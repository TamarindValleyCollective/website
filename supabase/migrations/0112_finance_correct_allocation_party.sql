-- Finance: correct the party on a posted salary allocation, with a reason and a permanent record.
--
-- A posted allocation is frozen (0083). 0086 added one exception: a party may be filled when it is EMPTY, and "an existing party is
-- never replaced here: that is still a reversal". A reversal only undoes money coming back on a line that moved money the other
-- way (a refund), so a salary DEBIT whose per-person split put a row on the wrong person has no way to be corrected: the row cannot
-- be deleted, reversed or re-pointed, and that person's total stays wrong for good.
--
-- The history import (scripts/import-payroll-history.mjs) found exactly this. In one family of rows a person who shares a bank
-- account with a partner had been matched to the partner's party. The bank line, its total and every amount are right; only the
-- name on some rows is wrong.
--
-- This adds the narrowest correction that fixes it, and nothing wider:
--   * only the party_id of a POSTED allocation may change; the amount, category, month, wording and line stay frozen;
--   * only an allocation in a SALARY category (fin_categories.is_salary) on a bank DEBIT, never a refund, never a reversal row;
--   * only from one real party to another (filling an empty party stays the job of 0086), and never into a merged or retired party;
--   * never in a closed month (reopening a month is a separate decision and is not made here);
--   * a written reason of at least ten characters, kept with the old and the new party in fin_allocation_party_corrections,
--     an append-only table: its rows can never be changed or deleted;
--   * only through the two functions below (a session setting the guard looks for, like 0086), granted to service_role alone.
-- The app writes its audit row (finance.allocation_party_corrected) BEFORE calling either function, as it does for every finance
-- write, and holds the second factor in front of it.
-- Public repository: nothing here is a real name, number or amount.

create table fin_allocation_party_corrections (
  id uuid primary key default gen_random_uuid(),
  entity_id uuid not null references fin_entities (id),
  allocation_id uuid not null references fin_allocations (id),
  old_party_id uuid not null references fin_parties (id),
  new_party_id uuid not null references fin_parties (id),
  reason text not null check (char_length(btrim(reason)) between 10 and 500),
  corrected_by uuid references staff_users (id),
  corrected_at timestamptz not null default now(),
  check (old_party_id <> new_party_id)
);
create index fin_allocation_party_corrections_alloc_idx on fin_allocation_party_corrections (allocation_id);

-- Append only: a correction is history.
create function fin_allocation_party_corrections_guard() returns trigger
language plpgsql set search_path = public as $$
begin
  raise exception 'a recorded correction is never changed or deleted';
end;
$$;
create trigger fin_allocation_party_corrections_guard_trg before update or delete on fin_allocation_party_corrections
  for each row execute function fin_allocation_party_corrections_guard();

alter table fin_allocation_party_corrections enable row level security;
revoke all on fin_allocation_party_corrections from anon, authenticated;

-- The guard of 0087, with one more narrow exception: party_id may change from one real party to another, only inside
-- fin_correct_allocation_party(ies). Everything else on a posted allocation stays frozen exactly as before.
create or replace function fin_allocations_guard() returns trigger
language plpgsql set search_path = public as $$
declare
  skip text[] := array['review_state', 'review_reason', 'reviewed_by', 'reviewed_at'];
begin
  if tg_op = 'DELETE' then
    if old.posted_at is not null then
      raise exception 'a posted allocation is never deleted; reverse it instead';
    end if;
    return old;
  end if;
  if old.posted_at is not null then
    if current_setting('fin.recategorise', true) = 'on' then skip := skip || array['category_id']; end if;
    if current_setting('fin.setparty', true) = 'on' and old.party_id is null and new.party_id is not null then
      skip := skip || array['party_id'];
    end if;
    if current_setting('fin.correctparty', true) = 'on' and old.party_id is not null and new.party_id is not null
       and new.party_id <> old.party_id then
      skip := skip || array['party_id'];
    end if;
    if (to_jsonb(new) - skip) is distinct from (to_jsonb(old) - skip) then
      raise exception 'a posted allocation cannot be changed; reverse it instead';
    end if;
  elsif new.posted_at is null and old.posted_at is not null then
    raise exception 'a posted allocation cannot be un-posted';
  end if;
  return new;
end;
$$;

-- One allocation. Returns 1 when the party changed, 0 when it already was that party (so a re-run changes nothing).
create function fin_correct_allocation_party(p_id uuid, p_party uuid, p_reason text, p_actor uuid) returns integer
language plpgsql security definer set search_path = public as $$
declare
  a record;
  target record;
begin
  if char_length(btrim(coalesce(p_reason, ''))) < 10 then raise exception 'give the reason for the correction (at least ten characters)'; end if;
  if char_length(btrim(p_reason)) > 500 then raise exception 'the reason is too long (500 characters at most)'; end if;

  select al.id, al.entity_id, al.party_id, al.period, al.posted_at, al.reverses_allocation_id, c.is_salary, l.direction
    into a
    from fin_allocations al
    join fin_bank_lines l on l.id = al.bank_line_id
    join fin_categories c on c.id = al.category_id
    where al.id = p_id for update of al;
  if not found then raise exception 'no such allocation'; end if;
  if a.posted_at is null then raise exception 'only a posted allocation is corrected here; a draft is simply edited'; end if;
  if a.reverses_allocation_id is not null then raise exception 'a reversal row is never corrected'; end if;
  if a.direction <> 'debit' or not coalesce(a.is_salary, false) then raise exception 'only a salary allocation on a bank debit can be corrected here'; end if;
  if a.party_id is null then raise exception 'this allocation has no party yet; fill it instead'; end if;

  select id, entity_id, active, merged_into into target from fin_parties where id = p_party;
  if not found then raise exception 'choose a party in the register'; end if;
  if target.entity_id <> a.entity_id then raise exception 'that party belongs to another entity'; end if;
  if target.merged_into is not null or not target.active then raise exception 'choose a party that is in use and not merged into another'; end if;

  if a.party_id = p_party then return 0; end if;
  if exists (select 1 from fin_periods p where p.entity_id = a.entity_id and p.month = a.period and p.status = 'closed') then
    raise exception 'that month is closed';
  end if;

  perform set_config('fin.correctparty', 'on', true);
  update fin_allocations set party_id = p_party where id = p_id;
  perform set_config('fin.correctparty', 'off', true);
  insert into fin_allocation_party_corrections (entity_id, allocation_id, old_party_id, new_party_id, reason, corrected_by)
    values (a.entity_id, p_id, a.party_id, p_party, btrim(p_reason), p_actor);
  return 1;
end;
$$;

-- Many at once, one reason, one transaction: either every row is corrected or none is.
create function fin_correct_allocation_parties(p_ids uuid[], p_parties uuid[], p_reason text, p_actor uuid) returns integer
language plpgsql security definer set search_path = public as $$
declare
  changed integer := 0;
  i integer;
begin
  if coalesce(array_length(p_ids, 1), 0) <> coalesce(array_length(p_parties, 1), 0) then raise exception 'one party for each allocation'; end if;
  if coalesce(array_length(p_ids, 1), 0) > 200 then raise exception 'at most 200 allocations in one correction'; end if;
  for i in 1 .. coalesce(array_length(p_ids, 1), 0) loop
    changed := changed + fin_correct_allocation_party(p_ids[i], p_parties[i], p_reason, p_actor);
  end loop;
  return changed;
end;
$$;

revoke all on function fin_allocation_party_corrections_guard() from public, anon, authenticated;
revoke all on function fin_correct_allocation_party(uuid, uuid, text, uuid), fin_correct_allocation_parties(uuid[], uuid[], text, uuid) from public, anon, authenticated;
grant execute on function fin_correct_allocation_party(uuid, uuid, text, uuid), fin_correct_allocation_parties(uuid[], uuid[], text, uuid) to service_role;

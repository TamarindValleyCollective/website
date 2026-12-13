-- Finance: correct the unit and the year of a posted Member maintenance allocation, with a reason and a permanent record.
--
-- A posted allocation is frozen (0083). 0084 added household_id (the unit the payment is against) and maintenance_year (the financial year it is for) and
-- said they are "set when a row is inserted and, like everything else on a posted row, then frozen: re-attributing a payment is a reversal and a new
-- allocation". That cannot be done for maintenance. A reversal only undoes money coming back, on a line that moves money the other way (a refund, 0083), so a
-- maintenance CREDIT that was posted without a unit or a year, or against the wrong unit or year, has no way to be put right: the row cannot be deleted,
-- reversed or re-pointed, and the unit's total for that year stays wrong for good. docs/finance/FINANCE.md already names the answer: "a narrowly-scoped audited
-- 'set the unit' function is the way, not editing rows".
--
-- Real cases from the maintenance collections review: payments posted with the right payer and the right "Maintenance (YY-YY)" wording but no unit and no year,
-- payments posted to a neighbouring unit, and a payment that arrived through a payment gateway and was posted against the wrong unit of two.
--
-- This adds the narrowest correction that fixes it, and nothing wider (the same shape as 0112, which does it for the party of a salary row):
--   * only household_id and maintenance_year of a POSTED allocation may change; the amount, category, party, month, wording and line stay frozen;
--   * only an allocation in a MEMBER CONTRIBUTION category (fin_categories.type = 'member_contribution'), never a reversal row, never a draft (a draft is edited);
--   * both are given: a unit that exists in member_households and a year like 2024-25 whose second half follows the first (2024-25, never 2024-27);
--   * never in a closed month (reopening a month is a separate decision and is not made here);
--   * a written reason of at least ten characters, kept with the old and the new unit and year in fin_allocation_unit_corrections, an append-only table: its
--     rows can never be changed or deleted;
--   * only through the two functions below (a session setting the guard looks for, like 0086 and 0112), granted to service_role alone.
-- The app writes its audit row (finance.allocation_unit_corrected) BEFORE calling either function, as it does for every finance write, and holds the second factor
-- in front of it.
-- Public repository: nothing here is a real name, number or amount.

create table fin_allocation_unit_corrections (
  id uuid primary key default gen_random_uuid(),
  entity_id uuid not null references fin_entities (id),
  allocation_id uuid not null references fin_allocations (id),
  old_household_id uuid references member_households (id),
  new_household_id uuid not null references member_households (id),
  old_maintenance_year text,
  new_maintenance_year text not null check (new_maintenance_year ~ '^[0-9]{4}-[0-9]{2}$'),
  reason text not null check (char_length(btrim(reason)) between 10 and 500),
  corrected_by uuid references staff_users (id),
  corrected_at timestamptz not null default now(),
  check (old_household_id is distinct from new_household_id or old_maintenance_year is distinct from new_maintenance_year)
);
create index fin_allocation_unit_corrections_alloc_idx on fin_allocation_unit_corrections (allocation_id);

-- Append only: a correction is history.
create function fin_allocation_unit_corrections_guard() returns trigger
language plpgsql set search_path = public as $$
begin
  raise exception 'a recorded correction is never changed or deleted';
end;
$$;
create trigger fin_allocation_unit_corrections_guard_trg before update or delete on fin_allocation_unit_corrections
  for each row execute function fin_allocation_unit_corrections_guard();

alter table fin_allocation_unit_corrections enable row level security;
revoke all on fin_allocation_unit_corrections from anon, authenticated;

-- The guard of 0112, with one more narrow exception: household_id and maintenance_year may change, only inside fin_correct_allocation_unit(s). Everything else on a
-- posted allocation stays frozen exactly as before.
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
    if current_setting('fin.correctunit', true) = 'on' then
      skip := skip || array['household_id', 'maintenance_year'];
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

-- One allocation. Returns 1 when the unit or the year changed, 0 when it already was that unit and year (so a re-run changes nothing).
create function fin_correct_allocation_unit(p_id uuid, p_household uuid, p_year text, p_reason text, p_actor uuid) returns integer
language plpgsql security definer set search_path = public as $$
declare
  a record;
begin
  if char_length(btrim(coalesce(p_reason, ''))) < 10 then raise exception 'give the reason for the correction (at least ten characters)'; end if;
  if char_length(btrim(p_reason)) > 500 then raise exception 'the reason is too long (500 characters at most)'; end if;
  if p_household is null then raise exception 'choose the unit'; end if;
  if p_year is null or p_year !~ '^[0-9]{4}-[0-9]{2}$' then raise exception 'the maintenance year looks like 2025-26'; end if;
  if substr(p_year, 6, 2)::int <> (substr(p_year, 1, 4)::int + 1) % 100 then raise exception 'the maintenance year runs from one year to the next, like 2025-26'; end if;
  if not exists (select 1 from member_households where id = p_household) then raise exception 'choose a unit that is in the member register'; end if;

  select al.id, al.entity_id, al.household_id, al.maintenance_year, al.period, al.posted_at, al.reverses_allocation_id, c.type as category_type
    into a
    from fin_allocations al
    join fin_categories c on c.id = al.category_id
    where al.id = p_id for update of al;
  if not found then raise exception 'no such allocation'; end if;
  if a.posted_at is null then raise exception 'only a posted allocation is corrected here; a draft is simply edited'; end if;
  if a.reverses_allocation_id is not null then raise exception 'a reversal row is never corrected'; end if;
  if a.category_type <> 'member_contribution' then raise exception 'only a member maintenance allocation can be corrected here'; end if;

  if a.household_id is not distinct from p_household and a.maintenance_year is not distinct from p_year then return 0; end if;
  if exists (select 1 from fin_periods p where p.entity_id = a.entity_id and p.month = a.period and p.status = 'closed') then
    raise exception 'that month is closed';
  end if;

  perform set_config('fin.correctunit', 'on', true);
  update fin_allocations set household_id = p_household, maintenance_year = p_year where id = p_id;
  perform set_config('fin.correctunit', 'off', true);
  insert into fin_allocation_unit_corrections (entity_id, allocation_id, old_household_id, new_household_id, old_maintenance_year, new_maintenance_year, reason, corrected_by)
    values (a.entity_id, p_id, a.household_id, p_household, a.maintenance_year, p_year, btrim(p_reason), p_actor);
  return 1;
end;
$$;

-- Many at once, one reason, one transaction: either every row is corrected or none is.
create function fin_correct_allocation_units(p_ids uuid[], p_households uuid[], p_years text[], p_reason text, p_actor uuid) returns integer
language plpgsql security definer set search_path = public as $$
declare
  changed integer := 0;
  i integer;
begin
  if coalesce(array_length(p_ids, 1), 0) <> coalesce(array_length(p_households, 1), 0)
     or coalesce(array_length(p_ids, 1), 0) <> coalesce(array_length(p_years, 1), 0) then raise exception 'one unit and one year for each allocation'; end if;
  if coalesce(array_length(p_ids, 1), 0) > 200 then raise exception 'at most 200 allocations in one correction'; end if;
  for i in 1 .. coalesce(array_length(p_ids, 1), 0) loop
    changed := changed + fin_correct_allocation_unit(p_ids[i], p_households[i], p_years[i], p_reason, p_actor);
  end loop;
  return changed;
end;
$$;

revoke all on function fin_allocation_unit_corrections_guard() from public, anon, authenticated;
revoke all on function fin_correct_allocation_unit(uuid, uuid, text, text, uuid), fin_correct_allocation_units(uuid[], uuid[], text[], text, uuid) from public, anon, authenticated;
grant execute on function fin_correct_allocation_unit(uuid, uuid, text, text, uuid), fin_correct_allocation_units(uuid[], uuid[], text[], text, uuid) to service_role;

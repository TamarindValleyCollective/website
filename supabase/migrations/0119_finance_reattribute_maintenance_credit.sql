-- Finance: put a mislabelled posted CREDIT right as Member maintenance (category, unit, year, payer and wording together), with a reason and a permanent record.
--
-- A posted allocation is frozen (0083). The narrow exceptions since then cannot fix a maintenance payment that was posted under the WRONG CATEGORY and the wrong payer:
--   * 0083 `fin_recategorise_allocations` moves the category only, and leaves no unit, year, payer or wording behind it;
--   * 0086 fills a party only when it is empty, and 0112 replaces a party only on a salary debit;
--   * 0118 sets the unit and the year, but only on a row that is already a Member maintenance row.
-- A reversal cannot undo a credit (0083). So a maintenance credit that was bulk-posted as, say, an online purchase to a shop, has no way to become what it was: the member's
-- year stays unpaid in every view for good. The maintenance collections review found exactly this: a run of payments posted by hand in one batch under a shop and a purchase
-- wording, which the Dashboard's Maintenance view then showed as owing.
--
-- This adds the narrowest correction that fixes it, and nothing wider (the same shape as 0112 and 0118):
--   * only a POSTED allocation on a bank CREDIT, never a reversal row, never a draft (a draft is edited), never a refund;
--   * only a row whose category is NOT already a member contribution (a Member maintenance row is corrected by 0118);
--   * it becomes a Member maintenance row: the category is the one active `member_contribution` category (exactly one must exist), the unit must be in member_households,
--     the year looks like 2024-25 and runs from one year to the next, the payer must be an active, unmerged party, and the wording becomes "Maintenance (YY-YY)";
--   * the amount, month, line and everything else stay frozen;
--   * never in a closed month (reopening a month is a separate decision and is not made here);
--   * a written reason of at least ten characters, kept with the old and the new category, payer, unit, year and wording in fin_allocation_reattributions, an append-only
--     table: its rows can never be changed or deleted;
--   * only through the two functions below (a session setting the guard looks for, like 0086, 0112 and 0118), granted to service_role alone.
-- Moving money from one category to another changes the budget bucket it counts in, as 0083 says of any recategorisation. The app asks for the second factor and writes
-- its audit row (finance.allocation_reattributed) BEFORE calling either function, as it does for every finance write.
-- Public repository: nothing here is a real name, number or amount.

create table fin_allocation_reattributions (
  id uuid primary key default gen_random_uuid(),
  entity_id uuid not null references fin_entities (id),
  allocation_id uuid not null references fin_allocations (id),
  old_category_id uuid not null references fin_categories (id),
  new_category_id uuid not null references fin_categories (id),
  old_party_id uuid references fin_parties (id),
  new_party_id uuid not null references fin_parties (id),
  old_household_id uuid references member_households (id),
  new_household_id uuid not null references member_households (id),
  old_maintenance_year text,
  new_maintenance_year text not null check (new_maintenance_year ~ '^[0-9]{4}-[0-9]{2}$'),
  old_nature text,
  new_nature text not null,
  reason text not null check (char_length(btrim(reason)) between 10 and 500),
  corrected_by uuid references staff_users (id),
  corrected_at timestamptz not null default now()
);
create index fin_allocation_reattributions_alloc_idx on fin_allocation_reattributions (allocation_id);

-- Append only: a correction is history.
create function fin_allocation_reattributions_guard() returns trigger
language plpgsql set search_path = public as $$
begin
  raise exception 'a recorded correction is never changed or deleted';
end;
$$;
create trigger fin_allocation_reattributions_guard_trg before update or delete on fin_allocation_reattributions
  for each row execute function fin_allocation_reattributions_guard();

alter table fin_allocation_reattributions enable row level security;
revoke all on fin_allocation_reattributions from anon, authenticated;

-- The guard of 0118, with one more narrow exception: category, party, unit, year and wording may change, only inside fin_reattribute_maintenance_credit(s).
-- Everything else on a posted allocation stays frozen exactly as before.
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
    if current_setting('fin.reattribute', true) = 'on' then
      skip := skip || array['category_id', 'party_id', 'household_id', 'maintenance_year', 'nature'];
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

-- One allocation. Returns 1 when it was corrected, 0 when it already is a Member maintenance row for that unit, year and payer (so a re-run changes nothing).
create function fin_reattribute_maintenance_credit(p_id uuid, p_household uuid, p_year text, p_party uuid, p_reason text, p_actor uuid) returns integer
language plpgsql security definer set search_path = public as $$
declare
  a record;
  to_category uuid;
  wording text;
begin
  if char_length(btrim(coalesce(p_reason, ''))) < 10 then raise exception 'give the reason for the correction (at least ten characters)'; end if;
  if char_length(btrim(p_reason)) > 500 then raise exception 'the reason is too long (500 characters at most)'; end if;
  if p_household is null then raise exception 'choose the unit'; end if;
  if p_party is null then raise exception 'choose who paid'; end if;
  if p_year is null or p_year !~ '^[0-9]{4}-[0-9]{2}$' then raise exception 'the maintenance year looks like 2025-26'; end if;
  if substr(p_year, 6, 2)::int <> (substr(p_year, 1, 4)::int + 1) % 100 then raise exception 'the maintenance year runs from one year to the next, like 2025-26'; end if;
  if not exists (select 1 from member_households where id = p_household) then raise exception 'choose a unit that is in the member register'; end if;
  if not exists (select 1 from fin_parties where id = p_party and active and merged_into is null) then raise exception 'choose a party that is in use and not merged'; end if;

  select id into to_category from fin_categories where type = 'member_contribution' and active;
  if to_category is null then raise exception 'there is no active Member maintenance category'; end if;
  if (select count(*) from fin_categories where type = 'member_contribution' and active) <> 1 then raise exception 'there is more than one active Member maintenance category'; end if;

  select al.id, al.entity_id, al.category_id, al.party_id, al.household_id, al.maintenance_year, al.nature, al.period, al.posted_at, al.reverses_allocation_id,
         c.type as category_type, l.direction as line_direction
    into a
    from fin_allocations al
    join fin_categories c on c.id = al.category_id
    join fin_bank_lines l on l.id = al.bank_line_id
    where al.id = p_id for update of al;
  if not found then raise exception 'no such allocation'; end if;
  if a.posted_at is null then raise exception 'only a posted allocation is corrected here; a draft is simply edited'; end if;
  if a.reverses_allocation_id is not null then raise exception 'a reversal row is never corrected'; end if;
  if a.line_direction <> 'credit' then raise exception 'only money received can be corrected here'; end if;
  if a.category_type = 'member_contribution' then raise exception 'this is already a member maintenance allocation; correct its unit and year instead'; end if;
  if exists (select 1 from fin_periods p where p.entity_id = a.entity_id and p.month = a.period and p.status = 'closed') then
    raise exception 'that month is closed';
  end if;

  wording := 'Maintenance (' || substr(p_year, 3, 2) || '-' || substr(p_year, 6, 2) || ')';
  perform set_config('fin.reattribute', 'on', true);
  update fin_allocations set category_id = to_category, party_id = p_party, household_id = p_household, maintenance_year = p_year, nature = wording where id = p_id;
  perform set_config('fin.reattribute', 'off', true);
  insert into fin_allocation_reattributions (entity_id, allocation_id, old_category_id, new_category_id, old_party_id, new_party_id, old_household_id, new_household_id,
                                              old_maintenance_year, new_maintenance_year, old_nature, new_nature, reason, corrected_by)
    values (a.entity_id, p_id, a.category_id, to_category, a.party_id, p_party, a.household_id, p_household, a.maintenance_year, p_year, a.nature, wording, btrim(p_reason), p_actor);
  return 1;
end;
$$;

-- Many at once, one reason, one transaction: either every row is corrected or none is.
create function fin_reattribute_maintenance_credits(p_ids uuid[], p_households uuid[], p_years text[], p_parties uuid[], p_reason text, p_actor uuid) returns integer
language plpgsql security definer set search_path = public as $$
declare
  changed integer := 0;
  i integer;
begin
  if coalesce(array_length(p_ids, 1), 0) <> coalesce(array_length(p_households, 1), 0)
     or coalesce(array_length(p_ids, 1), 0) <> coalesce(array_length(p_years, 1), 0)
     or coalesce(array_length(p_ids, 1), 0) <> coalesce(array_length(p_parties, 1), 0) then raise exception 'one unit, one year and one payer for each allocation'; end if;
  if coalesce(array_length(p_ids, 1), 0) > 50 then raise exception 'at most 50 allocations in one correction'; end if;
  for i in 1 .. coalesce(array_length(p_ids, 1), 0) loop
    changed := changed + fin_reattribute_maintenance_credit(p_ids[i], p_households[i], p_years[i], p_parties[i], p_reason, p_actor);
  end loop;
  return changed;
end;
$$;

revoke all on function fin_allocation_reattributions_guard() from public, anon, authenticated;
revoke all on function fin_reattribute_maintenance_credit(uuid, uuid, text, uuid, text, uuid), fin_reattribute_maintenance_credits(uuid[], uuid[], text[], uuid[], text, uuid) from public, anon, authenticated;
grant execute on function fin_reattribute_maintenance_credit(uuid, uuid, text, uuid, text, uuid), fin_reattribute_maintenance_credits(uuid[], uuid[], text[], uuid[], text, uuid) to service_role;

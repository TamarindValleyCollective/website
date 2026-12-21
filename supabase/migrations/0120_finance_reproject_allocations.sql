-- Finance: move a posted capital allocation to the project it belongs to, with a reason and a permanent record.
--
-- A posted allocation is frozen (0083). The narrow exceptions since then (0083 category, 0086 and 0112 party, 0118 unit and year, 0119 maintenance credits) leave out the
-- PROJECT. A reversal only undoes money coming back, on a line that moves money the other way (a refund, 0083), and the save route refuses a line that is already posted.
-- So a capital payment posted to a placeholder project ("details to add"), or to no project, has no way to be put against the project it was really for, and a project's
-- spend against its budget stays wrong for good. The project is a label on the payment: it is not money, so changing it never changes what was paid, when, or to whom.
--
-- This adds the narrowest correction that fixes it, and nothing wider (the same shape as 0118 and 0119):
--   * only project_id of a POSTED allocation may change; the amount, month, line, category, party, unit, year and wording stay frozen;
--   * only an allocation in a CAPITAL category (fin_categories.type = 'capex'), never a reversal row, never a draft (a draft is edited);
--   * never one that has been refunded or reversed (the refund row carries the project of what it undoes, and the two must not part);
--   * the project must exist for the same entity and must not be cancelled; it may belong to any financial year (a project is funded in one year and its payments fall in
--     the years that follow, so the payment's own month is never compared with the project's year);
--   * never in a closed month (reopening a month is a separate decision and is not made here);
--   * a written reason of at least ten characters, kept with the old and the new project in fin_allocation_reprojections, an append-only table: its rows can never be
--     changed or deleted;
--   * only through the two functions below (a session setting the guard looks for, like 0086, 0112, 0118 and 0119), granted to service_role alone.
-- The app asks for the second factor and writes its audit row (finance.allocation_reprojected) BEFORE calling either function, as it does for every finance write.
-- Public repository: nothing here is a real name, number or amount.

create table fin_allocation_reprojections (
  id uuid primary key default gen_random_uuid(),
  entity_id uuid not null references fin_entities (id),
  allocation_id uuid not null references fin_allocations (id),
  old_project_id uuid references fin_projects (id),
  new_project_id uuid not null references fin_projects (id),
  reason text not null check (char_length(btrim(reason)) between 10 and 500),
  corrected_by uuid references staff_users (id),
  corrected_at timestamptz not null default now(),
  check (old_project_id is distinct from new_project_id)
);
create index fin_allocation_reprojections_alloc_idx on fin_allocation_reprojections (allocation_id);

-- Append only: a correction is history.
create function fin_allocation_reprojections_guard() returns trigger
language plpgsql set search_path = public as $$
begin
  raise exception 'a recorded correction is never changed or deleted';
end;
$$;
create trigger fin_allocation_reprojections_guard_trg before update or delete on fin_allocation_reprojections
  for each row execute function fin_allocation_reprojections_guard();

alter table fin_allocation_reprojections enable row level security;
revoke all on fin_allocation_reprojections from anon, authenticated;

-- The guard of 0119, with one more narrow exception: project_id may change, only inside fin_reproject_allocation(s). Everything else on a posted allocation stays frozen
-- exactly as before.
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
    if current_setting('fin.reproject', true) = 'on' then
      skip := skip || array['project_id'];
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

-- One allocation. Returns 1 when it was moved, 0 when it already belongs to that project (so a re-run changes nothing).
create function fin_reproject_allocation(p_id uuid, p_project uuid, p_reason text, p_actor uuid) returns integer
language plpgsql security definer set search_path = public as $$
declare
  a record;
begin
  if char_length(btrim(coalesce(p_reason, ''))) < 10 then raise exception 'give the reason for the correction (at least ten characters)'; end if;
  if char_length(btrim(p_reason)) > 500 then raise exception 'the reason is too long (500 characters at most)'; end if;
  if p_project is null then raise exception 'choose the project'; end if;

  select al.id, al.entity_id, al.project_id, al.period, al.posted_at, al.reverses_allocation_id, c.type as category_type
    into a
    from fin_allocations al
    join fin_categories c on c.id = al.category_id
    where al.id = p_id for update of al;
  if not found then raise exception 'no such allocation'; end if;
  if a.posted_at is null then raise exception 'only a posted allocation is moved here; a draft is simply edited'; end if;
  if a.reverses_allocation_id is not null then raise exception 'a reversal row is never moved'; end if;
  if a.category_type <> 'capex' then raise exception 'only a capital payment belongs to a project'; end if;
  if exists (select 1 from fin_allocations r where r.reverses_allocation_id = p_id) then raise exception 'this payment has been refunded or reversed; its project cannot be changed'; end if;
  if not exists (select 1 from fin_projects p where p.id = p_project and p.entity_id = a.entity_id and p.status <> 'cancelled') then
    raise exception 'choose a project that exists and is not cancelled';
  end if;
  if exists (select 1 from fin_periods p where p.entity_id = a.entity_id and p.month = a.period and p.status = 'closed') then
    raise exception 'that month is closed';
  end if;
  if a.project_id is not distinct from p_project then return 0; end if;

  perform set_config('fin.reproject', 'on', true);
  update fin_allocations set project_id = p_project where id = p_id;
  perform set_config('fin.reproject', 'off', true);
  insert into fin_allocation_reprojections (entity_id, allocation_id, old_project_id, new_project_id, reason, corrected_by)
    values (a.entity_id, p_id, a.project_id, p_project, btrim(p_reason), p_actor);
  return 1;
end;
$$;

-- Many at once, one reason, one transaction: either every row is moved or none is. Each allocation has its own project.
create function fin_reproject_allocations(p_ids uuid[], p_projects uuid[], p_reason text, p_actor uuid) returns integer
language plpgsql security definer set search_path = public as $$
declare
  changed integer := 0;
  i integer;
begin
  if coalesce(array_length(p_ids, 1), 0) <> coalesce(array_length(p_projects, 1), 0) then raise exception 'one project for each allocation'; end if;
  if coalesce(array_length(p_ids, 1), 0) > 50 then raise exception 'at most 50 allocations in one correction'; end if;
  for i in 1 .. coalesce(array_length(p_ids, 1), 0) loop
    changed := changed + fin_reproject_allocation(p_ids[i], p_projects[i], p_reason, p_actor);
  end loop;
  return changed;
end;
$$;

revoke all on function fin_allocation_reprojections_guard() from public, anon, authenticated;
revoke all on function fin_reproject_allocation(uuid, uuid, text, uuid), fin_reproject_allocations(uuid[], uuid[], text, uuid) from public, anon, authenticated;
grant execute on function fin_reproject_allocation(uuid, uuid, text, uuid), fin_reproject_allocations(uuid[], uuid[], text, uuid) to service_role;

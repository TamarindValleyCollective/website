-- Finance: what payroll prepared in the page needs to store (the first slice of session 09b, docs/finance/sessions/09-payroll.md).
--
-- Until now the farm manager typed each person's net pay for the month and the app recorded it. In the page he keys in the month's working days,
-- then each person's days worked, any extra work pay, any bonus and the advance recovered, and the payout is worked out for him:
--
--   pay for the days = monthly pay x days worked / the month's working days, in whole rupees, rounded half up
--   payout           = pay for the days + extra work pay + bonus - advance recovered
--
-- The working days are calendar days less weekly offs and holidays, decided for the month by the farm manager (the employee policy). Days worked may be
-- more than the working days (a weekly off was worked, paid at the daily rate) and takes half days; it is capped at 31, as before.
--
-- This adds only what that needs to be stored:
--
--   * fin_employee_pay: a person's monthly pay with history, so a raise never changes an old run. A month's pay is the live row with the latest
--     effective_from not after that month (fin_employee_pay_for). Append-only, like the advance register (0114): a mistake is voided once with a reason
--     and the right row is added. Only the approver's side writes it (increments are decided once a year); the app enforces who.
--   * fin_payroll_runs.working_days: the month's working days, on a salary run (a bonus run has none).
--   * fin_payroll_lines.bonus_paise, extra_pay_paise, adjustment_note: whole rupees each, and a note for either. A note is asked for by the screen, not required here.
--     agreed_pay_paise (0105) is the snapshot of the monthly pay used for the line; days_worked and advance_deducted_paise already exist.
--   * fin_payroll_net_paise(): the one formula, in SQL. The same rule is netPayPaise in scripts/lib/finance-payroll.mjs, and a test holds the two to the same answers.
--
-- Rules enforced here, not only in the screens:
--   * When a line has monthly pay and days worked and its run has working days, net_paise must be the formula's result.
--   * Once the file is generated, the inputs are history along with the amounts: bonus, extra pay, the note, monthly pay, days worked and the advance
--     deducted can no longer change (0105 froze only the net and the account; the advance recovery is what the register (0114) records, so it must not drift).
--   * A run's working days cannot change once its file is generated, and a run cannot be confirmed while any of its lines disagrees with the formula.
--
-- Same posture as the other fin_ tables (0077): RLS on with no policies, anon and authenticated revoked, service role only.
-- Public repository: nothing here is a real name, number or amount.

-- ---- the formula ----------------------------------------------------------------------------------------------------------------
-- Integer arithmetic, so the answer is exact: rupees x tenths of a day / (working days x 10), rounded half up as floor((2n + d) / 2d).
create function fin_payroll_net_paise(
  monthly_pay_paise bigint, days_worked numeric, working_days integer,
  bonus_paise bigint, extra_pay_paise bigint, advance_deducted_paise bigint
) returns bigint
language sql
immutable
set search_path = ''
as $$
  select (
    floor((2 * (monthly_pay_paise / 100) * round(days_worked * 10) + working_days * 10)::numeric / (2 * working_days * 10)) * 100
    + coalesce(bonus_paise, 0) + coalesce(extra_pay_paise, 0) - coalesce(advance_deducted_paise, 0)
  )::bigint
$$;

-- ---- a person's monthly pay, with history ---------------------------------------------------------------------------------------
create table fin_employee_pay (
  id uuid primary key default gen_random_uuid(),
  entity_id uuid not null references fin_entities (id),
  employee_id uuid not null references fin_employees (id),
  -- Whole rupees, as paise.
  monthly_pay_paise bigint not null check (monthly_pay_paise > 0 and monthly_pay_paise % 100 = 0),
  -- The first day of the first salary month this pay applies to.
  effective_from date not null check (extract(day from effective_from) = 1),
  note text check (note is null or (char_length(btrim(note)) between 1 and 200 and note !~ '[0-9]{9,}')),
  set_by uuid references staff_users (id),
  created_at timestamptz not null default now(),
  voided_at timestamptz,
  voided_by uuid references staff_users (id),
  void_reason text check (void_reason is null or char_length(btrim(void_reason)) between 3 and 200),
  check ((voided_at is null) = (voided_by is null) and (voided_at is null) = (void_reason is null))
);
-- One live pay per person per starting month.
create unique index fin_employee_pay_live_idx on fin_employee_pay (employee_id, effective_from) where voided_at is null;
create index fin_employee_pay_employee_idx on fin_employee_pay (employee_id, effective_from desc);

create function fin_employee_pay_guard() returns trigger
language plpgsql
set search_path = ''
as $$
declare
  emp record;
begin
  if tg_op = 'DELETE' then
    raise exception 'pay rows are never deleted: void the row with a reason';
  end if;
  if tg_op = 'UPDATE' then
    -- The only change ever allowed is to void a live row, once.
    if old.voided_at is not null
       or new.voided_at is null
       or new.id is distinct from old.id
       or new.entity_id is distinct from old.entity_id
       or new.employee_id is distinct from old.employee_id
       or new.monthly_pay_paise is distinct from old.monthly_pay_paise
       or new.effective_from is distinct from old.effective_from
       or new.note is distinct from old.note
       or new.set_by is distinct from old.set_by
       or new.created_at is distinct from old.created_at then
      raise exception 'pay rows are never edited: void the row with a reason and add the right one';
    end if;
    return new;
  end if;
  select entity_id into emp from public.fin_employees where id = new.employee_id;
  if emp.entity_id is distinct from new.entity_id then
    raise exception 'the employee belongs to a different entity';
  end if;
  if new.voided_at is not null then
    raise exception 'a pay row cannot be created already voided';
  end if;
  return new;
end;
$$;
create trigger fin_employee_pay_guard_trg
  before insert or update or delete on fin_employee_pay
  for each row execute function fin_employee_pay_guard();

-- A month's pay: the live row with the latest effective_from not after the month (any day of it). Null when none applies yet.
create function fin_employee_pay_for(p_employee_id uuid, p_month date) returns bigint
language sql
stable
set search_path = ''
as $$
  select p.monthly_pay_paise
  from public.fin_employee_pay p
  where p.employee_id = p_employee_id and p.voided_at is null and p.effective_from <= date_trunc('month', p_month)::date
  order by p.effective_from desc
  limit 1
$$;

-- ---- the month's working days, and the line's extra amounts ---------------------------------------------------------------------
alter table fin_payroll_runs
  add column working_days smallint check (working_days is null or working_days between 1 and 31),
  add constraint fin_payroll_runs_working_days_salary check (working_days is null or run_type = 'salary');

alter table fin_payroll_lines
  add column bonus_paise bigint check (bonus_paise is null or (bonus_paise >= 0 and bonus_paise % 100 = 0)),
  add column extra_pay_paise bigint check (extra_pay_paise is null or (extra_pay_paise >= 0 and extra_pay_paise % 100 = 0)),
  add column adjustment_note text check (adjustment_note is null or (char_length(btrim(adjustment_note)) between 1 and 200 and adjustment_note !~ '[0-9]{9,}'));

-- ---- the guards -----------------------------------------------------------------------------------------------------------------
-- 0105's guard, with the inputs frozen along with the amounts once the file is generated, and the net held to the formula while the run can still change.
create or replace function fin_payroll_lines_guard() returns trigger
language plpgsql
set search_path = ''
as $$
declare
  run record;
  expected bigint;
begin
  select status, working_days into run from public.fin_payroll_runs where id = coalesce(new.run_id, old.run_id);
  if tg_op = 'DELETE' then
    if run.status <> 'draft' then
      raise exception 'a payroll line cannot be deleted once the run has been confirmed';
    end if;
    return old;
  end if;
  if tg_op = 'INSERT' and run.status <> 'draft' then
    raise exception 'lines can only be added to a draft run';
  end if;
  if tg_op = 'UPDATE' and run.status not in ('draft', 'confirmed')
     and (new.net_paise is distinct from old.net_paise
          or new.employee_id is distinct from old.employee_id
          or new.run_id is distinct from old.run_id
          or new.party_account_id is distinct from old.party_account_id
          or new.account_last4 is distinct from old.account_last4
          or new.account_fingerprint is distinct from old.account_fingerprint
          or new.reference is distinct from old.reference
          or new.agreed_pay_paise is distinct from old.agreed_pay_paise
          or new.days_worked is distinct from old.days_worked
          or new.advance_deducted_paise is distinct from old.advance_deducted_paise
          or new.bonus_paise is distinct from old.bonus_paise
          or new.extra_pay_paise is distinct from old.extra_pay_paise
          or new.adjustment_note is distinct from old.adjustment_note) then
    raise exception 'a payroll line is fixed once the file has been generated';
  end if;
  -- While the run can still change, a line with monthly pay, days worked and a run with working days must come to exactly what the formula says.
  if run.status in ('draft', 'confirmed') and new.agreed_pay_paise is not null and new.days_worked is not null and run.working_days is not null then
    expected := public.fin_payroll_net_paise(new.agreed_pay_paise, new.days_worked, run.working_days, new.bonus_paise, new.extra_pay_paise, new.advance_deducted_paise);
    if new.net_paise is distinct from expected then
      raise exception 'the net must be monthly pay x days worked / working days, plus extra work pay and bonus, less the advance recovered';
    end if;
  end if;
  return new;
end;
$$;

create function fin_payroll_runs_guard() returns trigger
language plpgsql
set search_path = ''
as $$
begin
  if old.status in ('file_generated', 'approved', 'settled') and new.working_days is distinct from old.working_days then
    raise exception 'the working days are fixed once the file has been generated';
  end if;
  -- Confirming checks every line against the formula, so changing the working days after the lines were written cannot slip through.
  if old.status = 'draft' and new.status = 'confirmed' and new.working_days is not null and exists (
    select 1 from public.fin_payroll_lines l
    where l.run_id = new.id and l.agreed_pay_paise is not null and l.days_worked is not null
      and l.net_paise is distinct from public.fin_payroll_net_paise(l.agreed_pay_paise, l.days_worked, new.working_days, l.bonus_paise, l.extra_pay_paise, l.advance_deducted_paise)
  ) then
    raise exception 'a line no longer matches the working days: save the lines again before confirming';
  end if;
  return new;
end;
$$;
create trigger fin_payroll_runs_guard_trg
  before update on fin_payroll_runs
  for each row execute function fin_payroll_runs_guard();

alter table fin_employee_pay enable row level security;
revoke all on fin_employee_pay from anon, authenticated;
revoke all on function fin_employee_pay_guard() from public, anon, authenticated;
revoke all on function fin_employee_pay_for(uuid, date) from public, anon, authenticated;
revoke all on function fin_payroll_net_paise(bigint, numeric, integer, bigint, bigint, bigint) from public, anon, authenticated;
revoke all on function fin_payroll_runs_guard() from public, anon, authenticated;

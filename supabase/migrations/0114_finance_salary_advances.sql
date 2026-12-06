-- Finance: the salary advance register.
--
-- An advance is money paid to an employee from the bank outside a payroll run, then recovered over several months as a reduced
-- payout. Today the bank payment is booked as an ordinary Salaries posting (often with "Salary Advance" typed into its nature), the
-- recovery is only a number typed into the monthly salary sheet, and nothing adds the two up, so nobody can say what an employee
-- still owes. This register keeps the two sides together and adds them up. It does not calculate salary: the sheet still does that,
-- and a payroll run still records the net actually paid (and, optionally, the advance deducted from it: fin_payroll_lines).
--
-- One table of entries per employee, four kinds:
--   opening    what was already owed when this register began (one per person; advances given before the ledger starts, or
--              before this register, cannot be linked to a bank posting, so they are carried as a single figure);
--   given      an advance paid from the bank: normally linked to the Salaries posting that records it (allocation_id), which is
--              left exactly as it is: nothing already posted is changed;
--   recovered  an amount taken off a month's pay: from a payroll run's "advance deducted" (payroll_line_id), or typed in from a
--              salary sheet for months before the app made the runs (source 'sheet');
--   waived     an amount the organisation decides not to recover.
-- Outstanding = opening + given - recovered - waived. A view adds it up. It can go negative if entries are keyed out of order or
-- a recovery is mistyped; that is shown, not hidden or refused, because a refusal would make correcting history impossible.
--
-- Entries are never edited or deleted (a guard refuses both). A mistake is voided with a reason, once, and a void leaves the row in
-- place and out of the sums; the right entry is then added. Rules enforced here, not only in the screens: a recovery taken from a
-- payroll line must match that line's person and its "advance deducted"; a given advance linked to a posting must be to that
-- person's party and no more than the posting; one posting and one payroll line are each used at most once; one opening per person;
-- whole rupees; a note never holds an account number.
--
-- Month convention: for a recovery, occurred_on is the first day of the salary month it was deducted from. For a given advance it is
-- the bank date. For an opening entry it is the date the figure is true as of.
--
-- The app writes its audit row (finance.salary_advance_recorded / finance.salary_advance_voided) BEFORE each write, as it does for
-- every finance write. fin_audit_log has no list of allowed action names, so nothing changes there.
--
-- Employees who have left and were paid before the employee table existed need a (inactive) fin_employees row before they can have
-- entries; that is data, loaded by the app or by hand, not part of this migration.
--
-- Same posture as the other fin_ tables (0077): RLS on with no policies, anon/authenticated revoked, service role only.
-- Public repository: nothing here is a real name, number or amount.

create table fin_salary_advances (
  id uuid primary key default gen_random_uuid(),
  entity_id uuid not null references fin_entities (id),
  employee_id uuid not null references fin_employees (id),
  kind text not null check (kind in ('opening', 'given', 'recovered', 'waived')),
  -- Whole rupees, as paise, like a payout.
  amount_paise bigint not null check (amount_paise > 0 and amount_paise % 100 = 0),
  occurred_on date not null,
  -- The Salaries posting that records a given advance, and the payroll line that carried a recovery.
  allocation_id uuid references fin_allocations (id),
  payroll_line_id uuid references fin_payroll_lines (id),
  -- Where the entry came from: the ledger posting, a payroll run, a salary sheet keyed in for older months, or typed by hand.
  source text not null check (source in ('ledger', 'payroll', 'sheet', 'manual')),
  note text check (note is null or (char_length(btrim(note)) between 1 and 200 and note !~ '[0-9]{9,}')),
  created_by uuid references staff_users (id),
  created_at timestamptz not null default now(),
  voided_at timestamptz,
  voided_by uuid references staff_users (id),
  void_reason text check (void_reason is null or char_length(btrim(void_reason)) between 3 and 200),
  check ((voided_at is null) = (voided_by is null) and (voided_at is null) = (void_reason is null)),
  check (allocation_id is null or kind = 'given'),
  check (payroll_line_id is null or kind = 'recovered'),
  check (source <> 'ledger' or (kind = 'given' and allocation_id is not null)),
  check (source <> 'payroll' or (kind = 'recovered' and payroll_line_id is not null)),
  check (kind <> 'recovered' or source in ('payroll', 'sheet', 'manual')),
  check (kind <> 'given' or source in ('ledger', 'manual'))
);
create index fin_salary_advances_employee_idx on fin_salary_advances (employee_id, occurred_on);
-- A posting records one advance; a payroll line carries one recovery; a person has one opening figure. Voided rows do not count.
create unique index fin_salary_advances_allocation_idx on fin_salary_advances (allocation_id) where allocation_id is not null and voided_at is null;
create unique index fin_salary_advances_payroll_line_idx on fin_salary_advances (payroll_line_id) where payroll_line_id is not null and voided_at is null;
create unique index fin_salary_advances_opening_idx on fin_salary_advances (employee_id) where kind = 'opening' and voided_at is null;

create function fin_salary_advances_guard() returns trigger
language plpgsql
set search_path = ''
as $$
declare
  emp record;
  line record;
  post record;
begin
  if tg_op = 'DELETE' then
    raise exception 'advance entries are never deleted: void the entry with a reason';
  end if;
  if tg_op = 'UPDATE' then
    -- The only change ever allowed is to void a live entry, once: everything else stays as written.
    if old.voided_at is not null
       or new.voided_at is null
       or new.id is distinct from old.id
       or new.entity_id is distinct from old.entity_id
       or new.employee_id is distinct from old.employee_id
       or new.kind is distinct from old.kind
       or new.amount_paise is distinct from old.amount_paise
       or new.occurred_on is distinct from old.occurred_on
       or new.allocation_id is distinct from old.allocation_id
       or new.payroll_line_id is distinct from old.payroll_line_id
       or new.source is distinct from old.source
       or new.note is distinct from old.note
       or new.created_by is distinct from old.created_by
       or new.created_at is distinct from old.created_at then
      raise exception 'advance entries are never edited: void the entry with a reason and add the right one';
    end if;
    return new;
  end if;

  -- INSERT
  select entity_id, party_id into emp from public.fin_employees where id = new.employee_id;
  if emp.entity_id is distinct from new.entity_id then
    raise exception 'the employee belongs to a different entity';
  end if;
  if new.voided_at is not null then
    raise exception 'an entry cannot be created already voided';
  end if;
  if new.payroll_line_id is not null then
    select l.employee_id, l.advance_deducted_paise into line from public.fin_payroll_lines l where l.id = new.payroll_line_id;
    if line.employee_id is distinct from new.employee_id then
      raise exception 'that payroll line is for a different person';
    end if;
    if line.advance_deducted_paise is distinct from new.amount_paise then
      raise exception 'the recovery must equal the advance deducted on that payroll line';
    end if;
  end if;
  if new.allocation_id is not null then
    select a.party_id, a.amount_paise, a.entity_id into post from public.fin_allocations a where a.id = new.allocation_id;
    if post.entity_id is distinct from new.entity_id or post.party_id is distinct from emp.party_id then
      raise exception 'that posting is not to this person';
    end if;
    if new.amount_paise > post.amount_paise then
      raise exception 'an advance cannot be more than the posting that records it';
    end if;
  end if;
  return new;
end;
$$;
create trigger fin_salary_advances_guard_trg
  before insert or update or delete on fin_salary_advances
  for each row execute function fin_salary_advances_guard();

-- What each employee owes, from the live (not voided) entries. Negative means more was recovered than was lent: look at the entries.
create view fin_salary_advance_balances with (security_invoker = true) as
select
  e.id as employee_id,
  e.entity_id,
  coalesce(sum(a.amount_paise) filter (where a.kind in ('opening', 'given')), 0)::bigint as lent_paise,
  coalesce(sum(a.amount_paise) filter (where a.kind = 'recovered'), 0)::bigint as recovered_paise,
  coalesce(sum(a.amount_paise) filter (where a.kind = 'waived'), 0)::bigint as waived_paise,
  coalesce(sum(case when a.kind in ('opening', 'given') then a.amount_paise else -a.amount_paise end), 0)::bigint as outstanding_paise,
  max(a.occurred_on) as last_entry_on
from public.fin_employees e
left join public.fin_salary_advances a on a.employee_id = e.id and a.voided_at is null
group by e.id, e.entity_id;

alter table fin_salary_advances enable row level security;
revoke all on fin_salary_advances from anon, authenticated;
revoke all on fin_salary_advance_balances from anon, authenticated;
revoke all on function fin_salary_advances_guard() from public, anon, authenticated;

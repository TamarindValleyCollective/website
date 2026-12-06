-- Finance: salary advance requests (the third kind of payout, after payment requests (0092) and payroll (0105); docs/finance/FINANCE.md).
--
-- The advance register (0114) records an advance after the bank has paid it. This is the step before: the farm manager asks for an advance for a person, with
-- the monthly deduction agreed for repaying it, a director approves or rejects it (never the person who asked), and when it has been paid the request points at the
-- register's `given` entry that records it (which itself points at the Salaries posting, as 0114 already does).
--
--   requested -> approved -> paid          the normal path
--   requested -> rejected | cancelled      a no, or the request withdrawn
--   approved  -> cancelled                 withdrawn before it was paid
--
-- The agreed instalment is what payroll fills in as the advance recovered for that person each month, until it is repaid: fin_salary_advance_instalments adds
-- up the instalments of the person's paid requests that still have something owing (the register's recoveries are applied to the oldest advance first), never more
-- than the person still owes. An advance with no request (given before this, or outside it) has no instalment; the farm manager types its recovery as before.
--
-- Rules enforced here, not only in the screens:
--   * Whole rupees; the instalment is more than nothing and no more than the advance; the reason says why, without an account number.
--   * An approval or a rejection is by someone other than the requester (maker is not checker). The requester may cancel their own.
--   * A rejection says why. A paid request points at a live `given` entry for the same person and the same amount, and one entry pays at most one request.
--   * What was asked is never edited, a decided request keeps who decided it and when, and nothing is deleted: a request that is no longer wanted is cancelled.
--
-- Same posture as the other fin_ tables (0077): RLS on with no policies, anon and authenticated revoked, service role only.
-- Public repository: nothing here is a real name, number or amount.

create table fin_salary_advance_requests (
  id uuid primary key default gen_random_uuid(),
  entity_id uuid not null references fin_entities (id),
  employee_id uuid not null references fin_employees (id),
  -- Whole rupees, as paise.
  amount_paise bigint not null check (amount_paise > 0 and amount_paise % 100 = 0 and amount_paise <= 10000000000),
  -- The agreed deduction each month until it is repaid.
  instalment_paise bigint not null check (instalment_paise > 0 and instalment_paise % 100 = 0 and instalment_paise <= amount_paise),
  reason text not null check (char_length(btrim(reason)) between 3 and 200 and reason !~ '[0-9]{9,}'),
  status text not null default 'requested' check (status in ('requested', 'approved', 'rejected', 'cancelled', 'paid')),
  requested_by uuid not null references staff_users (id),
  -- Who approved, rejected or cancelled it, and when.
  decided_by uuid references staff_users (id),
  decided_at timestamptz,
  decision_reason text check (decision_reason is null or char_length(btrim(decision_reason)) between 3 and 200),
  -- When paid: the register's `given` entry that records it, and when.
  advance_entry_id uuid references fin_salary_advances (id),
  paid_at timestamptz,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  check (status = 'requested' or (decided_by is not null and decided_at is not null)),
  check (decided_by is null or decided_by <> requested_by or status = 'cancelled'),
  check (status <> 'rejected' or decision_reason is not null),
  check ((status = 'paid') = (advance_entry_id is not null and paid_at is not null))
);
create index fin_salary_advance_requests_status_idx on fin_salary_advance_requests (status, created_at desc);
create index fin_salary_advance_requests_employee_idx on fin_salary_advance_requests (employee_id, created_at desc);
create index fin_salary_advance_requests_requester_idx on fin_salary_advance_requests (requested_by, created_at desc);
-- One register entry pays at most one request.
create unique index fin_salary_advance_requests_entry_idx on fin_salary_advance_requests (advance_entry_id) where advance_entry_id is not null;

create function fin_salary_advance_requests_guard() returns trigger
language plpgsql
set search_path = ''
as $$
declare
  emp record;
  entry record;
begin
  if tg_op = 'DELETE' then
    raise exception 'advance requests are never deleted: cancel the request';
  end if;
  if tg_op = 'INSERT' then
    select entity_id into emp from public.fin_employees where id = new.employee_id;
    if emp.entity_id is distinct from new.entity_id then
      raise exception 'the employee belongs to a different entity';
    end if;
    if new.status <> 'requested' or new.decided_by is not null or new.decided_at is not null or new.advance_entry_id is not null or new.paid_at is not null then
      raise exception 'a request starts as requested, with nothing decided';
    end if;
    return new;
  end if;

  -- UPDATE: what was asked never changes.
  if new.id is distinct from old.id
     or new.entity_id is distinct from old.entity_id
     or new.employee_id is distinct from old.employee_id
     or new.amount_paise is distinct from old.amount_paise
     or new.instalment_paise is distinct from old.instalment_paise
     or new.reason is distinct from old.reason
     or new.requested_by is distinct from old.requested_by
     or new.created_at is distinct from old.created_at then
    raise exception 'what was asked for is never edited: cancel the request and ask again';
  end if;
  -- Once decided, who decided it and when stay as they were.
  if old.status <> 'requested' and (new.decided_by is distinct from old.decided_by or new.decided_at is distinct from old.decided_at or new.decision_reason is distinct from old.decision_reason) then
    raise exception 'a decided request keeps who decided it';
  end if;
  if new.status = old.status then
    if new.advance_entry_id is distinct from old.advance_entry_id or new.paid_at is distinct from old.paid_at
       or (old.status = 'requested' and (new.decided_by is not null or new.decided_at is not null or new.decision_reason is not null)) then
      raise exception 'that change is not allowed';
    end if;
    return new;
  end if;
  if not ((old.status = 'requested' and new.status in ('approved', 'rejected', 'cancelled'))
          or (old.status = 'approved' and new.status in ('paid', 'cancelled'))) then
    raise exception 'a % request cannot become %', old.status, new.status;
  end if;
  if new.status = 'paid' then
    select e.kind, e.employee_id, e.amount_paise, e.voided_at into entry from public.fin_salary_advances e where e.id = new.advance_entry_id;
    if entry.kind is distinct from 'given' or entry.voided_at is not null then
      raise exception 'a request is paid by a live advance given entry';
    end if;
    if entry.employee_id is distinct from new.employee_id or entry.amount_paise is distinct from new.amount_paise then
      raise exception 'that entry is not this advance: same person and same amount';
    end if;
  end if;
  return new;
end;
$$;
create trigger fin_salary_advance_requests_guard_trg
  before insert or update or delete on fin_salary_advance_requests
  for each row execute function fin_salary_advance_requests_guard();

-- What payroll should fill in as each person's advance recovered: the agreed instalments of their paid requests that still have something owing, never more than they owe.
-- The register's recoveries and waivers are applied to the oldest lent amount first: the opening balance, then the paid requests in the order they were paid.
create view fin_salary_advance_instalments with (security_invoker = true) as
with paid as (
  select r.employee_id, r.amount_paise, r.instalment_paise,
         sum(r.amount_paise) over (partition by r.employee_id order by r.paid_at, r.id rows between unbounded preceding and current row) as cum_paise
  from public.fin_salary_advance_requests r
  where r.status = 'paid'
), base as (
  select e.id as employee_id, e.entity_id,
         coalesce(sum(a.amount_paise) filter (where a.kind = 'opening'), 0) as opening_paise,
         coalesce(sum(a.amount_paise) filter (where a.kind in ('recovered', 'waived')), 0) as repaid_paise,
         coalesce(sum(case when a.kind in ('opening', 'given') then a.amount_paise else -a.amount_paise end), 0) as outstanding_paise
  from public.fin_employees e
  left join public.fin_salary_advances a on a.employee_id = e.id and a.voided_at is null
  group by e.id, e.entity_id
)
select b.employee_id, b.entity_id,
       least(
         coalesce(sum(least(p.instalment_paise, greatest(0, least(p.amount_paise, b.opening_paise + p.cum_paise - b.repaid_paise)))), 0),
         greatest(b.outstanding_paise, 0)
       )::bigint as instalment_paise
from base b
left join paid p on p.employee_id = b.employee_id
group by b.employee_id, b.entity_id, b.opening_paise, b.repaid_paise, b.outstanding_paise;

alter table fin_salary_advance_requests enable row level security;
revoke all on fin_salary_advance_requests from anon, authenticated;
revoke all on fin_salary_advance_instalments from anon, authenticated;
revoke all on function fin_salary_advance_requests_guard() from public, anon, authenticated;

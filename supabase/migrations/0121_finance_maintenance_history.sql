-- Finance: the history of maintenance for the years before the bank account existed.
--
-- Maintenance for 2020-21 and 2021-22 was collected before TVC had a bank account: the first year's share was paid to the builder,
-- who had paid the farm's costs, and the second year's was paid straight to employees and vendors. None of it went through a TVC
-- account, so none of it can be a ledger entry (a ledger allocation always points at a bank line, and a dummy bank line would falsify
-- the bank record). The ledger years start at 2022-23. This register keeps the earlier years in the app instead: what each unit
-- owed, how each payment was settled, and what is still outstanding, with every change kept.
--
-- One table of entries per unit (household) and year, three kinds:
--   due          what the unit owed for the year (one per unit and year);
--   paid         an amount settled outside the ledger, with how: to the builder, direct to an employee or vendor, in cash, set
--                off by a balancing entry (the builder owed the members money, so their payment was accounted for as cash), or other;
--   written_off  an amount the organisation decides not to collect.
-- Outstanding = due - paid - written_off. A view adds it up. It can go negative if entries are keyed out of order or mistyped; that is
-- shown, not hidden or refused, because a refusal would make correcting history impossible. A bank receipt that arrives later (for
-- example an arrear collected from a new owner) is an ordinary ledger allocation tagged to the old year; the app adds it on top.
--
-- Only years before 2022-23 are accepted here. From 2022-23 on, payments are bank lines in the ledger, and the same money must not
-- be counted twice.
--
-- Entries are never edited or deleted (a guard refuses both). A mistake is voided with a reason, once, and a void leaves the row in
-- place and out of the sums; the right entry is then added. Rules enforced here, not only in the screens: one live 'due' per unit and
-- year; 'how' only on a paid entry and always on it; whole rupees;
-- a note never holds an account number. A date may be empty: the spreadsheet these early years come from often does not know when a payment
-- was made, and an invented date would be worse than none.
--
-- Dates: occurred_on is the date the money was paid or written off, or the date a due amount fell due, when known; otherwise empty.
-- The app writes its audit row (finance.maintenance_history_recorded / finance.maintenance_history_voided) BEFORE each write, as it
-- does for every finance write. fin_audit_log has no list of allowed action names, so nothing changes there.
--
-- Same posture as the other fin_ tables (0077): RLS on with no policies, anon/authenticated revoked, service role only.
-- Public repository: nothing here is a real name, number or amount.

create table fin_maintenance_history (
  id uuid primary key default gen_random_uuid(),
  entity_id uuid not null references fin_entities (id),
  household_id uuid not null references member_households (id),
  -- "2021-22": the same label fin_allocations.maintenance_year uses. Before the ledger's first year only (see above).
  maintenance_year text not null check (maintenance_year ~ '^[0-9]{4}-[0-9]{2}$' and maintenance_year < '2022-23'),
  kind text not null check (kind in ('due', 'paid', 'written_off')),
  -- Whole rupees, as paise, like a payout.
  amount_paise bigint not null check (amount_paise > 0 and amount_paise % 100 = 0),
  occurred_on date,
  -- How a paid entry was settled.
  how text check (how in ('builder', 'direct', 'cash', 'balancing_entry', 'other')),
  -- Where the entry came from: the owner's spreadsheet (loaded for the early years) or typed in the app.
  source text not null check (source in ('sheet', 'manual')),
  note text check (note is null or (char_length(btrim(note)) between 1 and 200 and note !~ '[0-9]{9,}')),
  created_by uuid references staff_users (id),
  created_at timestamptz not null default now(),
  voided_at timestamptz,
  voided_by uuid references staff_users (id),
  void_reason text check (void_reason is null or char_length(btrim(void_reason)) between 3 and 200),
  check ((voided_at is null) = (voided_by is null) and (voided_at is null) = (void_reason is null)),
  check ((kind = 'paid') = (how is not null))
);
create index fin_maintenance_history_household_idx on fin_maintenance_history (household_id, maintenance_year, occurred_on);
-- A unit owes one amount per year; voided rows do not count.
create unique index fin_maintenance_history_due_idx on fin_maintenance_history (household_id, maintenance_year) where kind = 'due' and voided_at is null;

create function fin_maintenance_history_guard() returns trigger
language plpgsql
set search_path = ''
as $$
declare
  hh record;
begin
  if tg_op = 'DELETE' then
    raise exception 'maintenance history entries are never deleted: void the entry with a reason';
  end if;
  if tg_op = 'UPDATE' then
    -- The only change ever allowed is to void a live entry, once: everything else stays as written.
    if old.voided_at is not null
       or new.voided_at is null
       or new.id is distinct from old.id
       or new.entity_id is distinct from old.entity_id
       or new.household_id is distinct from old.household_id
       or new.maintenance_year is distinct from old.maintenance_year
       or new.kind is distinct from old.kind
       or new.amount_paise is distinct from old.amount_paise
       or new.occurred_on is distinct from old.occurred_on
       or new.how is distinct from old.how
       or new.source is distinct from old.source
       or new.note is distinct from old.note
       or new.created_by is distinct from old.created_by
       or new.created_at is distinct from old.created_at then
      raise exception 'maintenance history entries are never edited: void the entry with a reason and add the right one';
    end if;
    return new;
  end if;

  -- INSERT
  select id into hh from public.member_households where id = new.household_id;
  if hh.id is null then
    raise exception 'that unit does not exist';
  end if;
  if new.voided_at is not null then
    raise exception 'an entry cannot be created already voided';
  end if;
  return new;
end;
$$;
create trigger fin_maintenance_history_guard_trg
  before insert or update or delete on fin_maintenance_history
  for each row execute function fin_maintenance_history_guard();

-- What each unit owed, paid and still owes for each year before the ledger, from the live (not voided) entries. Negative outstanding means
-- more was settled than was due: look at the entries.
create view fin_maintenance_history_balances with (security_invoker = true) as
select
  a.entity_id,
  a.household_id,
  a.maintenance_year,
  coalesce(sum(a.amount_paise) filter (where a.kind = 'due'), 0)::bigint as due_paise,
  coalesce(sum(a.amount_paise) filter (where a.kind = 'paid'), 0)::bigint as paid_paise,
  coalesce(sum(a.amount_paise) filter (where a.kind = 'written_off'), 0)::bigint as written_off_paise,
  coalesce(sum(case when a.kind = 'due' then a.amount_paise else -a.amount_paise end), 0)::bigint as outstanding_paise,
  max(a.occurred_on) as last_entry_on
from public.fin_maintenance_history a
where a.voided_at is null
group by a.entity_id, a.household_id, a.maintenance_year;

alter table fin_maintenance_history enable row level security;
revoke all on fin_maintenance_history from anon, authenticated;
revoke all on fin_maintenance_history_balances from anon, authenticated;
revoke all on function fin_maintenance_history_guard() from public, anon, authenticated;

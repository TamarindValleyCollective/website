-- Finance: a permanent code for every employee (TVCEMP00001), the identifier PayPro files and the admin screens refer to.
--
-- Until now a person's number was their roll_no, handed out as "the highest number plus one". That can give a number out twice (delete the highest row and the next
-- person gets it again), and the numbers in the old rosters and PayPro files changed from year to year, so none of them could name a person for good.
--
--   * employee_code: 'TVCEMP' and five digits, eleven characters, so up to 99,999 people. Unique.
--   * It comes from a sequence (fin_employee_code_seq), never from the existing rows, so a code is never handed out twice, even if the row that held it is deleted or an
--     insert is rolled back (a rolled-back insert leaves a gap, which is harmless).
--   * A new employee always gets the next code: any code sent with an insert is ignored.
--   * A code is given once and never changes: setting it on a row that has none is allowed (the one-time fill of the people already on payroll, by hand, in the order
--     the owner chose), changing or clearing one is refused.
--   * roll_no is left exactly as it is (the screens and the payroll code still read it); the code is what a person is called from now on.
--
-- The rows that exist are filled in by hand after this is applied (the order is the owner's, and the repository is public, so no names live here), and then
-- `alter table fin_employees validate constraint fin_employees_code_present` makes "every employee has a code" true for the whole table. Until then the constraint holds for
-- every row inserted or changed. Apply, fill and validate in one sitting.
--
-- Same posture as the other fin_ tables (0077): service role only. Public repository: nothing here is a real name, number or amount.

create sequence fin_employee_code_seq as integer minvalue 1 maxvalue 99999 no cycle;

alter table fin_employees add column employee_code text;
alter table fin_employees add constraint fin_employees_code_format check (employee_code is null or employee_code ~ '^TVCEMP[0-9]{5}$');
alter table fin_employees add constraint fin_employees_code_present check (employee_code is not null) not valid;
create unique index fin_employees_code_idx on fin_employees (employee_code);

create function fin_employees_code_guard() returns trigger
language plpgsql
set search_path = ''
as $$
begin
  if tg_op = 'INSERT' then
    -- always the next code from the sequence: one sent with the insert is ignored
    new.employee_code := 'TVCEMP' || lpad(nextval('public.fin_employee_code_seq')::text, 5, '0');
    return new;
  end if;
  if old.employee_code is not null and new.employee_code is distinct from old.employee_code then
    raise exception 'an employee code is permanent: it is never changed, cleared or given to anyone else';
  end if;
  return new;
end;
$$;

create trigger fin_employees_code_guard_trg
  before insert or update on fin_employees
  for each row execute function fin_employees_code_guard();

revoke all on sequence fin_employee_code_seq from public, anon, authenticated;
revoke all on function fin_employees_code_guard() from public, anon, authenticated;

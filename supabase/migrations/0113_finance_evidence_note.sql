-- Finance: the person who attaches evidence to a payee account can say what it shows.
--
-- Evidence on a payee account (0094) is a file and a label (name_check, payment, other). Nothing typed is kept with it, so the
-- admin who enters the details and uploads the bank's name screen cannot leave the name the bank showed, or a comment, for the
-- second admin who verifies. The verifier has had to type the name again and cannot simply accept evidence that is already there.
--
-- This adds two optional fields to the evidence record, filled when the file is attached:
--   shown_name  the name the bank showed on that screen (2 to 120 characters, no digits: a name is not an account number);
--   note        a short comment for whoever verifies (up to 200 characters, no run of 9 or more digits).
-- Nothing else changes. Evidence rows stay append-only (the guard from 0094 still refuses every update and delete), so the words
-- can never be edited after the fact, and the checks on verifying an account (0082, 0094) are untouched: a name check still needs
-- its file and the name recorded as verified_name, and who may verify is still decided by the app (never the person who entered
-- the details). The app also refuses an account number, UPI ID or IFSC in either field, as it does for the verification note.
-- Existing rows keep both fields empty.
-- Public repository: nothing here is a real name, number or UPI id.

alter table fin_party_account_files
  add column shown_name text check (shown_name is null or (char_length(shown_name) between 2 and 120 and shown_name !~ '[0-9]')),
  add column note text check (note is null or (char_length(note) between 1 and 200 and note !~ '[0-9]{9,}'));

# Domain map

How the core things in TVC's systems relate: members, stays, units, finance parties, events, and the people who
act on them. This is the page to review regularly. The glossary of single terms is `CONTEXT.md`; this page is only
about the links between them.

**Last reviewed:** 2026-11-29 (drafted from the migrations; not yet reviewed by a person)

The first diagram shows only the links that matter across modules. Finance is the one module with its own diagram
below, because most money, whoever it is for, ends up in the ledger. The other modules' tables are in their design
docs (`docs/partner-api/`, and `docs/finance/FINANCE.md` for finance detail). Names below are concepts; the tables
behind them are `member_*`, `accommodation_*`, `fin_*` and `partner_*`.

## Diagram

```mermaid
erDiagram
    HOUSEHOLD ||--o{ PERSON : "has members"
    HOUSEHOLD ||--o{ PLOT : owns
    HOUSEHOLD ||--o| UNIT_STORY : "tells one"
    HOUSEHOLD ||--o{ UNIT_CONTRACT : "holds"
    HOUSEHOLD ||--o{ STAY : books
    UNIT_POOL ||--o{ UNIT : groups
    UNIT_POOL ||--o{ UNIT_CONTRACT : "is the type of"
    STAY ||--|{ GUEST : "has"
    GUEST }o--|| STAY_PERSON : "is a"
    STAY }o--o{ UNIT : "assigned to"
    PARTY }o--o| HOUSEHOLD : "may be"
    PARTY }o--o| PERSON : "may be"
    PARTY ||--o{ ALLOCATION : "paid or received"
    ALLOCATION }o--o| PROJECT : "may name"
    EVENT_BOOKING }o--|| EVENT_PAGE : "pays for"
    STAY }o--o| EVENT_PAGE : "may belong to"
```

## The core things

**Household and person (members)**
A household is the member unit: it owns plots, holds the member card, tells the unit story and books stays. A
person (`member_people`) belongs to a household and is who signs in with Google, by email (not every person has
one yet). Most member records hang off the household.

**Stay (accommodation booking)**
One row in the accommodation calendar, with a type: public event, private event, casual stay, member stay, unit
closure or farm closure. Closures block the calendar and have no guests. A stay is assigned to units through
tent assignments, and its guests are stay people.
_Avoid_: reservation (when you mean the calendar row), booking (alone, when it could mean an event booking).

**Stay person**
A guest on the accommodation calendar (`accommodation_people`). A separate record from a member person, matched by
mobile number and name, because most guests are not members. Do not assume one is the other.

**Unit and unit pool**
A unit is one physical place to stay (fixed, removable, bring-your-own-tent or member home). A pool groups units of
the same type and is what a member's unit contract and a partner's access are granted on, so access is by pool as
well as by single unit.

**Party and person**
A party is the finance record for anyone money moves to or from. It may link to a household (member parties) or to
a person, so a member's rent, refund and payout reach the ledger without copying their details. Many parties are
neither (vendors, banks); link only when it is true.

**Event page, event booking, and finance event**
These are three different things. An event page is the public content entry under `src/content/events`
(`_template.md`). An event booking (`event_booking_requests`, `event_payments`) is a paying attendee's request and
Razorpay payment, keyed by a payment reference. A finance Event is a profit-and-loss tag on allocations. A
public-event stay on the calendar points at the page by `event_slug`. Do not assume one id works across them.
_Avoid_: event (alone) when it could be any of these.

**Admin and partner (who acts)**
Admins are `staff_users` with a module role. A partner (Linger) is an API key with a grant on pools or units; what
happens to its units is recorded as events in `partner_events`. Neither is a member, and neither signs in as one.

## Finance in more detail

How money is recorded. Read it left to right: a bank or UPI statement is imported, each line is split into
allocations (what it was for), and each allocation names a party. Everything else hangs off those.

```mermaid
erDiagram
    ENTITY ||--o{ BANK_ACCOUNT : owns
    BANK_ACCOUNT ||--o{ IMPORT_BATCH : "imported in"
    IMPORT_BATCH ||--o{ BANK_LINE : holds
    IMPORT_BATCH ||--o{ UPI_LINE : holds
    BANK_LINE ||--o{ ALLOCATION : "split into"
    UPI_LINE }o--o| BANK_LINE : "belongs to"
    ALLOCATION }o--o| PARTY : "paid to or from"
    ALLOCATION }o--o| CATEGORY : "filed under"
    ALLOCATION }o--o| FIN_PROJECT : "tagged to"
    ALLOCATION }o--o| RULE : "set by"
    ALLOCATION ||--o{ VOUCHER : "backed by"
    RULE }o--o| PARTY : "suggests"
    RULE }o--o| CATEGORY : "suggests"
    PARTY }o--o| HOUSEHOLD : "may be"
    PARTY }o--o| PERSON : "may be"
    PARTY ||--o{ PARTY_ACCOUNT : "paid through"
    PARTY_ACCOUNT ||--o{ PARTY_ACCOUNT_FILE : "evidence"
    PAYMENT_REQUEST }o--o| PARTY : "asks to pay"
    PAYMENT_REQUEST }o--o| BANK_LINE : "settled by"
    PAYMENT_REQUEST }o--o| UPI_LINE : "settled by"
    PAYMENT_BATCH }o--o| BANK_LINE : "paid as one line"
    EMPLOYEE }o--o| PARTY : "is"
    PAYROLL_RUN ||--o{ PAYROLL_LINE : holds
    PAYROLL_RUN }o--o| PAYMENT_BATCH : "paid in"
    PAYROLL_LINE }o--|| EMPLOYEE : "pays"
    PAYROLL_LINE }o--o| ALLOCATION : "recorded as"
    PAYROLL_LINE }o--o| PARTY_ACCOUNT : "paid to"
    PEOPLE_REQUEST }o--o| EMPLOYEE : "changes"
    BUDGET_YEAR ||--o{ BUDGET_LINE : holds
    BUDGET_LINE }o--o| CATEGORY : "for"
    BUDGET_LINE }o--o| FIN_PROJECT : "for"
    DELEGATE ||--o{ UPI_DELEGATE_LINK : "assigned"
    PAYMENT_REQUEST }o--o| DELEGATE : "may name"
```

**Finance things, in plain words**
- **Entity:** the legal body whose books these are. Nearly every finance table carries `entity_id`.
- **Bank line and UPI line:** one row of an imported statement. A UPI line may belong to a bank line (the bank
  shows one debit for the batch of UPI payments). Imports come in as batches, each tied to one bank account.
- **Allocation:** the unit of accounting. A bank line is split into one or more allocations, each with a party,
  category and optional project. Corrections are new allocations that reverse an old one
  (`reverses_allocation_id`); the old one is not edited away.
- **Party:** who money moved to or from (see "Party and person" above). Payment details (a bank or UPI account)
  sit on a **party account**, with scanned evidence files, not on the party itself.
- **Finance project:** a tag on allocations. Its `kind` is `project` or `event`; an "event" here is only a
  profit-and-loss tag (see "Event page, event booking, and finance event" above).
- **Rule:** a saved suggestion (this wording means this party and category). It proposes; a person confirms.
- **Payment request:** someone asks the finance team to pay a party. It is later matched to the bank or UPI line
  that settled it. A payment batch groups several payments that left the bank as one line.
- **Payroll:** an employee is a party. A payroll run holds one line per employee, each recorded as an allocation
  and paid to one of that employee's party accounts, usually through a payment batch. Employee changes (bank
  details, pay) go through people requests.
- **Budget:** a budget year holds lines by category and/or project; the dashboards compare them with allocations.
- **Delegate:** someone who pays on the farm's behalf, identified by a number and optionally capped. A UPI
  transaction (by its reference) is linked to the delegate who made it, and a payment request can name one.
  **UPI operator:** a named person whose signatures identify who made a UPI payment on a statement.
- **Audit log:** `fin_audit_log` records finance actions, reads included. It points at an admin
  (`staff_users`), not at a party.

**Where finance meets the other modules.** Only two links are real foreign keys: a party may be a member household
(`household_id`) and a member person (`person_id`), kept in step by triggers when a person joins or leaves a
household. Event booking payments, stays and partner activity have **no foreign key** into the ledger; money for
them reaches it only as imported bank or Razorpay lines that a person or a rule then allocates. Do not assume you
can join an event booking or a stay to a ledger line by id.

## How to review

Read the diagram and each paragraph and ask: is this still how it works? Then fix the page, bump the date above, and
add a line to the log below. To find what changed since the last review:

```
git log --since=<last reviewed date> --stat -- supabase/migrations CONTEXT.md
```

Look for new tables or foreign keys that link two modules (a `household_id`, `person_id`, `party_id` or `event_slug`
column on a table outside its own module). Those are the links this page exists to record.

## Open questions

- Is the cardinality in the diagram right? It was read from foreign keys, not tested. Check especially
  stay-to-unit (many to many via tent assignments) and party-to-person.
- Finance diagram: it was read from foreign keys in migrations 0077-0111 and `docs/finance/FINANCE.md`, not
  tested. Check the cardinalities, and whether an allocation may really have no party.
- Is it right that event booking payments and stays have no link into the ledger, or should reconciliation record
  one (see `RAZORPAY.md` and the payment reconciliation gaps)?
- Should a stay person ever be linked to a member person, for example to show a member their own past stays? Today
  they are separate by design.

## Review log

- **2026-11-29** First draft from the migrations (Sharath to review).
- **2026-11-29** Added "Finance in more detail" (Sharath asked; from `fin_*` foreign keys, not yet reviewed).

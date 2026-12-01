# Domain map

How the core things in TVC's systems relate: members, stays, units, finance parties, events, and the people who
act on them. This is the page to review regularly. The glossary of single terms is `CONTEXT.md`; this page is only
about the links between them.

**Last reviewed:** 2026-11-29 (drafted from the migrations; not yet reviewed by a person)

The first diagram shows only the links that matter across modules. Below it, each module has a diagram of its own
(finance, then members, stays, events, partners, admin and the rest). Detail lives in the design docs
(`docs/partner-api/`, `docs/finance/FINANCE.md`). Names below are concepts; the tables behind them are `member_*`,
`accommodation_*`, `event_*`, `fin_*`, `partner_*`, `staff_*`, `site_map_*` and `whatsapp_*`.

**Solid line = a real database foreign key. Dotted line = a link by value only** (a number, a slug or a phone
number that matches by convention, with nothing in the database to enforce it). A dotted link can silently break,
so check it before relying on it.

## Diagram

```mermaid
erDiagram
    HOUSEHOLD ||--o{ HOUSEHOLD_MEMBER : has
    PERSON ||--o{ HOUSEHOLD_MEMBER : "belongs through"
    HOUSEHOLD ||--o{ PLOT : owns
    HOUSEHOLD ||--o| UNIT_STORY : "tells one"
    HOUSEHOLD ||--o{ UNIT_CONTRACT : "holds"
    HOUSEHOLD }o..o{ UNIT : "owns (by farm unit)"
    UNIT_POOL |o--o{ UNIT : groups
    UNIT_POOL ||--o{ UNIT_CONTRACT : "is the type of"
    STAY ||--o{ TENT_ASSIGNMENT : "has"
    TENT_ASSIGNMENT }o--|| UNIT : "in"
    TENT_ASSIGNMENT ||--o{ GUEST : "has"
    GUEST }o--|| STAY_PERSON : "is a"
    PARTY }o--o| HOUSEHOLD : "may be"
    PARTY }o--o| PERSON : "may be"
    PARTY |o--o{ ALLOCATION : "paid or received"
    ALLOCATION }o--o| PROJECT : "may name"
    EVENT_BOOKING }o..|| EVENT_PAGE : "pays for (by slug)"
    STAY }o..o| EVENT_PAGE : "may belong to (by slug)"
```

## The core things

**Household and person (members)**
A household is the member unit: it owns plots, holds the member card and tells the unit story. It does not book stays through a link: a member stay on
the calendar carries no household reference (see "Open questions"). A
person (`member_people`) belongs to a household and is who signs in with Google, by email (not every person has
one yet). Most member records hang off the household.

**Stay (accommodation booking)**
One row in the accommodation calendar, with a type: public event, private event, casual stay, member stay, unit
closure or farm closure. Closures block the calendar and have no guests. A stay is assigned to units through
tent assignments (one per unit), and each assignment has its guests, who are stay people.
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
    BANK_ACCOUNT |o--o{ IMPORT_BATCH : "imported in"
    BANK_ACCOUNT ||--o{ BANK_LINE : "has"
    BANK_ACCOUNT |o--o{ UPI_LINE : "has"
    IMPORT_BATCH ||--o{ BANK_LINE : holds
    IMPORT_BATCH ||--o{ UPI_LINE : holds
    BANK_LINE ||--o{ ALLOCATION : "split into"
    UPI_LINE }o--o| BANK_LINE : "belongs to"
    ALLOCATION }o--o| PARTY : "paid to or from"
    ALLOCATION }o--|| CATEGORY : "filed under"
    ALLOCATION }o--o| FIN_PROJECT : "tagged to"
    ALLOCATION }o--o| RULE : "set by"
    ALLOCATION }o--o| HOUSEHOLD : "against (member unit)"
    ALLOCATION }o--o| ALLOCATION : "reverses"
    PARTY }o--o| PARTY : "merged into"
    VOUCHER }o--o| PAYMENT_REQUEST : "backs"
    VOUCHER }o--o| PAYMENT_BATCH : "backs"
    ALLOCATION |o--o{ VOUCHER : "backed by"
    RULE }o--o| PARTY : "suggests"
    RULE }o--|| CATEGORY : "suggests"
    PARTY }o--o| HOUSEHOLD : "may be"
    PARTY }o--o| PERSON : "may be"
    PARTY ||--o{ PARTY_ACCOUNT : "paid through"
    PARTY_ACCOUNT ||--o{ PARTY_ACCOUNT_FILE : "evidence"
    PAYMENT_REQUEST }o--o| PARTY : "asks to pay"
    PAYMENT_REQUEST }o--o| BANK_LINE : "settled by"
    PAYMENT_REQUEST }o--o| UPI_LINE : "settled by"
    PAYMENT_BATCH }o--o| BANK_LINE : "paid as one line"
    EMPLOYEE }o--|| PARTY : "is"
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
    UPI_LINE ||..o| UPI_DELEGATE_LINK : "same UPI reference number"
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
- **Delegate:** someone who pays on the farm's behalf, identified by a number and optionally capped. A UPI line is
  tied to its delegate **by value**: both carry the same 12-digit UPI reference number (`upi_ref`), and there is no
  foreign key between `fin_upi_lines` and `fin_upi_delegate_links`. A payment request names its delegate by a real
  foreign key (`delegate_id`), allowed only when the request was paid via a delegate.
  **UPI operator:** a named person whose signatures identify who made a UPI payment on a statement.
- **Audit log:** `fin_audit_log` records finance actions, reads included. It points at an admin
  (`staff_users`), not at a party.

**Where finance meets the other modules.** Three real foreign keys: a party may be a member household
(`household_id`) and a member person (`person_id`), kept in step by triggers when a person joins or leaves a
household; and an allocation may name the **member household the payment is against** (`fin_allocations.household_id`,
used for maintenance by year), which is not always the payer's own household. Event booking payments, stays and partner activity have **no foreign key** into the ledger; money for
them reaches it only as imported bank or Razorpay lines that a person or a rule then allocates. Do not assume you
can join an event booking or a stay to a ledger line by id.

## Other modules in more detail

Dotted lines are links by value (see the key at the top).

### Members

```mermaid
erDiagram
    HOUSEHOLD ||--o{ HOUSEHOLD_MEMBER : has
    PERSON ||--o{ HOUSEHOLD_MEMBER : "belongs through"
    HOUSEHOLD ||--o{ PLOT : owns
    HOUSEHOLD ||--o{ HOUSE_PATTA : holds
    HOUSEHOLD ||--o{ LAND_DOCUMENT : holds
    LAND_DOCUMENT |o--o{ PLOT : "source of"
    LAND_DOCUMENT |o--o{ HOUSE_PATTA : "source of"
    HOUSEHOLD ||--o| MEMBER_CARD : has
    HOUSEHOLD ||--o| UNIT_STORY : tells
    HOUSEHOLD ||--o{ UNIT_STORY_ASSESSMENT : "risk-checked as"
    PERSON ||--o| MEMBER_STORY : tells
    PERSON ||--o{ STORY_ASSESSMENT : "risk-checked as"
    HOUSEHOLD ||--o{ UNIT_OFFER : "is offered"
    UNIT_POOL ||--o{ UNIT_OFFER : "type of"
    UNIT_OFFER ||--o| UNIT_CONTRACT : "becomes"
    HOUSEHOLD ||--o{ UNIT_CONTRACT : signs
    UNIT_POOL ||--o{ UNIT_CONTRACT : "type of"
    HOUSEHOLD ||--o| PAYOUT_ACCOUNT : "paid to"
    HOUSEHOLD ||--o{ FEATURE_ACCESS : "granted"
    HOUSEHOLD ||--o{ FAMILY_REQUEST : "asks to add"
    HOUSEHOLD |o--o{ ADMIN_NOTICE : "told"
    HOUSEHOLD ||--o{ HOUSEHOLD_NOTE : "noted on"
    PERSON |o--o{ MEMBER_AUDIT_LOG : "acted in"
    HOUSEHOLD }o..o| SITE_MAP_UNIT : "stands at (by house number)"
    SITE_MAP_CLUSTER ||--o{ SITE_MAP_UNIT : groups
    HOUSEHOLD }o..o{ UNIT : "owns (by farm unit)"
```

- Not drawn, to keep the diagram readable: several tables record which **person** did something (a family request's
  `requested_by`, an offer's `requested_by`, a contract's `signed_uploaded_by`, a story's `submitted_by`, a land
  document's uploader). Those are real foreign keys to a person.
- **Household** is the hub: nearly every member record points at it. **Person** (`member_people`) joins households
  through `member_household_members`, so one person can in principle sit in several households and a household has
  several people. Sign-in is a person, with Google.
- A **unit story** is one per household; a **member story** is one per person. Each has a risk-assessment table
  (shadow mode), but an assessment points at the **household** or **person**, not at the story row, and there can be
  many over time.
- **Offer then contract:** a household is offered a unit type (a pool, such as 1 BHK), and a signed contract
  follows. Both point at the pool, not at one unit.
- **Feature access** switches a feature (today only `rental`) on for a household.
- **Payout account** is where a household's rental income goes. It is a member's own record and is separate from
  finance party accounts, even though both hold bank details.
- **Site map** is a drawing of the farm. A household stands at a site map unit by `house_no`, matched by number only.
- The **member to unit** link is `accommodation_units.owner_farm_unit` matching `member_households.farm_unit`. It
  is not a foreign key, so renaming or retiring a farm unit would silently break it.

### Stays (accommodation)

```mermaid
erDiagram
    STAY ||--o{ TENT_ASSIGNMENT : has
    TENT_ASSIGNMENT }o--|| UNIT : "in"
    TENT_ASSIGNMENT ||--o{ GUEST : has
    GUEST }o--|| STAY_PERSON : "is a"
    UNIT_POOL |o--o{ UNIT : groups
    STAY ||--o| BOOKING_NOTICE : "finalised by"
    STAY |o--o{ CHANGE_REQUEST : "changed by"
    STAY }o..o| EVENT_PAGE : "belongs to (by slug)"
    UNIT }o..o| HOUSEHOLD : "owned by (farm unit)"
```

- A **stay** (`accommodation_bookings`) has a type (public event, private event, casual, member, unit closure,
  farm closure). It has no guests of its own: **guests hang off tent assignments**, one assignment per unit used.
  A guest is a **stay person**; the same person can be a guest on many stays.
- **Unit** is the physical place and its id is the farm number (such as `F-12`), used as a key by the calendar,
  bookings and the partner API, never as a display name. A unit belongs to at most one **pool**.
- A stay's link to an **event page** is the event slug, which is text. Nothing checks that the page exists.
- A stay has an audit log (`accommodation_booking_audit_log`) of who changed it.

### Events and event payments

```mermaid
erDiagram
    EVENT_PAGE ||..o{ EVENT_BOOKING_REQUEST : "booked via (by reference)"
    EVENT_BOOKING_REQUEST }o..o{ EVENT_PAYMENT : "paid by (by reference)"
    EVENT_PAYMENT }o..o| RAZORPAY_PAYMENT_LINK : "settled by"
    EVENT_PAGE ||..o{ STAY : "hosts (by slug)"
```

- This is the loosest module: **no foreign keys at all**. A booking request and a payment share an
  `event_reference_id` (the Razorpay payment link's own reference, such as `foraging-day-2026-10-10`), and a payment
  is keyed by its Razorpay payment id. The event page is a content file, not a database row, so it cannot be a
  foreign key.
- Neither table links to a household, a person, a stay person or the ledger. The attendee is identified by phone
  number only.

### Partners (Linger)

```mermaid
erDiagram
    PARTNER_API_KEY }o..o{ PARTNER_UNIT_ACCESS : "grants (by partner id)"
    PARTNER_API_KEY }o..o{ PARTNER_POOL_ACCESS : "grants (by partner id)"
    PARTNER_UNIT_ACCESS }o--|| UNIT : "on"
    PARTNER_POOL_ACCESS }o--|| UNIT_POOL : "on"
    PARTNER_EVENT }o..o| UNIT : "about (by subject)"
```

- A partner is a text `partner_id` (such as `linger`) shared by keys, grants and events, with no partner table.
  Access is by unit or by pool. A **partner event** (`unit.offered` and the like) records what happened, with a free
  `subject`, so it can name a unit by its text id but does not enforce it.

### Admin and everything else

```mermaid
erDiagram
    STAFF_USER ||--o{ MODULE_ROLE : "has per module"
    STAFF_USER ||--o| MFA_STATE : "unlocks with"
    STAFF_USER ||--o{ MFA_FACTOR : has
    STAFF_USER ||--o{ RECOVERY_CODE : has
    STAFF_USER |o--o{ STAFF_AUDIT_LOG : "recorded in"
    STAFF_USER |o--o{ FINANCE_AUDIT_LOG : "recorded in"
    WA_CONVERSATION ||--o{ WA_MESSAGE : holds
    WA_MESSAGE ||--o| WA_ASSESSMENT : "risk-checked by"
    WA_CONVERSATION }o..o| PERSON : "is (by phone number)"
    WA_CONVERSATION }o..o| STAY_PERSON : "is (by phone number)"
```

- **Admin** is `staff_users`, with a role per module, a second factor and an audit log. Many records store who
  acted as a `staff_users` id (finance `created_by`, for example). A member person is never an admin by link.
- **WhatsApp** conversations are keyed by phone number alone. They are not linked to a household, person, stay
  person or event booking; any of those is found only by matching the number. Sends and opt-outs are also by number.
- **Usage meters** (`usage_*`) and the **site map** (apart from the household house number) stand alone.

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
- **Member stays have no link to a household.** The calendar's member stay type has no household, person or
  contract reference, and a unit is tied to its owner only by farm unit number. Is that intended? It means "show a
  member their stays" and "which stays were in this member's home" can't be answered from the database.
- Dotted links break silently: farm unit number (unit to household), house number (household to site map), event
  slug (stay and booking to event page), partner id, and phone number (WhatsApp). Which of these should become
  real foreign keys, and which are fine as they are?
- Should a stay person ever be linked to a member person, for example to show a member their own past stays? Today
  they are separate by design.

## Review log

- **2026-11-29** First draft from the migrations (Sharath to review).
- **2026-11-29** Audited every line against the migration foreign keys (script, not by eye): fixed 2 wrong lines, 14
  required/optional or one/many markers, and added the missing allocation-to-household link and four finance links.
- **2026-11-29** Added "Other modules in more detail" (members, stays, events, partners, admin, WhatsApp). Removed the
  household-books-stay line from the first diagram: no foreign key backs it. Marked value-only links dotted.
- **2026-11-29** Added "Finance in more detail" (Sharath asked; from `fin_*` foreign keys, not yet reviewed).

# Context

The language used in this repo. Terms are added here as they are settled; see `docs/adr/` for decisions.

## How the core things relate

The nouns that cross modules, and how they connect. Only the links that matter across modules are here; each
module's own tables are in its design doc. Names below are the concepts; the tables behind them are
`member_*`, `accommodation_*`, `fin_*`, and `partner_*`.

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

## Finance

The finance module replaces the Google Sheets that run TVC's money (`docs/finance/DESIGN.md`).

**Bank line**
One row of a bank statement, imported once and never edited. A fact about what the bank did.
_Avoid_: transaction, entry (an entry is an allocation).

**Allocation**
An explanation of (part of) a bank line: who, which category, how much, which period, what for. A line's
allocations add up to its amount; a bulk salary debit has one per person. A correction or refund is a new
allocation that reverses an earlier one, never an edit.
_Avoid_: split, posting.

**Period**
The month a cost belongs to, which can differ from the date the bank moved the money (March salary paid in
April). Reports say whether they group by date (cash view) or by period (period view).
_Avoid_: month (alone), accounting date.

**Nature**
A plain-language statement of what an expense was for ("onion", "gas stove repair"), kept on each allocation
because auditors ask for it on listed payments.
_Avoid_: description, memo.

**Category**
The head an allocation is filed under. It carries the type (opex, capex, revenue, and so on), so the
type is never a property of a single row.
_Avoid_: account, head.

**Bucket**
Which budget a spend belongs to: Project if the allocation names a project, otherwise the type of its category
(Opex, Capex, revenue ...). Budget vs actual is reported per bucket.

**Project**
An explicit, community-approved plan with an owner (a name) and a breakdown of planned amounts, outside regular Opex
and one-off Capex. Reported on budget vs actual per project and per component.
_Avoid_: event (events are profit-and-loss only).

**Event**
A paid event tracked for profit and loss only: receipts against costs, with no approval or breakdown.

**Party**
Anyone money moves to or from: a member, vendor, employee, customer, bank, government body or director.
Its bank or UPI details are separate records that stay unverified until an approver confirms them.
_Avoid_: payee (when it could also be a payer), contact.

**Voucher**
The bill or receipt that supports a payment, scanned when the money is spent and attached to an allocation or a
payment request.
_Avoid_: invoice (a voucher may be a receipt or a photo), attachment.

**Circle**
The UPI spending circle: payments tagged "Pocket Money" in the Paytm export, capped at 15,000 rupees per
calendar month. A payment from the circle to the farm manager's own name is allowed but always flagged for review.
_Avoid_: pocket money (that is only the tag), wallet.

**Maker, checker**
The person who prepares or raises something and the person who approves it. They must be different people;
the server enforces it.

**Auditor**
A person with a read-only finance grant that has an end date. Every page they open is written to the audit log.

**Admin, staff**
"Admin" runs the internal tools under `/internal`; "staff" means the people TVC employs on the farm. Existing
code identifiers such as `StaffLayout` and `requireStaff` keep their names.

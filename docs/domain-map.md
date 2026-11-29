# Domain map

How the core things in TVC's systems relate: members, stays, units, finance parties, events, and the people who
act on them. This is the page to review regularly. The glossary of single terms is `CONTEXT.md`; this page is only
about the links between them.

**Last reviewed:** 2026-11-29 (drafted from the migrations; not yet reviewed by a person)

Only the links that matter across modules are here. Each module's own tables are in its design doc (for example
`docs/finance/`, `docs/partner-api/`). Names below are concepts; the tables behind them are `member_*`,
`accommodation_*`, `fin_*` and `partner_*`.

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
- Should a stay person ever be linked to a member person, for example to show a member their own past stays? Today
  they are separate by design.

## Review log

- **2026-11-29** First draft from the migrations (Sharath to review).

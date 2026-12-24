# Split Calendar and Reminders into separate modules

EventKit exposes Events and Reminders as distinct entity types under distinct
authorization scopes (`.event` vs `.reminder`), and macOS ships them as two separate
apps. We therefore expose them as two JS modules — `hs.calendar` (Events) and
`hs.reminders` (Reminders/tasks) — rather than one `hs.calendar` covering both, or a
framework-named `hs.eventkit`. They share a single `EKEventStore` internally.

We chose the split for API honesty and discoverability: JS users (and the glossary)
think in the two nouns, so one noun per module reads truthfully. The cost is roughly
double the module scaffolding and registration.

The permission plumbing is bifurcated regardless — `PermissionsManager` needs two cases
(`calendar` and `reminders`) either way, because EventKit has two auth scopes — so it
did not weigh on the decision.

Rejected: **one `hs.calendar` covering both** (least scaffolding, but "calendar"
dishonestly umbrellas tasks) and **`hs.eventkit`** (honest but non-idiomatic; HS2 names
modules after user concepts, not frameworks).

## Amendment: upstream now ships `hs.eventkit`, and the two modules stay

Upstream Hammerspoon 2 (2.0.0-rc.3) has a module of its own for this framework,
`hs.eventkit`, and its `PermissionsManager` has the two cases (`calendars` and
`reminders`). This fork is built on that upstream and leaves `hs.eventkit` as it is.
`hs.calendar` and `hs.reminders` are kept beside it, as fork-only modules, because the
Permission Proxy needs what `hs.eventkit` does not offer:

- **Writing Events.** `hs.eventkit` reads Events and cannot create, change or delete
  one. `hs.calendar` does all three, including one Occurrence of a recurring Event or
  that Occurrence and every later one (see ADR 0004).
- **Who is invited.** `hs.calendar` reports an Event's attendees and organizer.
- **What can be written where.** Both modules report whether a Calendar or Reminder
  List is `writable`, and `hs.calendar` which Calendar is the default. `hs.eventkit`
  reports neither for Calendars.
- **Why access is missing.** `authorizationStatus()` names the status (`notDetermined`,
  `denied`, `restricted`, `writeOnly`, `fullAccess`). Upstream offers a yes or no,
  `hs.permissions.checkCalendars()`.
- **Plain data in a fixed date model.** Both modules take and return plain objects with
  the dates of ADR 0002, which is the shape the MCP tools pass through. `hs.eventkit`
  returns live `HSCalendarEvent` and `HSReminder` objects with `Date` values.

The grant itself is upstream's: `hs.permissions.requestCalendars()` and
`requestReminders()`, or the Settings window. Neither module asks for access.

The two modules still share one `EKEventStore`, separate from the ones `hs.eventkit`
keeps. Upstream asks for access through a store of its own, so a grant never passes
through the shared one, and a store made before a grant can go on answering as if there
were none. The shared store is therefore made when it is first needed, and made again
whenever the authorization status differs from what it was when the store was made.

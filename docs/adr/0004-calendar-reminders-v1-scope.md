# hs.calendar / hs.reminders v1 scope — deliberate exclusions

Recording what is intentionally **out** of v1, so a future reader doesn't mistake these
gaps for oversights. Each is reversible additively.

- **No recurrence authoring.** `createEvent` makes single (non-recurring) events only,
  and refuses a `recurrence` field. `listEvents`/`searchEvents` return expanded
  Occurrences (read is unavoidable). Editing a recurring Event was excluded at first and
  is now supported: see the amendment below.

- **No attendee or organizer setting.** EventKit has no supported path to add arbitrary
  attendees programmatically (that is the invitation system). Attendees/organizer/status
  are exposed **read-only** on output; never writable.

- **No writable availability (busy/free).** Read-only on output; deferred to keep the
  writable field set small and avoid per-calendar-type availability edge cases.

- **No reminder alarms.** Events accept an `alarms` (minutes-before) field; Reminders in
  v1 are `{list, title, due?, priority?, notes?}` + completion only.

- **Full access only; no write-only path.** Full access is what gets requested
  (`requestFullAccessToEvents`, since the rebase onto upstream 2.0.0-rc.3 by upstream's
  `hs.permissions.requestCalendars()`) because the proxy's read tools need it; there is no
  write-only request path and no `NSCalendarsWriteOnlyAccessUsageDescription` Info.plist
  key. (`authorizationStatus()` still *reports* `writeOnly` if the user somehow granted
  only that.)

- **Local agents only; not cloud-reachable.** The MCP endpoint binds `127.0.0.1`, so
  claude.ai cannot reach it (that would need a public HTTPS tunnel + OAuth). Targets local
  clients — Claude Code and herdr daemon sessions.

- **Stateless MCP, no streaming.** One `POST /mcp`, single JSON-RPC object per response;
  no SSE, no sessions.

## Amendment: recurring Events can be changed and deleted

The first exclusion used to cover editing as well: `updateEvent`/`deleteEvent` rejected
an id that resolved to a recurring series rather than guess an EventKit `span`. That
left an Agent unable to move or cancel one meeting of a series, so the design
sub-project it was deferred for was done. Nothing is guessed:

- **The caller names the Occurrence and the span.** `updateEvent(id, fields,
  occurrenceStart, span)` and `deleteEvent(id, occurrenceStart, span)` take both for a
  recurring Event and refuse either for a non-recurring one. A recurring Event without
  them is refused, as before.
- **`occurrenceStart` is what a read reported.** Every Occurrence of a series shares the
  series' id (see `CONTEXT.md`), so reads report `recurring` and `occurrenceStart`: when
  the Occurrence was originally scheduled to start, a UTC instant for a timed Event and a
  `YYYY-MM-DD` day for an all-day one (ADR 0002). The caller passes it back unchanged.
- **`span` is `this` or `future`.** `this` changes the one Occurrence; `future` changes
  it and every later one. There is no "all": `future` at the first Occurrence is the whole
  series, which is how a series is deleted.
- **An Occurrence that was moved stays addressable by its original start.** It is looked
  for in a four-year window centred on `occurrenceStart`, and a detached Occurrence, whose
  identifier EventKit gives a suffix, is matched back to its series.

Recurrence *authoring* is still out: `createEvent` cannot make a repeating Event, and
`updateEvent` cannot change a series' rule.

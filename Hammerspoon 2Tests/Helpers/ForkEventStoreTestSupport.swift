//
//  ForkEventStoreTestSupport.swift
//  Hammerspoon 2Tests
//
//  Fork-only. What the hs.calendar and hs.reminders tests share: an EventKit store that holds
//  nothing and saves nothing, so that a test can run a module without reaching this Mac's
//  Calendars and Reminders, and the rule for which tests may write real ones.
//

import EventKit
import Testing
@testable import Hammerspoon_2

/// An EventKit store with no data of its own that refuses every write.
///
/// Every way hs.calendar and hs.reminders read or write a store is answered here and not by
/// EventKit, so a test that uses one cannot read or change real Calendars, Events or Reminders,
/// whatever the module under test does and whatever access the test host has.
///
/// It is nonisolated because the EventKit methods it overrides are; the tests make and use it
/// on the main actor only.
nonisolated final class ForkInertEventStore: EKEventStore {
    nonisolated struct Refused: LocalizedError {
        var errorDescription: String? { "The inert test store saves nothing" }
    }

    /// The reads and writes the module asked for, in order
    private(set) var calls: [String] = []
    /// What `calendars(for:)` answers: Calendars or Reminder Lists a test made with this store
    var lists: [EKCalendar] = []
    /// Whether a Reminder fetch waits for `finishFetches()`, rather than answering at once
    var holdsFetches = false
    private(set) var cancelledFetches = 0
    private var heldFetches: [([EKReminder]?) -> Void] = []

    /// Answers every fetch that was held, with no Reminders
    func finishFetches() {
        let held = heldFetches
        heldFetches = []
        held.forEach { $0([]) }
    }

    // MARK: Reads

    override func calendars(for entityType: EKEntityType) -> [EKCalendar] {
        calls.append("calendars")
        return lists
    }

    override var defaultCalendarForNewEvents: EKCalendar? {
        calls.append("defaultCalendarForNewEvents")
        return nil
    }

    override func defaultCalendarForNewReminders() -> EKCalendar? {
        calls.append("defaultCalendarForNewReminders")
        return nil
    }

    override func calendar(withIdentifier identifier: String) -> EKCalendar? {
        calls.append("calendar")
        return lists.first { $0.calendarIdentifier == identifier }
    }

    override func event(withIdentifier identifier: String) -> EKEvent? {
        calls.append("event")
        return nil
    }

    override func calendarItem(withIdentifier identifier: String) -> EKCalendarItem? {
        calls.append("calendarItem")
        return nil
    }

    override func predicateForEvents(withStart startDate: Date, end endDate: Date, calendars: [EKCalendar]?) -> NSPredicate {
        NSPredicate(value: true)
    }

    override func predicateForIncompleteReminders(withDueDateStarting startDate: Date?, ending endDate: Date?,
                                                  calendars: [EKCalendar]?) -> NSPredicate {
        NSPredicate(value: true)
    }

    override func predicateForCompletedReminders(withCompletionDateStarting startDate: Date?, ending endDate: Date?,
                                                 calendars: [EKCalendar]?) -> NSPredicate {
        NSPredicate(value: true)
    }

    override func events(matching predicate: NSPredicate) -> [EKEvent] {
        calls.append("events")
        return []
    }

    override func fetchReminders(matching predicate: NSPredicate, completion: @escaping ([EKReminder]?) -> Void) -> Any {
        calls.append("fetchReminders")
        if holdsFetches {
            heldFetches.append(completion)
        } else {
            completion([])
        }
        return NSObject()
    }

    override func cancelFetchRequest(_ fetchIdentifier: Any) {
        cancelledFetches += 1
    }

    // MARK: Writes

    override func save(_ event: EKEvent, span: EKSpan, commit: Bool) throws {
        calls.append("saveEvent")
        throw Refused()
    }

    override func remove(_ event: EKEvent, span: EKSpan, commit: Bool) throws {
        calls.append("removeEvent")
        throw Refused()
    }

    override func save(_ reminder: EKReminder, commit: Bool) throws {
        calls.append("saveReminder")
        throw Refused()
    }

    override func remove(_ reminder: EKReminder, commit: Bool) throws {
        calls.append("removeReminder")
        throw Refused()
    }

    override func saveCalendar(_ calendar: EKCalendar, commit: Bool) throws {
        calls.append("saveCalendar")
        throw Refused()
    }

    override func removeCalendar(_ calendar: EKCalendar, commit: Bool) throws {
        calls.append("removeCalendar")
        throw Refused()
    }

    override func commit() throws {
        calls.append("commit")
        throw Refused()
    }
}

@MainActor
enum ForkEventStoreTestSupport {
    /// An event store for a test of what a module does before it needs a store. It reports
    /// `status` for events and reminders alike, whatever the Mac running the test has granted,
    /// and records an issue if the module opens a store (which, being inert, still reaches nothing).
    static func unreachableStore(reporting status: EKAuthorizationStatus) -> HSEventStore {
        HSEventStore(
            status: { _ in status },
            makeStore: {
                Issue.record("The module opened an EventKit store, which this test is meant to rule out")
                return ForkInertEventStore()
            }
        )
    }

    /// An event store that reports `status` and hands the module `store`
    static func eventStore(reporting status: EKAuthorizationStatus = .fullAccess, serving store: ForkInertEventStore) -> HSEventStore {
        HSEventStore(status: { _ in status }, makeStore: { store })
    }

    /// Whether a test may create, change and delete real Calendars, Events and Reminders: only on
    /// a throwaway machine (an hs2vm VM, or a CI runner), as upstream's hs.eventkit tests do, so
    /// that running the tests never touches a developer's own data. xcodebuild passes only
    /// TEST_RUNNER_-prefixed variables to the test host, so neither is set by accident.
    nonisolated static func isThrowawayMachine() -> Bool {
        let environment = ProcessInfo.processInfo.environment
        return environment["HS2_VM"] != nil || environment["CI"] != nil
    }
}

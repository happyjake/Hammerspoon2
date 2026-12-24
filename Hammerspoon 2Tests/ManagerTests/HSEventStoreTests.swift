//
//  HSEventStoreTests.swift
//  Hammerspoon 2Tests
//
//  Fork-only: tests of the event store hs.calendar and hs.reminders share. The authorization
//  status is the test's own, and the stores hold nothing (ForkInertEventStore), so nothing here
//  depends on, or reads, this Mac's Calendars and Reminders.
//

import EventKit
import Testing
@testable import Hammerspoon_2

@Suite("Shared event store tests")
@MainActor
struct HSEventStoreTests {
    /// What the store under test is told the authorization is, and the stores it has made
    @MainActor
    private final class World {
        var events = EKAuthorizationStatus.notDetermined
        var reminders = EKAuthorizationStatus.notDetermined
        var statusReads = 0
        private(set) var made: [ForkInertEventStore] = []

        func makeEventStore() -> HSEventStore {
            HSEventStore(
                status: { [self] entityType in
                    statusReads += 1
                    return entityType == .event ? events : reminders
                },
                makeStore: { [self] in
                    let store = ForkInertEventStore()
                    made.append(store)
                    return store
                }
            )
        }
    }

    @Test("Asking for the authorization status never makes a store")
    func testStatusMakesNoStore() {
        let world = World()
        let eventStore = world.makeEventStore()
        world.events = .denied
        world.reminders = .fullAccess

        #expect(eventStore.authorizationStatus(for: .event) == .denied)
        #expect(eventStore.authorizationStatus(for: .reminder) == .fullAccess)
        #expect(world.statusReads == 2)
        #expect(world.made.isEmpty)
    }

    @Test("The store is made when it is first needed, and kept while access stays the same")
    func testStoreIsLazyAndShared() {
        let world = World()
        let eventStore = world.makeEventStore()
        #expect(world.made.isEmpty)

        let first = eventStore.eventStore
        #expect(world.made.count == 1)
        #expect(eventStore.eventStore === first)
        #expect(eventStore.eventStore === first)
        #expect(world.made.count == 1)
    }

    // The hazard: a store made before access was granted can go on answering as if there were
    // none. Upstream's PermissionsManager asks for access through a store of its own, so the
    // grant never passes through this one.
    @Test("A grant after the store was made replaces it", arguments: [EKEntityType.event, .reminder])
    func testGrantReplacesStore(entityType: EKEntityType) {
        let world = World()
        let eventStore = world.makeEventStore()
        let before = eventStore.eventStore

        if entityType == .event {
            world.events = .fullAccess
        } else {
            world.reminders = .fullAccess
        }
        let after = eventStore.eventStore
        #expect(after !== before, "The store made before the grant is still being served")
        #expect(world.made.count == 2)
        // And the new one is kept in its turn
        #expect(eventStore.eventStore === after)
        #expect(world.made.count == 2)
    }

    @Test("Access being taken away replaces the store as well")
    func testRevocationReplacesStore() {
        let world = World()
        world.events = .fullAccess
        world.reminders = .fullAccess
        let eventStore = world.makeEventStore()
        let before = eventStore.eventStore

        world.reminders = .denied
        #expect(eventStore.eventStore !== before)
        #expect(world.made.count == 2)
    }

    @Test("After a grant, hs.calendar and hs.reminders read from the store made after it")
    func testModulesReadFromTheReplacement() {
        let world = World()
        let eventStore = world.makeEventStore()
        let harness = JSTestHarness()
        harness.loadModule(HSCalendarModule(engineID: UUID(), eventStore: eventStore), as: "calendar")
        harness.loadModule(HSRemindersModule(engineID: UUID(), eventStore: eventStore), as: "reminders")

        // Before the grant, as a config that lists Calendars at launch would
        harness.eval("hs.calendar.listCalendars()")
        #expect(world.made.count == 1)
        let askedBefore = world.made.first?.calls ?? []
        #expect(askedBefore.contains("calendars"))

        world.events = .fullAccess
        world.reminders = .fullAccess
        harness.eval("hs.calendar.listCalendars(); hs.reminders.listReminderLists()")
        #expect(!harness.hasException, "\(harness.exceptionMessage ?? "")")
        #expect(world.made.count == 2)
        #expect(world.made.first?.calls == askedBefore, "The store made before the grant was asked again")
        #expect(world.made.last?.calls.filter { $0 == "calendars" }.count == 2)
    }

    @Test("hs.calendar and hs.reminders ask the store they are given, and make no store to read the status")
    func testModulesUseTheGivenStore() {
        let world = World()
        let eventStore = world.makeEventStore()
        _ = eventStore.eventStore
        #expect(world.made.count == 1)

        let harness = JSTestHarness()
        harness.loadModule(HSCalendarModule(engineID: UUID(), eventStore: eventStore), as: "calendar")
        harness.loadModule(HSRemindersModule(engineID: UUID(), eventStore: eventStore), as: "reminders")
        #expect(harness.evalString("hs.calendar.authorizationStatus()") == "notDetermined")
        #expect(harness.evalString("hs.reminders.authorizationStatus()") == "notDetermined")
        #expect(world.made.count == 1, "Reading the status made a store")

        // Without access the module refuses before it reaches for a store
        harness.eval("hs.reminders.listReminderLists()")
        #expect(harness.exceptionMessage?.contains("Reminders access is notDetermined") == true)
        #expect(world.made.count == 1)
    }

    @Test("The shared store the app uses reads the authorization status from EventKit")
    func testSharedDefaults() {
        // Both are static queries: no store is opened and no prompt is shown
        #expect(HSEventStore.shared.authorizationStatus(for: .event) == EKEventStore.authorizationStatus(for: .event))
        #expect(HSEventStore.shared.authorizationStatus(for: .reminder) == EKEventStore.authorizationStatus(for: .reminder))
    }
}

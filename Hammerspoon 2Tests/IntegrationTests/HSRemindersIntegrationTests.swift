//
//  HSRemindersIntegrationTests.swift
//  Hammerspoon 2Tests
//
//  Fork-only: tests of hs.reminders. The structure and access suites hand the module an event
//  store that fails the test if a store is ever opened, and the empty-store suite one that holds
//  nothing and saves nothing, so they run anywhere. The live suite creates and removes real
//  Reminder Lists and Reminders, and runs only on a throwaway machine.
//

import EventKit
import Testing
@testable import Hammerspoon_2

/// Whether the live suite may run: the test host has full access, and this is a throwaway machine
private nonisolated func canWriteReminders() -> Bool {
    EKEventStore.authorizationStatus(for: .reminder) == .fullAccess && ForkEventStoreTestSupport.isThrowawayMachine()
}

/// A harness whose hs.reminders believes access is `status`, and fails the test if it opens a store
@MainActor
private func makeRemindersHarness(reporting status: EKAuthorizationStatus) -> JSTestHarness {
    let harness = JSTestHarness()
    let store = ForkEventStoreTestSupport.unreachableStore(reporting: status)
    harness.loadModule(HSRemindersModule(engineID: UUID(), eventStore: store), as: "reminders")
    return harness
}

private func makeLiveReminderList(title: String, in eventStore: EKEventStore) throws -> EKCalendar {
    let list = EKCalendar(for: .reminder, eventStore: eventStore)
    list.title = title
    list.source = try #require(
        eventStore.defaultCalendarForNewReminders()?.source ??
            eventStore.sources.first(where: { $0.sourceType == .local }),
        "A writable Reminder List source is required for the live test"
    )
    try eventStore.saveCalendar(list, commit: true)
    return list
}

private func removeLiveReminderList(_ list: EKCalendar, from eventStore: EKEventStore) {
    do {
        try eventStore.removeCalendar(list, commit: true)
    } catch {
        Issue.record("Could not remove the live-test Reminder List: \(error)")
    }
}

@Suite("hs.reminders API structure tests")
@MainActor
struct HSRemindersIntegrationTests {
    private func makeHarness() -> JSTestHarness {
        makeRemindersHarness(reporting: .denied)
    }

    @Test("hs.reminders is registered on the module root")
    func testModuleRootRegistration() {
        let harness = JSTestHarness()
        harness.loadModuleRoot()
        harness.expectTrue("typeof hs.reminders === 'object'")
        #expect(harness.evalString("hs.reminders.toString()")?.hasPrefix("<hs.reminders: ") == true)
    }

    @Test("authorizationStatus is a function")
    func testAuthorizationStatusIsFunction() {
        makeHarness().expectTrue("typeof hs.reminders.authorizationStatus === 'function'")
    }

    // The module as the app makes it, with the shared store: the status comes from EventKit's
    // static query, which opens no store and shows no prompt
    @Test("authorizationStatus returns a documented Reminders status")
    func testAuthorizationStatusReturnsDocumentedStatus() {
        let harness = JSTestHarness()
        harness.loadModule(HSRemindersModule.self, as: "reminders")
        harness.expectTrue("['fullAccess', 'denied', 'restricted', 'notDetermined'].includes(hs.reminders.authorizationStatus())")
    }

    @Test("authorizationStatus names each EventKit status, without opening a store", arguments: [
        (EKAuthorizationStatus.fullAccess, "fullAccess"),
        (.denied, "denied"),
        (.restricted, "restricted"),
        (.notDetermined, "notDetermined"),
    ])
    func testAuthorizationStatusNames(status: EKAuthorizationStatus, name: String) {
        #expect(makeRemindersHarness(reporting: status).evalString("hs.reminders.authorizationStatus()") == name)
    }

    @Test("createReminder checks its fields before it opens a store", arguments: [
        ("'Not an object'", "options object required"),
        ("{}", "'title' must be a non-empty string"),
        ("{ title: '   ' }", "'title' must be a non-empty string"),
        ("{ title: 'Never saved', due: '2026-07-14T15:30:00' }", "explicit offset or Z"),
        ("{ title: 'Never saved', priority: 'urgent' }", "'priority' must be one of none, low, medium, or high"),
        ("{ title: 'Never saved', notes: 7 }", "'notes' must be a string"),
    ])
    func testCreateReminderValidatesBeforeStore(options: String, message: String) {
        let harness = makeRemindersHarness(reporting: .fullAccess)
        harness.eval("hs.reminders.createReminder(\(options))")
        #expect(harness.hasException, "createReminder(\(options)) did not throw")
        #expect(harness.exceptionMessage?.contains(message) == true,
                "createReminder(\(options)) threw \(harness.exceptionMessage ?? "nothing")")
    }

    @Test("listReminderLists is a function")
    func testListReminderListsIsFunction() {
        makeHarness().expectTrue("typeof hs.reminders.listReminderLists === 'function'")
    }

    @Test("listReminders is a function")
    func testListRemindersIsFunction() {
        makeHarness().expectTrue("typeof hs.reminders.listReminders === 'function'")
    }

    @Test("createReminder is a function")
    func testCreateReminderIsFunction() {
        makeHarness().expectTrue("typeof hs.reminders.createReminder === 'function'")
    }

    @Test("completeReminder is a function")
    func testCompleteReminderIsFunction() {
        makeHarness().expectTrue("typeof hs.reminders.completeReminder === 'function'")
    }

    @Test("deleteReminder is a function")
    func testDeleteReminderIsFunction() {
        makeHarness().expectTrue("typeof hs.reminders.deleteReminder === 'function'")
    }

    @Test("due parser rejects a timed value without an offset")
    @MainActor
    func testDueParserRejectsNakedTimedDue() {
        expectInvalidDue("2026-07-14T15:30:00", containing: "explicit offset or Z")
    }

    @Test("due parser rejects full-width digits without trapping")
    @MainActor
    func testDueParserRejectsFullWidthDigits() {
        expectInvalidDue("２０２６-０７-１４", containing: "not a valid date")
    }

    @Test("due parser rejects impossible ISO 8601 instants")
    @MainActor
    func testDueParserRejectsImpossibleInstants() {
        for due in [
            "2025-02-29T12:00:00Z",
            "2026-07-14T24:00:00Z",
            "2026-07-14T12:00:00+15:00",
            "2026-07-14T12:00:00+14:01",
        ] {
            expectInvalidDue(due, containing: "not a valid ISO 8601 instant")
        }
    }

    @MainActor
    private func expectInvalidDue(_ due: String, containing expectedMessage: String) {
        let module = HSRemindersModule(engineID: UUID())
        do {
            _ = try module.parseDue(due)
            Issue.record("Expected Reminder due value to be rejected: \(due)")
        } catch {
            #expect(error.localizedDescription.contains(expectedMessage))
        }
    }
}

// The module is told that access is missing, so these run the same whatever this Mac has granted,
// and they fail if the module opens a store before it refuses
@Suite("hs.reminders access diagnostic tests")
@MainActor
struct HSRemindersAccessDiagnosticTests {
    private func makeHarness() -> JSTestHarness {
        makeRemindersHarness(reporting: .denied)
    }

    @Test("the diagnostic names the status", arguments: [
        (EKAuthorizationStatus.denied, "denied"),
        (.notDetermined, "notDetermined"),
        (.restricted, "restricted"),
    ])
    func testDiagnosticNamesStatus(status: EKAuthorizationStatus, name: String) {
        let harness = makeRemindersHarness(reporting: status)
        harness.eval("hs.reminders.listReminderLists()")
        #expect(harness.exceptionMessage?.contains("Reminders access is \(name); grant Reminders access in Hammerspoon 2") == true,
                "listReminderLists() threw \(harness.exceptionMessage ?? "nothing")")
    }

    @Test("synchronous Reminder data methods require full access before lookup")
    func testSynchronousMethodsRequireFullAccess() {
        let harness = makeHarness()
        harness.eval("""
            const missingAccessErrors = []
            for (const operation of [
                () => hs.reminders.listReminderLists(),
                () => hs.reminders.createReminder({ title: 'Access diagnostic fixture' }),
                () => hs.reminders.completeReminder('missing-access-fixture'),
                () => hs.reminders.deleteReminder('missing-access-fixture')
            ]) {
                try {
                    operation()
                    missingAccessErrors.push(null)
                } catch (error) {
                    missingAccessErrors.push(String(error))
                }
            }
            """)
        harness.expectTrue("""
            missingAccessErrors.length === 4 &&
            missingAccessErrors.every(error =>
                error !== null &&
                error.includes('grant Reminders access in Hammerspoon 2')
            )
            """)
    }

    @Test("listReminders rejects with the full-access diagnostic before list resolution")
    @MainActor
    func testListRemindersRequiresFullAccess() async {
        let harness = makeHarness()
        harness.eval("""
            var missingListAccessError = null
            var missingListAccessDone = false
            hs.reminders.listReminders('missing-access-list').then(function() {
                missingListAccessDone = true
            }).catch(function(error) {
                missingListAccessError = String(error)
                missingListAccessDone = true
            })
            """)

        let settled = await harness.waitForAsync(timeout: 5.0) {
            harness.eval("missingListAccessDone") as? Bool ?? false
        }
        #expect(settled, "listReminders access rejection did not settle within 5 seconds")
        harness.expectTrue("""
            missingListAccessError !== null &&
            missingListAccessError.includes('grant Reminders access in Hammerspoon 2')
            """)
    }
}

// These create, complete and delete real Reminders (in a Reminder List each test makes and
// removes), so they only run where that is harmless: see ForkEventStoreTestSupport.
@Suite(
    "hs.reminders live CRUD tests",
    .serialized,
    .enabled(if: canWriteReminders(), "Needs Reminders full access, and only runs in an hs2vm VM or CI")
)
@MainActor
struct HSRemindersLiveTests {
    @Test("authorizationStatus reports fullAccess when Reminders access is granted")
    func testAuthorizationStatusReportsFullAccess() {
        let harness = JSTestHarness()
        harness.loadModule(HSRemindersModule.self, as: "reminders")
        harness.expectEqual("hs.reminders.authorizationStatus()", "fullAccess")
    }

    @Test("listReminderLists returns the exact throwaway Reminder List summary")
    func testListReminderListsReturnsReminderListSummaries() throws {
        let eventStore = HSEventStore.shared.eventStore
        let testList = try makeLiveReminderList(
            title: "Hammerspoon 2 listReminderLists test \(UUID().uuidString)",
            in: eventStore
        )
        defer { removeLiveReminderList(testList, from: eventStore) }

        let harness = JSTestHarness()
        harness.loadModule(HSRemindersModule.self, as: "reminders")
        harness.context.setObject(testList.calendarIdentifier, forKeyedSubscript: "testListID" as NSString)
        harness.context.setObject(testList.title, forKeyedSubscript: "testListTitle" as NSString)
        harness.expectTrue("""
            (() => {
                const lists = hs.reminders.listReminderLists()
                const list = lists.find(item => item.id === testListID)
                return list !== undefined &&
                    list.title === testListTitle &&
                    typeof list.id === 'string' &&
                    typeof list.title === 'string' &&
                    typeof list.writable === 'boolean' &&
                    typeof list.isDefault === 'boolean'
            })()
            """)
    }

    @Test("listReminders returns the exact seeded incomplete Reminder")
    @MainActor
    func testListRemindersReturnsSeededIncompleteReminder() async throws {
        let eventStore = HSEventStore.shared.eventStore
        let testList = try makeLiveReminderList(
            title: "Hammerspoon 2 listReminders test \(UUID().uuidString)",
            in: eventStore
        )
        defer { removeLiveReminderList(testList, from: eventStore) }

        let testReminder = EKReminder(eventStore: eventStore)
        testReminder.calendar = testList
        testReminder.title = "Seeded incomplete Reminder \(UUID().uuidString)"
        testReminder.notes = "known fixture notes"
        testReminder.priority = 1
        try eventStore.save(testReminder, commit: true)

        let harness = JSTestHarness()
        harness.loadModule(HSRemindersModule.self, as: "reminders")
        harness.context.setObject(testList.calendarIdentifier, forKeyedSubscript: "testListID" as NSString)
        harness.context.setObject(testReminder.calendarItemIdentifier, forKeyedSubscript: "testReminderID" as NSString)
        harness.context.setObject(testReminder.title, forKeyedSubscript: "testReminderTitle" as NSString)
        harness.eval("""
            var listedReminders = null
            var listRemindersError = null
            var listRemindersDone = false
            hs.reminders.listReminders(testListID).then(function(reminders) {
                listedReminders = reminders
                listRemindersDone = true
            }).catch(function(error) {
                listRemindersError = String(error)
                listRemindersDone = true
            })
            """)

        let completed = await harness.waitForAsync(timeout: 5.0) {
            harness.eval("listRemindersDone") as? Bool ?? false
        }
        #expect(completed, "listReminders did not settle within 5 seconds")
        harness.expectTrue("listRemindersError === null")
        harness.expectTrue("""
            (() => {
                const reminder = listedReminders.find(item => item.id === testReminderID)
                return reminder !== undefined &&
                    reminder.title === testReminderTitle &&
                    reminder.listId === testListID &&
                    reminder.listTitle.length > 0 &&
                    reminder.notes === 'known fixture notes' &&
                    reminder.priority === 'high' &&
                    reminder.due === null &&
                    reminder.completed === false &&
                    reminder.completionDate === null
            })()
            """)
    }

    @Test("createReminder round-trips a high-priority date-only Reminder")
    @MainActor
    func testCreateReminderRoundTripsDateOnlyAndPriority() async throws {
        let eventStore = HSEventStore.shared.eventStore
        let testList = try makeLiveReminderList(
            title: "Hammerspoon 2 createReminder test \(UUID().uuidString)",
            in: eventStore
        )
        defer { removeLiveReminderList(testList, from: eventStore) }

        let title = "Created Reminder \(UUID().uuidString)"
        let harness = JSTestHarness()
        harness.loadModule(HSRemindersModule.self, as: "reminders")
        harness.context.setObject(testList.calendarIdentifier, forKeyedSubscript: "createListID" as NSString)
        harness.context.setObject(title, forKeyedSubscript: "createReminderTitle" as NSString)
        harness.eval("""
            var createdReminder = hs.reminders.createReminder({
                list: createListID,
                title: createReminderTitle,
                due: '2026-07-14',
                priority: 'high',
                notes: 'created fixture notes'
            })
            """)
        #expect(!harness.hasException, "createReminder should not throw")
        harness.expectTrue("""
            createdReminder.id.length > 0 &&
            createdReminder.listId === createListID &&
            createdReminder.title === createReminderTitle &&
            createdReminder.due === '2026-07-14' &&
            createdReminder.priority === 'high' &&
            createdReminder.notes === 'created fixture notes' &&
            createdReminder.completed === false
            """)

        harness.eval("""
            var createdListResult = null
            var createdListDone = false
            hs.reminders.listReminders(createListID).then(function(reminders) {
                createdListResult = reminders
                createdListDone = true
            }).catch(function() { createdListDone = true })
            """)
        let completed = await harness.waitForAsync(timeout: 5.0) {
            harness.eval("createdListDone") as? Bool ?? false
        }
        #expect(completed, "listReminders did not settle within 5 seconds")
        harness.expectTrue("""
            (() => {
                const persisted = createdListResult.find(item => item.id === createdReminder.id)
                return persisted !== undefined &&
                    persisted.due === '2026-07-14' &&
                    persisted.priority === 'high' &&
                    persisted.notes === 'created fixture notes'
            })()
            """)
    }

    @Test("completeReminder moves the exact fixture between completion filters")
    @MainActor
    func testCompleteReminderUpdatesCompletionFilters() async throws {
        let eventStore = HSEventStore.shared.eventStore
        let testList = try makeLiveReminderList(
            title: "Hammerspoon 2 completeReminder test \(UUID().uuidString)",
            in: eventStore
        )
        defer { removeLiveReminderList(testList, from: eventStore) }

        let harness = JSTestHarness()
        harness.loadModule(HSRemindersModule.self, as: "reminders")
        harness.context.setObject(testList.calendarIdentifier, forKeyedSubscript: "completeListID" as NSString)
        harness.eval("""
            var reminderToComplete = hs.reminders.createReminder({
                list: completeListID,
                title: 'Completion fixture'
            })
            var completedReminder = hs.reminders.completeReminder(reminderToComplete.id)
            """)
        #expect(!harness.hasException, "completeReminder should not throw")
        harness.expectTrue("""
            completedReminder.id === reminderToComplete.id &&
            completedReminder.completed === true &&
            /^\\d{4}-\\d{2}-\\d{2}T.*Z$/.test(completedReminder.completionDate)
            """)

        harness.eval("""
            var completionFilterResults = null
            var completionFilterError = null
            var completionFilterDone = false
            Promise.all([
                hs.reminders.listReminders(completeListID, false),
                hs.reminders.listReminders(completeListID, true)
            ]).then(function(results) {
                completionFilterResults = results
                completionFilterDone = true
            }).catch(function(error) {
                completionFilterError = String(error)
                completionFilterDone = true
            })
            """)
        let settled = await harness.waitForAsync(timeout: 5.0) {
            harness.eval("completionFilterDone") as? Bool ?? false
        }
        #expect(settled, "completion-filter queries did not settle within 5 seconds")
        harness.expectTrue("completionFilterError === null")
        harness.expectTrue("""
            !completionFilterResults[0].some(item => item.id === reminderToComplete.id) &&
            completionFilterResults[1].some(item => item.id === reminderToComplete.id && item.completed === true)
            """)
    }

    @Test("deleteReminder removes a fixture that was first observed through the public API")
    @MainActor
    func testDeleteReminderRemovesObservedFixture() async throws {
        let eventStore = HSEventStore.shared.eventStore
        let testList = try makeLiveReminderList(
            title: "Hammerspoon 2 deleteReminder test \(UUID().uuidString)",
            in: eventStore
        )
        defer { removeLiveReminderList(testList, from: eventStore) }

        let harness = JSTestHarness()
        harness.loadModule(HSRemindersModule.self, as: "reminders")
        harness.context.setObject(testList.calendarIdentifier, forKeyedSubscript: "deleteListID" as NSString)
        harness.eval("""
            var reminderToDelete = hs.reminders.createReminder({
                list: deleteListID,
                title: 'Deletion fixture'
            })
            var beforeDelete = null
            var afterDelete = null
            var deleteResult = null
            var deleteError = null
            var deleteDone = false
            hs.reminders.listReminders(deleteListID, false).then(function(reminders) {
                beforeDelete = reminders
                deleteResult = hs.reminders.deleteReminder(reminderToDelete.id)
                return hs.reminders.listReminders(deleteListID, false)
            }).then(function(reminders) {
                afterDelete = reminders
                deleteDone = true
            }).catch(function(error) {
                deleteError = String(error)
                deleteDone = true
            })
            """)

        let settled = await harness.waitForAsync(timeout: 5.0) {
            harness.eval("deleteDone") as? Bool ?? false
        }
        #expect(settled, "delete round-trip did not settle within 5 seconds")
        harness.expectTrue("deleteError === null")
        harness.expectTrue("""
            beforeDelete.some(item => item.id === reminderToDelete.id) &&
            deleteResult === true &&
            !afterDelete.some(item => item.id === reminderToDelete.id)
            """)
    }

    @Test("raw EventKit priorities are returned in friendly buckets")
    @MainActor
    func testRawPrioritiesAreBucketedOnRead() async throws {
        let eventStore = HSEventStore.shared.eventStore
        let testList = try makeLiveReminderList(
            title: "Hammerspoon 2 priority bucket test \(UUID().uuidString)",
            in: eventStore
        )
        defer { removeLiveReminderList(testList, from: eventStore) }

        var expectedBuckets: [String: String] = [:]
        for (rawPriority, bucket) in [(0, "none"), (2, "high"), (5, "medium"), (8, "low")] {
            let reminder = EKReminder(eventStore: eventStore)
            reminder.calendar = testList
            reminder.title = "Raw priority \(rawPriority) fixture \(UUID().uuidString)"
            reminder.priority = rawPriority
            try eventStore.save(reminder, commit: true)
            expectedBuckets[reminder.calendarItemIdentifier] = bucket
        }

        let harness = JSTestHarness()
        harness.loadModule(HSRemindersModule.self, as: "reminders")
        harness.context.setObject(testList.calendarIdentifier, forKeyedSubscript: "priorityListID" as NSString)
        harness.context.setObject(expectedBuckets, forKeyedSubscript: "expectedPriorityBuckets" as NSString)
        harness.eval("""
            var priorityResults = null
            var priorityError = null
            var priorityDone = false
            hs.reminders.listReminders(priorityListID, false).then(function(reminders) {
                priorityResults = reminders
                priorityDone = true
            }).catch(function(error) {
                priorityError = String(error)
                priorityDone = true
            })
            """)
        let settled = await harness.waitForAsync(timeout: 5.0) {
            harness.eval("priorityDone") as? Bool ?? false
        }
        #expect(settled, "priority query did not settle within 5 seconds")
        harness.expectTrue("priorityError === null")
        harness.expectTrue("""
            Object.keys(expectedPriorityBuckets).length === 4 &&
            Object.entries(expectedPriorityBuckets).every(function(entry) {
                return priorityResults.some(function(reminder) {
                    return reminder.id === entry[0] && reminder.priority === entry[1]
                })
            })
            """)
    }

    @Test("timed due values are accepted only as instants and returned in UTC")
    @MainActor
    func testTimedDueRoundTripsAsUTC() async throws {
        let eventStore = HSEventStore.shared.eventStore
        let testList = try makeLiveReminderList(
            title: "Hammerspoon 2 timed due test \(UUID().uuidString)",
            in: eventStore
        )
        defer { removeLiveReminderList(testList, from: eventStore) }

        let harness = JSTestHarness()
        harness.loadModule(HSRemindersModule.self, as: "reminders")
        harness.context.setObject(testList.calendarIdentifier, forKeyedSubscript: "timedDueListID" as NSString)
        harness.eval("""
            var timedDueReminder = hs.reminders.createReminder({
                list: timedDueListID,
                title: 'Timed due fixture',
                due: '2026-07-14T15:30:00+08:00'
            })
            """)
        #expect(!harness.hasException, "strict timed due should be accepted")
        harness.expectTrue("timedDueReminder.due === '2026-07-14T07:30:00Z'")

        harness.eval("""
            var timedDueResults = null
            var timedDueError = null
            var timedDueDone = false
            hs.reminders.listReminders(timedDueListID, false).then(function(reminders) {
                timedDueResults = reminders
                timedDueDone = true
            }).catch(function(error) {
                timedDueError = String(error)
                timedDueDone = true
            })
            """)
        let settled = await harness.waitForAsync(timeout: 5.0) {
            harness.eval("timedDueDone") as? Bool ?? false
        }
        #expect(settled, "timed due query did not settle within 5 seconds")
        harness.expectTrue("timedDueError === null")
        harness.expectTrue("""
            timedDueResults.some(item =>
                item.id === timedDueReminder.id &&
                item.due === '2026-07-14T07:30:00Z'
            )
            """)
    }

    @Test("an ambiguous Reminder List title reports every candidate id")
    func testAmbiguousReminderListTitleReportsCandidates() throws {
        let eventStore = HSEventStore.shared.eventStore
        let sharedTitle = "Hammerspoon 2 ambiguous list \(UUID().uuidString)"
        var testLists: [EKCalendar] = []
        defer {
            for list in testLists {
                removeLiveReminderList(list, from: eventStore)
            }
        }
        let firstList = try makeLiveReminderList(title: sharedTitle, in: eventStore)
        testLists.append(firstList)
        let secondList = try makeLiveReminderList(title: sharedTitle, in: eventStore)
        testLists.append(secondList)

        let harness = JSTestHarness()
        harness.loadModule(HSRemindersModule.self, as: "reminders")
        harness.context.setObject(sharedTitle, forKeyedSubscript: "ambiguousListTitle" as NSString)
        harness.context.setObject(firstList.calendarIdentifier, forKeyedSubscript: "firstAmbiguousListID" as NSString)
        harness.context.setObject(secondList.calendarIdentifier, forKeyedSubscript: "secondAmbiguousListID" as NSString)
        harness.eval("""
            var ambiguousListError = null
            try {
                hs.reminders.createReminder({
                    list: ambiguousListTitle,
                    title: 'Must not be created'
                })
            } catch (error) {
                ambiguousListError = String(error)
            }
            """)
        harness.expectTrue("""
            ambiguousListError !== null &&
            ambiguousListError.includes('ambiguous') &&
            ambiguousListError.includes(firstAmbiguousListID) &&
            ambiguousListError.includes(secondAmbiguousListID)
            """)
    }

    @Test("omitting list creates in the default Reminder List")
    func testOmittedListUsesDefaultReminderList() throws {
        let eventStore = HSEventStore.shared.eventStore
        let defaultList = try #require(
            eventStore.defaultCalendarForNewReminders(),
            "A default Reminder List is required for the live test"
        )
        let title = "Hammerspoon 2 default-list Reminder \(UUID().uuidString)"
        var createdIdentifier: String?
        defer {
            if let createdIdentifier,
               let reminder = eventStore.calendarItem(withIdentifier: createdIdentifier) as? EKReminder {
                do {
                    try eventStore.remove(reminder, commit: true)
                } catch {
                    Issue.record("Could not remove the live-test Reminder from the default list: \(error)")
                }
            }
        }

        let harness = JSTestHarness()
        harness.loadModule(HSRemindersModule.self, as: "reminders")
        harness.context.setObject(defaultList.calendarIdentifier, forKeyedSubscript: "defaultListID" as NSString)
        harness.context.setObject(title, forKeyedSubscript: "defaultListReminderTitle" as NSString)
        harness.eval("""
            var defaultListReminder = hs.reminders.createReminder({
                title: defaultListReminderTitle
            })
            """)
        #expect(!harness.hasException, "createReminder without a list should not throw")
        createdIdentifier = harness.eval("defaultListReminder.id") as? String
        harness.expectTrue("""
            defaultListReminder.id.length > 0 &&
            defaultListReminder.title === defaultListReminderTitle &&
            defaultListReminder.listId === defaultListID
            """)
    }
}

// What the module does with a store, shown on one that holds nothing and saves nothing: these
// run anywhere, with the module told it has full access
@Suite("hs.reminders tests against an empty store")
@MainActor
struct HSRemindersEmptyStoreTests {
    @MainActor
    private struct World {
        let harness = JSTestHarness()
        let store = ForkInertEventStore()
        let module: HSRemindersModule

        init() {
            module = HSRemindersModule(engineID: UUID(), eventStore: ForkEventStoreTestSupport.eventStore(serving: store))
            harness.loadModule(module, as: "reminders")
        }

        /// Gives the store one Reminder List, which exists nowhere else
        func addList(titled title: String) -> EKCalendar {
            let list = EKCalendar(for: .reminder, eventStore: store)
            list.title = title
            store.lists = [list]
            return list
        }

        /// Starts `hs.reminders.listReminders(arguments)`, leaving its outcome in the JS variable `outcome`
        func startListing(_ arguments: String) {
            harness.eval("""
                var outcome = null
                hs.reminders.listReminders(\(arguments))
                    .then(reminders => { outcome = 'resolved:' + JSON.stringify(reminders) })
                    .catch(error => { outcome = 'rejected:' + String(error) })
                """)
        }

        func outcome(timeout: TimeInterval = 5) async -> String? {
            _ = await harness.waitForAsync(timeout: timeout) { harness.evalString("outcome") != nil }
            return harness.evalString("outcome")
        }
    }

    @Test("listReminderLists returns an array")
    func testListReminderListsEmpty() {
        let world = World()
        world.harness.expectTrue("Array.isArray(hs.reminders.listReminderLists()) && hs.reminders.listReminderLists().length === 0")
        #expect(world.store.calls.contains("calendars"))
        #expect(!world.harness.hasException)
    }

    @Test("listReminderLists describes a Reminder List")
    func testListReminderListsSummary() {
        let world = World()
        let list = world.addList(titled: "Errands")
        world.harness.eval("var lists = hs.reminders.listReminderLists()")
        #expect(!world.harness.hasException, "\(world.harness.exceptionMessage ?? "")")
        #expect(world.harness.evalString("Object.keys(lists[0]).sort().join(',')") == "id,isDefault,title,writable")
        #expect(world.harness.evalString("lists[0].title") == "Errands")
        #expect(world.harness.evalString("lists[0].id") == list.calendarIdentifier)
        #expect(world.harness.evalBool("lists[0].writable") == list.allowsContentModifications)
        #expect(world.harness.evalBool("lists[0].isDefault") == false)
    }

    @Test("completeReminder and deleteReminder report the exact unknown Reminder id, and write nothing")
    func testUnknownReminderID() {
        let world = World()
        for call in ["completeReminder('missing-reminder-id')", "deleteReminder('missing-reminder-id')"] {
            world.harness.eval("hs.reminders.\(call)")
            #expect(world.harness.exceptionMessage?.contains("Reminder not found: missing-reminder-id") == true,
                    "\(call) threw \(world.harness.exceptionMessage ?? "nothing")")
        }
        #expect(!world.store.calls.contains("saveReminder") && !world.store.calls.contains("removeReminder"))
    }

    @Test("createReminder says when no Reminder List can take the Reminder, and writes nothing", arguments: [
        ("", "No default Reminder List is available"),
        (", list: 'No such list'", "Reminder List not found: No such list"),
    ])
    func testCreateReminderWithoutList(list: String, message: String) {
        let world = World()
        world.harness.eval("hs.reminders.createReminder({ title: 'Never saved'\(list) })")
        #expect(world.harness.exceptionMessage?.contains(message) == true,
                "createReminder threw \(world.harness.exceptionMessage ?? "nothing")")
        #expect(!world.store.calls.contains("saveReminder"))
    }

    @Test("createReminder reports a save that the store refuses")
    func testCreateReminderSaveFailure() throws {
        let world = World()
        let list = world.addList(titled: "Errands")
        try #require(list.allowsContentModifications, "A Reminder List that was never saved is expected to be writable")
        world.harness.eval("hs.reminders.createReminder({ title: 'Never saved', list: 'Errands', due: '2026-07-14', priority: 'high' })")
        #expect(world.store.calls.contains("saveReminder"))
        #expect(world.harness.exceptionMessage?.contains("The inert test store saves nothing") == true,
                "createReminder threw \(world.harness.exceptionMessage ?? "nothing")")
    }

    @Test("listReminders rejects when the Reminder List is not found")
    func testListRemindersUnknownList() async {
        let world = World()
        world.startListing("'No such list'")
        #expect(await world.outcome()?.contains("rejected:") == true)
        #expect(world.harness.evalString("outcome")?.contains("Reminder List not found: No such list") == true)
        #expect(!world.store.calls.contains("fetchReminders"))
    }

    @Test("listReminders resolves with the Reminders the store fetched", arguments: ["'Errands'", "'Errands', true", "'Errands', false"])
    func testListRemindersResolves(arguments: String) async {
        let world = World()
        _ = world.addList(titled: "Errands")
        world.startListing(arguments)
        #expect(await world.outcome() == "resolved:[]")
        #expect(world.store.calls.contains("fetchReminders"))
    }

    // A fetch can outlive a config reload. Its promise belongs to the JavaScript context that
    // is being torn down, so the module drops it and cancels the fetch
    @Test("shutdown cancels a fetch that hasn't finished, and its late answer settles nothing")
    func testShutdownDropsPendingFetch() async {
        let world = World()
        _ = world.addList(titled: "Errands")
        world.store.holdsFetches = true
        world.startListing("'Errands'")
        await JSTestHarness.drainMainActorQueue()
        #expect(world.store.calls.contains("fetchReminders"))
        #expect(world.harness.evalString("outcome") == nil)

        world.module.shutdown()
        #expect(world.store.cancelledFetches == 1)

        world.store.finishFetches()
        await JSTestHarness.drainMainActorQueue()
        #expect(await world.outcome(timeout: 0.5) == nil, "A fetch that finished after shutdown settled its promise")
        #expect(!world.harness.hasException)
    }

    @Test("A fetch that the store finishes settles its promise")
    func testHeldFetchResolvesWhenFinished() async {
        let world = World()
        _ = world.addList(titled: "Errands")
        world.store.holdsFetches = true
        world.startListing("'Errands'")
        await JSTestHarness.drainMainActorQueue()
        #expect(world.harness.evalString("outcome") == nil)

        world.store.finishFetches()
        #expect(await world.outcome() == "resolved:[]")
        #expect(world.store.cancelledFetches == 0)
    }
}

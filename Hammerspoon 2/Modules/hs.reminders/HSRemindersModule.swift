//
//  HSRemindersModule.swift
//  Hammerspoon 2
//
//  Fork-only module. It reports the authorization status as a string and whether a list is
//  writable, neither of which upstream's hs.eventkit does, and returns plain objects in the
//  shape the fleet's calendar service passes on to its clients (see docs/adr/0001).
//

import EventKit
import Foundation
import JavaScriptCore

/// Module for accessing Reminders.
///
/// Reminders are plain objects, not live ones. A due date is a day (`2026-07-14`) or a UTC
/// instant (`2026-07-14T09:00:00Z`), in and out.
///
/// - Typedef HSReminderListSummary: A Reminder List, from `hs.reminders.listReminderLists()`
///   - id: {string} The Reminder List's identifier
///   - title: {string} The Reminder List's name
///   - writable: {boolean} Whether Reminders can be created, completed or deleted in it
///   - isDefault: {boolean} Whether new Reminders go to it when no Reminder List is named
/// - Typedef HSReminderSummary: A Reminder, as every `hs.reminders` function returns it
///   - id: {string} The Reminder's stable identifier
///   - listId: {string} The identifier of the Reminder List it belongs to
///   - listTitle: {string} The name of that Reminder List
///   - title: {string} The Reminder's title
///   - due: {string | null} When it is due: a `YYYY-MM-DD` day, or a UTC instant if it has a time
///   - priority: {"none" | "low" | "medium" | "high"} Its priority
///   - notes: {string | null} Its notes
///   - completed: {boolean} Whether it has been completed
///   - completionDate: {string | null} When it was completed, as a UTC instant
/// - Typedef HSReminderFields: The fields of a new Reminder, for `hs.reminders.createReminder()`
///   - list?: {string | null} A Reminder List id or exact title. The default Reminder List when left out
///   - title: {string} The Reminder's title
///   - due?: {string | null} When it is due: a `YYYY-MM-DD` day, or an ISO 8601 datetime with a UTC offset or `Z`
///   - priority?: {"none" | "low" | "medium" | "high" | null} Its priority. Defaults to `none`
///   - notes?: {string | null} Its notes
@objc protocol HSRemindersModuleAPI: JSExport {
    /// Return the app's current Reminders authorization status.
    /// - Returns: {"fullAccess" | "denied" | "restricted" | "notDetermined"} The status
    /// - Example:
    /// ```js
    /// const status = hs.reminders.authorizationStatus()
    /// console.log(status)
    /// ```
    @objc func authorizationStatus() -> String

    /// List the Reminder Lists available for Reminders.
    /// - Returns: {HSReminderListSummary[]} Reminder List summaries containing `id`, `title`, `writable`, and `isDefault`
    /// - Example:
    /// ```js
    /// for (const list of hs.reminders.listReminderLists()) {
    ///   console.log(list.title, list.id)
    /// }
    /// ```
    @objc func listReminderLists() -> [[String: Any]]

    /// List Reminders in a Reminder List, filtered by completion state.
    /// - Parameters:
    ///   - list?: {string} A Reminder List id or exact title. Omit it to use the default Reminder List.
    ///   - completed?: {boolean} `true` for completed Reminders or `false` for incomplete Reminders. Defaults to `false`.
    /// - Returns: {Promise<HSReminderSummary[]>} A Promise resolving to Reminder summaries
    /// - Example:
    /// ```js
    /// const outstanding = await hs.reminders.listReminders('Work')
    /// const completed = await hs.reminders.listReminders('Work', true)
    /// ```
    @objc func listReminders(_ list: String?, _ completed: NSNumber?) -> JSPromise?

    /// Create a Reminder.
    /// - Parameter options: {HSReminderFields} An object containing the Reminder fields
    /// - Returns: {HSReminderSummary | null} The created Reminder summary, or `null` after throwing a JavaScript error
    /// - Example:
    /// ```js
    /// const reminder = hs.reminders.createReminder({
    ///   list: 'Work',
    ///   title: 'Submit expenses',
    ///   due: '2026-07-14',
    ///   priority: 'high'
    /// })
    /// ```
    @objc func createReminder(_ options: JSValue) -> [String: Any]?

    /// Mark a Reminder complete.
    /// - Parameter id: The Reminder's stable identifier
    /// - Returns: {HSReminderSummary | null} The completed Reminder summary, or `null` after throwing a JavaScript error
    /// - Example:
    /// ```js
    /// const completed = hs.reminders.completeReminder(reminder.id)
    /// ```
    @objc func completeReminder(_ id: String) -> [String: Any]?

    /// Delete a Reminder.
    /// - Parameter id: The Reminder's stable identifier
    /// - Returns: `true` when the Reminder was deleted, or `false` after throwing a JavaScript error
    /// - Example:
    /// ```js
    /// hs.reminders.deleteReminder(reminder.id)
    /// ```
    @objc func deleteReminder(_ id: String) -> Bool
}

private enum HSRemindersModuleError: LocalizedError {
    case accessRequired(String)
    case noDefaultList
    case listNotFound(String)
    case ambiguousList(String, candidates: [String])
    case readOnlyList(String)
    case reminderNotFound(String)
    case invalidInput(String)

    var errorDescription: String? {
        switch self {
        case .accessRequired(let status):
            return "Reminders access is \(status); grant Reminders access in Hammerspoon 2 and retry"
        case .noDefaultList:
            return "No default Reminder List is available"
        case .listNotFound(let target):
            return "Reminder List not found: \(target)"
        case .ambiguousList(let title, let candidates):
            return "Reminder List title '\(title)' is ambiguous; retry with one of these ids: \(candidates.joined(separator: ", "))"
        case .readOnlyList(let title):
            return "Reminder List '\(title)' is read-only"
        case .reminderNotFound(let id):
            return "Reminder not found: \(id)"
        case .invalidInput(let message):
            return message
        }
    }
}

private enum HSReminderPriority: String {
    case none
    case low
    case medium
    case high

    init(eventKitValue: Int) {
        switch eventKitValue {
        case 1...4: self = .high
        case 5:     self = .medium
        case 6...9: self = .low
        default:    self = .none
        }
    }

    var eventKitValue: Int {
        switch self {
        case .none:   return 0
        case .high:   return 1
        case .medium: return 5
        case .low:    return 9
        }
    }
}

@_documentation(visibility: private)
@MainActor
@objc class HSRemindersModule: NSObject, HSModuleAPI, HSRemindersModuleAPI {
    var moduleName = "hs.reminders"
    let engineID: UUID

    private let eventStore: HSEventStore

    /// Reminder fetches that haven't finished, holding their promises until they do
    private var pendingFetches: [UUID: PendingReminderListing] = [:]

    required convenience init(engineID: UUID) {
        self.init(engineID: engineID, eventStore: .shared)
    }

    /// - Parameter eventStore: Where the module gets its EventKit store. Tests pass their own.
    init(engineID: UUID, eventStore: HSEventStore) {
        self.engineID = engineID
        self.eventStore = eventStore
        super.init()
        AKGarbage("Init of \(moduleName): \(engineID)")
    }

    func shutdown() {
        // Drop the promises of unfinished fetches, so a late result never reaches the old JSContext
        for fetch in pendingFetches.values {
            if let request = fetch.request { fetch.store.cancelFetchRequest(request) }
        }
        pendingFetches.removeAll()
    }

    isolated deinit {
        AKGarbage("Deinit of \(moduleName): \(engineID)")
    }

    @objc func toString() -> String {
        "<\(moduleName): \(authorizationStatus())>"
    }

    nonisolated override var description: String {
        MainActor.assumeIsolated { toString() }
    }

    @objc func authorizationStatus() -> String {
        switch eventStore.authorizationStatus(for: .reminder) {
        case .fullAccess:    return "fullAccess"
        case .denied:        return "denied"
        case .restricted:    return "restricted"
        case .notDetermined: return "notDetermined"
        case .writeOnly:     return "denied"
        @unknown default:    return "notDetermined"
        }
    }

    @objc func listReminderLists() -> [[String: Any]] {
        do {
            try requireFullAccess()
            let store = eventStore.eventStore
            let defaultIdentifier = store.defaultCalendarForNewReminders()?.calendarIdentifier

            return store.calendars(for: .reminder).map { list in
                [
                    "id": list.calendarIdentifier,
                    "title": list.title,
                    "writable": list.allowsContentModifications,
                    "isDefault": list.calendarIdentifier == defaultIdentifier,
                ]
            }
        } catch {
            if let context = JSContext.current() {
                context.exception = JSValue(newErrorFromMessage: error.localizedDescription, in: context)
            }
            return []
        }
    }

    @objc func listReminders(_ list: String?, _ completed: NSNumber?) -> JSPromise? {
        guard let context = JSContext.current() else { return nil }

        let store: EKEventStore
        let resolvedList: EKCalendar
        do {
            try requireFullAccess()
            store = eventStore.eventStore
            resolvedList = try resolveList(list, in: store)
        } catch {
            return context.createRejectedPromise(with: error.localizedDescription)
        }

        let predicate: NSPredicate
        if completed?.boolValue ?? false {
            predicate = store.predicateForCompletedReminders(
                withCompletionDateStarting: nil,
                ending: nil,
                calendars: [resolvedList]
            )
        } else {
            predicate = store.predicateForIncompleteReminders(
                withDueDateStarting: nil,
                ending: nil,
                calendars: [resolvedList]
            )
        }

        // The promise is held by the module until the fetch finishes, and dropped at shutdown
        let id = UUID()
        let promise = wrapAsyncInJSPromise(in: context) { holder in
            self.pendingFetches[id] = PendingReminderListing(holder: holder, store: store)
        }
        let request = store.fetchReminders(matching: predicate, completion: Self.fetchCompletion { [weak self] reminders in
            guard let self, let fetch = self.pendingFetches.removeValue(forKey: id) else { return }
            guard let reminders else {
                fetch.holder.rejectWithMessage("Could not fetch Reminders; grant Reminders access in Hammerspoon 2 and retry")
                return
            }
            fetch.holder.resolveWith(reminders.map { self.reminderSummary($0) })
        })
        pendingFetches[id]?.request = request
        return promise
    }

    /// EventKit calls a fetch's completion on a queue of its own, so it can't be main-actor isolated
    private nonisolated static func fetchCompletion(
        _ deliver: @escaping @MainActor @Sendable ([EKReminder]?) -> Void
    ) -> @Sendable ([EKReminder]?) -> Void {
        { reminders in
            // EventKit is done with them, and only the main actor touches them from here on
            nonisolated(unsafe) let unsafeReminders = reminders
            Task { @MainActor in deliver(unsafe unsafeReminders) }
        }
    }

    @objc func createReminder(_ options: JSValue) -> [String: Any]? {
        let context = options.context
        do {
            try requireFullAccess()
            guard options.isObject && !options.isArray else {
                throw HSRemindersModuleError.invalidInput("hs.reminders.createReminder: options object required")
            }

            let titleValue = options.objectForKeyedSubscript("title")
            guard let titleValue, titleValue.isString,
                  let title = titleValue.toString(),
                  !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw HSRemindersModuleError.invalidInput("hs.reminders.createReminder: 'title' must be a non-empty string")
            }

            let list = try optionalString(in: options, key: "list")
            let due = try optionalString(in: options, key: "due").map(parseDue)
            let priority = try priorityValue(try optionalString(in: options, key: "priority") ?? "none")
            let notes = try optionalString(in: options, key: "notes")

            let store = eventStore.eventStore
            let targetList = try resolveList(list, in: store)
            guard targetList.allowsContentModifications else {
                throw HSRemindersModuleError.readOnlyList(targetList.title)
            }

            let reminder = EKReminder(eventStore: store)
            reminder.calendar = targetList
            reminder.title = title
            reminder.dueDateComponents = due
            reminder.priority = priority
            reminder.notes = notes
            try store.save(reminder, commit: true)
            return reminderSummary(reminder)
        } catch {
            context?.exception = JSValue(newErrorFromMessage: error.localizedDescription, in: context)
            return nil
        }
    }

    @objc func completeReminder(_ id: String) -> [String: Any]? {
        guard let context = JSContext.current() else { return nil }
        do {
            try requireFullAccess()
            let store = eventStore.eventStore
            guard let reminder = store.calendarItem(withIdentifier: id) as? EKReminder else {
                throw HSRemindersModuleError.reminderNotFound(id)
            }
            guard reminder.calendar.allowsContentModifications else {
                throw HSRemindersModuleError.readOnlyList(reminder.calendar.title)
            }

            reminder.isCompleted = true
            reminder.completionDate = Date()
            try store.save(reminder, commit: true)
            return reminderSummary(reminder)
        } catch {
            context.exception = JSValue(newErrorFromMessage: error.localizedDescription, in: context)
            return nil
        }
    }

    @objc func deleteReminder(_ id: String) -> Bool {
        guard let context = JSContext.current() else { return false }
        do {
            try requireFullAccess()
            let store = eventStore.eventStore
            guard let reminder = store.calendarItem(withIdentifier: id) as? EKReminder else {
                throw HSRemindersModuleError.reminderNotFound(id)
            }
            guard reminder.calendar.allowsContentModifications else {
                throw HSRemindersModuleError.readOnlyList(reminder.calendar.title)
            }

            try store.remove(reminder, commit: true)
            return true
        } catch {
            context.exception = JSValue(newErrorFromMessage: error.localizedDescription, in: context)
            return false
        }
    }

    private func resolveList(_ target: String?, in store: EKEventStore) throws -> EKCalendar {
        let lists = store.calendars(for: .reminder)
        guard let target else {
            guard let defaultList = store.defaultCalendarForNewReminders() else {
                throw HSRemindersModuleError.noDefaultList
            }
            return defaultList
        }

        if let identifierMatch = lists.first(where: { $0.calendarIdentifier == target }) {
            return identifierMatch
        }

        let titleMatches = lists.filter { $0.title == target }
        if titleMatches.count == 1, let titleMatch = titleMatches.first {
            return titleMatch
        }
        if titleMatches.count > 1 {
            let candidates = titleMatches.map { "\($0.title) (\($0.calendarIdentifier))" }
            throw HSRemindersModuleError.ambiguousList(target, candidates: candidates)
        }
        throw HSRemindersModuleError.listNotFound(target)
    }

    private func requireFullAccess() throws {
        guard eventStore.authorizationStatus(for: .reminder) == .fullAccess else {
            throw HSRemindersModuleError.accessRequired(authorizationStatus())
        }
    }

    private func reminderSummary(_ reminder: EKReminder) -> [String: Any] {
        [
            "id": reminder.calendarItemIdentifier,
            "listId": reminder.calendar.calendarIdentifier,
            "listTitle": reminder.calendar.title,
            "title": reminder.title ?? "",
            "due": reminder.dueDateComponents.flatMap(dueString) ?? NSNull(),
            "priority": HSReminderPriority(eventKitValue: reminder.priority).rawValue,
            "notes": reminder.notes ?? NSNull(),
            "completed": reminder.isCompleted,
            "completionDate": reminder.completionDate.map(instantString) ?? NSNull(),
        ]
    }

    private func dueString(_ components: DateComponents) -> String? {
        guard let year = components.year, let month = components.month, let day = components.day else {
            return nil
        }
        if components.hour == nil && components.minute == nil && components.second == nil {
            return padded(year, length: 4) + "-" + padded(month, length: 2) + "-" + padded(day, length: 2)
        }

        var resolved = components
        if resolved.calendar == nil {
            resolved.calendar = Calendar(identifier: .gregorian)
        }
        if resolved.timeZone == nil {
            resolved.timeZone = .current
        }
        guard let date = resolved.date else { return nil }
        return instantString(date)
    }

    private func instantString(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        return formatter.string(from: date)
    }

    private func optionalString(in options: JSValue, key: String) throws -> String? {
        guard let value = options.objectForKeyedSubscript(key), !value.isUndefined, !value.isNull else {
            return nil
        }
        guard value.isString, let string = value.toString() else {
            throw HSRemindersModuleError.invalidInput("hs.reminders.createReminder: '\(key)' must be a string")
        }
        return string
    }

    private func priorityValue(_ priority: String) throws -> Int {
        guard let priority = HSReminderPriority(rawValue: priority) else {
            throw HSRemindersModuleError.invalidInput(
                "hs.reminders.createReminder: 'priority' must be one of none, low, medium, or high"
            )
        }
        return priority.eventKitValue
    }

    func parseDue(_ due: String) throws -> DateComponents {
        if !due.contains("T") {
            guard due.range(of: #"^[0-9]{4}-[0-9]{2}-[0-9]{2}$"#, options: .regularExpression) != nil else {
                throw HSRemindersModuleError.invalidInput("hs.reminders.createReminder: 'due' is not a valid date")
            }
            let parts = due.split(separator: "-").compactMap { Int($0) }
            guard parts.count == 3 else {
                throw HSRemindersModuleError.invalidInput("hs.reminders.createReminder: 'due' is not a valid date")
            }
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = .gmt
            let components = DateComponents(year: parts[0], month: parts[1], day: parts[2])
            guard components.isValidDate(in: calendar) else {
                throw HSRemindersModuleError.invalidInput("hs.reminders.createReminder: 'due' is not a valid date")
            }
            return components
        }

        let instantPattern = #"^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(?:\.[0-9]+)?(?:Z|[+-][0-9]{2}:[0-9]{2})$"#
        guard due.range(of: instantPattern, options: .regularExpression) != nil else {
            throw HSRemindersModuleError.invalidInput(
                "hs.reminders.createReminder: timed 'due' must be an ISO 8601 instant with an explicit offset or Z"
            )
        }

        if due.last != "Z" {
            let offset = due.suffix(6)
            guard let offsetHours = Int(offset.dropFirst().prefix(2)),
                  let offsetMinutes = Int(offset.suffix(2)),
                  offsetHours <= 14,
                  offsetMinutes <= 59,
                  offsetHours < 14 || offsetMinutes == 0 else {
                throw HSRemindersModuleError.invalidInput(
                    "hs.reminders.createReminder: 'due' is not a valid ISO 8601 instant"
                )
            }
        }

        let values = String(due.prefix(19))
            .components(separatedBy: CharacterSet(charactersIn: "-T:"))
            .compactMap(Int.init)
        guard values.count == 6 else {
            throw HSRemindersModuleError.invalidInput(
                "hs.reminders.createReminder: 'due' is not a valid ISO 8601 instant"
            )
        }

        var validationCalendar = Calendar(identifier: .gregorian)
        validationCalendar.timeZone = .gmt
        let inputComponents = DateComponents(
            calendar: validationCalendar,
            timeZone: .gmt,
            year: values[0],
            month: values[1],
            day: values[2],
            hour: values[3],
            minute: values[4],
            second: values[5]
        )
        guard let componentDate = validationCalendar.date(from: inputComponents) else {
            throw HSRemindersModuleError.invalidInput(
                "hs.reminders.createReminder: 'due' is not a valid ISO 8601 instant"
            )
        }
        let parsedComponents = validationCalendar.dateComponents(
            [.year, .month, .day, .hour, .minute, .second],
            from: componentDate
        )
        guard parsedComponents.year == values[0],
              parsedComponents.month == values[1],
              parsedComponents.day == values[2],
              parsedComponents.hour == values[3],
              parsedComponents.minute == values[4],
              parsedComponents.second == values[5] else {
            throw HSRemindersModuleError.invalidInput(
                "hs.reminders.createReminder: 'due' is not a valid ISO 8601 instant"
            )
        }

        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let wholeSeconds = ISO8601DateFormatter()
        wholeSeconds.formatOptions = [.withInternetDateTime]
        guard let date = fractional.date(from: due) ?? wholeSeconds.date(from: due) else {
            throw HSRemindersModuleError.invalidInput("hs.reminders.createReminder: 'due' is not a valid ISO 8601 instant")
        }

        let utc = TimeZone.gmt
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = utc
        var components = calendar.dateComponents(
            [.year, .month, .day, .hour, .minute, .second, .nanosecond],
            from: date
        )
        components.calendar = calendar
        components.timeZone = utc
        return components
    }

    private func padded(_ value: Int, length: Int) -> String {
        let raw = String(value)
        return String(repeating: "0", count: max(0, length - raw.count)) + raw
    }
}

/// A fetch started by `hs.reminders.listReminders()`, until it finishes
@MainActor
private final class PendingReminderListing {
    let holder: JSPromiseHolder
    let store: EKEventStore
    /// EventKit's handle for the fetch, which cancels it
    var request: Any?

    init(holder: JSPromiseHolder, store: EKEventStore) {
        self.holder = holder
        self.store = store
    }
}

// MARK: - Registration

/// SKIP_DOCS
@objc protocol ModuleRootRemindersAPI: JSExport {
    @objc var reminders: HSRemindersModule { get }
}

extension ModuleRoot: ModuleRootRemindersAPI {
    @objc var reminders: HSRemindersModule { getOrCreate(name: "reminders", type: HSRemindersModule.self) }
}

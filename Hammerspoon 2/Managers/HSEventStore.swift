//
//  HSEventStore.swift
//  Hammerspoon 2
//
//  Fork-only. The EventKit store that hs.calendar and hs.reminders share.
//

import EventKit

/// The EventKit store shared by `hs.calendar` and `hs.reminders`.
///
/// An `EKEventStore` created before the user grants access can keep answering as if there were
/// no calendars after the grant. Nothing tells this class when access changes:
/// `hs.permissions.requestCalendars()` and `requestReminders()` ask through a store of their own,
/// and access can also be granted or revoked in System Settings. So the store is created on first
/// use, together with a note of the access it was created under, and is replaced by a new one
/// when either status has changed by the next use. Asking for the status never creates a store.
///
/// Take `eventStore` once per operation and keep using that one: EventKit objects belong to the
/// store that returned them.
@_documentation(visibility: private)
@MainActor
final class HSEventStore {
    static let shared = HSEventStore()

    /// The access to events and to reminders, which are granted separately
    private struct Access: Equatable {
        let events: EKAuthorizationStatus
        let reminders: EKAuthorizationStatus
    }

    private let readStatus: (EKEntityType) -> EKAuthorizationStatus
    private let makeStore: () -> EKEventStore
    private var current: (store: EKEventStore, access: Access)?

    /// - Parameters:
    ///   - status: Reads the authorization status of an entity type. Tests pass their own.
    ///   - makeStore: Creates a store. Tests pass their own, to count the stores created.
    init(status: @escaping (EKEntityType) -> EKAuthorizationStatus = { EKEventStore.authorizationStatus(for: $0) },
         makeStore: @escaping () -> EKEventStore = { EKEventStore() }) {
        self.readStatus = status
        self.makeStore = makeStore
    }

    /// The current authorization status. Creates no store.
    func authorizationStatus(for entityType: EKEntityType) -> EKAuthorizationStatus {
        readStatus(entityType)
    }

    /// The store to use now: the one created earlier if access is still what it was then,
    /// otherwise a new one.
    var eventStore: EKEventStore {
        let access = Access(events: readStatus(.event), reminders: readStatus(.reminder))
        if let current, current.access == access { return current.store }
        let store = makeStore()
        current = (store, access)
        return store
    }
}

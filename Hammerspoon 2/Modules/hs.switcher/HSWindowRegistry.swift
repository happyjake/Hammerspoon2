//
//  HSWindowRegistry.swift
//  Hammerspoon 2
//
//  Fork-only. hs.switcher's private data source: the running applications and their windows,
//  both in most-recently-used order, kept current in memory so that opening the picker asks no
//  application anything.
//
//  Upstream's `WindowStore` (Engine/WindowStore) tracks windows for hs.window and
//  hs.windowfilter. It doesn't hold what the switcher also needs (regular applications with no
//  windows, and an order of applications by last activation), so the switcher keeps this
//  registry of its own, and the two run side by side.
//

import AppKit
import ApplicationServices
import AXSwift
import Foundation

/// Does nothing. `installObserver(for:)` only creates an observer with it to find out whether
/// one can be created.
private nonisolated func axProbeCallback(_ observer: AXObserver, _ element: AXUIElement,
                                         _ notification: CFString, _ refcon: UnsafeMutableRawPointer?) {}

/// A window read on the seed queue, on its way to the main thread. `UIElement` holds nothing
/// but an immutable `AXUIElement`, which any thread may use.
private nonisolated struct SeededWindow: @unchecked Sendable {
    let element: UIElement
    let title: String
    let subrole: UIElement.Role.Subrole?
}

/// The running applications and their windows, maintained from NSWorkspace notifications and
/// one Accessibility observer per application. The switcher takes a snapshot when it opens.
///
/// One per process, not per JavaScript engine: running applications are system state, and the
/// registry is worth keeping warm across a config reload. It starts the first time
/// `hs.switcher.enable()` touches `shared`.
@MainActor
final class HSWindowRegistry {
    static let shared = HSWindowRegistry()

    // The registry's own records, never handed to JavaScript
    private var appsByPid: [pid_t: HSAppEntry] = [:]
    /// Most recently activated first
    private var appMRU: [pid_t] = []
    private var nextWindowID: UInt64 = 1
    private var workspaceObservers: [NSObjectProtocol] = []
    private let seedQueue = DispatchQueue(label: "hs.switcher.registry.seed", qos: .userInitiated)

    /// The timeout for every Accessibility request the registry makes, so an application that
    /// doesn't answer can't hold up the main thread for long
    private static let messagingTimeout: Float = 0.1

    private init() {
        installWorkspaceObservers()
        seedInitialApps()
    }

    // MARK: - Snapshot

    /// The applications, most recently activated first, each with its windows, most recently
    /// focused first. Read from memory: no Accessibility request, nothing that can block.
    func snapshot() -> [HSAppEntry] {
        appMRU.compactMap { appsByPid[$0] }
    }

    // MARK: - Workspace observers

    private func installWorkspaceObservers() {
        let center = NSWorkspace.shared.notificationCenter
        // Each observer takes the process ID out of the notification where it is delivered, and
        // hops to the main actor with that alone: a Notification isn't Sendable.
        func observe(_ name: Notification.Name, _ action: @escaping @MainActor (HSWindowRegistry, pid_t) -> Void) {
            workspaceObservers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] notification in
                guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
                let pid = app.processIdentifier
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    action(self, pid)
                }
            })
        }
        observe(NSWorkspace.didLaunchApplicationNotification) { registry, pid in registry.addApp(pid: pid) }
        observe(NSWorkspace.didTerminateApplicationNotification) { registry, pid in registry.removeApp(pid: pid) }
        observe(NSWorkspace.didActivateApplicationNotification) { registry, pid in registry.markActivated(pid: pid) }
    }

    // MARK: - Applications

    private func addApp(pid: pid_t) {
        guard let app = NSRunningApplication(processIdentifier: pid) else { return }
        addApp(app)
    }

    private func addApp(_ runningApp: NSRunningApplication) {
        let pid = runningApp.processIdentifier
        guard appsByPid[pid] == nil else { return }
        guard runningApp.activationPolicy != .prohibited else { return }
        let entry = HSAppEntry(runningApp: runningApp)
        appsByPid[pid] = entry
        appMRU.append(pid)
        installObserver(for: entry)
        seedWindows(for: entry)
    }

    private func removeApp(pid: pid_t) {
        if let entry = appsByPid[pid] {
            entry.observer?.stop()
            entry.observer = nil
            entry.pollTimer?.invalidate()
            entry.pollTimer = nil
        }
        appsByPid.removeValue(forKey: pid)
        appMRU.removeAll { $0 == pid }
    }

    private func markActivated(pid: pid_t) {
        guard let entry = appsByPid[pid] else { return }
        entry.lastActivatedAt = Date()
        appMRU.removeAll { $0 == pid }
        appMRU.insert(pid, at: 0)
    }

    private func seedInitialApps() {
        for app in NSWorkspace.shared.runningApplications where app.activationPolicy != .prohibited {
            addApp(app)
        }
        if let front = NSWorkspace.shared.frontmostApplication {
            markActivated(pid: front.processIdentifier)
        }
    }

    private func mintWindowID() -> UInt64 {
        defer { nextWindowID &+= 1 }
        return nextWindowID
    }

    // MARK: - Accessibility observer

    private func installObserver(for entry: HSAppEntry) {
        // AXSwift's `Observer.init` throws after it has assigned every stored property, so
        // when AXObserverCreate fails Swift runs the half-made object's deinit, which calls
        // stop(), which unwraps the AXObserver that was never created, and the app crashes.
        // The usual cause is a newly installed build that macOS hasn't granted Accessibility
        // to yet. So AXObserverCreate is tried here first, and AXSwift's initializer only runs
        // once it is known to succeed. Otherwise the application is polled instead.
        var probe: AXObserver?
        let probeError = unsafe AXObserverCreate(entry.pid, axProbeCallback, &probe)
        guard probeError == .success, probe != nil else {
            AKDebug("hs.switcher registry: AXObserverCreate probe failed for pid \(entry.pid) (\(entry.name)): \(probeError.rawValue); polling instead")
            installPollFallback(for: entry)
            return
        }
        probe = nil

        do {
            // Delivered on the main run loop, where the observer is created
            let observer = try Observer(processID: entry.pid) { [weak self, weak entry] (_: Observer, element: UIElement, notification: UIElement.AXNotification) in
                guard let self, let entry else { return }
                self.handleAXEvent(entry: entry, element: element, notification: notification)
            }
            guard let axApp = Application(forProcessID: entry.pid) else {
                observer.stop()
                return
            }
            AXUIElementSetMessagingTimeout(axApp.element, Self.messagingTimeout)
            try? observer.addNotification(.windowCreated, forElement: axApp)
            try? observer.addNotification(.focusedWindowChanged, forElement: axApp)
            entry.observer = observer
        } catch {
            AKDebug("hs.switcher registry: no observer for pid \(entry.pid) (\(entry.name)): \(error); polling instead")
            installPollFallback(for: entry)
        }
    }

    private func handleAXEvent(entry: HSAppEntry, element: UIElement, notification: UIElement.AXNotification) {
        switch notification {
        case .windowCreated:
            AXUIElementSetMessagingTimeout(element.element, Self.messagingTimeout)
            if addWindow(element, to: entry) {
                watch(element, of: entry)
            }

        case .uiElementDestroyed:
            entry.windows.removeAll { $0.axElement.element == element.element }

        case .titleChanged:
            if let window = entry.windows.first(where: { $0.axElement.element == element.element }) {
                let newTitle: String? = try? element.attribute(.title)
                window.title = newTitle ?? window.title
            }

        case .focusedWindowChanged:
            // The focused window is ground truth. If the registry doesn't know it (its
            // application was cold when it was seeded, and the retries missed it too), it is
            // adopted now rather than only failing to move up. The application is frontmost,
            // so its Accessibility is warm and these reads are cheap.
            if !entry.windows.contains(where: { $0.axElement.element == element.element }) {
                AXUIElementSetMessagingTimeout(element.element, Self.messagingTimeout)
                if addWindow(element, to: entry) {
                    AKDebug("hs.switcher registry: adopted the focused window of \(entry.name), missed when it was seeded")
                    watch(element, of: entry)
                }
            }
            bumpWindowMRU(matching: element, in: entry)

        default:
            break
        }
    }

    /// Asks to hear when a tracked window closes or is retitled
    private func watch(_ element: UIElement, of entry: HSAppEntry) {
        try? entry.observer?.addNotification(.uiElementDestroyed, forElement: element)
        try? entry.observer?.addNotification(.titleChanged, forElement: element)
    }

    // MARK: - Windows

    /// Whether a window with this subrole is tracked as something to switch to.
    ///
    /// It fails OPEN: a window is tracked unless its subrole positively says it isn't one.
    /// Subrole reads are unreliable while the registry seeds (they run on a background queue
    /// under a 0.1 s timeout, and come back nil while applications are busy launching), and a
    /// real window's subrole only reads as `.standardWindow` once things are calm. An earlier
    /// rule that required `.standardWindow` dropped every real window at seed time, and
    /// nothing ever looked at them again, so the switcher listed no windows at all.
    ///
    /// So `.standardWindow` is kept, nil (unreadable) is kept, dialogs and floating panels are
    /// kept. Only `.unknown` is dropped: that's what this app's own overlay panels report.
    /// The untitled ghosts that get through are hidden later, by
    /// `HSAppEntry.switcherDisplayCopy()`.
    nonisolated static func isSwitchableSubrole(_ subrole: UIElement.Role.Subrole?) -> Bool {
        subrole != .unknown
    }

    private func isSwitchableWindow(subrole: UIElement.Role.Subrole?, appName: String, title: String) -> Bool {
        let switchable = Self.isSwitchableSubrole(subrole)
        if !switchable {
            AKDebug("hs.switcher registry: skipping \(appName) window (subrole=\(subrole?.rawValue ?? "none"), title=\"\(title)\")")
        }
        return switchable
    }

    /// - Returns: Whether the window was added. Only an added window is worth watching.
    @discardableResult
    private func addWindow(_ element: UIElement, to entry: HSAppEntry) -> Bool {
        if entry.windows.contains(where: { $0.axElement.element == element.element }) { return false }
        let title: String = (try? element.attribute(.title)) ?? ""
        let subrole: UIElement.Role.Subrole? = try? element.subrole()
        guard isSwitchableWindow(subrole: subrole, appName: entry.name, title: title) else { return false }
        let window = HSWindowEntry(stableID: mintWindowID(), axElement: element, title: title, subrole: subrole)
        entry.windows.insert(window, at: 0)
        return true
    }

    private func bumpWindowMRU(matching element: UIElement, in entry: HSAppEntry) {
        guard let index = entry.windows.firstIndex(where: { $0.axElement.element == element.element }) else { return }
        let window = entry.windows.remove(at: index)
        window.lastFocusedAt = Date()
        entry.windows.insert(window, at: 0)
    }

    // MARK: - Seeding (read off the main thread, applied on it)

    private func seedWindows(for entry: HSAppEntry) {
        let pid = entry.pid
        let timeout = Self.messagingTimeout
        seedQueue.async { [weak self] in
            guard let axApp = Application(forProcessID: pid) else { return }
            AXUIElementSetMessagingTimeout(axApp.element, timeout)
            let windows: [UIElement] = (try? axApp.windows()) ?? []
            let seeded = windows.map { window in
                AXUIElementSetMessagingTimeout(window.element, timeout)
                let title: String? = try? window.attribute(.title)
                let subrole: UIElement.Role.Subrole? = try? window.subrole()
                return SeededWindow(element: window, title: title ?? "", subrole: subrole)
            }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self?.applySeed(pid: pid, seeded: seeded)
                }
            }
        }
    }

    private func applySeed(pid: pid_t, seeded: [SeededWindow]) {
        guard let entry = appsByPid[pid] else { return }
        for seed in seeded {
            if let existing = entry.windows.first(where: { $0.axElement.element == seed.element.element }) {
                // A later seed can heal a read that timed out while the application was
                // launching, but never replaces a good value with a failed read.
                if existing.title.isEmpty && !seed.title.isEmpty { existing.title = seed.title }
                if existing.subrole == nil { existing.subrole = seed.subrole }
                continue
            }
            guard isSwitchableWindow(subrole: seed.subrole, appName: entry.name, title: seed.title) else { continue }
            let window = HSWindowEntry(stableID: mintWindowID(), axElement: seed.element, title: seed.title, subrole: seed.subrole)
            entry.windows.append(window)
            watch(seed.element, of: entry)
        }
        scheduleSeedRetryIfEmpty(for: entry)
    }

    /// An application whose Accessibility was cold answers the seed with no windows under the
    /// 0.1 s timeout: Gecko (Firefox) builds its Accessibility tree on the first request, so the
    /// request that came back empty is the one that woke it. Nothing else lists windows that
    /// already exist (`windowCreated` is only sent for new ones), so the seed is retried a
    /// bounded number of times, and the next pass finds a warm application.
    private func scheduleSeedRetryIfEmpty(for entry: HSAppEntry) {
        guard entry.windows.isEmpty, entry.seedRetriesLeft > 0 else { return }
        entry.seedRetriesLeft -= 1
        AKDebug("hs.switcher registry: \(entry.name) seeded no windows, retrying in 3 s (\(entry.seedRetriesLeft) more after this)")
        let pid = entry.pid
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, let entry = self.appsByPid[pid], entry.windows.isEmpty else { return }
                self.seedWindows(for: entry)
            }
        }
    }

    // MARK: - Polling, for an application that can't be observed

    private func installPollFallback(for entry: HSAppEntry) {
        entry.pollTimer = Timer.scheduledTimer(withTimeInterval: 5.0, repeats: true) { [weak self, weak entry] _ in
            MainActor.assumeIsolated {
                guard let self, let entry else { return }
                self.seedWindows(for: entry)
            }
        }
    }
}

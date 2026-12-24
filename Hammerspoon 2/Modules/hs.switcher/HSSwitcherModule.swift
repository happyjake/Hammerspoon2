//
//  HSSwitcherModule.swift
//  Hammerspoon 2
//
//  Fork-only module. hs.switcher: a picker of the running applications, their windows and their
//  browser tabs, opened by pressing ctrl twice. Its keys, its list and the window registry
//  behind it are native, so opening it and moving through it never wait on JavaScript.
//

import AppKit
import ApplicationServices
import Foundation
import JavaScriptCore

// MARK: - JavaScript API

/// A replacement for the Cmd-Tab application switcher, opened by pressing ctrl twice.
///
/// The picker lists the running applications, most recently used first, each with its windows
/// and, if you supply them, its browser tabs. It is drawn and driven natively, from a list of
/// windows kept up to date in the background, so it opens at once however many applications
/// are running.
///
/// - Typedef HSSwitcherTabRow: A browser tab for the picker to list under its browser
///   - bundleID: {string} The bundle identifier of the browser the tab is open in
///   - title: {string} The tab's title
///   - url?: {string} The tab's address, shown when the title is empty. Defaults to `""`
///   - windowIndex?: {number} The browser's own index of the window the tab is in. Defaults to `1`
///   - tabIndex?: {number} The tab's index within that window. Defaults to `1`
/// - Typedef HSSwitcherSelection: What was picked, passed to `onCommit`
///   - kind: {"window" | "tab"} `"window"` for an application or one of its windows, `"tab"` for a browser tab
///   - appName: {string} The application's name
///   - appPid: {number} The application's process ID
///   - windowTitle?: {string | null} For `"window"`: the window's title, or null if the application was picked without a window
///   - windowID?: {number | null} For `"window"`: the picker's own number for the window (not an ID any other module knows), or null without a window
///   - bundleID?: {string | null} For `"tab"`: the browser's bundle identifier
///   - tabTitle?: {string} For `"tab"`: the tab's title
///   - url?: {string} For `"tab"`: the tab's address
///   - tabWindowIndex?: {number} For `"tab"`: the `windowIndex` the tab's row was given with
///   - tabIndex?: {number} For `"tab"`: the `tabIndex` the tab's row was given with
@objc protocol HSSwitcherModuleAPI: JSExport {
    /// Turn the switcher on. From then on, pressing ctrl twice opens the picker.
    ///
    /// With the picker open, hold ctrl and press tab (shift-tab to go back), or press ← and →,
    /// to move between applications, and ↑ and ↓ to move through every row. Return switches to
    /// the selected row, and so does letting go of ctrl after ctrl-tab, `commitDelayMs` later.
    /// Escape closes the picker, and it closes by itself after 15 seconds.
    ///
    /// Typing filters the rows by application name, window title and tab title, selecting the
    /// best match: a tab first, then a window, then an application. Chinese text also matches
    /// by its pinyin, and the keyboard is switched to a Latin input source when you start
    /// typing. While filtering, tab closes the picker and passes what you typed to `onHandoff`.
    ///
    /// Picking a window raises it and activates its application. Picking a browser tab only
    /// calls `onCommit`: bringing the tab forward is up to you.
    /// - Note: Needs the Accessibility permission.
    /// - Parameter options?: How the switcher behaves
    ///   - commitDelayMs?: {number} How long after ctrl is let go the selected row is switched to, in milliseconds. Defaults to `250`
    ///   - filterPlaceholder?: {string} The text shown in the filter field while it is empty. Defaults to `"Type to filter…"`
    ///   - onCommit?: {(selection: HSSwitcherSelection) => void} Called after a row was picked and the picker has closed
    ///   - onHandoff?: {(handoff: {query: string}) => void} Called with the filter text when tab is pressed while filtering, after the picker has closed. Use it to offer applications that aren't running
    ///   - tabsProvider?: {() => HSSwitcherTabRow[]} Called each time the picker opens, for the browser tabs to list. The picker waits for it, so return what you already know and send anything newer with `updateTabs()`
    /// - Returns: An object with `disable` if the switcher was turned on, or with `error` if it could not be
    ///   - disable?: {() => void} Turns this switcher off again
    ///   - error?: {string} Why the switcher wasn't turned on: `"accessibility"` if Hammerspoon doesn't have the Accessibility permission
    /// - Example:
    /// ```js
    /// const switcher = hs.switcher.enable({
    ///     onCommit: (selection) => console.log(`switched to ${selection.appName}`),
    ///     onHandoff: (handoff) => console.log(`not running: ${handoff.query}`)
    /// })
    /// if (switcher.error) {
    ///     console.log(`switcher unavailable: ${switcher.error}`)
    /// }
    /// // later
    /// switcher.disable()
    /// ```
    @objc func enable(_ options: JSValue) -> [String: Any]

    /// Replace the browser tabs listed in the picker while it is open
    ///
    /// This is the other half of `tabsProvider`: the provider returns the tabs it already
    /// knows straight away, then looks again and passes the result here, so a tab that was
    /// closed disappears from the open picker. A browser with no rows in `rows` loses its
    /// tabs. The selection moves to the best match of the filter, or stays within the rows
    /// that are left.
    /// - Parameter rows: {HSSwitcherTabRow[]} Every tab to list, for all browsers
    /// - Returns: true if the picker was open and took the rows, false if it wasn't open
    /// - Example:
    /// ```js
    /// const tabs = [{ bundleID: 'com.apple.Safari', title: 'Hammerspoon', url: 'https://www.hammerspoon.org/', windowIndex: 1, tabIndex: 2 }]
    /// const switcher = hs.switcher.enable({ tabsProvider: () => tabs })
    /// // later, once you have looked at the browser again
    /// hs.switcher.updateTabs(tabs)
    /// ```
    @objc func updateTabs(_ rows: JSValue) -> Bool
}

// MARK: - Implementation

@_documentation(visibility: private)
@MainActor
@objc class HSSwitcherModule: NSObject, HSModuleAPI, HSSwitcherModuleAPI {
    var moduleName = "hs.switcher"
    let engineID: UUID

    // One per enable() that hasn't been disabled. These are the module's own records: nothing
    // in JavaScript refers to one, the `disable` function it gets only finds it weakly.
    private var activeBindings: [HSSwitcherBinding] = []

    /// What `enable()` uses of the system. Tests put stand-ins here before calling it.
    var system = HSSwitcherSystem()

    required init(engineID: UUID) {
        self.engineID = engineID
        super.init()
        AKGarbage("Init of \(moduleName): \(engineID)")
    }

    isolated deinit {
        AKGarbage("Deinit of \(moduleName): \(engineID)")
    }

    func shutdown() {
        for binding in activeBindings {
            binding.disable()
        }
        activeBindings.removeAll()
    }

    @objc func toString() -> String { moduleName }

    @objc func enable(_ options: JSValue) -> [String: Any] {
        guard system.isAccessibilityTrusted() else {
            return ["error": "accessibility"]
        }
        let binding = HSSwitcherBinding(config: HSSwitcherConfig(jsValue: options, owner: self), owner: self, system: system)
        binding.install()
        activeBindings.append(binding)

        let disable: @convention(block) () -> Void = { [weak self, weak binding] in
            MainActor.assumeIsolated {
                guard let binding else { return }
                binding.disable()
                self?.activeBindings.removeAll { $0 === binding }
            }
        }
        // A block in a dictionary reaches JavaScript as a function
        return ["disable": unsafe unsafeBitCast(disable, to: AnyObject.self)]
    }

    @objc func updateTabs(_ rows: JSValue) -> Bool {
        guard let binding = activeBindings.first else { return false }
        return binding.updateTabs(rows)
    }
}

// MARK: - Registration

/// SKIP_DOCS
@objc protocol ModuleRootSwitcherAPI: JSExport {
    @objc var switcher: HSSwitcherModule { get }
}

extension ModuleRoot: ModuleRootSwitcherAPI {
    @objc var switcher: HSSwitcherModule { getOrCreate(name: "switcher", type: HSSwitcherModule.self) }
}

// MARK: - System

/// The parts of the system `hs.switcher.enable()` touches. The real ones read the state of the
/// Accessibility permission, watch the keyboard and start the window registry, none of which a
/// test may do on a Mac somebody is using, so tests replace them.
struct HSSwitcherSystem {
    var isAccessibilityTrusted: @MainActor () -> Bool = { AXIsProcessTrusted() }

    /// Makes the source of the key events ctrl pressed twice is recognised in
    var makeTriggerSource: @MainActor () -> DoubleTapEventSource = { DoubleTapKeyMonitors() }

    /// The running applications, most recently used first, each with its windows. The first
    /// call starts the window registry.
    var applications: @MainActor () -> [HSAppEntry] = { HSWindowRegistry.shared.snapshot() }
}

// MARK: - Config

/// The options of one `hs.switcher.enable()`, with the defaults filled in.
///
/// The callbacks belong to the module that was given them: they stay callable for as long as
/// the module is reachable from JavaScript, until `detach(from:)`.
struct HSSwitcherConfig {
    static let defaultCommitDelayMs = 250
    static let defaultFilterPlaceholder = "Type to filter…"

    let commitDelayMs: Int
    let filterPlaceholder: String
    let onCommit: JSCallback?
    let onHandoff: JSCallback?
    let tabsProvider: JSCallback?

    /// - Parameters:
    ///   - jsValue: The options object. Anything else gives the defaults and no callbacks.
    ///   - owner: The JavaScript-visible object that keeps the callbacks alive: the module
    init(jsValue: JSValue, owner: AnyObject) {
        guard jsValue.isObject else {
            commitDelayMs = Self.defaultCommitDelayMs
            filterPlaceholder = Self.defaultFilterPlaceholder
            onCommit = nil
            onHandoff = nil
            tabsProvider = nil
            return
        }
        if let delay = jsValue.forProperty("commitDelayMs"), delay.isNumber {
            commitDelayMs = Int(delay.toInt32())
        } else {
            commitDelayMs = Self.defaultCommitDelayMs
        }
        if let placeholder = jsValue.forProperty("filterPlaceholder"), placeholder.isString {
            filterPlaceholder = placeholder.toString() ?? Self.defaultFilterPlaceholder
        } else {
            filterPlaceholder = Self.defaultFilterPlaceholder
        }
        func callback(_ name: String) -> JSCallback? {
            guard let value = jsValue.forProperty(name) else { return nil }
            return JSCallback(value: value, owner: owner, silentOnUndefined: true)
        }
        onCommit = callback("onCommit")
        onHandoff = callback("onHandoff")
        tabsProvider = callback("tabsProvider")
    }

    /// Lets go of the callbacks. They are not called again.
    func detach(from owner: AnyObject) {
        onCommit?.detach(from: owner)
        onHandoff?.detach(from: owner)
        tabsProvider?.detach(from: owner)
    }
}

// MARK: - Binding

/// One `hs.switcher.enable()`: watches for ctrl pressed twice, and opens a new session each
/// time it sees it.
@MainActor
final class HSSwitcherBinding {
    let config: HSSwitcherConfig
    private let system: HSSwitcherSystem
    private weak var owner: HSSwitcherModule?
    private var detector: DoubleTapDetector?
    private var activeSession: HSSwitcherSession?

    init(config: HSSwitcherConfig, owner: HSSwitcherModule, system: HSSwitcherSystem = HSSwitcherSystem()) {
        self.config = config
        self.owner = owner
        self.system = system
    }

    func install() {
        // Start the window registry now, so it has found the applications and their windows by
        // the time ctrl is pressed twice. Started by the first trigger instead, it would give
        // the first picker a list with most windows missing.
        _ = system.applications()

        let detector = DoubleTapDetector(modifier: .control, eventSource: system.makeTriggerSource()) { [weak self] in
            self?.triggerNow()
        }
        detector.start()
        self.detector = detector
        AKDebug("hs.switcher: watching for ctrl pressed twice")
    }

    func disable() {
        activeSession?.cancel()
        activeSession = nil
        detector?.stop()
        detector = nil
        if let owner {
            config.detach(from: owner)
        }
    }

    /// Opens the picker.
    /// - Returns: Whether it opened. It doesn't when it is open already, when there is nothing
    ///   to list, or when the keyboard can't be watched.
    @discardableResult
    func triggerNow() -> Bool {
        if activeSession != nil { return false }
        // Only what a person would switch to: no menu-bar utilities or system helpers, and (in
        // each application's display copy) none of the untitled helper surfaces that would
        // show as "(untitled)" rows. The copies share the registry's window entries, so a
        // commit still raises the real window.
        let snapshot = system.applications()
            .filter { $0.isSwitchable }
            .map { $0.switcherDisplayCopy() }
        attachTabs(to: snapshot)
        AKDebug("hs.switcher: triggered with \(snapshot.count) switchable apps")
        let session = HSSwitcherSession(config: config) { [weak self] in
            self?.activeSession = nil
        }
        if !session.start(snapshot: snapshot) {
            AKError("hs.switcher: the picker could not be opened")
            return false
        }
        activeSession = session
        return true
    }

    /// Asks `tabsProvider`, if there is one, for the browser tabs, and attaches them to their
    /// browsers. The picker waits for the answer: the provider is expected to return what it
    /// has cached, and to send anything newer through `updateTabs`.
    private func attachTabs(to apps: [HSAppEntry]) {
        guard let provider = config.tabsProvider?.value else { return }
        let result = provider.callSafely(withArguments: [], context: "hs.switcher tabsProvider")
        let tabsByBundleID = Self.parseTabRows(result)
        guard !tabsByBundleID.isEmpty else { return }
        Self.apply(tabs: tabsByBundleID, to: apps)
    }

    /// Hands a new list of tabs to the open picker.
    /// - Returns: Whether a picker was open to take them
    func updateTabs(_ rows: JSValue) -> Bool {
        guard let activeSession else { return false }
        activeSession.updateTabs(Self.parseTabRows(rows))
        return true
    }

    /// `HSSwitcherTabRow` objects, sorted by browser. A row without a `bundleID` or a `title`
    /// is left out; anything but an array of objects gives no tabs.
    static func parseTabRows(_ result: JSValue?) -> [String: [HSSwitcherTab]] {
        guard let result, result.isArray, let rows = result.toArray() as? [[String: Any]] else { return [:] }
        var tabsByBundleID: [String: [HSSwitcherTab]] = [:]
        for row in rows {
            guard let bundleID = row["bundleID"] as? String, let title = row["title"] as? String else { continue }
            let tab = HSSwitcherTab(
                title: title,
                url: row["url"] as? String ?? "",
                windowIndex: (row["windowIndex"] as? NSNumber)?.intValue ?? 1,
                tabIndex: (row["tabIndex"] as? NSNumber)?.intValue ?? 1
            )
            tabsByBundleID[bundleID, default: []].append(tab)
        }
        return tabsByBundleID
    }

    /// Gives each application the tabs of its bundle identifier, and none to an application
    /// without rows (its browser has closed them all). The limit of 1000 only bounds memory:
    /// it has to stay far above real tab counts (sessions of 200 and more exist), because
    /// these are the tabs the filter searches. How many are shown is `HSSwitcherState`'s limit.
    static func apply(tabs tabsByBundleID: [String: [HSSwitcherTab]], to apps: [HSAppEntry]) {
        for app in apps {
            let tabs = app.bundleID.flatMap { tabsByBundleID[$0] } ?? []
            app.switcherTabs = Array(tabs.prefix(1000))
        }
    }
}

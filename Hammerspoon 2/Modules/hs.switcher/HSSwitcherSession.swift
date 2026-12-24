//
//  HSSwitcherSession.swift
//  Hammerspoon 2
//
//  Fork-only. Part of hs.switcher.
//

import AppKit
import ApplicationServices
import AXSwift
import Foundation
import SwiftUI

/// One showing of the picker, from ctrl pressed twice to a commit, a hand-off or a cancel. It
/// owns the key handler, the panel, the safety timer and the state, and every way out takes
/// them down exactly once.
@MainActor
final class HSSwitcherSession {
    private let config: HSSwitcherConfig
    private let switchToASCIIInput: () -> Void
    private let onClose: () -> Void
    let state = HSSwitcherState()

    private var keyHandler: HSSwitcherKeyHandler?
    private var safetyTimer: Timer?
    private var window: NSWindow?
    private var isClosed = false

    /// - Parameters:
    ///   - config: The options of the `enable()` this session belongs to
    ///   - switchToASCIIInput: Called when the user starts typing a filter. Tests pass their
    ///     own, because the real one changes the input source of whoever is using the Mac.
    ///   - onClose: Called once, when the session is over
    init(config: HSSwitcherConfig,
         switchToASCIIInput: @escaping () -> Void = { switchToASCIIInputSource() },
         onClose: @escaping () -> Void) {
        self.config = config
        self.switchToASCIIInput = switchToASCIIInput
        self.onClose = onClose
    }

    /// Opens the picker.
    /// - Returns: false, with the session closed, if there is nothing to list or the keyboard
    ///   can't be watched
    @discardableResult
    func start(snapshot: [HSAppEntry]) -> Bool {
        state.apps = snapshot
        state.applyDefaultSelection()
        guard !state.apps.isEmpty else {
            close()
            return false
        }

        // The key handler first: a picker that can't see the keyboard couldn't be dismissed
        let handler = HSSwitcherKeyHandler(commitDelayMs: config.commitDelayMs) { [weak self] intent in
            self?.handle(intent: intent)
        }
        guard handler.install() else {
            handler.stop()
            close()
            return false
        }
        keyHandler = handler

        showWindow()

        // Whatever happens, the picker doesn't stay up for more than 15 seconds
        safetyTimer = Timer.scheduledTimer(withTimeInterval: 15.0, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.cancel() }
        }
        return true
    }

    /// Switches to the selected row and tells `onCommit`.
    func commit() {
        guard !isClosed else { return }
        guard let (app, window, tab) = state.currentSelection() else {
            cancel()
            return
        }

        // The picker is taken down first, so it doesn't compete with the target for key
        // window status
        isClosed = true
        tearDown()
        let payload: [String: Any]
        if let tab {
            // A browser tab is JavaScript's to bring forward (by AppleScript, which raises the
            // right browser window and selects the tab): raising a window here would race it
            payload = Self.payload(app: app, tab: tab)
        } else {
            payload = Self.payload(app: app, window: window)
            focus(app: app, window: window)
        }
        config.onCommit?.value?.callSafely(withArguments: [payload], context: "hs.switcher onCommit")
        onClose()
    }

    /// Closes the picker without switching.
    func cancel() {
        close()
    }

    /// Tab while filtering: closes the picker and gives the filter text to `onHandoff`, so a
    /// launcher can offer an application that isn't running, which this picker can't list.
    func emitHandoff() {
        guard !isClosed else { return }
        isClosed = true
        tearDown()
        let payload: [String: Any] = ["query": state.filterText]
        config.onHandoff?.value?.callSafely(withArguments: [payload], context: "hs.switcher onHandoff")
        onClose()
    }

    /// Replaces the tabs of the session's applications (see `hs.switcher.updateTabs`), then
    /// moves the selection to the filter's best match, or back within the rows that are left.
    func updateTabs(_ tabsByBundleID: [String: [HSSwitcherTab]]) {
        guard !isClosed else { return }
        HSSwitcherBinding.apply(tabs: tabsByBundleID, to: state.apps)
        // An HSAppEntry isn't observable, so this is what tells SwiftUI to draw the rows again
        state.tabsVersion += 1
        applyFilterSelection()
    }

    /// Acts on what the key handler made of a key press.
    func handle(intent: HSSwitcherKeyHandler.Intent) {
        switch intent {
        case .nextApp: state.moveAppSelection(by: 1)
        case .prevApp: state.moveAppSelection(by: -1)
        case .nextRow: state.moveLinearSelection(by: 1)
        case .prevRow: state.moveLinearSelection(by: -1)
        case .commit: commit()
        case .cancel: cancel()
        case .handoff: emitHandoff()
        case .enterFilter(let text):
            state.mode = .filter
            state.filterText = text
            keyHandler?.setFilterMode(true)
            // The first letter of a filter: from here on the user must be typing Latin
            // letters, even if a Chinese, Japanese or Korean input method was active
            switchToASCIIInput()
            applyFilterSelection()
        case .filterAppend(let text):
            state.filterText += text
            applyFilterSelection()
        case .filterBackspace:
            if !state.filterText.isEmpty {
                state.filterText.removeLast()
                if state.filterText.isEmpty {
                    state.mode = .cycle
                    keyHandler?.setFilterMode(false)
                }
                applyFilterSelection()
            }
        }
    }

    // MARK: - What onCommit is told

    static func payload(app: HSAppEntry, window: HSWindowEntry?) -> [String: Any] {
        [
            "kind": "window",
            "appName": app.name,
            "appPid": Int(app.pid),
            "windowTitle": window.map { $0.title as Any } ?? NSNull(),
            "windowID": window.map { $0.stableID as Any } ?? NSNull(),
        ]
    }

    static func payload(app: HSAppEntry, tab: HSSwitcherTab) -> [String: Any] {
        [
            "kind": "tab",
            "appName": app.name,
            "appPid": Int(app.pid),
            "bundleID": app.bundleID.map { $0 as Any } ?? NSNull(),
            "tabTitle": tab.title,
            "url": tab.url,
            "tabWindowIndex": tab.windowIndex,
            "tabIndex": tab.tabIndex,
        ]
    }

    // MARK: - Internals

    private func close() {
        guard !isClosed else { return }
        isClosed = true
        tearDown()
        onClose()
    }

    private func tearDown() {
        keyHandler?.stop()
        keyHandler = nil
        safetyTimer?.invalidate()
        safetyTimer = nil
        window?.orderOut(nil)
        window = nil
    }

    /// After every change to the filter the selection goes to its best match (a tab, then a
    /// window, then an application: see `HSSwitcherState.selectBestFilterMatch`), so return
    /// lands on what was typed. With the filter empty again, the selection only has to stay
    /// within the list.
    private func applyFilterSelection() {
        if state.mode == .filter, !state.filterText.isEmpty {
            state.selectBestFilterMatch()
        } else {
            ensureSelectionInBounds()
        }
    }

    private func ensureSelectionInBounds() {
        let list = state.filteredApps()
        if list.isEmpty {
            state.selectedAppIndex = -1
            state.selectedWindowIndex = -1
            return
        }
        if state.selectedAppIndex < 0 || state.selectedAppIndex >= list.count {
            state.selectedAppIndex = 0
        }
        let rows = state.rowCount(for: list[state.selectedAppIndex])
        if rows == 0 {
            state.selectedWindowIndex = -1
        } else if state.selectedWindowIndex < 0 || state.selectedWindowIndex >= rows {
            state.selectedWindowIndex = 0
        }
    }

    /// The screen the picker opens on: the one the pointer is on, where the user is working.
    /// The main screen if the pointer is on none (it can be, between two displays).
    private var hostScreen: NSScreen? {
        let location = NSEvent.mouseLocation
        return NSScreen.screens.first { NSMouseInRect(location, $0.frame, false) } ?? NSScreen.main
    }

    private func showWindow() {
        let view = HSSwitcherView(state: state, placeholder: config.filterPlaceholder) { [weak self] appIndex, rowIndex in
            guard let self else { return }
            self.state.selectedAppIndex = appIndex
            self.state.selectedWindowIndex = rowIndex
            self.commit()
        }
        // The size is spelled out, here and for the frame below, rather than read back from the
        // panel: with an NSHostingController as its content, the panel reports 0×0 until
        // SwiftUI has laid out once, which hasn't happened yet, and centring on that puts an
        // empty panel in the middle of the screen.
        let size = NSSize(width: 640, height: 480)
        let panel = HSSwitcherPanel(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.contentViewController = NSHostingController(rootView: view)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.level = .modalPanel
        panel.hasShadow = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        panel.hidesOnDeactivate = false
        // Centred in the screen's visible frame, so below the menu bar and above the Dock
        if let screen = hostScreen {
            let visible = screen.visibleFrame
            panel.setFrame(
                NSRect(x: visible.midX - size.width / 2, y: visible.midY - size.height / 2, width: size.width, height: size.height),
                display: true
            )
        }
        panel.makeKeyAndOrderFront(nil)
        panel.orderFrontRegardless()
        window = panel

        // The session deliberately doesn't end when the panel stops being the key window. A
        // non-activating panel often loses key status moments after it opens, when the
        // frontmost application takes it back, and that would close the picker before the
        // user could pick. It ends on escape, on a commit, or after 15 seconds.
    }

    private func focus(app: HSAppEntry, window: HSWindowEntry?) {
        // The window is raised first, so that it's the front one when its application activates
        if let window {
            AXUIElementSetMessagingTimeout(window.axElement.element, 0.1)
            try? window.axElement.performAction(.raise)
        }

        // Since macOS 14 a background process can't bring another application forward with
        // NSRunningApplication.activate(). Opening it through NSWorkspace goes by way of
        // LaunchServices, which may.
        guard let running = NSRunningApplication(processIdentifier: app.pid), let bundleURL = running.bundleURL else { return }
        let appName = app.name
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        NSWorkspace.shared.openApplication(at: bundleURL, configuration: configuration) { _, error in
            if let error {
                AKError("hs.switcher: could not activate \(appName): \(error.localizedDescription)")
            }
        }
    }
}

/// A panel that can become the key window without making Hammerspoon the frontmost
/// application, so the picker gets clicks without taking focus from the application the user
/// was in.
final class HSSwitcherPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

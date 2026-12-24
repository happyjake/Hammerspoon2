//
//  HSHotkeyModule+Fork.swift
//  Hammerspoon 2
//
//  Fork-only additions to hs.hotkey: a callback on a double tap of a bare modifier key, which
//  upstream's hotkeys (a key with modifiers) can't express.
//

import AppKit
import Foundation
import JavaScriptCore

// MARK: - hs.hotkey additions

@objc protocol HSHotkeyModuleForkAPI: JSExport {
    /// Bind a callback to a double tap of a bare modifier key
    ///
    /// A double tap is the modifier pressed and released twice, with no other key pressed and no
    /// other modifier held along the way, the second press starting within 300 ms of the first
    /// release. The callback runs when the modifier is released the second time. The key
    /// presses themselves are only observed, they still reach the focused application.
    /// - Note: The binding stays until you call its `unbind()`, even if you don't keep a reference to it.
    /// - Parameters:
    ///   - modifier: The modifier key: `shift`, `ctrl` / `control`, `cmd` / `command`, or `alt` / `opt` / `option`
    ///   - callback: {() => void} A JavaScript function to call on each double tap
    /// - Returns: The binding, or null if the modifier isn't one of the names above or the callback isn't a function
    /// - Example:
    /// ```js
    /// const doubleShift = hs.hotkey.bindDoubleTap('shift', () => console.log('shift, twice'))
    /// // later
    /// doubleShift.unbind()
    /// ```
    @objc func bindDoubleTap(_ modifier: String, _ callback: JSFunction) -> HSDoubleTapHotkey?
}

extension HSHotkeyModule: HSHotkeyModuleForkAPI {
    @objc func bindDoubleTap(_ modifier: String, _ callback: JSFunction) -> HSDoubleTapHotkey? {
        bindDoubleTap(modifier, callback, eventSource: DoubleTapKeyMonitors())
    }

    /// `bindDoubleTap` with the source of its events given. Tests pass their own, because the
    /// real one watches the keyboard of whoever is using the Mac.
    func bindDoubleTap(_ modifier: String, _ callback: JSFunction, eventSource: DoubleTapEventSource) -> HSDoubleTapHotkey? {
        let flag: NSEvent.ModifierFlags
        switch modifier.lowercased() {
        case "shift": flag = .shift
        case "ctrl", "control": flag = .control
        case "cmd", "command": flag = .command
        case "opt", "alt", "option": flag = .option
        default:
            AKError("hs.hotkey.bindDoubleTap: unknown modifier '\(modifier)'")
            return nil
        }
        guard callback.isFunction else {
            AKError("hs.hotkey.bindDoubleTap: callback must be a function")
            return nil
        }

        let tracker = DoubleTapBindings.tracker(for: engineID)
        let binding = HSDoubleTapHotkey(modifierName: modifier.lowercased(), tracker: tracker)
        tracker.add(binding)
        binding.bind(modifier: flag, callback: callback, eventSource: eventSource)
        return binding
    }

    /// Unbinds every double tap this module bound. `shutdown()` calls it.
    func shutdownDoubleTaps() {
        DoubleTapBindings.shutdown(for: engineID)
    }
}

/// The double-tap bindings of each engine's hs.hotkey. An extension can't add a stored property
/// to `HSHotkeyModule`, so each module's tracker is kept here, under the module's engine ID,
/// from its first `bindDoubleTap()` until its `shutdown()`.
@MainActor
private enum DoubleTapBindings {
    private static var trackers: [UUID: HSObjectTracker<HSDoubleTapHotkey>] = [:]

    static func tracker(for engineID: UUID) -> HSObjectTracker<HSDoubleTapHotkey> {
        if let tracker = trackers[engineID] { return tracker }
        let tracker = HSObjectTracker<HSDoubleTapHotkey>()
        trackers[engineID] = tracker
        return tracker
    }

    static func shutdown(for engineID: UUID) {
        trackers.removeValue(forKey: engineID)?.shutdown()
    }
}

// MARK: - HSDoubleTapHotkey

/// A double-tap binding made by `hs.hotkey.bindDoubleTap()`. Call `unbind()` to remove it.
@objc protocol HSDoubleTapHotkeyAPI: HSTypeAPI, JSExport {
    /// Remove the binding. Its callback is released and is not called again.
    /// - Example:
    /// ```js
    /// const doubleShift = hs.hotkey.bindDoubleTap('shift', () => {})
    /// doubleShift.unbind()
    /// ```
    @objc func unbind()
}

@_documentation(visibility: private)
@MainActor
@objc class HSDoubleTapHotkey: NSObject, HSDoubleTapHotkeyAPI, HSTrackedObject {
    @objc var typeName = "HSDoubleTapHotkey"

    private let modifierName: String
    private var callback: JSCallback?
    private weak var tracker: HSObjectTracker<HSDoubleTapHotkey>?

    // A bound double tap is active: it stays alive with its callback until unbind(), even if the
    // user dropped their reference to it.
    private var detector: DoubleTapDetector? {
        didSet { tracker?.setActive(self, detector != nil) }
    }

    init(modifierName: String, tracker: HSObjectTracker<HSDoubleTapHotkey>) {
        self.modifierName = modifierName
        self.tracker = tracker
        super.init()
    }

    isolated deinit {
        destroy()
        AKGarbage("deinit of HSDoubleTapHotkey: \(modifierName)")
    }

    @objc func toString() -> String {
        "<\(typeName): \(modifierName), \(detector == nil ? "unbound" : "bound")>"
    }

    nonisolated override var description: String {
        MainActor.assumeIsolated { toString() }
    }

    /// Starts watching for the double tap. Called once, by the module, right after `init`
    /// (a property observer doesn't run inside `init`, so the binding couldn't become active there).
    func bind(modifier: NSEvent.ModifierFlags, callback: JSFunction, eventSource: DoubleTapEventSource) {
        self.callback = JSCallback(value: callback, owner: self)
        let detector = DoubleTapDetector(modifier: modifier, eventSource: eventSource) { [weak self] in
            self?.fire()
        }
        detector.start()
        self.detector = detector
    }

    @objc func unbind() {
        destroy()
    }

    func destroy() {
        detector?.stop()
        detector = nil
        callback?.detach(from: self)
        callback = nil
    }

    private func fire() {
        callback?.value?.callSafely(withArguments: [], context: "hs.hotkey.bindDoubleTap callback")
    }
}

//
//  HSInputTapModule.swift
//  Hammerspoon 2
//
//  Fork-only module.
//

import AppKit
import CoreGraphics
import Foundation
import IOKit.hidsystem
import JavaScriptCore
import JavaScriptCoreExtras
import Synchronization

// MARK: - Declare our JavaScript API

/// Tap keyboard and mouse events with plain-object events, and synthesise key strokes, chords,
/// clicks and scrolls.
///
/// This is the fork's own event tap. `hs.eventtap` covers similar ground with a different
/// contract. Here a tap is made from event type names, its callback gets one plain object per
/// event (built once in native code) and consumes the event by returning `true`, and `start()`
/// says whether macOS let the tap be created.
///
/// ```js
/// const tap = hs.inputtap.make(['keyDown', 'leftMouseDown'], e => {
///     if (e.type === 'keyDown' && e.keyCode === 53) return true   // swallow Escape
///     return false
/// })
/// if (!tap.start()) console.log('No Accessibility permission')
/// ```
///
/// Synthesised events are posted in call order: `keyStroke`, `scrollWheel`, `leftClick` and an
/// event's `post()` wait for any `chordStroke` still being posted.
@objc protocol HSInputTapModuleAPI: JSExport {
    /// Create an event tap for the given event types. Call `start()` on the result to begin
    /// receiving events.
    ///
    /// Every event object has `type` (one of the names below) and `modifiers` (the names of the
    /// modifiers held, from `'shift'`, `'ctrl'`, `'cmd'`, `'opt'`, in that order). The other
    /// fields depend on the type:
    /// - `'keyDown'`, `'keyUp'`, `'flagsChanged'`: `keyCode`, `characters`, `isRepeat`
    /// - `'mouseMoved'`, `'leftMouseDown'`, `'leftMouseUp'`, `'rightMouseDown'`, `'rightMouseUp'`, `'otherMouseDown'`, `'otherMouseUp'`, `'leftMouseDragged'`, `'rightMouseDragged'`, `'otherMouseDragged'`: `x` and `y` (global coordinates, origin at the top left of the primary display), `dx` and `dy` (the movement since the last event)
    /// - `'scrollWheel'`: `x`, `y`, `scrollDy` (lines, positive scrolls up)
    /// - `'systemDefined'`: `subtype`, and for the media keys (subtype 8) `nxKeyCode`, `down` and `isRepeat`
    /// - `'magnify'` (a trackpad pinch): `magnification` (the change in scale for this frame, positive when zooming in) and `phase` (`'began'`, `'changed'` or `'ended'`)
    /// - Parameter eventTypes: The event type names to tap. Unknown names are ignored.
    /// - Parameter callback: {(event: {type: string, modifiers: string[], keyCode?: number, characters?: string, isRepeat?: boolean, x?: number, y?: number, dx?: number, dy?: number, scrollDy?: number, subtype?: number, nxKeyCode?: number, down?: boolean, magnification?: number, phase?: string}) => boolean | void} Called with an event object for each event. Return `true` to consume the event, so that nothing else receives it.
    /// - Returns: The tap, not yet started
    /// - Example:
    /// ```js
    /// const tap = hs.inputtap.make(['keyDown'], e => {
    ///     console.log(e.keyCode, e.modifiers)
    ///     return false // don't consume
    /// })
    /// tap.start()
    /// ```
    @objc func make(_ eventTypes: JSArray<String>, _ callback: JSFunction) -> HSInputTap?

    /// Construct a keyboard event from a numeric macOS virtual key code.
    ///
    /// Modifiers given here replace the modifier state on the event. Omit them or pass `null`
    /// to keep the current state, or pass an empty array to clear it. Invalid arguments throw.
    /// - Parameter keyCode: {number} A macOS virtual key code, such as 105 for F13
    /// - Parameter isDown: {boolean} `true` for key down, `false` for key up
    /// - Parameter mods?: {string[] | null} Modifier names, from `'cmd'`, `'ctrl'`, `'alt'` or `'option'`, `'shift'`, `'fn'`
    /// - Returns: The keyboard event, or `null` if it could not be created
    /// - Example:
    /// ```js
    /// const down = hs.inputtap.makeKeyEventWithCode(105, true, [])
    /// const up = hs.inputtap.makeKeyEventWithCode(105, false, [])
    /// if (down && up) {
    ///     down.post()
    ///     up.post()
    /// }
    /// ```
    @objc func makeKeyEventWithCode(_ keyCode: JSValue, _ isDown: JSValue, _ mods: JSValue) -> HSInputTapEvent?

    /// Synthesise a key stroke: press the key with the modifiers set as flags on it, hold, then
    /// release.
    ///
    /// Key names are positions on a US keyboard, whatever layout is active. This blocks until
    /// the key is released. To press the modifier keys themselves, as a keyboard does, use
    /// `chordStroke`.
    /// - Parameter mods: Modifier names, from `'cmd'`/`'command'`, `'ctrl'`/`'control'`, `'alt'`/`'opt'`/`'option'`, `'shift'`, `'fn'`
    /// - Parameter key: A key name, such as `'v'`, `'return'`, `'escape'`, `'delete'`, `'left'` or `'f13'`
    /// - Parameter delay?: {number} Microseconds to hold the key between key down and key up. Defaults to 200000 (200 ms), and is capped at 5 seconds. A key released too soon is often dropped by the application it is sent to.
    /// - Example:
    /// ```js
    /// hs.inputtap.keyStroke(['cmd'], 'v')          // 200 ms hold
    /// hs.inputtap.keyStroke(['cmd'], 'v', 10000)   // 10 ms hold
    /// ```
    @objc func keyStroke(_ mods: JSArray<String>, _ key: String, _ delay: JSValue)

    /// Synthesise a chord the way a keyboard produces one: press each modifier's left key (a
    /// `flagsChanged` event carrying the left-side device bits), press and release the key,
    /// then release the modifiers in reverse order.
    ///
    /// Use this instead of `keyStroke` for input methods and shortcut recorders that watch
    /// `flagsChanged` or the left/right modifier bits. The events are posted in order on a
    /// background queue, about 5 ms apart, and this returns at once. A chord still being posted
    /// when the config reloads or the app quits is cut short, and every key it holds is released.
    /// - Parameter mods: Modifier names, from `'ctrl'`/`'control'`, `'shift'`, `'alt'`/`'opt'`/`'option'`, `'cmd'`/`'command'`, `'fn'`
    /// - Parameter key: A key name, as for `keyStroke`
    /// - Parameter delay?: {number} Microseconds to hold the key between key down and key up. Defaults to 200000 (200 ms), and is capped at 5 seconds.
    /// - Example:
    /// ```js
    /// hs.inputtap.chordStroke(['alt', 'cmd'], '9')          // 200 ms hold
    /// hs.inputtap.chordStroke(['alt', 'cmd'], '9', 10000)   // 10 ms hold
    /// ```
    @objc func chordStroke(_ mods: JSArray<String>, _ key: String, _ delay: JSValue)

    /// Synthesise a scroll-wheel event at the mouse pointer.
    ///
    /// The window server sends a scroll to the window under the pointer, whichever window has
    /// keyboard focus.
    /// - Parameter dx: Horizontal amount (positive scrolls left)
    /// - Parameter dy: Vertical amount (positive scrolls up)
    /// - Parameter unit?: {string} `'pixel'` (the default) or `'line'`
    /// - Example:
    /// ```js
    /// hs.inputtap.scrollWheel(0, -450, 'pixel')  // scroll down 450 pixels under the pointer
    /// hs.inputtap.scrollWheel(0, 3, 'line')      // scroll up 3 lines
    /// ```
    @objc func scrollWheel(_ dx: Double, _ dy: Double, _ unit: JSValue)

    /// Synthesise a left mouse click (press, hold 200 ms, release) at a point in global
    /// coordinates: the origin is the top left of the primary display, as for
    /// `hs.mouse.absolutePosition()` and window frames. The pointer does not move.
    /// - Parameter point: {{x: number, y: number}} The point to click at. A point without finite `x` and `y` is ignored.
    /// - Example:
    /// ```js
    /// hs.inputtap.leftClick({ x: 800, y: 450 })
    /// ```
    @objc func leftClick(_ point: JSDictionary<Double>)
}

// MARK: - Implementation

@_documentation(visibility: private)
@MainActor
@objc class HSInputTapModule: NSObject, HSModuleAPI, HSInputTapModuleAPI {
    var moduleName = "hs.inputtap"
    let engineID: UUID

    /// Cancels every chord a module has queued, including ones queued after it was cancelled.
    nonisolated final class ModuleCancelScope: Sendable {
        private let cancelled = Mutex(false)

        var isCancelled: Bool { cancelled.withLock { $0 } }
        func cancel() { cancelled.withLock { $0 = true } }
    }

    private struct ActiveChord: Sendable {
        let moduleID: UUID
        let scope: ModuleCancelScope
        let token: ChordToken
    }

    private struct ChordRegistry: Sendable {
        var terminationGeneration: UInt64 = 0
        var activeChords: [UUID: ActiveChord] = [:]
    }

    // One serial queue for the whole process, so chords from any engine post in order.
    nonisolated private static let postQueue = DispatchQueue(
        label: "net.tenshu.Hammerspoon-2.inputtap.post",
        qos: .userInteractive
    )
    nonisolated private static let chordRegistry = Mutex(ChordRegistry())

    // Module shutdown releases a chord's keys on reload and on quit. This covers a quit that
    // never reaches shutdown(): JSEngine finds the module root through the `hs` global, so a
    // config that replaced `hs` is torn down without any module being shut down.
    private static let installTerminationObserver: Void = {
        _ = NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification,
            object: nil,
            queue: nil
        ) { _ in
            cancelAllChordsAndDrain()
        }
    }()

    private let instanceID = UUID()
    private let cancelScope = ModuleCancelScope()
    private var isShutDown = false
    // Started taps are kept alive by the tracker while they run; stopped ones are ordinary
    // garbage once JS drops them.
    private var taps = HSObjectTracker<HSInputTap>()

    // Replaced in tests, so that nothing they do reaches the real event stream.
    var chordDispatcher = ChordDispatcher()
    var makeKeyboardEvent: (CGKeyCode, Bool) -> CGEvent? = { code, isDown in
        let source = CGEventSource(stateID: .hidSystemState)
        return CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: isDown)
    }

    private var isAlive: Bool {
        !isShutDown && !cancelScope.isCancelled
    }

    // MARK: - Module lifecycle

    required init(engineID: UUID) {
        self.engineID = engineID
        super.init()
        _ = Self.installTerminationObserver
        AKGarbage("Init of \(moduleName): \(engineID)")
    }

    /// Called by ModuleRoot.shutdown() when the config reloads and when the app quits. Stops
    /// every tap, cancels this module's queued chords and releases the keys a chord holds down,
    /// before returning.
    func shutdown() {
        guard !isShutDown else { return }
        isShutDown = true

        taps.shutdown()

        let moduleID = instanceID
        let scope = cancelScope
        Self.cancelAndDrain(
            where: { $0.moduleID == moduleID },
            mutateRegistry: { _ in scope.cancel() }
        )
    }

    isolated deinit {
        AKGarbage("Deinit of \(moduleName): \(engineID)")
    }

    @objc func toString() -> String {
        let count = taps.activeCount
        return "<\(moduleName): \(count) running tap\(count == 1 ? "" : "s")>"
    }

    nonisolated override var description: String {
        MainActor.assumeIsolated { toString() }
    }

    /// Cancels every queued or in-flight chord in the process, releases the keys they hold down
    /// and waits for the posting queue to drain. Called when the app is about to terminate.
    nonisolated static func cancelAllChordsAndDrain() {
        cancelAndDrain(
            where: { _ in true },
            mutateRegistry: { registry in
                registry.terminationGeneration &+= 1
            }
        )
    }

    nonisolated private static func cancelAndDrain(
        where predicate: (ActiveChord) -> Bool,
        mutateRegistry: (inout ChordRegistry) -> Void
    ) {
        // Mark the shared scope or generation, and every matching token, cancelled under one
        // lock before waking anything, so an in-flight worker cannot finish and start a queued
        // chord before that chord's token is marked cancelled.
        let tokens = chordRegistry.withLock { registry -> [ChordToken] in
            mutateRegistry(&registry)
            var matched: [ChordToken] = []
            for entry in registry.activeChords.values where predicate(entry) {
                entry.scope.cancel()
                entry.token.markCancelled()
                matched.append(entry.token)
            }
            return matched
        }
        for token in tokens {
            token.broadcast()
        }
        postQueue.sync {}
    }

    /// Waits for all queued chord work on the shared posting queue to finish.
    nonisolated static func drainPostQueue() {
        postQueue.sync {}
    }

    // MARK: - API

    @objc func make(_ eventTypes: JSArray<String>, _ callback: JSFunction) -> HSInputTap? {
        let arguments = convertJSArguments("hs.inputtap.make()") { () throws -> [String] in
            let types = try eventTypes.toArray(of: String.self, named: "eventTypes")
            guard callback.isFunction else {
                throw JSArgumentError(message: "callback must be a function, not \(callback.typeDescription)")
            }
            return types
        }
        guard let arguments else { return nil }

        let tap = HSInputTap(eventTypes: arguments, callback: callback, tracker: taps)
        taps.add(tap)
        return tap
    }

    @objc func makeKeyEventWithCode(_ keyCode: JSValue, _ isDown: JSValue, _ mods: JSValue) -> HSInputTapEvent? {
        let method = "hs.inputtap.makeKeyEventWithCode()"
        let arguments = convertJSArguments(method) { () throws -> (code: CGKeyCode, flags: CGEventFlags?) in
            guard keyCode.isNumber, let code = CGKeyCode(exactly: keyCode.toDouble()) else {
                throw JSArgumentError(message: "keyCode must be an integer from 0 to \(CGKeyCode.max)")
            }
            guard isDown.isBoolean else {
                throw JSArgumentError(message: "isDown must be a boolean, not \(isDown.typeDescription)")
            }
            guard let names = try mods.toOptionalArray(of: String.self, named: "mods") else {
                return (code, nil)
            }
            var flags: CGEventFlags = []
            for name in names {
                guard let modifier = ChordModifier(rawValue: name == "option" ? "alt" : name) else {
                    throw JSArgumentError(message: "mods contains the unknown modifier '\(name)'")
                }
                flags.insert(modifier.flag)
            }
            return (code, flags)
        }
        guard let arguments else { return nil }

        guard let event = makeKeyboardEvent(arguments.code, isDown.toBool()) else {
            AKError("\(method): failed to create a CGEvent for key code \(arguments.code)")
            return nil
        }
        if let flags = arguments.flags {
            event.flags = event.flags.subtracting(Self.keyEventModifierMask).union(flags)
        }
        let post = chordDispatcher.post
        return HSInputTapEvent(cgEvent: event) { event in
            Self.drainPostQueue()
            post(event, .cghidEventTap)
        }
    }

    @objc func keyStroke(_ mods: JSArray<String>, _ key: String, _ delay: JSValue) {
        guard let mods = convertJSArguments("hs.inputtap.keyStroke()", { try mods.toArray(of: String.self, named: "mods") }) else {
            return
        }
        guard let keyCode = Self.keyCode(for: key) else {
            AKError("hs.inputtap.keyStroke: unknown key '\(key)'")
            return
        }

        var flags: CGEventFlags = []
        for name in mods {
            if let modifier = ChordModifier.parse(name) {
                flags.insert(modifier.flag)
            } else {
                AKWarning("hs.inputtap.keyStroke: unknown modifier '\(name)'")
            }
        }

        let dispatcher = chordDispatcher
        Self.drainPostQueue()

        let source = CGEventSource(stateID: .combinedSessionState)
        guard let down = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: false) else {
            AKError("hs.inputtap.keyStroke: failed to create a CGEvent")
            return
        }
        down.flags = flags
        up.flags = flags

        // The key is held between key down and key up, as Hammerspoon 1's keyStroke does
        // (default 200000). With no hold, or too short a one, the application the key is sent
        // to often drops it: the clipboard gets set but the paste never lands.
        let hold = Self.parseHoldMicroseconds(delay)
        dispatcher.post(down, .cghidEventTap)
        if hold > 0 { dispatcher.performSleep(hold) }
        dispatcher.post(up, .cghidEventTap)
    }

    @objc func chordStroke(_ mods: JSArray<String>, _ key: String, _ delay: JSValue) {
        guard isAlive else { return }

        guard let mods = convertJSArguments("hs.inputtap.chordStroke()", { try mods.toArray(of: String.self, named: "mods") }) else {
            return
        }
        guard let keyCode = Self.keyCode(for: key) else {
            AKError("hs.inputtap.chordStroke: unknown key '\(key)'")
            return
        }
        let hold = Self.parseHoldMicroseconds(delay)

        // Reading the arguments can run JavaScript (an array getter, a valueOf hook), which can
        // reload the config and so shut this module down.
        guard isAlive else { return }

        let sequence = Self.buildChordSequence(mods: mods, keyCode: keyCode)
        let interEventDelay = Self.chordInterEventDelayMicroseconds
        let dispatcher = chordDispatcher
        let chordID = UUID()
        let token = ChordToken()
        let scope = cancelScope
        let moduleID = instanceID

        let generation = Self.chordRegistry.withLock { registry -> UInt64 in
            registry.activeChords[chordID] = ActiveChord(moduleID: moduleID, scope: scope, token: token)
            return registry.terminationGeneration
        }

        Self.postQueue.async {
            defer {
                _ = Self.chordRegistry.withLock { $0.activeChords.removeValue(forKey: chordID) }
            }

            Self.dispatchChord(
                sequence: sequence,
                holdMicroseconds: hold,
                interEventDelayMicroseconds: interEventDelay,
                dispatcher: dispatcher,
                token: token,
                isScopeCancelled: {
                    if scope.isCancelled { return true }
                    return Self.chordRegistry.withLock { $0.terminationGeneration != generation }
                }
            )
        }
    }

    @objc func scrollWheel(_ dx: Double, _ dy: Double, _ unit: JSValue) {
        var cgUnit = CGScrollEventUnit.pixel
        if unit.isString, let name = unit.toString()?.lowercased() {
            switch name {
            case "pixel": cgUnit = .pixel
            case "line": cgUnit = .line
            default:
                AKWarning("hs.inputtap.scrollWheel: unknown unit '\(name)', using 'pixel'")
            }
        }

        // Wheel deltas are Int32 on the CG side: NaN and infinities become 0, the rest is clamped.
        func wheelDelta(_ value: Double) -> Int32 {
            guard value.isFinite else { return 0 }
            return Int32(max(Double(Int32.min), min(Double(Int32.max), value.rounded())))
        }
        let wheelVertical = wheelDelta(dy)
        let wheelHorizontal = wheelDelta(dx)

        let dispatcher = chordDispatcher
        Self.drainPostQueue()

        let source = CGEventSource(stateID: .combinedSessionState)
        // wheel1 is the vertical axis, wheel2 the horizontal (the CGEvent convention)
        guard let event = CGEvent(scrollWheelEvent2Source: source,
                                  units: cgUnit,
                                  wheelCount: 2,
                                  wheel1: wheelVertical,
                                  wheel2: wheelHorizontal,
                                  wheel3: 0) else {
            AKError("hs.inputtap.scrollWheel: failed to create a CGEvent")
            return
        }
        // An event made in code is located at (0,0). Put it at the pointer, so the window
        // server sends the scroll to the window under it.
        event.location = CGEvent(source: nil)?.location ?? .zero
        dispatcher.post(event, .cghidEventTap)
    }

    @objc func leftClick(_ point: JSDictionary<Double>) {
        guard let point = convertJSArguments("hs.inputtap.leftClick()", { try point.toDictionary(of: Double.self, named: "point") }) else {
            return
        }
        guard let x = point["x"], let y = point["y"], x.isFinite, y.isFinite else {
            AKError("hs.inputtap.leftClick: point must be {x, y} with finite numbers")
            return
        }
        let location = CGPoint(x: x, y: y)

        let dispatcher = chordDispatcher
        Self.drainPostQueue()

        let source = CGEventSource(stateID: .combinedSessionState)
        guard let down = CGEvent(mouseEventSource: source, mouseType: .leftMouseDown,
                                 mouseCursorPosition: location, mouseButton: .left),
              let up = CGEvent(mouseEventSource: source, mouseType: .leftMouseUp,
                               mouseCursorPosition: location, mouseButton: .left) else {
            AKError("hs.inputtap.leftClick: failed to create a CGEvent")
            return
        }
        // A single click. Applications ignore mouse events whose click state is 0.
        down.setIntegerValueField(.mouseEventClickState, value: 1)
        up.setIntegerValueField(.mouseEventClickState, value: 1)

        dispatcher.post(down, .cghidEventTap)
        dispatcher.performSleep(Self.defaultHoldMicroseconds)
        dispatcher.post(up, .cghidEventTap)
    }

    // MARK: - Key names

    // US-QWERTY virtual key codes (the Carbon kVK_* constants)
    private static let virtualKeyCodes: [String: CGKeyCode] = [
        // Letters, digits and punctuation
        "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7,
        "c": 8, "v": 9, "b": 11, "q": 12, "w": 13, "e": 14, "r": 15, "y": 16,
        "t": 17, "1": 18, "2": 19, "3": 20, "4": 21, "6": 22, "5": 23,
        "=": 24, "9": 25, "7": 26, "-": 27, "8": 28, "0": 29, "]": 30, "o": 31,
        "u": 32, "[": 33, "i": 34, "p": 35, "l": 37, "j": 38, "'": 39,
        "k": 40, ";": 41, "\\": 42, ",": 43, "/": 44, "n": 45, "m": 46,
        ".": 47, "`": 50,
        // Named keys
        "return": 36, "enter": 36, "tab": 48, "space": 49, " ": 49,
        "delete": 51, "backspace": 51, "escape": 53, "esc": 53,
        "left": 123, "right": 124, "down": 125, "up": 126,
        "home": 115, "pageup": 116, "forwarddelete": 117, "end": 119, "pagedown": 121,
        // Function keys
        "f1": 122, "f2": 120, "f3": 99, "f4": 118, "f5": 96, "f6": 97,
        "f7": 98, "f8": 100, "f9": 101, "f10": 109, "f11": 103, "f12": 111,
        "f13": 105, "f14": 107, "f15": 113, "f16": 106,
        "f17": 64, "f18": 79, "f19": 80, "f20": 90,
    ]

    static func keyCode(for name: String) -> CGKeyCode? {
        virtualKeyCodes[name.lowercased()]
    }

    // MARK: - Chord sequence

    private static let keyEventModifierMask = CGEventFlags([
        .maskAlphaShift, .maskCommand, .maskControl, .maskAlternate, .maskShift, .maskSecondaryFn,
        CGEventFlags(rawValue: UInt64(NX_DEVICELCTLKEYMASK | NX_DEVICERCTLKEYMASK |
                                      NX_DEVICELSHIFTKEYMASK | NX_DEVICERSHIFTKEYMASK |
                                      NX_DEVICELALTKEYMASK | NX_DEVICERALTKEYMASK |
                                      NX_DEVICELCMDKEYMASK | NX_DEVICERCMDKEYMASK)),
    ])

    private enum ChordModifier: String, CaseIterable {
        case ctrl, shift, alt, cmd, fn

        var keyCode: CGKeyCode {
            switch self {
            case .ctrl:  return 59 // kVK_Control
            case .shift: return 56 // kVK_Shift
            case .alt:   return 58 // kVK_Option
            case .cmd:   return 55 // kVK_Command
            case .fn:    return 63 // kVK_Function
            }
        }

        var flag: CGEventFlags {
            switch self {
            case .ctrl:  return .maskControl
            case .shift: return .maskShift
            case .alt:   return .maskAlternate
            case .cmd:   return .maskCommand
            case .fn:    return .maskSecondaryFn
            }
        }

        /// The modifier's flag with the device bit of its left-hand key
        var flags: CGEventFlags {
            let deviceMask: UInt64
            switch self {
            case .ctrl:  deviceMask = UInt64(NX_DEVICELCTLKEYMASK)
            case .shift: deviceMask = UInt64(NX_DEVICELSHIFTKEYMASK)
            case .alt:   deviceMask = UInt64(NX_DEVICELALTKEYMASK)
            case .cmd:   deviceMask = UInt64(NX_DEVICELCMDKEYMASK)
            case .fn:    deviceMask = 0
            }
            return flag.union(CGEventFlags(rawValue: deviceMask))
        }

        static func parse(_ name: String) -> ChordModifier? {
            switch name.lowercased() {
            case "ctrl", "control":      return .ctrl
            case "shift":                return .shift
            case "alt", "opt", "option": return .alt
            case "cmd", "command":       return .cmd
            case "fn":                   return .fn
            default:                     return nil
            }
        }
    }

    /// Thread-safe cancellation token for a single queued or in-flight chord.
    nonisolated final class ChordToken: @unchecked Sendable {
        private let condition = NSCondition()
        private var cancelled = false

        var isCancelled: Bool {
            condition.lock()
            defer { condition.unlock() }
            return cancelled
        }

        func markCancelled() {
            condition.lock()
            cancelled = true
            condition.unlock()
        }

        func broadcast() {
            condition.lock()
            condition.broadcast()
            condition.unlock()
        }

        /// Sleeps up to `microseconds` unless cancelled first. Returns `true` if cancelled.
        func wait(microseconds: useconds_t) -> Bool {
            condition.lock()
            defer { condition.unlock() }
            if cancelled { return true }
            guard microseconds > 0 else { return false }
            let deadline = Date(timeIntervalSinceNow: Double(microseconds) / 1_000_000.0)
            while !cancelled {
                if !condition.wait(until: deadline) {
                    break
                }
            }
            return cancelled
        }

        /// Blocks until the token is cancelled.
        func waitUntilCancelled() {
            condition.lock()
            while !cancelled {
                condition.wait()
            }
            condition.unlock()
        }
    }

    /// How events reach the system and how time passes between them. Tests replace the parts.
    nonisolated struct ChordDispatcher: Sendable {
        var post: @Sendable (CGEvent, CGEventTapLocation) -> Void = { event, tap in
            event.post(tap: tap)
        }
        var sleep: (@Sendable (useconds_t) -> Void)?
        var wait: (@Sendable (useconds_t, ChordToken) -> Void)?
        var makeEvent: @Sendable (SyntheticKeyEvent, CGEventSource?) -> CGEvent? = HSInputTapModule.buildChordCGEvent

        func performSleep(_ microseconds: useconds_t) {
            if let sleep {
                sleep(microseconds)
            } else if let wait {
                wait(microseconds, ChordToken())
            } else {
                usleep(microseconds)
            }
        }
    }

    nonisolated struct SyntheticKeyEvent: Equatable, Sendable {
        let type: CGEventType
        let keyCode: CGKeyCode
        let flags: CGEventFlags
    }

    /// The gap between a chord's modifier events and its key stroke, so that event taps and
    /// input methods further down see each event in order.
    private static let chordInterEventDelayMicroseconds: useconds_t = 5_000

    private static let defaultHoldMicroseconds: useconds_t = 200_000

    /// The hold a script asked for: a finite number from 0 up, capped at 5 seconds. Anything
    /// else gives the default.
    static func parseHoldMicroseconds(_ delay: JSValue) -> useconds_t {
        var hold = defaultHoldMicroseconds
        if delay.isNumber {
            let value = delay.toDouble()
            if value.isFinite && value >= 0 {
                hold = useconds_t(min(value, 5_000_000))
            }
        }
        return hold
    }

    static func buildChordSequence(mods: [String], keyCode: CGKeyCode) -> [SyntheticKeyEvent] {
        var requested: Set<ChordModifier> = []
        for name in mods {
            if let parsed = ChordModifier.parse(name) {
                requested.insert(parsed)
            } else {
                AKWarning("hs.inputtap.chordStroke: unknown modifier '\(name)'")
            }
        }

        let activeModifiers = ChordModifier.allCases.filter { requested.contains($0) }
        guard !activeModifiers.isEmpty else {
            return [
                SyntheticKeyEvent(type: .keyDown, keyCode: keyCode, flags: []),
                SyntheticKeyEvent(type: .keyUp, keyCode: keyCode, flags: []),
            ]
        }

        var events: [SyntheticKeyEvent] = []
        events.reserveCapacity(activeModifiers.count * 2 + 2)

        var flags: CGEventFlags = .maskNonCoalesced
        for modifier in activeModifiers {
            flags.insert(modifier.flags)
            events.append(SyntheticKeyEvent(type: .flagsChanged, keyCode: modifier.keyCode, flags: flags))
        }

        events.append(SyntheticKeyEvent(type: .keyDown, keyCode: keyCode, flags: flags))
        events.append(SyntheticKeyEvent(type: .keyUp, keyCode: keyCode, flags: flags))

        for modifier in activeModifiers.reversed() {
            flags.remove(modifier.flags)
            events.append(SyntheticKeyEvent(type: .flagsChanged, keyCode: modifier.keyCode, flags: flags))
        }

        return events
    }

    nonisolated static func buildChordCGEvent(spec: SyntheticKeyEvent, source: CGEventSource?) -> CGEvent? {
        let keyDown = (spec.type != .keyUp)
        guard let event = CGEvent(keyboardEventSource: source, virtualKey: spec.keyCode, keyDown: keyDown) else {
            return nil
        }
        if spec.type == .flagsChanged {
            event.type = .flagsChanged
        }
        event.flags = spec.flags
        return event
    }

    // MARK: - Chord posting

    nonisolated private static func logErrorAsync(_ message: String) {
        DispatchQueue.main.async {
            AKError(message)
        }
    }

    /// Posts a chord's events in order, on the posting queue. When the chord is cancelled, or
    /// an event cannot be made, the keys already pressed are released and nothing more is
    /// pressed.
    /// - Returns: true if every event was posted
    @discardableResult
    nonisolated private static func dispatchChord(
        sequence: [SyntheticKeyEvent],
        holdMicroseconds: useconds_t,
        interEventDelayMicroseconds: useconds_t,
        dispatcher: ChordDispatcher,
        token: ChordToken,
        isScopeCancelled: @Sendable () -> Bool
    ) -> Bool {
        func isCancelled() -> Bool {
            token.isCancelled || isScopeCancelled()
        }

        guard !sequence.isEmpty, sequence.count.isMultiple(of: 2), !isCancelled() else {
            return false
        }

        let source = CGEventSource(stateID: .combinedSessionState)
        let pressCount = sequence.count / 2
        var reservedReleases: [CGEvent] = []
        reservedReleases.reserveCapacity(pressCount)

        func postReservedReleases() {
            while let fallback = reservedReleases.popLast() {
                fallback.timestamp = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
                dispatcher.post(fallback, .cghidEventTap)
            }
        }

        func sleepGap(_ gap: useconds_t) {
            guard gap > 0 else { return }
            if let wait = dispatcher.wait {
                wait(gap, token)
            } else if let sleep = dispatcher.sleep {
                sleep(gap)
            } else {
                _ = token.wait(microseconds: gap)
            }
        }

        // Press phase: build and reserve each press's matching release before posting the press.
        for index in 0..<pressCount {
            if isCancelled() {
                postReservedReleases()
                return false
            }
            let releaseSpec = sequence[sequence.count - 1 - index]
            guard let reservedRelease = dispatcher.makeEvent(releaseSpec, source) else {
                logErrorAsync("hs.inputtap.chordStroke: failed to reserve a release CGEvent")
                postReservedReleases()
                return false
            }
            guard let pressEvent = dispatcher.makeEvent(sequence[index], source) else {
                logErrorAsync("hs.inputtap.chordStroke: failed to create a CGEvent")
                postReservedReleases()
                return false
            }
            reservedReleases.append(reservedRelease)
            dispatcher.post(pressEvent, .cghidEventTap)

            let gap = (sequence[index].type == .keyDown) ? holdMicroseconds : interEventDelayMicroseconds
            sleepGap(gap)
            if isCancelled() {
                postReservedReleases()
                return false
            }
        }

        // Release phase: a release made now has the right timestamp. The reserved one is the
        // fallback when it cannot be made.
        for index in pressCount..<sequence.count {
            if isCancelled() {
                postReservedReleases()
                return false
            }
            let fallback = reservedReleases.removeLast()
            let releaseEvent: CGEvent
            if let fresh = dispatcher.makeEvent(sequence[index], source) {
                releaseEvent = fresh
            } else {
                logErrorAsync("hs.inputtap.chordStroke: failed to create a release CGEvent, using the reserved one")
                fallback.timestamp = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
                releaseEvent = fallback
            }
            dispatcher.post(releaseEvent, .cghidEventTap)

            if index < sequence.count - 1 {
                sleepGap(interEventDelayMicroseconds)
                if isCancelled() {
                    postReservedReleases()
                    return false
                }
            }
        }

        return true
    }
}

// MARK: - Registration

/// SKIP_DOCS
@objc protocol ModuleRootInputTapAPI: JSExport {
    @objc var inputtap: HSInputTapModule { get }
}

extension ModuleRoot: ModuleRootInputTapAPI {
    @objc var inputtap: HSInputTapModule { getOrCreate(name: "inputtap", type: HSInputTapModule.self) }
}

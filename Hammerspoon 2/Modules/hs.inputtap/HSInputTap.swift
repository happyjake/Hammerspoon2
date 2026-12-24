//
//  HSInputTap.swift
//  Hammerspoon 2
//
//  Fork-only. The tap that hs.inputtap.make() returns.
//

import AppKit
import CoreGraphics
import Foundation
import JavaScriptCore

/// An event tap made by `hs.inputtap.make()`.
///
/// The tap sits at the head of the login session's event stream. Its callback is called with one
/// plain object for each event of the types the tap was made for, and consumes the event by
/// returning `true`.
@objc protocol HSInputTapAPI: HSTypeAPI, JSExport {
    /// Start the event tap.
    ///
    /// Requires the Accessibility permission, because the tap can consume events.
    /// - Note: A started tap, and its callback, stay alive until it is stopped, even if you don't keep a reference to it
    /// - Returns: true if the tap is running, false if macOS refused to create it
    /// - Example:
    /// ```js
    /// const tap = hs.inputtap.make(['keyDown'], e => false)
    /// if (!tap.start()) console.log('The tap did not start: check the Accessibility permission')
    /// ```
    @objc func start() -> Bool

    /// Stop the event tap. It can be started again.
    /// - Example:
    /// ```js
    /// tap.stop()
    /// ```
    @objc func stop()
}

@_documentation(visibility: private)
@MainActor
@objc class HSInputTap: NSObject, HSInputTapAPI, HSTrackedObject {
    @objc var typeName = "HSInputTap"

    private var callback: JSCallback?
    /// The event types the tap was made for, as the mask macOS takes
    let eventMask: CGEventMask
    private var tapPort: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private weak var tracker: HSObjectTracker<HSInputTap>?

    // A running tap is active: it stays alive with its callback until it is stopped, even if the
    // script dropped its reference. The C callback's userInfo pointer is unretained, which is
    // safe because a tap is always stopped (in destroy(), from deinit) before it is freed.
    private(set) var isRunning = false {
        didSet { tracker?.setActive(self, isRunning) }
    }

    /// Makes the tap's Mach port: an active tap at the head of the login session's event
    /// stream, which needs the Accessibility permission. Tests replace it, because the test
    /// host has no such permission: with a plain Mach port a tap runs there and taps nothing.
    var makePort: (HSInputTap) -> CFMachPort? = { tap in
        unsafe CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: tap.eventMask,
            callback: HSInputTap.tapCallback,
            userInfo: Unmanaged.passUnretained(tap).toOpaque()
        )
    }

    /// - Parameter tracker: The module's tracker, which keeps the tap alive while it runs
    init(eventTypes: [String], callback: JSFunction, tracker: HSObjectTracker<HSInputTap>?) {
        var mask: CGEventMask = 0
        for name in eventTypes {
            switch name {
            case "keyDown":           mask |= CGEventMask(1 << CGEventType.keyDown.rawValue)
            case "keyUp":             mask |= CGEventMask(1 << CGEventType.keyUp.rawValue)
            case "flagsChanged":      mask |= CGEventMask(1 << CGEventType.flagsChanged.rawValue)
            case "mouseMoved":        mask |= CGEventMask(1 << CGEventType.mouseMoved.rawValue)
            case "leftMouseDown":     mask |= CGEventMask(1 << CGEventType.leftMouseDown.rawValue)
            case "leftMouseUp":       mask |= CGEventMask(1 << CGEventType.leftMouseUp.rawValue)
            case "rightMouseDown":    mask |= CGEventMask(1 << CGEventType.rightMouseDown.rawValue)
            case "rightMouseUp":      mask |= CGEventMask(1 << CGEventType.rightMouseUp.rawValue)
            case "otherMouseDown":    mask |= CGEventMask(1 << CGEventType.otherMouseDown.rawValue)
            case "otherMouseUp":      mask |= CGEventMask(1 << CGEventType.otherMouseUp.rawValue)
            case "leftMouseDragged":  mask |= CGEventMask(1 << CGEventType.leftMouseDragged.rawValue)
            case "rightMouseDragged": mask |= CGEventMask(1 << CGEventType.rightMouseDragged.rawValue)
            case "otherMouseDragged": mask |= CGEventMask(1 << CGEventType.otherMouseDragged.rawValue)
            case "scrollWheel":       mask |= CGEventMask(1 << CGEventType.scrollWheel.rawValue)
            // NSEvent-layer types. CGEventType has no cases for these, but an event tap delivers
            // them when the mask bit is set (the bit is the NSEvent.EventType raw value).
            case "systemDefined":     mask |= CGEventMask(1 << NSEvent.EventType.systemDefined.rawValue)
            // A trackpad pinch reaches a session tap as a gesture (29) event whose bridged
            // NSEvent type is .magnify. There is no standalone magnify (30) event at this layer.
            case "magnify":           mask |= CGEventMask(1 << NSEvent.EventType.gesture.rawValue)
            default: break
            }
        }
        self.eventMask = mask
        self.tracker = tracker
        super.init()
        self.callback = JSCallback(value: callback, owner: self)
    }

    isolated deinit {
        destroy()
        AKGarbage("deinit of \(typeName)")
    }

    func destroy() {
        stop()
        callback?.detach(from: self)
        callback = nil
    }

    @objc func toString() -> String {
        "<\(typeName): \(isRunning ? "running" : "stopped")>"
    }

    nonisolated override var description: String {
        MainActor.assumeIsolated { toString() }
    }

    // MARK: - HSInputTapAPI

    @objc func start() -> Bool {
        if isRunning { return true }
        // Destroyed, by the module shutting down: there is no callback left to call
        guard callback != nil else { return false }

        guard let port = makePort(self) else {
            AKError("hs.inputtap: CGEvent.tapCreate returned nil. Grant Accessibility permission (active event taps require Accessibility; keyboard monitoring may also need Input Monitoring).")
            return false
        }

        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, port, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: port, enable: true)

        tapPort = port
        runLoopSource = source
        isRunning = true
        return true
    }

    @objc func stop() {
        guard isRunning else { return }

        // The port is not invalidated here: it goes when its last reference does, after the
        // callback that is running has returned. A callback may stop its own tap and still
        // return true (the key that ends a modal key mode), and that event must stay consumed.
        if let tapPort {
            CGEvent.tapEnable(tap: tapPort, enable: false)
        }
        if let runLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), runLoopSource, .commonModes)
        }

        tapPort = nil
        runLoopSource = nil
        isRunning = false
    }

    // MARK: - Event delivery

    // Delivery is always on the main thread: the tap's source is on the main run loop.
    private static let tapCallback: CGEventTapCallBack = { _, type, event, userInfo in
        guard let userInfo = unsafe userInfo else {
            return unsafe Unmanaged.passUnretained(event)
        }
        let tap = unsafe Unmanaged<HSInputTap>.fromOpaque(userInfo).takeUnretainedValue()
        return unsafe tap.handle(type: type, event: event)
    }

    /// Turn one tapped event into the object the callback gets, call the callback, and return
    /// the event to pass it on or nil to consume it. Internal, so tests can deliver an event
    /// without a running tap.
    func handle(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        // macOS disables a tap that runs slowly, and one the user out-types
        // (tapDisabledByUserInput, e.g. mashing keys in a panic). A tap that is not re-enabled
        // is silently dead: anything riding it, such as the way out of a mode that forwards
        // every key to another Mac, stops working. Both events are delivered whatever the mask.
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tapPort { CGEvent.tapEnable(tap: tapPort, enable: true) }
            return unsafe Unmanaged.passUnretained(event)
        }
        let flags = event.flags
        var mods: [String] = []
        if flags.contains(.maskShift) { mods.append("shift") }
        if flags.contains(.maskControl) { mods.append("ctrl") }
        if flags.contains(.maskCommand) { mods.append("cmd") }
        if flags.contains(.maskAlternate) { mods.append("opt") }

        // NSEvent-layer types (no CGEventType case): media keys and trackpad gestures. They are
        // read through NSEvent(cgEvent:), because the CGEvent field accessors don't cover them.
        switch UInt(type.rawValue) {
        case NSEvent.EventType.systemDefined.rawValue:
            return unsafe dispatch(Self.systemDefinedJSEvent(event: event, modifiers: mods), typeName: "systemDefined", event: event)
        case NSEvent.EventType.gesture.rawValue:
            // Every trackpad gesture frame has CG type 29. Only a pinch is delivered: its
            // bridged NSEvent type is .magnify. Other gesture frames pass through.
            guard let nsEvent = NSEvent(cgEvent: event), nsEvent.type == .magnify else {
                return unsafe Unmanaged.passUnretained(event)
            }
            return unsafe dispatch(Self.magnifyJSEvent(nsEvent, modifiers: mods), typeName: "magnify", event: event)
        default:
            break
        }

        let typeName: String
        switch type {
        case .keyDown:           typeName = "keyDown"
        case .keyUp:             typeName = "keyUp"
        case .flagsChanged:      typeName = "flagsChanged"
        case .mouseMoved:        typeName = "mouseMoved"
        case .leftMouseDown:     typeName = "leftMouseDown"
        case .leftMouseUp:       typeName = "leftMouseUp"
        case .rightMouseDown:    typeName = "rightMouseDown"
        case .rightMouseUp:      typeName = "rightMouseUp"
        case .otherMouseDown:    typeName = "otherMouseDown"
        case .otherMouseUp:      typeName = "otherMouseUp"
        case .leftMouseDragged:  typeName = "leftMouseDragged"
        case .rightMouseDragged: typeName = "rightMouseDragged"
        case .otherMouseDragged: typeName = "otherMouseDragged"
        case .scrollWheel:       typeName = "scrollWheel"
        default:                 typeName = "other"
        }

        let jsEvent: [String: Any]

        switch type {
        case .mouseMoved, .leftMouseDown, .leftMouseUp,
             .rightMouseDown, .rightMouseUp,
             .otherMouseDown, .otherMouseUp,
             .leftMouseDragged, .rightMouseDragged, .otherMouseDragged:
            let loc = event.location
            jsEvent = [
                "type": typeName,
                "modifiers": mods,
                "x": loc.x,
                "y": loc.y,
                "dx": Int(event.getIntegerValueField(.mouseEventDeltaX)),
                "dy": Int(event.getIntegerValueField(.mouseEventDeltaY)),
            ]

        case .scrollWheel:
            let loc = event.location
            jsEvent = [
                "type": typeName,
                "modifiers": mods,
                "x": loc.x,
                "y": loc.y,
                "scrollDy": Int(event.getIntegerValueField(.scrollWheelEventDeltaAxis1)),
            ]

        default:
            // Keyboard, flagsChanged and anything else
            let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
            var chars = ""
            let maxLen = 4
            var actualLen = 0
            var buf = [UniChar](repeating: 0, count: maxLen)
            unsafe event.keyboardGetUnicodeString(maxStringLength: maxLen, actualStringLength: &actualLen, unicodeString: &buf)
            if actualLen > 0 {
                chars = unsafe String(utf16CodeUnits: buf, count: min(actualLen, maxLen))
            }
            jsEvent = [
                "type": typeName,
                "keyCode": Int(keyCode),
                "characters": chars,
                "modifiers": mods,
                "isRepeat": event.getIntegerValueField(.keyboardEventAutorepeat) != 0,
            ]
        }

        return unsafe dispatch(jsEvent, typeName: typeName, event: event)
    }

    /// Deliver an event object to the callback. The callback consumes the event by returning true.
    private func dispatch(_ jsEvent: [String: Any], typeName: String, event: CGEvent) -> Unmanaged<CGEvent>? {
        let result = callback?.value?.callSafely(withArguments: [jsEvent], context: "hs.inputtap \(typeName)")
        let consume = result?.toBool() ?? false
        return consume ? nil : unsafe Unmanaged.passUnretained(event)
    }

    /// NSSystemDefined (type 14). Subtype 8 is NX_SUBTYPE_AUX_CONTROL_BUTTONS: the media keys
    /// (brightness, volume, play/pause and so on). data1 packs the NX key code in the high word,
    /// and the key state (0x0A down, 0x0B up) and the repeat flag in the low word. Other subtypes
    /// (e.g. 7, aux mouse buttons) are delivered with only `type`, `subtype` and `modifiers`.
    private static func systemDefinedJSEvent(event: CGEvent, modifiers: [String]) -> [String: Any] {
        var js: [String: Any] = ["type": "systemDefined", "modifiers": modifiers]
        guard let nsEvent = NSEvent(cgEvent: event) else { return js }
        let subtype = Int(nsEvent.subtype.rawValue)
        js["subtype"] = subtype
        if subtype == 8 {
            let data1 = nsEvent.data1
            let keyFlags = data1 & 0x0000_FFFF
            js["nxKeyCode"] = (data1 & 0xFFFF_0000) >> 16
            js["down"] = ((keyFlags & 0xFF00) >> 8) == 0x0A
            js["isRepeat"] = (keyFlags & 0x1) != 0
        }
        return js
    }

    /// A pinch frame. `magnification` is the frame's scale change (positive when the fingers
    /// move apart; sum it for the total, see `NSEvent.magnification`). `phase` comes from the
    /// gesture's touches, because `NSEvent.phase` is unreliable for tapped gesture events.
    private static func magnifyJSEvent(_ nsEvent: NSEvent, modifiers: [String]) -> [String: Any] {
        [
            "type": "magnify",
            "modifiers": modifiers,
            "magnification": Double(nsEvent.magnification),
            "phase": touchPhase(nsEvent.touches(matching: .any, in: nil)),
        ]
    }

    /// One phase for a gesture's set of touches. The end comes first: with no touch left, or
    /// every touch lifted, the gesture has ended, so the consumer always sees an end. A finger
    /// that has just landed begins it. Anything else is a change.
    static func touchPhase(_ touches: Set<NSTouch>) -> String {
        touchPhase(touches.map(\.phase))
    }

    static func touchPhase(_ phases: [NSTouch.Phase]) -> String {
        if phases.isEmpty { return "ended" }
        var anyBegan = false
        var allEnded = true
        for phase in phases {
            switch phase {
            case .began: anyBegan = true; allEnded = false
            case .ended, .cancelled: break
            default: allEnded = false
            }
        }
        if allEnded { return "ended" }
        if anyBegan { return "began" }
        return "changed"
    }
}

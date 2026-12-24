//
//  HSInputTapIntegrationTests.swift
//  Hammerspoon 2Tests
//
//  Fork-only. Tests for hs.inputtap, the fork's own event tap and input synthesis.
//
//  Nothing in `HSInputTapIntegrationTests` reaches the real event stream or needs a permission:
//  synthesis goes to a recording dispatcher, tapped events are handed to a tap directly, and a
//  tap that has to count as running is given a plain Mach port. The tests that create a real
//  event tap are in `HSInputTapLiveTests`, which needs the Accessibility permission.
//

import AppKit
import CoreGraphics
import Foundation
import IOKit.hidsystem
import JavaScriptCore
import Synchronization
import Testing
@testable import Hammerspoon_2

// MARK: - Helpers

nonisolated private enum RecordedAction: Equatable, Sendable {
    case post(tap: CGEventTapLocation, type: CGEventType, keyCode: CGKeyCode, flags: CGEventFlags)
    case sleep(useconds_t)
}

/// Stands in for the real event stream: records what would have been posted, and how long the
/// code would have slept, without posting or sleeping.
nonisolated private final class InputRecorder: Sendable {
    private struct State: Sendable {
        var actions: [RecordedAction] = []
        var postedOnMainThread = false
    }

    private let state = Mutex(State())

    var actions: [RecordedAction] { state.withLock { $0.actions } }
    var postedOnMainThread: Bool { state.withLock { $0.postedOnMainThread } }

    func append(_ action: RecordedAction, isMainThread: Bool = false) {
        state.withLock { state in
            state.actions.append(action)
            if isMainThread { state.postedOnMainThread = true }
        }
    }

    func makeDispatcher(
        onPost: (@Sendable (CGEvent, CGEventTapLocation) -> Void)? = nil,
        onSleep: (@Sendable (useconds_t) -> Void)? = nil,
        onWait: (@Sendable (useconds_t, HSInputTapModule.ChordToken) -> Void)? = nil,
        makeEvent: (@Sendable (HSInputTapModule.SyntheticKeyEvent, CGEventSource?) -> CGEvent?)? = nil
    ) -> HSInputTapModule.ChordDispatcher {
        let waitClosure: (@Sendable (useconds_t, HSInputTapModule.ChordToken) -> Void)?
        if let onWait {
            waitClosure = { [weak self] microseconds, token in
                self?.append(.sleep(microseconds))
                onWait(microseconds, token)
            }
        } else {
            waitClosure = nil
        }

        return HSInputTapModule.ChordDispatcher(
            post: { [weak self] event, tap in
                let action = RecordedAction.post(
                    tap: tap,
                    type: event.type,
                    keyCode: CGKeyCode(event.getIntegerValueField(.keyboardEventKeycode)),
                    flags: event.flags
                )
                self?.append(action, isMainThread: Thread.isMainThread)
                onPost?(event, tap)
            },
            sleep: { [weak self] microseconds in
                self?.append(.sleep(microseconds))
                onSleep?(microseconds)
            },
            wait: waitClosure,
            makeEvent: makeEvent ?? HSInputTapModule.buildChordCGEvent
        )
    }
}

/// A Mach port that is not an event tap, so a tap can count as running in a test host that has
/// no Accessibility permission. Nothing is ever delivered on it.
@MainActor private func makeInertPort() -> CFMachPort? {
    unsafe CFMachPortCreate(nil, { _, _, _, _ in }, nil, nil)
}

/// Parks a chord until it is cancelled. Bounded, so that a module that fails to cancel fails
/// its test instead of hanging the run.
nonisolated private func holdUntilCancelled(_ token: HSInputTapModule.ChordToken) {
    _ = token.wait(microseconds: 5_000_000)
}

nonisolated private let altBits = CGEventFlags(rawValue: CGEventFlags.maskAlternate.rawValue | UInt64(NX_DEVICELALTKEYMASK))
nonisolated private let cmdBits = CGEventFlags(rawValue: CGEventFlags.maskCommand.rawValue | UInt64(NX_DEVICELCMDKEYMASK))
nonisolated private let nonCoalesced = CGEventFlags.maskNonCoalesced

/// alt+cmd+9 with a 10 ms hold, cut short during the hold: the three presses, then 9, cmd and
/// alt released with no gap.
nonisolated private let altCmd9CancelledInHold: [RecordedAction] = [
    .post(tap: .cghidEventTap, type: .flagsChanged, keyCode: 58, flags: [nonCoalesced, altBits]),
    .sleep(5_000),
    .post(tap: .cghidEventTap, type: .flagsChanged, keyCode: 55, flags: [nonCoalesced, altBits, cmdBits]),
    .sleep(5_000),
    .post(tap: .cghidEventTap, type: .keyDown, keyCode: 25, flags: [nonCoalesced, altBits, cmdBits]),
    .sleep(10_000),
    .post(tap: .cghidEventTap, type: .keyUp, keyCode: 25, flags: [nonCoalesced, altBits, cmdBits]),
    .post(tap: .cghidEventTap, type: .flagsChanged, keyCode: 55, flags: [nonCoalesced, altBits]),
    .post(tap: .cghidEventTap, type: .flagsChanged, keyCode: 58, flags: [nonCoalesced]),
]

/// alt+cmd+9 with a 10 ms hold, posted in full.
nonisolated private let altCmd9Complete: [RecordedAction] = [
    .post(tap: .cghidEventTap, type: .flagsChanged, keyCode: 58, flags: [nonCoalesced, altBits]),
    .sleep(5_000),
    .post(tap: .cghidEventTap, type: .flagsChanged, keyCode: 55, flags: [nonCoalesced, altBits, cmdBits]),
    .sleep(5_000),
    .post(tap: .cghidEventTap, type: .keyDown, keyCode: 25, flags: [nonCoalesced, altBits, cmdBits]),
    .sleep(10_000),
    .post(tap: .cghidEventTap, type: .keyUp, keyCode: 25, flags: [nonCoalesced, altBits, cmdBits]),
    .sleep(5_000),
    .post(tap: .cghidEventTap, type: .flagsChanged, keyCode: 55, flags: [nonCoalesced, altBits]),
    .sleep(5_000),
    .post(tap: .cghidEventTap, type: .flagsChanged, keyCode: 58, flags: [nonCoalesced]),
]

// MARK: - Tests that touch nothing outside the process

@Suite("hs.inputtap tests", .serialized)
struct HSInputTapIntegrationTests {
    /// A harness whose module drops whatever it is asked to post. No harness in this suite has
    /// the real dispatcher, so no test here can reach the real event stream, whatever it calls.
    private func makeHarness() -> JSTestHarness {
        let harness = JSTestHarness()
        harness.loadModule(HSInputTapModule.self, as: "inputtap")
        guard let module = harness.evalValue("hs.inputtap")?.toObjectOf(HSInputTapModule.self) as? HSInputTapModule else {
            // Stopping the run is the safe outcome: a test must not go on with the real dispatcher
            preconditionFailure("hs.inputtap did not load, so its dispatcher could not be replaced")
        }
        module.chordDispatcher = HSInputTapModule.ChordDispatcher(post: { _, _ in }, sleep: { _ in })
        return harness
    }

    /// A harness whose module posts to a recorder, never to the real event stream
    private func makeRecordingHarness(
        onPost: (@Sendable (CGEvent, CGEventTapLocation) -> Void)? = nil,
        onSleep: (@Sendable (useconds_t) -> Void)? = nil,
        onWait: (@Sendable (useconds_t, HSInputTapModule.ChordToken) -> Void)? = nil,
        makeEvent: (@Sendable (HSInputTapModule.SyntheticKeyEvent, CGEventSource?) -> CGEvent?)? = nil
    ) throws -> (harness: JSTestHarness, module: HSInputTapModule, recorder: InputRecorder) {
        let harness = makeHarness()
        let module = try #require(harness.evalValue("hs.inputtap")?.toObjectOf(HSInputTapModule.self) as? HSInputTapModule)
        let recorder = InputRecorder()
        module.chordDispatcher = recorder.makeDispatcher(onPost: onPost, onSleep: onSleep, onWait: onWait, makeEvent: makeEvent)
        return (harness, module, recorder)
    }

    /// The Swift tap behind the JS global `tap`
    private func tap(in harness: JSTestHarness, named name: String = "tap") throws -> HSInputTap {
        try #require(harness.evalValue(name)?.toObjectOf(HSInputTap.self) as? HSInputTap)
    }

    /// Hands `event` to a tap as the window server would, and says whether the tap consumed it
    private func deliver(_ event: CGEvent, as type: CGEventType? = nil, to tap: HSInputTap) -> Bool {
        unsafe tap.handle(type: type ?? event.type, event: event) == nil
    }

    // MARK: API shape

    @Test("The module is registered on hs beside upstream's hs.eventtap, which is untouched")
    func testRegistration() {
        let harness = JSTestHarness()
        harness.loadModuleRoot()
        #expect(harness.evalTypeOf("hs.inputtap") == "object")
        for member in ["make", "makeKeyEventWithCode", "keyStroke", "chordStroke", "scrollWheel", "leftClick"] {
            #expect(harness.evalTypeOf("hs.inputtap.\(member)") == "function", "hs.inputtap.\(member)")
        }
        harness.expectTrue("hs.inputtap === hs.inputtap")
        #expect(harness.evalString("String(hs.inputtap)") == "<hs.inputtap: 0 running taps>")
        // Upstream's module keeps its own contract under its own name
        #expect(harness.evalTypeOf("hs.eventtap.addWatcher") == "function")
        #expect(harness.evalTypeOf("hs.eventtap.make") == "undefined")
        #expect(harness.evalTypeOf("hs.eventtap.chordStroke") == "undefined")
        #expect(!harness.hasException)
    }

    @Test("Members the fork dropped are not exported")
    func testDroppedMembersAreAbsent() {
        let harness = makeHarness()
        for member in ["new", "typeText"] {
            #expect(harness.evalTypeOf("hs.inputtap.\(member)") == "undefined", "hs.inputtap.\(member)")
        }
        harness.eval("var tap = hs.inputtap.make(['keyDown'], () => false)")
        #expect(harness.evalTypeOf("tap.isRunning") == "undefined")
        harness.eval("var key = hs.inputtap.makeKeyEventWithCode(105, true, [])")
        for member in ["code", "keyCode", "rawFlags"] {
            #expect(harness.evalTypeOf("key.\(member)") == "undefined", "event.\(member)")
        }
        #expect(!harness.hasException)
    }

    @Test("make() returns a stopped tap with start() and stop()")
    func testMake() throws {
        let harness = makeHarness()
        harness.eval("var tap = hs.inputtap.make(['keyDown'], () => false)")
        #expect(harness.evalTypeOf("tap") == "object")
        #expect(harness.evalTypeOf("tap.start") == "function")
        #expect(harness.evalTypeOf("tap.stop") == "function")
        #expect(harness.evalString("tap.typeName") == "HSInputTap")
        #expect(harness.evalString("String(tap)") == "<HSInputTap: stopped>")
        #expect(try tap(in: harness).isRunning == false)
        // The classes are reachable only through the module, not as globals
        #expect(harness.evalTypeOf("HSInputTap") == "undefined")
        #expect(harness.evalTypeOf("HSInputTapEvent") == "undefined")
        #expect(!harness.hasException)
    }

    @Test("make() taps exactly the event types named, and ignores names it does not know")
    func testMakeEventTypes() throws {
        let harness = makeHarness()
        func mask(_ types: String) throws -> CGEventMask {
            harness.eval("var typed = hs.inputtap.make(\(types), () => false)")
            return try tap(in: harness, named: "typed").eventMask
        }
        // The CGEventType (or, for the last two, NSEvent.EventType) raw value behind each name
        let types: [(name: String, rawValue: UInt64)] = [
            ("keyDown", 10), ("keyUp", 11), ("flagsChanged", 12), ("mouseMoved", 5),
            ("leftMouseDown", 1), ("leftMouseUp", 2), ("rightMouseDown", 3), ("rightMouseUp", 4),
            ("otherMouseDown", 25), ("otherMouseUp", 26),
            ("leftMouseDragged", 6), ("rightMouseDragged", 7), ("otherMouseDragged", 27),
            ("scrollWheel", 22), ("systemDefined", 14), ("magnify", 29),
        ]
        for type in types {
            #expect(try mask("['\(type.name)']") == 1 << type.rawValue, "type '\(type.name)'")
        }
        #expect(try mask("['keyDown', 'mouseMoved', 'scrollWheel']") == (1 << 10) | (1 << 5) | (1 << 22))
        // 'gesture' was dropped from the fork's module; names are case sensitive
        for unknown in ["gesture", "noSuchType", "keydown"] {
            #expect(try mask("['\(unknown)']") == 0, "type '\(unknown)'")
        }
        #expect(try mask("['noSuchType', 'keyUp']") == 1 << 11)
        #expect(try mask("[]") == 0)
        #expect(!harness.hasException)
    }

    @Test("stop() on a tap that never started does nothing, and the tap still starts afterwards")
    func testStopBeforeStart() throws {
        let harness = makeHarness()
        harness.eval("var tap = hs.inputtap.make(['keyDown'], () => false); tap.stop(); tap.stop()")
        #expect(!harness.hasException)
        let tap = try self.tap(in: harness)
        #expect(tap.isRunning == false)

        tap.makePort = { _ in makeInertPort() }
        #expect(harness.evalBool("tap.start()") == true)
        harness.eval("tap.stop()")
        #expect(tap.isRunning == false)
    }

    // MARK: Argument validation

    @Test("make, keyStroke, chordStroke and leftClick throw on wrong-typed arguments, and leave JavaScript usable")
    func testArgumentValidation() throws {
        let (harness, _, recorder) = try makeRecordingHarness()
        let result = harness.eval("""
        (function() {
            function throwsNaming(call, method, parameter) {
                try { call(); return false; }
                catch (e) { return (e instanceof Error) && e.message.includes(method) && e.message.includes(parameter); }
            }
            var checks = [
                throwsNaming(function() { hs.inputtap.make('keyDown', function() { return false; }); }, 'hs.inputtap.make', 'eventTypes'),
                throwsNaming(function() { hs.inputtap.make(['keyDown', 3], function() { return false; }); }, 'hs.inputtap.make', 'eventTypes'),
                throwsNaming(function() { hs.inputtap.make(['keyDown'], 'not a function'); }, 'hs.inputtap.make', 'callback'),
                throwsNaming(function() { hs.inputtap.make(['keyDown']); }, 'hs.inputtap.make', 'callback'),
                throwsNaming(function() { hs.inputtap.keyStroke('cmd', 'a', 0); }, 'hs.inputtap.keyStroke', 'mods'),
                throwsNaming(function() { hs.inputtap.leftClick({ x: 'bad', y: 10 }); }, 'hs.inputtap.leftClick', 'point'),
                throwsNaming(function() { hs.inputtap.leftClick('not-a-point'); }, 'hs.inputtap.leftClick', 'point'),
            ];
            ['cmd', 123, null, undefined, {}, ['cmd', 42]].forEach(function(mods) {
                checks.push(throwsNaming(function() { hs.inputtap.chordStroke(mods, '9', 0); }, 'hs.inputtap.chordStroke', 'mods'));
            });
            // Valid calls still work after the caught errors
            checks.push(typeof hs.inputtap.make(['keyDown'], function() { return false; }) === 'object');
            return checks.indexOf(false);
        })()
        """)
        HSInputTapModule.drainPostQueue()
        #expect(!harness.hasException)
        #expect(result as? Int == -1, "check \(String(describing: result)) did not throw as expected")
        #expect(recorder.actions.isEmpty)
    }

    @Test("An unknown key name posts nothing and does not throw")
    func testUnknownKey() throws {
        let (harness, _, recorder) = try makeRecordingHarness()
        harness.eval("""
            hs.inputtap.keyStroke(['cmd'], 'not_a_real_key', 0);
            hs.inputtap.chordStroke(['alt', 'cmd'], 'not_a_real_key', 0);
            hs.inputtap.chordStroke([], 'not_a_real_key', 0);
            """)
        HSInputTapModule.drainPostQueue()
        #expect(!harness.hasException)
        #expect(recorder.actions.isEmpty)
    }

    @Test("leftClick ignores a point without finite x and y, without throwing or posting")
    func testLeftClickValidation() throws {
        let (harness, _, recorder) = try makeRecordingHarness()
        harness.eval("""
            hs.inputtap.leftClick({})                  // no x or y
            hs.inputtap.leftClick({ x: 10 })           // no y
            hs.inputtap.leftClick({ x: NaN, y: 5 })    // not finite
            hs.inputtap.leftClick({ x: 5, y: Infinity })
            hs.inputtap.leftClick({ x: NaN, y: 5, extra: undefined })
            """)
        #expect(!harness.hasException)
        #expect(recorder.actions.isEmpty)
    }

    // MARK: Event objects made by makeKeyEventWithCode

    @Test("makeKeyEventWithCode builds key-down and key-up events with the flags asked for")
    func testMakeKeyEventWithCode() throws {
        let (harness, module, _) = try makeRecordingHarness()
        let source = try #require(CGEventSource(stateID: .privateState))
        let heldShift: CGEventFlags = [.maskShift, CGEventFlags(rawValue: UInt64(NX_DEVICELSHIFTKEYMASK))]
        module.makeKeyboardEvent = { code, isDown in
            let event = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: isDown)
            event?.flags = heldShift
            return event
        }
        harness.eval("""
            var down = hs.inputtap.makeKeyEventWithCode(105, true, ['cmd', 'ctrl', 'option', 'shift', 'fn']);
            var up = hs.inputtap.makeKeyEventWithCode(105, false, []);
            var inherited = hs.inputtap.makeKeyEventWithCode(105, true);
            var inheritedNull = hs.inputtap.makeKeyEventWithCode(105, true, null);
            """)
        #expect(!harness.hasException)
        #expect(harness.evalTypeOf("down.post") == "function")
        #expect(harness.evalString("down.typeName") == "HSInputTapEvent")
        #expect(harness.evalString("String(down)") == "<HSInputTapEvent: keyDown 105>")
        #expect(harness.evalString("String(up)") == "<HSInputTapEvent: keyUp 105>")

        func event(_ name: String) throws -> CGEvent {
            try #require(harness.evalValue(name)?.toObjectOf(HSInputTapEvent.self) as? HSInputTapEvent).cgEvent
        }
        let modifiers: CGEventFlags = [.maskCommand, .maskControl, .maskAlternate, .maskShift, .maskSecondaryFn]
        let mask = modifiers.union([.maskAlphaShift, heldShift])

        let down = try event("down")
        #expect(down.type == .keyDown)
        #expect(down.getIntegerValueField(.keyboardEventKeycode) == 105)
        #expect(down.flags.intersection(mask) == modifiers)

        let up = try event("up")
        #expect(up.type == .keyUp)
        #expect(up.getIntegerValueField(.keyboardEventKeycode) == 105)
        #expect(up.flags.intersection(mask) == [])

        // No modifier list, or null, keeps the state the event was made with
        #expect(try event("inherited").flags.intersection(mask) == heldShift)
        #expect(try event("inheritedNull").flags.intersection(mask) == heldShift)
    }

    @Test("makeKeyEventWithCode returns null when the event cannot be made")
    func testMakeKeyEventWithCodeFailure() throws {
        let (harness, module, _) = try makeRecordingHarness()
        module.makeKeyboardEvent = { _, _ in nil }
        harness.expectTrue("hs.inputtap.makeKeyEventWithCode(105, true, []) === null")
        #expect(!harness.hasException)
    }

    @Test("makeKeyEventWithCode rejects invalid arguments and leaves JavaScript usable")
    func testMakeKeyEventWithCodeValidation() {
        let harness = makeHarness()
        harness.expectTrue("""
            (() => {
                const make = hs.inputtap.makeKeyEventWithCode.bind(hs.inputtap);
                const throwsNaming = (parameter, args) => {
                    try {
                        make(...args);
                        return false;
                    } catch (e) {
                        return e instanceof Error &&
                            e.message.includes('hs.inputtap.makeKeyEventWithCode') &&
                            e.message.includes(parameter);
                    }
                };
                return ['105', true, null, undefined, {}, Symbol(), NaN, Infinity, -1, 105.5, 65536]
                    .every(code => throwsNaming('keyCode', [code, true])) &&
                    throwsNaming('isDown', [105, 1]) &&
                    ['cmd', 123, {}, ['cmd', 42], ['invalid'], ['capslock'], ['opt'], Array(1)]
                    .every(mods => throwsNaming('mods', [105, true, mods])) &&
                    typeof make(105, true, null).post === 'function';
            })()
            """)
        #expect(!harness.hasException)
    }

    // MARK: Tapped events: the object the callback gets, and consuming

    /// A tap whose callback stores each event as JSON in `seen` and returns `verdict`
    private func makeCapturingTap(in harness: JSTestHarness, types: String = "['keyDown']") throws -> HSInputTap {
        harness.eval("""
            var seen = [];
            var verdict = false;
            var tap = hs.inputtap.make(\(types), function(e) { seen.push(JSON.stringify(e)); return verdict; });
            """)
        return try tap(in: harness)
    }

    /// The last event the capturing tap saw, as a dictionary
    private func lastSeen(_ harness: JSTestHarness) throws -> [String: Any] {
        let json = try #require(harness.evalString("seen[seen.length - 1]"))
        return try #require(try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
    }

    @Test("A key event reaches the callback as a plain object with the fork's field names")
    func testKeyEventObject() throws {
        let harness = makeHarness()
        let tap = try makeCapturingTap(in: harness)
        let source = try #require(CGEventSource(stateID: .privateState))

        let down = try #require(CGEvent(keyboardEventSource: source, virtualKey: 9, keyDown: true))
        down.flags = [.maskAlternate, .maskCommand, .maskShift, .maskControl]
        let typed = Array("v".utf16)
        unsafe down.keyboardSetUnicodeString(stringLength: typed.count, unicodeString: typed)
        down.setIntegerValueField(.keyboardEventAutorepeat, value: 1)
        #expect(deliver(down, to: tap) == false)

        var seen = try lastSeen(harness)
        #expect(Set(seen.keys) == ["type", "keyCode", "characters", "modifiers", "isRepeat"])
        #expect(seen["type"] as? String == "keyDown")
        #expect(seen["keyCode"] as? Int == 9)
        #expect(seen["characters"] as? String == "v")
        // Always in this order, and option is 'opt'
        #expect(seen["modifiers"] as? [String] == ["shift", "ctrl", "cmd", "opt"])
        #expect(seen["isRepeat"] as? Bool == true)
        harness.expectTrue("JSON.parse(seen[0]).isRepeat === true")

        let up = try #require(CGEvent(keyboardEventSource: source, virtualKey: 53, keyDown: false))
        up.flags = []
        #expect(deliver(up, to: tap) == false)
        seen = try lastSeen(harness)
        #expect(seen["type"] as? String == "keyUp")
        #expect(seen["keyCode"] as? Int == 53)
        #expect(seen["modifiers"] as? [String] == [])
        harness.expectTrue("JSON.parse(seen[1]).isRepeat === false")

        let shift = try #require(CGEvent(keyboardEventSource: source, virtualKey: 56, keyDown: true))
        shift.type = .flagsChanged
        shift.flags = [.maskShift]
        #expect(deliver(shift, to: tap) == false)
        seen = try lastSeen(harness)
        #expect(seen["type"] as? String == "flagsChanged")
        #expect(seen["keyCode"] as? Int == 56)
        #expect(seen["modifiers"] as? [String] == ["shift"])
        #expect(!harness.hasException)
    }

    @Test("A mouse event carries its position and its movement", arguments: [
        (CGEventType.mouseMoved, "mouseMoved"),
        (.leftMouseDown, "leftMouseDown"), (.leftMouseUp, "leftMouseUp"),
        (.rightMouseDown, "rightMouseDown"), (.rightMouseUp, "rightMouseUp"),
        (.otherMouseDown, "otherMouseDown"), (.otherMouseUp, "otherMouseUp"),
        (.leftMouseDragged, "leftMouseDragged"), (.rightMouseDragged, "rightMouseDragged"),
        (.otherMouseDragged, "otherMouseDragged"),
    ])
    func testMouseEventObject(type: CGEventType, name: String) throws {
        let harness = makeHarness()
        let tap = try makeCapturingTap(in: harness, types: "['\(name)']")
        let source = try #require(CGEventSource(stateID: .privateState))
        let event = try #require(CGEvent(mouseEventSource: source, mouseType: type,
                                         mouseCursorPosition: CGPoint(x: 321.5, y: 654.25), mouseButton: .left))
        event.flags = [.maskCommand]
        event.setIntegerValueField(.mouseEventDeltaX, value: -7)
        event.setIntegerValueField(.mouseEventDeltaY, value: 12)
        #expect(deliver(event, to: tap) == false)

        let seen = try lastSeen(harness)
        #expect(Set(seen.keys) == ["type", "modifiers", "x", "y", "dx", "dy"])
        #expect(seen["type"] as? String == name)
        #expect(seen["modifiers"] as? [String] == ["cmd"])
        #expect(seen["x"] as? Double == 321.5)
        #expect(seen["y"] as? Double == 654.25)
        #expect(seen["dx"] as? Int == -7)
        #expect(seen["dy"] as? Int == 12)
        #expect(!harness.hasException)
    }

    @Test("A scroll event carries its position and its vertical line count")
    func testScrollEventObject() throws {
        let harness = makeHarness()
        let tap = try makeCapturingTap(in: harness, types: "['scrollWheel']")
        let source = try #require(CGEventSource(stateID: .privateState))
        let event = try #require(CGEvent(scrollWheelEvent2Source: source, units: .line, wheelCount: 2,
                                         wheel1: -3, wheel2: 5, wheel3: 0))
        event.location = CGPoint(x: 40, y: 50)
        event.flags = []
        #expect(deliver(event, to: tap) == false)

        let seen = try lastSeen(harness)
        #expect(Set(seen.keys) == ["type", "modifiers", "x", "y", "scrollDy"])
        #expect(seen["type"] as? String == "scrollWheel")
        #expect(seen["x"] as? Double == 40)
        #expect(seen["y"] as? Double == 50)
        #expect(seen["scrollDy"] as? Int == -3)
        #expect(!harness.hasException)
    }

    @Test("A media key reaches the callback with its NX key code, state and repeat flag",
          arguments: [(true, false), (false, false), (true, true)])
    func testSystemDefinedEventObject(isDown: Bool, isRepeat: Bool) throws {
        let harness = makeHarness()
        let tap = try makeCapturingTap(in: harness, types: "['systemDefined']")
        let nxKeyCode = 16 // NX_KEYTYPE_PLAY
        let data1 = (nxKeyCode << 16) | ((isDown ? 0x0A : 0x0B) << 8) | (isRepeat ? 1 : 0)
        let nsEvent = try #require(NSEvent.otherEvent(with: .systemDefined, location: .zero, modifierFlags: [],
                                                      timestamp: 0, windowNumber: 0, context: nil,
                                                      subtype: 8, data1: data1, data2: -1))
        let event = try #require(nsEvent.cgEvent)
        let systemDefined = try #require(CGEventType(rawValue: UInt32(NSEvent.EventType.systemDefined.rawValue)))
        #expect(deliver(event, as: systemDefined, to: tap) == false)

        let seen = try lastSeen(harness)
        #expect(Set(seen.keys) == ["type", "modifiers", "subtype", "nxKeyCode", "down", "isRepeat"])
        #expect(seen["type"] as? String == "systemDefined")
        #expect(seen["subtype"] as? Int == 8)
        #expect(seen["nxKeyCode"] as? Int == nxKeyCode)
        harness.expectTrue("JSON.parse(seen[0]).down === \(isDown)")
        harness.expectTrue("JSON.parse(seen[0]).isRepeat === \(isRepeat)")
        #expect(!harness.hasException)
    }

    @Test("A system-defined event that is not a media key carries only its subtype")
    func testSystemDefinedOtherSubtype() throws {
        let harness = makeHarness()
        let tap = try makeCapturingTap(in: harness, types: "['systemDefined']")
        let nsEvent = try #require(NSEvent.otherEvent(with: .systemDefined, location: .zero, modifierFlags: [],
                                                      timestamp: 0, windowNumber: 0, context: nil,
                                                      subtype: 7, data1: 1, data2: 1))
        let event = try #require(nsEvent.cgEvent)
        let systemDefined = try #require(CGEventType(rawValue: UInt32(NSEvent.EventType.systemDefined.rawValue)))
        #expect(deliver(event, as: systemDefined, to: tap) == false)

        let seen = try lastSeen(harness)
        #expect(Set(seen.keys) == ["type", "modifiers", "subtype"])
        #expect(seen["subtype"] as? Int == 7)
    }

    @Test("A gesture frame that is not a pinch passes through without reaching the callback")
    func testNonPinchGesturePassesThrough() throws {
        let harness = makeHarness()
        let tap = try makeCapturingTap(in: harness, types: "['magnify']")
        harness.eval("verdict = true")
        let source = try #require(CGEventSource(stateID: .privateState))
        // Any event that is not a pinch: only the CG type says "gesture"
        let event = try #require(CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: true))
        let gesture = try #require(CGEventType(rawValue: UInt32(NSEvent.EventType.gesture.rawValue)))
        #expect(deliver(event, as: gesture, to: tap) == false)
        #expect(harness.evalInt("seen.length") == 0)
    }

    @Test("A pinch's phase comes from its touches: ended when none is left down, began when one has just landed")
    func testTouchPhase() {
        #expect(HSInputTap.touchPhase([NSTouch.Phase]()) == "ended")
        #expect(HSInputTap.touchPhase([.ended, .cancelled]) == "ended")
        #expect(HSInputTap.touchPhase([.began, .moved]) == "began")
        #expect(HSInputTap.touchPhase([.began, .ended]) == "began")
        #expect(HSInputTap.touchPhase([.moved, .stationary]) == "changed")
        #expect(HSInputTap.touchPhase([.moved, .ended]) == "changed")
    }

    @Test("Returning true consumes the event; false, nothing, or an exception passes it on")
    func testConsume() throws {
        let harness = makeHarness()
        let tap = try makeCapturingTap(in: harness)
        let source = try #require(CGEventSource(stateID: .privateState))
        let event = try #require(CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: true))

        harness.eval("verdict = true")
        #expect(deliver(event, to: tap) == true)
        harness.eval("verdict = false")
        #expect(deliver(event, to: tap) == false)
        harness.eval("verdict = undefined")
        #expect(deliver(event, to: tap) == false)
        harness.eval("verdict = null")
        #expect(deliver(event, to: tap) == false)
        #expect(harness.evalInt("seen.length") == 4)

        harness.eval("var thrower = hs.inputtap.make(['keyDown'], function() { throw new Error('boom'); })")
        #expect(deliver(event, to: try self.tap(in: harness, named: "thrower")) == false)
    }

    @Test("A passed-on event is the event that came in")
    func testPassThroughReturnsTheSameEvent() throws {
        let harness = makeHarness()
        let tap = try makeCapturingTap(in: harness)
        let source = try #require(CGEventSource(stateID: .privateState))
        let event = try #require(CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: true))
        let passed = unsafe tap.handle(type: .keyDown, event: event)
        #expect(unsafe passed?.takeUnretainedValue() === event)
    }

    @Test("The system's tap-disabled notices pass through without reaching the callback",
          arguments: [CGEventType.tapDisabledByTimeout, .tapDisabledByUserInput])
    func testTapDisabledNotice(type: CGEventType) throws {
        let harness = makeHarness()
        let tap = try makeCapturingTap(in: harness)
        harness.eval("verdict = true")
        let source = try #require(CGEventSource(stateID: .privateState))
        let event = try #require(CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: true))
        #expect(deliver(event, as: type, to: tap) == false)
        #expect(harness.evalInt("seen.length") == 0)
    }

    // MARK: Lifetime

    @Test("A callback nothing else references is still called after garbage collection")
    func testCallbackSurvivesGC() throws {
        let harness = makeHarness()
        var calls = 0
        harness.registerCallback("tapped") { calls += 1 }
        // `void` + autoreleasepool, so eval's completion value doesn't keep the function alive
        autoreleasepool { _ = harness.eval("var tap = hs.inputtap.make(['keyDown'], function() { __test_callback('tapped'); return true }); void 0") }
        harness.collectGarbage()

        let source = try #require(CGEventSource(stateID: .privateState))
        let event = try #require(CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: true))
        #expect(deliver(event, to: try tap(in: harness)) == true)
        #expect(calls == 1)
    }

    @Test("A tap that never started is collected once JavaScript drops it, even when its callback refers to it")
    func testStoppedTapIsCollected() {
        let harness = makeHarness()
        weak var tap: HSInputTap?
        autoreleasepool {
            // The callback closes over the tap itself: tap -> callback -> closure -> tap
            harness.eval("""
                var tap = (function() {
                    const made = hs.inputtap.make(['keyDown'], function() { return made !== null });
                    return made;
                })();
                void 0
                """)
            tap = harness.evalValue("tap")?.toObjectOf(HSInputTap.self) as? HSInputTap
            harness.eval("tap = null; void 0")
        }
        #expect(tap != nil)
        harness.collectGarbage()
        #expect(tap == nil)
    }

    @Test("A started tap the script dropped survives garbage collection with its callback, and is collected once stopped")
    func testStartedTapLifetime() throws {
        let harness = makeHarness()
        var calls = 0
        harness.registerCallback("tapped") { calls += 1 }
        weak var tap: HSInputTap?
        try autoreleasepool {
            harness.eval("var tap = hs.inputtap.make(['keyDown'], function() { __test_callback('tapped'); return true }); void 0")
            let made = try self.tap(in: harness)
            made.makePort = { _ in makeInertPort() }
            tap = made
            #expect(harness.evalBool("tap.start()") == true)
            // Starting again changes nothing
            #expect(harness.evalBool("tap.start()") == true)
            #expect(harness.evalString("String(tap)") == "<HSInputTap: running>")
            #expect(harness.evalString("String(hs.inputtap)") == "<hs.inputtap: 1 running tap>")
            harness.eval("tap = null; void 0")
        }
        harness.collectGarbage()
        #expect(tap?.isRunning == true, "A started tap must not be collected")

        let source = try #require(CGEventSource(stateID: .privateState))
        let event = try #require(CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: true))
        if let tap {
            #expect(deliver(event, to: tap) == true, "Its callback must still be there to consume the event")
        }
        #expect(calls == 1)

        tap?.stop()
        #expect(tap?.isRunning == false)
        harness.collectGarbage()
        #expect(tap == nil, "A stopped tap must not be kept alive")
    }

    @Test("start() returns false, and leaves the tap stopped, when macOS refuses to create the tap")
    func testStartFailure() throws {
        let harness = makeHarness()
        harness.eval("var tap = hs.inputtap.make(['keyDown'], () => false)")
        let tap = try tap(in: harness)
        tap.makePort = { _ in nil }
        #expect(harness.evalBool("tap.start()") == false)
        #expect(tap.isRunning == false)
        #expect(!harness.hasException)
    }

    @Test("A stopped tap starts again")
    func testRestart() throws {
        let harness = makeHarness()
        harness.eval("var tap = hs.inputtap.make(['keyDown'], () => false)")
        let tap = try tap(in: harness)
        tap.makePort = { _ in makeInertPort() }
        #expect(harness.evalBool("tap.start()") == true)
        harness.eval("tap.stop()")
        #expect(tap.isRunning == false)
        #expect(harness.evalBool("tap.start()") == true)
        #expect(tap.isRunning == true)
        harness.eval("tap.stop()")
        #expect(!harness.hasException)
    }

    @Test("Module shutdown stops running taps, and a tap cannot start afterwards")
    func testShutdownStopsTaps() throws {
        let harness = makeHarness()
        harness.eval("var tap = hs.inputtap.make(['keyDown'], () => true)")
        let tap = try tap(in: harness)
        tap.makePort = { _ in makeInertPort() }
        #expect(harness.evalBool("tap.start()") == true)

        let module = try #require(harness.evalValue("hs.inputtap")?.toObjectOf(HSInputTapModule.self) as? HSInputTapModule)
        module.shutdown()
        #expect(tap.isRunning == false)
        #expect(harness.evalBool("tap.start()") == false)
        #expect(tap.isRunning == false)

        // Its callback is gone with the module, so an event that still arrives passes through
        let source = try #require(CGEventSource(stateID: .privateState))
        let event = try #require(CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: true))
        #expect(deliver(event, to: tap) == false)
    }

    @Test("Taps, running or not, are freed after a reload")
    func testNoLeakAfterReload() {
        let tracker = WeakLeakTracker()
        autoreleasepool {
            let harness = makeHarness()
            harness.eval("""
                var running = hs.inputtap.make(['keyDown'], function() { return running !== null });
                var stopped = hs.inputtap.make(['keyDown'], function() { return stopped !== null });
                var key = hs.inputtap.makeKeyEventWithCode(105, true, []);
                void 0
                """)
            if let running = harness.evalValue("running")?.toObjectOf(HSInputTap.self) as? HSInputTap {
                running.makePort = { _ in makeInertPort() }
                #expect(running.start() == true)
                tracker.track(running, name: "running tap")
            }
            if let stopped = harness.evalValue("stopped")?.toObjectOf(HSInputTap.self) as? HSInputTap {
                tracker.track(stopped, name: "stopped tap")
            }
            if let key = harness.evalValue("key")?.toObjectOf(HSInputTapEvent.self) as? HSInputTapEvent {
                tracker.track(key, name: "key event")
            }
            if let module = harness.evalValue("hs.inputtap")?.toObjectOf(HSInputTapModule.self) as? HSInputTapModule {
                tracker.track(module, name: "module")
            }
            harness.shutdownForLeakTest()
        }
        tracker.assertNoLeaks()
    }

    // MARK: keyStroke, scrollWheel, leftClick

    @Test("keyStroke posts key down, holds, and posts key up, with the modifiers as flags")
    func testKeyStroke() throws {
        let (harness, _, recorder) = try makeRecordingHarness()
        harness.eval("hs.inputtap.keyStroke(['cmd'], 'v')")
        #expect(!harness.hasException)
        #expect(recorder.actions == [
            .post(tap: .cghidEventTap, type: .keyDown, keyCode: 9, flags: .maskCommand),
            .sleep(200_000),
            .post(tap: .cghidEventTap, type: .keyUp, keyCode: 9, flags: .maskCommand),
        ])
        #expect(recorder.postedOnMainThread)
    }

    @Test("keyStroke takes its hold in microseconds, and every spelling of a modifier")
    func testKeyStrokeHoldAndModifierNames() throws {
        let (harness, _, recorder) = try makeRecordingHarness()
        harness.eval("""
            hs.inputtap.keyStroke(['command', 'control', 'opt', 'shift', 'fn'], 'escape', 10000);
            hs.inputtap.keyStroke(['ctrl', 'alt', 'option', 'nonsense'], 'RETURN', 0);
            hs.inputtap.keyStroke([], 'esc', 20000);
            """)
        #expect(!harness.hasException)
        let all: CGEventFlags = [.maskCommand, .maskControl, .maskAlternate, .maskShift, .maskSecondaryFn]
        let ctrlAlt: CGEventFlags = [.maskControl, .maskAlternate]
        #expect(recorder.actions == [
            .post(tap: .cghidEventTap, type: .keyDown, keyCode: 53, flags: all),
            .sleep(10_000),
            .post(tap: .cghidEventTap, type: .keyUp, keyCode: 53, flags: all),
            // A hold of 0 posts back to back
            .post(tap: .cghidEventTap, type: .keyDown, keyCode: 36, flags: ctrlAlt),
            .post(tap: .cghidEventTap, type: .keyUp, keyCode: 36, flags: ctrlAlt),
            .post(tap: .cghidEventTap, type: .keyDown, keyCode: 53, flags: []),
            .sleep(20_000),
            .post(tap: .cghidEventTap, type: .keyUp, keyCode: 53, flags: []),
        ])
    }

    @Test("keyStroke knows the key names the fleet's config sends")
    func testKeyNames() {
        let expected: [String: CGKeyCode] = [
            "v": 9, "c": 8, "w": 13, "9": 25,
            "delete": 51, "backspace": 51, "escape": 53, "esc": 53,
            "return": 36, "enter": 36, "tab": 48, "space": 49,
            "left": 123, "right": 124, "down": 125, "up": 126,
            "f1": 122, "f13": 105, "f14": 107, "f15": 113, "f16": 106,
            "f17": 64, "f18": 79, "f19": 80, "f20": 90,
        ]
        for (name, code) in expected {
            #expect(HSInputTapModule.keyCode(for: name) == code, "key '\(name)'")
        }
        #expect(HSInputTapModule.keyCode(for: "V") == 9)
        #expect(HSInputTapModule.keyCode(for: "not_a_real_key") == nil)
    }

    @Test("A hold is the number given, from 0 to 5 seconds; anything else is 200 ms")
    func testHoldParsing() throws {
        let harness = JSTestHarness()
        func hold(_ script: String) throws -> useconds_t {
            HSInputTapModule.parseHoldMicroseconds(try #require(harness.evalValue(script)))
        }
        #expect(try hold("undefined") == 200_000)
        #expect(try hold("null") == 200_000)
        #expect(try hold("NaN") == 200_000)
        #expect(try hold("-10") == 200_000)
        #expect(try hold("'10000'") == 200_000)
        #expect(try hold("0") == 0)
        #expect(try hold("15000") == 15_000)
        #expect(try hold("9999999") == 5_000_000)
    }

    @Test("scrollWheel posts one event in pixels by default, or in lines, located at the pointer")
    func testScrollWheel() throws {
        let posted = Mutex<[(continuous: Int64, pointY: Int64, pointX: Int64, lineY: Int64, lineX: Int64, type: CGEventType)]>([])
        let (harness, _, recorder) = try makeRecordingHarness(onPost: { event, _ in
            let entry = (
                continuous: event.getIntegerValueField(.scrollWheelEventIsContinuous),
                pointY: event.getIntegerValueField(.scrollWheelEventPointDeltaAxis1),
                pointX: event.getIntegerValueField(.scrollWheelEventPointDeltaAxis2),
                lineY: event.getIntegerValueField(.scrollWheelEventDeltaAxis1),
                lineX: event.getIntegerValueField(.scrollWheelEventDeltaAxis2),
                type: event.type
            )
            posted.withLock { $0.append(entry) }
        })
        harness.eval("""
            hs.inputtap.scrollWheel(0, -450, 'pixel')
            hs.inputtap.scrollWheel(7, 450.4)            // unit left out: pixels
            hs.inputtap.scrollWheel(0, 3, 'line')
            hs.inputtap.scrollWheel(2, -3, 'LINE')
            hs.inputtap.scrollWheel(0, 20, 'bogus')      // warns, and scrolls in pixels
            hs.inputtap.scrollWheel(NaN, NaN, 'pixel')
            hs.inputtap.scrollWheel(Infinity, -Infinity, 'pixel')
            """)
        #expect(!harness.hasException)
        #expect(recorder.actions.count == 7)
        let events = posted.withLock { $0 }
        try #require(events.count == 7)
        #expect(events.allSatisfy { $0.type == .scrollWheel })

        #expect(events[0].continuous == 1)
        #expect(events[0].pointY == -450)
        #expect(events[0].pointX == 0)
        #expect(events[1].continuous == 1)
        #expect(events[1].pointY == 450)
        #expect(events[1].pointX == 7)
        #expect(events[2].continuous == 0)
        #expect(events[2].lineY == 3)
        #expect(events[3].continuous == 0)
        #expect(events[3].lineY == -3)
        #expect(events[3].lineX == 2)
        #expect(events[4].continuous == 1)
        #expect(events[4].pointY == 20)
        // Not a number, or not finite, scrolls nowhere
        for index in [5, 6] {
            #expect(events[index].pointY == 0)
            #expect(events[index].pointX == 0)
        }
    }

    @Test("leftClick posts a single click at the point, held for 200 ms")
    func testLeftClick() throws {
        let posted = Mutex<[(type: CGEventType, location: CGPoint, clickState: Int64, button: Int64)]>([])
        let (harness, _, recorder) = try makeRecordingHarness(onPost: { event, _ in
            let entry = (
                type: event.type,
                location: event.location,
                clickState: event.getIntegerValueField(.mouseEventClickState),
                button: event.getIntegerValueField(.mouseEventButtonNumber)
            )
            posted.withLock { $0.append(entry) }
        })
        harness.eval("hs.inputtap.leftClick({ x: 800.5, y: 450 })")
        #expect(!harness.hasException)

        let events = posted.withLock { $0 }
        try #require(events.count == 2)
        #expect(events.map(\.type) == [.leftMouseDown, .leftMouseUp])
        #expect(events.allSatisfy { $0.location == CGPoint(x: 800.5, y: 450) })
        #expect(events.allSatisfy { $0.clickState == 1 })
        #expect(events.allSatisfy { $0.button == 0 })
        // The hold sits between the two posts, and they go to the HID tap
        try #require(recorder.actions.count == 3)
        #expect(recorder.actions[1] == .sleep(200_000))
        for index in [0, 2] {
            guard case .post(let tap, _, _, _) = recorder.actions[index] else {
                Issue.record("action \(index) is not a post")
                continue
            }
            #expect(tap == .cghidEventTap)
        }
    }

    // MARK: chordStroke

    @Test("chordStroke presses the left modifier keys, strokes the key and releases in reverse, off the main thread")
    func testChordStroke() throws {
        let (harness, _, recorder) = try makeRecordingHarness()
        harness.eval("hs.inputtap.chordStroke(['alt', 'cmd'], '9', 10000)")
        #expect(!harness.hasException)

        HSInputTapModule.drainPostQueue()
        #expect(recorder.postedOnMainThread == false)
        #expect(recorder.actions == altCmd9Complete)
    }

    @Test("chordStroke holds the key 200 ms when no hold is given")
    func testChordStrokeDefaultHold() throws {
        let (harness, _, recorder) = try makeRecordingHarness()
        harness.eval("hs.inputtap.chordStroke(['shift'], 'a')")
        HSInputTapModule.drainPostQueue()
        #expect(!harness.hasException)
        #expect(recorder.actions.contains(.sleep(200_000)))
        #expect(recorder.actions.count == 7)
    }

    @Test("chordStroke returns before the chord has been posted")
    func testChordStrokeReturnsImmediately() throws {
        let enteredFirstSleep = DispatchSemaphore(value: 0)
        let allowContinue = DispatchSemaphore(value: 0)
        let firstSleepOnly = Mutex(true)

        let (harness, _, recorder) = try makeRecordingHarness(onSleep: { _ in
            let isFirst = firstSleepOnly.withLock { flag -> Bool in
                let was = flag
                flag = false
                return was
            }
            if isFirst {
                enteredFirstSleep.signal()
                _ = allowContinue.wait(timeout: .now() + .seconds(5))
            }
        })
        defer { allowContinue.signal() }

        harness.eval("hs.inputtap.chordStroke(['alt', 'cmd'], '9', 10000)")
        #expect(!harness.hasException)

        try #require(enteredFirstSleep.wait(timeout: .now() + .seconds(2)) == .success)
        #expect(recorder.actions.count == 2) // the first press and the first gap; five posts to go

        allowContinue.signal()
        HSInputTapModule.drainPostQueue()
        #expect(recorder.actions.count == 11)
    }

    @Test("Constructed events, key strokes and chords post in call order behind a chord still being posted")
    func testPostingOrder() throws {
        let chordHolding = DispatchSemaphore(value: 0)
        let resumeChord = DispatchSemaphore(value: 0)
        let postAttempted = DispatchSemaphore(value: 0)
        let rawEventPosted = DispatchSemaphore(value: 0)
        let (harness, _, recorder) = try makeRecordingHarness(
            onPost: { event, _ in
                if event.getIntegerValueField(.keyboardEventKeycode) == 105 {
                    rawEventPosted.signal()
                }
            },
            onWait: { _, _ in
                chordHolding.signal()
                _ = resumeChord.wait(timeout: .now() + .seconds(5))
            }
        )
        defer {
            resumeChord.signal()
            HSInputTapModule.drainPostQueue()
        }

        let signalPostAttempt: @convention(block) () -> Void = { postAttempted.signal() }
        harness.context.setObject(signalPostAttempt, forKeyedSubscript: "__postAttempt" as NSString)
        harness.eval("""
            var down = hs.inputtap.makeKeyEventWithCode(105, true, ['alt']);
            var up = hs.inputtap.makeKeyEventWithCode(105, false, ['alt']);
            hs.inputtap.chordStroke([], 'f1', 10000);
            """)
        #expect(!harness.hasException)
        try #require(chordHolding.wait(timeout: .now() + .seconds(2)) == .success)

        // Lets the chord go on only once post() has been entered, and has had time to post early
        DispatchQueue.global().async {
            defer { resumeChord.signal() }
            if postAttempted.wait(timeout: .now() + .seconds(2)) == .success {
                _ = rawEventPosted.wait(timeout: .now() + .milliseconds(100))
            }
        }
        harness.eval("""
            __postAttempt();
            down.post();
            up.post();
            hs.inputtap.keyStroke([], 'f2', 0);
            hs.inputtap.chordStroke([], 'f3', 0);
            """)
        #expect(!harness.hasException)
        HSInputTapModule.drainPostQueue()

        let modifierMask: CGEventFlags = [.maskAlphaShift, .maskCommand, .maskControl, .maskAlternate, .maskShift, .maskSecondaryFn]
        let posts = recorder.actions.compactMap { action -> RecordedAction? in
            guard case let .post(tap, type, keyCode, flags) = action else { return nil }
            return .post(tap: tap, type: type, keyCode: keyCode, flags: flags.intersection(modifierMask))
        }
        #expect(posts == [
            .post(tap: .cghidEventTap, type: .keyDown, keyCode: 122, flags: []),
            .post(tap: .cghidEventTap, type: .keyUp, keyCode: 122, flags: []),
            .post(tap: .cghidEventTap, type: .keyDown, keyCode: 105, flags: .maskAlternate),
            .post(tap: .cghidEventTap, type: .keyUp, keyCode: 105, flags: .maskAlternate),
            .post(tap: .cghidEventTap, type: .keyDown, keyCode: 120, flags: []),
            .post(tap: .cghidEventTap, type: .keyUp, keyCode: 120, flags: []),
            .post(tap: .cghidEventTap, type: .keyDown, keyCode: 99, flags: []),
            .post(tap: .cghidEventTap, type: .keyUp, keyCode: 99, flags: []),
        ])
    }

    @Test("keyStroke waits for a chord still being posted")
    func testKeyStrokeWaitsForInFlightChord() throws {
        let chordPaused = DispatchSemaphore(value: 0)
        let keyStrokeEntered = DispatchSemaphore(value: 0)
        let keyStrokePosted = DispatchSemaphore(value: 0)
        let allowChordResume = DispatchSemaphore(value: 0)
        let firstSleepOnly = Mutex(true)
        let postedBeforeResume = Mutex(false)

        let (harness, _, recorder) = try makeRecordingHarness(
            onPost: { event, _ in
                if CGKeyCode(event.getIntegerValueField(.keyboardEventKeycode)) == 9 { // 'v'
                    keyStrokePosted.signal()
                }
            },
            onSleep: { _ in
                let isFirst = firstSleepOnly.withLock { flag -> Bool in
                    let was = flag
                    flag = false
                    return was
                }
                if isFirst {
                    chordPaused.signal()
                    _ = allowChordResume.wait(timeout: .now() + .seconds(2))
                }
            }
        )
        defer { allowChordResume.signal() }

        let notifyEntered: @convention(block) () -> Void = { keyStrokeEntered.signal() }
        harness.context.setObject(notifyEntered, forKeyedSubscript: "__keyStrokeEntered" as NSString)
        // Reading mods[0] tells the test that keyStroke is inside Swift, just short of the queue
        harness.eval("""
            globalThis.__keyStrokeMods = [];
            Object.defineProperty(globalThis.__keyStrokeMods, 0, {
                enumerable: true,
                get() {
                    __keyStrokeEntered();
                    return 'cmd';
                }
            });
            globalThis.__keyStrokeMods.length = 1;
            """)
        #expect(!harness.hasException)

        harness.eval("hs.inputtap.chordStroke(['alt', 'cmd'], '9', 10000)")
        #expect(!harness.hasException)
        try #require(chordPaused.wait(timeout: .now() + .seconds(2)) == .success)

        let coordinatorDone = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInitiated).async {
            let entered = (keyStrokeEntered.wait(timeout: .now() + .seconds(2)) == .success)
            let postedEarly = entered
                ? (keyStrokePosted.wait(timeout: .now() + .milliseconds(200)) == .success)
                : false
            postedBeforeResume.withLock { $0 = postedEarly }
            allowChordResume.signal()
            coordinatorDone.signal()
        }

        harness.eval("hs.inputtap.keyStroke(globalThis.__keyStrokeMods, 'v', 10000)")
        #expect(!harness.hasException)
        #expect(coordinatorDone.wait(timeout: .now() + .seconds(2)) == .success)
        #expect(postedBeforeResume.withLock { $0 } == false)

        #expect(recorder.actions == altCmd9Complete + [
            .post(tap: .cghidEventTap, type: .keyDown, keyCode: 9, flags: .maskCommand),
            .sleep(10_000),
            .post(tap: .cghidEventTap, type: .keyUp, keyCode: 9, flags: .maskCommand),
        ])
    }

    // MARK: Cancelling chords: shutdown, reload, quit

    @Test("Shutdown during the hold drops queued chords and releases only the keys that are down")
    func testShutdownMidHold() throws {
        let enteredHold = DispatchSemaphore(value: 0)
        let (harness, module, recorder) = try makeRecordingHarness(onWait: { microseconds, token in
            if microseconds == 10_000 {
                enteredHold.signal()
                holdUntilCancelled(token)
            }
        })

        harness.eval("hs.inputtap.chordStroke(['alt', 'cmd'], '9', 10000)")
        harness.eval("hs.inputtap.chordStroke(['shift'], 'a', 10000)")
        #expect(!harness.hasException)

        try #require(enteredHold.wait(timeout: .now() + .seconds(2)) == .success)
        module.shutdown()
        #expect(recorder.actions == altCmd9CancelledInHold)

        // A shut-down module starts no more chords
        harness.eval("hs.inputtap.chordStroke(['shift'], 'a', 0)")
        HSInputTapModule.drainPostQueue()
        #expect(recorder.actions == altCmd9CancelledInHold)
    }

    @Test("Shutdown while the modifiers are going down releases only the modifiers already pressed")
    func testShutdownMidPress() throws {
        let enteredFirstGap = DispatchSemaphore(value: 0)
        let firstGapOnly = Mutex(true)
        let (harness, module, recorder) = try makeRecordingHarness(onWait: { _, token in
            let isFirst = firstGapOnly.withLock { flag -> Bool in
                let was = flag
                flag = false
                return was
            }
            if isFirst {
                enteredFirstGap.signal()
                holdUntilCancelled(token)
            }
        })

        harness.eval("hs.inputtap.chordStroke(['alt', 'cmd'], '9', 10000)")
        #expect(!harness.hasException)

        try #require(enteredFirstGap.wait(timeout: .now() + .seconds(2)) == .success)
        module.shutdown()

        #expect(recorder.actions == [
            .post(tap: .cghidEventTap, type: .flagsChanged, keyCode: 58, flags: [nonCoalesced, altBits]),
            .sleep(5_000),
            .post(tap: .cghidEventTap, type: .flagsChanged, keyCode: 58, flags: [nonCoalesced]),
        ])
    }

    @Test("The app's termination hook releases the keys of a chord in flight and drops the queued ones")
    func testTerminationCancelsAllChords() throws {
        let enteredHold = DispatchSemaphore(value: 0)
        let (harness, _, recorder) = try makeRecordingHarness(onWait: { microseconds, token in
            if microseconds == 10_000 {
                enteredHold.signal()
                holdUntilCancelled(token)
            }
        })

        harness.eval("hs.inputtap.chordStroke(['alt', 'cmd'], '9', 10000)")
        harness.eval("hs.inputtap.chordStroke(['shift'], 'a', 10000)")
        try #require(enteredHold.wait(timeout: .now() + .seconds(2)) == .success)

        // What the module's NSApplication.willTerminateNotification observer calls. The
        // notification itself is not posted here: the test host is the app.
        HSInputTapModule.cancelAllChordsAndDrain()
        #expect(recorder.actions == altCmd9CancelledInHold)
    }

    @Test("The module hears the app's termination notice itself, for a quit that never reaches shutdown()")
    func testTerminationObserver() throws {
        let enteredHold = DispatchSemaphore(value: 0)
        let (harness, _, recorder) = try makeRecordingHarness(onWait: { microseconds, token in
            if microseconds == 10_000 {
                enteredHold.signal()
                holdUntilCancelled(token)
            }
        })

        harness.eval("hs.inputtap.chordStroke(['alt', 'cmd'], '9', 10000)")
        try #require(enteredHold.wait(timeout: .now() + .seconds(2)) == .success)

        // Posted by an object that is not the application. AppKit registers the app delegate
        // for notices from NSApp only, so the test host is not told that it is quitting; the
        // module listens whoever posts.
        NotificationCenter.default.post(name: NSApplication.willTerminateNotification, object: NSObject())
        #expect(recorder.actions == altCmd9CancelledInHold)
    }

    @Test("Shutdown and termination cancel a long backlog before the chord in flight wakes")
    func testBacklogIsCancelledAtomically() throws {
        for viaShutdown in [true, false] {
            let enteredHold = DispatchSemaphore(value: 0)
            let (harness, module, recorder) = try makeRecordingHarness(onWait: { microseconds, token in
                if microseconds == 10_000 {
                    enteredHold.signal()
                    holdUntilCancelled(token)
                }
            })

            harness.eval("""
                hs.inputtap.chordStroke(['alt', 'cmd'], '9', 10000);
                for (let i = 0; i < 5000; i++) {
                    hs.inputtap.chordStroke(['shift'], 'a', 0);
                }
                """)
            #expect(!harness.hasException)
            try #require(enteredHold.wait(timeout: .now() + .seconds(2)) == .success)

            if viaShutdown {
                module.shutdown()
            } else {
                HSInputTapModule.cancelAllChordsAndDrain()
            }
            #expect(recorder.actions == altCmd9CancelledInHold, "via \(viaShutdown ? "shutdown" : "termination")")
        }
    }

    @Test("A press is posted only once its release exists, and a reserved release is used when a new one cannot be made")
    func testReleasesAreReservedBeforePresses() throws {
        // The cmd release cannot be made: cmd is never pressed, and the reserved alt release lifts alt
        do {
            let (harness, _, recorder) = try makeRecordingHarness(makeEvent: { spec, source in
                if spec.type == .flagsChanged && spec.keyCode == 55 && !spec.flags.contains(.maskCommand) {
                    return nil
                }
                return HSInputTapModule.buildChordCGEvent(spec: spec, source: source)
            })

            harness.eval("hs.inputtap.chordStroke(['alt', 'cmd'], '9', 10000)")
            HSInputTapModule.drainPostQueue()

            #expect(recorder.actions == [
                .post(tap: .cghidEventTap, type: .flagsChanged, keyCode: 58, flags: [nonCoalesced, altBits]),
                .sleep(5_000),
                .post(tap: .cghidEventTap, type: .flagsChanged, keyCode: 58, flags: [nonCoalesced]),
            ])
        }

        // Events stop being creatable during the hold: cancelling still releases 9, cmd and alt
        do {
            let failAllNewEvents = Mutex(false)
            let enteredHold = DispatchSemaphore(value: 0)
            let (harness, module, recorder) = try makeRecordingHarness(
                onWait: { microseconds, token in
                    if microseconds == 10_000 {
                        failAllNewEvents.withLock { $0 = true }
                        enteredHold.signal()
                        holdUntilCancelled(token)
                    }
                },
                makeEvent: { spec, source in
                    if failAllNewEvents.withLock({ $0 }) {
                        return nil
                    }
                    return HSInputTapModule.buildChordCGEvent(spec: spec, source: source)
                }
            )

            harness.eval("hs.inputtap.chordStroke(['alt', 'cmd'], '9', 10000)")
            try #require(enteredHold.wait(timeout: .now() + .seconds(2)) == .success)
            module.shutdown()
            #expect(recorder.actions == altCmd9CancelledInHold)
        }
    }

    @Test("chordStroke starts nothing when reading its arguments shut the module down")
    func testLivenessIsRecheckedAfterReadingArguments() throws {
        let (harness, module, recorder) = try makeRecordingHarness()
        let triggerShutdown: @convention(block) () -> Void = {
            MainActor.assumeIsolated {
                module.shutdown()
            }
        }
        harness.context.setObject(triggerShutdown, forKeyedSubscript: "__triggerShutdown" as NSString)

        harness.eval("""
            const mods = [];
            Object.defineProperty(mods, 0, {
                enumerable: true,
                get() {
                    __triggerShutdown();
                    return 'alt';
                }
            });
            mods.length = 1;
            hs.inputtap.chordStroke(mods, '9', 0);
            """)
        #expect(!harness.hasException)

        HSInputTapModule.drainPostQueue()
        #expect(recorder.actions.isEmpty)
    }

    /// How a real `JSEngine` is torn down
    enum Teardown: String, CaseIterable {
        /// `hs.reload()`: `JSEngine.resetContext()`
        case reload
        /// Quitting: `applicationWillTerminate` calls `ManagerManager.prepareForTermination()`,
        /// which calls `JSEngine.shutdown(reason:)`
        case quit
    }

    @Test("A real engine's reload and quit both shut the module down, which releases the keys a chord holds",
          arguments: Teardown.allCases)
    func testEngineTeardownReleasesHeldKeys(teardown: Teardown) throws {
        let engine = JSEngine()
        try engine.resetContext()
        defer { engine.shutdown() }

        let module = try #require(engine.evalValue("hs.inputtap")?.toObjectOf(HSInputTapModule.self) as? HSInputTapModule)
        let enteredHold = DispatchSemaphore(value: 0)
        let recorder = InputRecorder()
        module.chordDispatcher = recorder.makeDispatcher(onWait: { microseconds, token in
            if microseconds == 10_000 {
                enteredHold.signal()
                holdUntilCancelled(token)
            }
        })

        engine.eval("hs.inputtap.chordStroke(['alt', 'cmd'], '9', 10000); hs.inputtap.chordStroke(['shift'], 'a', 10000)")
        try #require(enteredHold.wait(timeout: .now() + .seconds(2)) == .success)

        switch teardown {
        case .reload: try engine.resetContext()
        case .quit: engine.shutdown(reason: .quit)
        }
        // Already released by the time teardown returns: nothing is left to drain
        #expect(recorder.actions == altCmd9CancelledInHold)
    }

    // MARK: Chord sequences

    @Test("The sequence for alt+cmd+9 presses and releases left modifier keys in a fixed order")
    func testChordSequenceAltCmd() throws {
        let keyCode9 = try #require(HSInputTapModule.keyCode(for: "9"))
        #expect(keyCode9 == 25)

        let expected: [HSInputTapModule.SyntheticKeyEvent] = [
            .init(type: .flagsChanged, keyCode: 58, flags: [nonCoalesced, altBits]),
            .init(type: .flagsChanged, keyCode: 55, flags: [nonCoalesced, altBits, cmdBits]),
            .init(type: .keyDown, keyCode: 25, flags: [nonCoalesced, altBits, cmdBits]),
            .init(type: .keyUp, keyCode: 25, flags: [nonCoalesced, altBits, cmdBits]),
            .init(type: .flagsChanged, keyCode: 55, flags: [nonCoalesced, altBits]),
            .init(type: .flagsChanged, keyCode: 58, flags: [nonCoalesced]),
        ]

        let sequence = HSInputTapModule.buildChordSequence(mods: ["alt", "cmd"], keyCode: keyCode9)
        #expect(sequence == expected)

        // Order, aliases and duplicates make no difference
        #expect(HSInputTapModule.buildChordSequence(mods: ["COMMAND", "opt", "cmd"], keyCode: keyCode9) == expected)

        // The events built from it carry the same types, key codes and flags
        for spec in expected {
            let event = try #require(HSInputTapModule.buildChordCGEvent(spec: spec, source: nil))
            #expect(event.type == spec.type)
            #expect(CGKeyCode(event.getIntegerValueField(.keyboardEventKeycode)) == spec.keyCode)
            #expect(event.flags == spec.flags)
        }
    }

    @Test("A single modifier wraps the key stroke in its own press and release")
    func testChordSequenceSingleModifiers() throws {
        let keyCodeV = try #require(HSInputTapModule.keyCode(for: "v"))

        let cases: [(mod: String, modKeyCode: CGKeyCode, modFlags: CGEventFlags)] = [
            ("ctrl", 59, CGEventFlags(rawValue: CGEventFlags.maskControl.rawValue | UInt64(NX_DEVICELCTLKEYMASK))),
            ("shift", 56, CGEventFlags(rawValue: CGEventFlags.maskShift.rawValue | UInt64(NX_DEVICELSHIFTKEYMASK))),
            ("alt", 58, altBits),
            ("cmd", 55, cmdBits),
            ("fn", 63, .maskSecondaryFn),
        ]

        for entry in cases {
            let expected: [HSInputTapModule.SyntheticKeyEvent] = [
                .init(type: .flagsChanged, keyCode: entry.modKeyCode, flags: [nonCoalesced, entry.modFlags]),
                .init(type: .keyDown, keyCode: keyCodeV, flags: [nonCoalesced, entry.modFlags]),
                .init(type: .keyUp, keyCode: keyCodeV, flags: [nonCoalesced, entry.modFlags]),
                .init(type: .flagsChanged, keyCode: entry.modKeyCode, flags: [nonCoalesced]),
            ]
            #expect(HSInputTapModule.buildChordSequence(mods: [entry.mod], keyCode: keyCodeV) == expected, "modifier '\(entry.mod)'")
        }
    }

    @Test("All five modifiers go down as ctrl, shift, alt, cmd, fn and come up in reverse")
    func testChordSequenceAllModifiers() throws {
        let keyCodeA = try #require(HSInputTapModule.keyCode(for: "a"))
        let sequence = HSInputTapModule.buildChordSequence(mods: ["fn", "cmd", "alt", "shift", "ctrl"], keyCode: keyCodeA)
        #expect(sequence.map(\.type) == [
            .flagsChanged, .flagsChanged, .flagsChanged, .flagsChanged, .flagsChanged,
            .keyDown, .keyUp,
            .flagsChanged, .flagsChanged, .flagsChanged, .flagsChanged, .flagsChanged,
        ])
        #expect(sequence.map(\.keyCode) == [59, 56, 58, 55, 63, keyCodeA, keyCodeA, 63, 55, 58, 56, 59])
        #expect(sequence.last?.flags == .maskNonCoalesced)
    }

    @Test("With no modifier, or only unknown ones, a chord is a bare key stroke")
    func testChordSequenceNoModifiers() throws {
        let keyCode9 = try #require(HSInputTapModule.keyCode(for: "9"))
        let expected: [HSInputTapModule.SyntheticKeyEvent] = [
            .init(type: .keyDown, keyCode: keyCode9, flags: []),
            .init(type: .keyUp, keyCode: keyCode9, flags: []),
        ]
        #expect(HSInputTapModule.buildChordSequence(mods: [], keyCode: keyCode9) == expected)
        #expect(HSInputTapModule.buildChordSequence(mods: ["unknown"], keyCode: keyCode9) == expected)
    }
}

// MARK: - Tests that create a real event tap

/// These create a real, active event tap, which macOS allows only with the Accessibility
/// permission, and may ask for Input Monitoring on first use. They are skipped without
/// Accessibility. Nothing here posts an event.
@Suite("hs.inputtap live tap tests",
       .serialized,
       .disabled(if: !AXIsProcessTrusted(), "Accessibility permission not granted"))
struct HSInputTapLiveTests {
    private func makeHarness() -> JSTestHarness {
        let harness = JSTestHarness()
        harness.loadModule(HSInputTapModule.self, as: "inputtap")
        return harness
    }

    @Test("start() creates a real tap and stop() removes it")
    func testStartStop() {
        let harness = makeHarness()
        harness.eval("var tap = hs.inputtap.make(['keyDown'], () => false)")
        #expect(harness.evalBool("tap.start()") == true)
        #expect(harness.evalString("String(tap)") == "<HSInputTap: running>")
        harness.eval("tap.stop()")
        #expect(harness.evalString("String(tap)") == "<HSInputTap: stopped>")
        #expect(!harness.hasException)
    }

    @Test("A tap for media keys and pinches starts and stops")
    func testStartStopSystemDefinedAndMagnify() {
        let harness = makeHarness()
        harness.eval("var tap = hs.inputtap.make(['systemDefined', 'magnify'], () => false)")
        #expect(harness.evalBool("tap.start()") == true)
        harness.eval("tap.stop()")
        #expect(!harness.hasException)
    }

    @Test("A started real tap the script dropped survives garbage collection, and is collected once stopped")
    func testStartedTapLifetime() {
        let harness = makeHarness()
        weak var tap: HSInputTap?
        autoreleasepool {
            harness.eval("var tap = hs.inputtap.make(['keyDown'], function() { return false }); tap.start(); void 0")
            tap = harness.evalValue("tap")?.toObjectOf(HSInputTap.self) as? HSInputTap
            harness.eval("tap = null; void 0")
        }
        harness.collectGarbage()
        #expect(tap?.isRunning == true, "A started tap must not be collected")

        tap?.stop()
        harness.collectGarbage()
        #expect(tap == nil, "A stopped tap must not be kept alive")
    }
}

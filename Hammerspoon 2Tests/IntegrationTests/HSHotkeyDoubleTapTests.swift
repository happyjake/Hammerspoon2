//
//  HSHotkeyDoubleTapTests.swift
//  Hammerspoon 2Tests
//
//  Fork-only. hs.hotkey.bindDoubleTap and the detector behind it, in three suites:
//
//  - HSHotkeyDoubleTapTests: the JavaScript surface, bound through a fake event source.
//  - DoubleTapDetectorTests: the state machine, fed directly.
//  - HSHotkeyDoubleTapLiveTests: `hs.hotkey.bindDoubleTap` itself, which installs real `NSEvent`
//    monitors on the keyboard of whoever is using the Mac. Kept apart so the other two can be
//    run by name without watching anybody's keys.
//

import Testing
import AppKit
import JavaScriptCore
@testable import Hammerspoon_2

/// An event source the test drives by hand
@MainActor
final class FakeDoubleTapEventSource: DoubleTapEventSource {
    private var handler: (@MainActor (NSEvent.EventType, NSEvent.ModifierFlags) -> Void)?
    private(set) var startCount = 0

    var isRunning: Bool { handler != nil }

    func start(_ handler: @escaping @MainActor (NSEvent.EventType, NSEvent.ModifierFlags) -> Void) {
        self.handler = handler
        startCount += 1
    }

    func stop() {
        handler = nil
    }

    func send(_ type: NSEvent.EventType, _ flags: NSEvent.ModifierFlags) {
        handler?(type, flags)
    }

    /// Press and release `modifier` twice
    func doubleTap(_ modifier: NSEvent.ModifierFlags) {
        for flags in [modifier, [], modifier, []] {
            send(.flagsChanged, flags)
        }
    }
}

@Suite("hs.hotkey.bindDoubleTap tests")
@MainActor
struct HSHotkeyDoubleTapTests {
    /// A harness with hs.hotkey loaded, and `__bindDoubleTap(modifier, callback)`: the module's
    /// `bindDoubleTap` with `source` in place of the real key monitors. It is called from
    /// JavaScript, as `hs.hotkey.bindDoubleTap` is, so the binding is pinned in this context.
    private func makeHarness(source: FakeDoubleTapEventSource) -> (harness: JSTestHarness, module: HSHotkeyModule) {
        let harness = JSTestHarness()
        let module = HSHotkeyModule(engineID: UUID())
        harness.loadModule(module, as: "hotkey")
        let bind: @convention(block) (String, JSValue) -> HSDoubleTapHotkey? = { [weak module] modifier, callback in
            MainActor.assumeIsolated {
                module?.bindDoubleTap(modifier, callback, eventSource: source)
            }
        }
        harness.context.setObject(bind, forKeyedSubscript: "__bindDoubleTap" as NSString)
        harness.eval("var count = 0")
        return (harness, module)
    }

    /// Lets the main queue run, so a queued double-tap callback has been called
    private func settle() async {
        try? await Task.sleep(for: .milliseconds(50))
    }

    @Test("bindDoubleTap is exported beside upstream's hs.hotkey members")
    func testExported() {
        let harness = JSTestHarness()
        harness.loadModule(HSHotkeyModule.self, as: "hotkey")
        #expect(harness.evalTypeOf("hs.hotkey.bindDoubleTap") == "function")
        #expect(harness.evalTypeOf("hs.hotkey.bind") == "function")
        #expect(harness.evalTypeOf("hs.hotkey.testDoubleTapSequence") == "undefined")
    }

    @Test("bindDoubleTap returns null for an unknown modifier")
    func testRejectsUnknownModifier() {
        let harness = JSTestHarness()
        harness.loadModule(HSHotkeyModule.self, as: "hotkey")
        // Returns before any event monitor is created
        #expect(harness.evalValue("hs.hotkey.bindDoubleTap('nope', () => {})")?.isNull == true)
        #expect(!harness.hasException)
    }

    @Test("bindDoubleTap returns null, and watches nothing, when the callback isn't a function")
    func testRejectsNonFunctionCallback() {
        let source = FakeDoubleTapEventSource()
        let (harness, _) = makeHarness(source: source)
        harness.eval("var hk = __bindDoubleTap('shift', 'not a function')")
        #expect(harness.evalBool("hk === null || hk === undefined") == true)
        #expect(source.startCount == 0)
        // The public member takes the same path, and also returns before any event monitor is created
        #expect(harness.evalValue("hs.hotkey.bindDoubleTap('shift', 42)")?.isNull == true)
        #expect(!harness.hasException)
    }

    @Test("the callback runs once for each double tap of the bound modifier")
    func testCallbackFiresOnDoubleTap() async {
        let source = FakeDoubleTapEventSource()
        let (harness, _) = makeHarness(source: source)
        harness.eval("var hk = __bindDoubleTap('shift', () => { count++ })")
        #expect(source.isRunning)
        #expect(harness.evalString("String(hk)") == "<HSDoubleTapHotkey: shift, bound>")

        source.doubleTap(.shift)
        await settle()
        #expect(harness.evalInt("count") == 1)

        // Another modifier's double tap is not this binding's
        source.doubleTap(.control)
        await settle()
        #expect(harness.evalInt("count") == 1)

        source.doubleTap(.shift)
        await settle()
        #expect(harness.evalInt("count") == 2)
        #expect(!harness.hasException)
    }

    @Test("every documented modifier name binds its own key, in any letter case", arguments: [
        ("shift", NSEvent.ModifierFlags.shift), ("ctrl", .control), ("control", .control),
        ("cmd", .command), ("command", .command), ("opt", .option), ("alt", .option),
        ("option", .option), ("Shift", .shift), ("CTRL", .control),
    ])
    func testModifierNames(name: String, flag: NSEvent.ModifierFlags) async {
        let source = FakeDoubleTapEventSource()
        let (harness, _) = makeHarness(source: source)
        harness.eval("var hk = __bindDoubleTap('\(name)', () => { count++ })")
        source.doubleTap(flag)
        await settle()
        #expect(harness.evalInt("count") == 1)
    }

    @Test("an exception thrown by the callback is contained, and the binding keeps working")
    func testCallbackExceptionIsContained() async {
        let source = FakeDoubleTapEventSource()
        let (harness, _) = makeHarness(source: source)
        harness.eval("var hk = __bindDoubleTap('shift', () => { count++; throw new Error('boom') })")
        source.doubleTap(.shift)
        await settle()
        source.doubleTap(.shift)
        await settle()
        #expect(harness.evalInt("count") == 2)
    }

    @Test("unbind stops the callbacks and the event source")
    func testUnbindStopsCallbacks() async {
        let source = FakeDoubleTapEventSource()
        let (harness, _) = makeHarness(source: source)
        harness.eval("var hk = __bindDoubleTap('shift', () => { count++ })")
        source.doubleTap(.shift)
        await settle()
        #expect(harness.evalInt("count") == 1)

        harness.eval("hk.unbind()")
        #expect(!source.isRunning)
        #expect(harness.evalString("String(hk)") == "<HSDoubleTapHotkey: shift, unbound>")
        source.doubleTap(.shift)
        await settle()
        #expect(harness.evalInt("count") == 1)

        // A second unbind is harmless
        harness.eval("hk.unbind()")
        #expect(!harness.hasException)
    }

    @Test("a binding whose handle was dropped keeps calling back after garbage collection")
    func testSurvivesGarbageCollectionWhileBound() async {
        let source = FakeDoubleTapEventSource()
        let (harness, _) = makeHarness(source: source)
        autoreleasepool {
            _ = harness.eval("void __bindDoubleTap('shift', () => { count++ })")
        }
        harness.collectGarbage()

        source.doubleTap(.shift)
        await settle()
        #expect(harness.evalInt("count") == 1)
        #expect(source.isRunning)
    }

    @Test("an unbound binding is no longer kept alive")
    func testUnboundBindingIsCollectable() throws {
        let source = FakeDoubleTapEventSource()
        let (harness, _) = makeHarness(source: source)
        let tracker = WeakLeakTracker()
        try autoreleasepool {
            let binding = try #require(harness.evalValue("__bindDoubleTap('shift', () => { count++ })")?
                .toObjectOf(HSDoubleTapHotkey.self) as? HSDoubleTapHotkey)
            tracker.track(binding)
            binding.unbind()
        }
        harness.collectGarbage()
        tracker.assertNoLeaks()
    }

    @Test("module shutdown unbinds every double tap")
    func testShutdownUnbinds() async {
        let source = FakeDoubleTapEventSource()
        let (harness, module) = makeHarness(source: source)
        harness.eval("var hk = __bindDoubleTap('cmd', () => { count++ })")
        #expect(source.isRunning)
        #expect(HSActiveObjects.wrappers(in: harness.context).count == 1)

        module.shutdown()
        #expect(!source.isRunning)
        #expect(HSActiveObjects.wrappers(in: harness.context).isEmpty)
        source.doubleTap(.command)
        await settle()
        #expect(harness.evalInt("count") == 0)
    }

    @Test("A bound HSDoubleTapHotkey is released after shutdown")
    func testDoubleTapHotkeyDoesNotLeakAfterReload() throws {
        let tracker = WeakLeakTracker()
        try autoreleasepool {
            let source = FakeDoubleTapEventSource()
            let (harness, _) = makeHarness(source: source)
            harness.eval("var hk = __bindDoubleTap('shift', () => { count++ })")
            // Shut down with one double tap's callback still queued and half of the next one made
            source.doubleTap(.shift)
            source.send(.flagsChanged, .shift)
            let binding = try #require(harness.evalValue("hk")?.toObjectOf(HSDoubleTapHotkey.self) as? HSDoubleTapHotkey)
            tracker.track(binding)
            harness.eval("hk = null")
            harness.shutdownForLeakTest()
        }
        tracker.assertNoLeaks()
    }
}

/// The detector's state machine, fed directly: its event source is never started unless the
/// test says so, and is always the fake one.
@Suite("DoubleTapDetector tests")
@MainActor
struct DoubleTapDetectorTests {
    /// Counts a detector's callbacks
    @MainActor
    final class Counter {
        var count = 0
    }

    private typealias Event = (NSEvent.EventType, NSEvent.ModifierFlags, Int)

    private static let origin = Date(timeIntervalSinceReferenceDate: 1_000_000)

    private func makeDetector(_ modifier: NSEvent.ModifierFlags, counter: Counter = Counter()) -> DoubleTapDetector {
        DoubleTapDetector(modifier: modifier, eventSource: FakeDoubleTapEventSource()) { counter.count += 1 }
    }

    /// Feeds `events` (type, modifiers down, milliseconds since the start) and returns how many
    /// of them completed a double tap
    private func feed(_ detector: DoubleTapDetector, _ events: [Event]) -> Int {
        var completed = 0
        for (type, flags, atMs) in events
        where detector.feed(eventType: type, flags: flags, now: Self.origin.addingTimeInterval(Double(atMs) / 1000)) {
            completed += 1
        }
        return completed
    }

    @Test("down, up, down, up of the bare modifier is a double tap, completed by the second release")
    func testDoubleTap() {
        let detector = makeDetector(.control)
        let start = Self.origin
        #expect(!detector.feed(eventType: .flagsChanged, flags: .control, now: start))
        #expect(!detector.feed(eventType: .flagsChanged, flags: [], now: start.addingTimeInterval(0.05)))
        #expect(!detector.feed(eventType: .flagsChanged, flags: .control, now: start.addingTimeInterval(0.15)))
        #expect(detector.feed(eventType: .flagsChanged, flags: [], now: start.addingTimeInterval(0.20)))
    }

    @Test("the callback runs after the event has been handled, not inside it")
    func testCallbackIsQueued() async {
        let counter = Counter()
        let detector = makeDetector(.shift, counter: counter)
        let completed = feed(detector, [(.flagsChanged, .shift, 0), (.flagsChanged, [], 50),
                                        (.flagsChanged, .shift, 100), (.flagsChanged, [], 150)])
        #expect(completed == 1)
        #expect(counter.count == 0)
        try? await Task.sleep(for: .milliseconds(50))
        #expect(counter.count == 1)
    }

    @Test("a second press more than 300 ms after the first release starts over")
    func testSlowSecondPress() {
        let detector = makeDetector(.shift)
        #expect(feed(detector, [(.flagsChanged, .shift, 0), (.flagsChanged, [], 50),
                                (.flagsChanged, .shift, 351), (.flagsChanged, [], 400)]) == 0)
        // The late press was the first of a new double tap
        #expect(feed(detector, [(.flagsChanged, .shift, 500), (.flagsChanged, [], 550)]) == 1)
    }

    @Test("a second press exactly 300 ms after the first release still counts")
    func testWindowIsInclusive() {
        let detector = makeDetector(.shift)
        #expect(feed(detector, [(.flagsChanged, .shift, 0), (.flagsChanged, [], 50),
                                (.flagsChanged, .shift, 350), (.flagsChanged, [], 400)]) == 1)
    }

    @Test("after a stale first tap, the next two taps are a double tap (no third tap needed)")
    func testStaleTapDoesNotSwallowTheNextPress() {
        let detector = makeDetector(.control)
        // One lone tap, then seconds in another app
        #expect(feed(detector, [(.flagsChanged, .control, 0), (.flagsChanged, [], 50)]) == 0)
        #expect(feed(detector, [(.flagsChanged, .control, 8000), (.flagsChanged, [], 8050),
                                (.flagsChanged, .control, 8150), (.flagsChanged, [], 8200)]) == 1)
    }

    @Test("a key pressed between the taps, or during one, cancels the double tap")
    func testKeyDownCancels() {
        let detector = makeDetector(.shift)
        #expect(feed(detector, [(.flagsChanged, .shift, 0), (.flagsChanged, [], 50), (.keyDown, [], 80),
                                (.flagsChanged, .shift, 100), (.flagsChanged, [], 150)]) == 0)
        // Typing two capital letters is not a double tap either
        #expect(feed(detector, [(.flagsChanged, .shift, 1000), (.keyDown, .shift, 1020), (.flagsChanged, [], 1050),
                                (.flagsChanged, .shift, 1100), (.keyDown, .shift, 1120), (.flagsChanged, [], 1150)]) == 0)
    }

    @Test("another modifier held during the first tap, or tapped between the taps, cancels it")
    func testOtherModifierCancels() {
        let detector = makeDetector(.shift)
        // cmd joins the first press
        #expect(feed(detector, [(.flagsChanged, .shift, 0), (.flagsChanged, [.shift, .command], 20),
                                (.flagsChanged, .command, 40), (.flagsChanged, [], 60),
                                (.flagsChanged, .shift, 100), (.flagsChanged, [], 150)]) == 0)
        // ctrl tapped between two shift taps
        #expect(feed(detector, [(.flagsChanged, .shift, 1000), (.flagsChanged, [], 1050),
                                (.flagsChanged, .control, 1080), (.flagsChanged, [], 1100),
                                (.flagsChanged, .shift, 1150), (.flagsChanged, [], 1200)]) == 0)
        // The modifier pressed while another is already down is not a bare press
        #expect(feed(detector, [(.flagsChanged, .command, 2000), (.flagsChanged, [.command, .shift], 2020),
                                (.flagsChanged, .command, 2040), (.flagsChanged, [], 2060)]) == 0)
    }

    @Test("a detector for one modifier ignores a double tap of another")
    func testOtherModifierDoubleTap() {
        let detector = makeDetector(.control)
        #expect(feed(detector, [(.flagsChanged, .shift, 0), (.flagsChanged, [], 50),
                                (.flagsChanged, .shift, 100), (.flagsChanged, [], 150)]) == 0)
    }

    @Test("each double tap needs two taps of its own: three taps fire once, four fire twice")
    func testRepeatedTaps() {
        let detector = makeDetector(.shift)
        let tap = { (start: Int) -> [Event] in
            [(.flagsChanged, .shift, start), (.flagsChanged, [], start + 40)]
        }
        #expect(feed(detector, tap(0) + tap(100) + tap(200)) == 1)
        #expect(feed(detector, tap(300)) == 1)
    }

    @Test("start and stop drive the event source, and a stopped detector forgets a half-made tap")
    func testStartStop() {
        let source = FakeDoubleTapEventSource()
        let detector = DoubleTapDetector(modifier: .shift, eventSource: source) {}
        #expect(!source.isRunning)
        detector.start()
        #expect(source.isRunning)
        source.send(.flagsChanged, .shift)
        source.send(.flagsChanged, [])
        detector.stop()
        #expect(!source.isRunning)
        // One more tap straight away would have completed the double tap
        #expect(feed(detector, [(.flagsChanged, .shift, 0), (.flagsChanged, [], 50)]) == 0)
    }

    @Test("modifiers the detector doesn't track (caps lock, fn) don't disturb a double tap")
    func testUntrackedModifiersAreIgnored() async {
        let source = FakeDoubleTapEventSource()
        let counter = Counter()
        let detector = DoubleTapDetector(modifier: .shift, eventSource: source) { counter.count += 1 }
        detector.start()
        for flags: NSEvent.ModifierFlags in [[.shift, .capsLock], .capsLock, [.shift, .capsLock, .function], .capsLock] {
            source.send(.flagsChanged, flags)
        }
        try? await Task.sleep(for: .milliseconds(50))
        #expect(counter.count == 1)
        detector.stop()
    }
}

/// `hs.hotkey.bindDoubleTap` with the real key monitors. These need no permission to pass, but
/// while one runs Hammerspoon observes the modifier and key-down events of the logged-in user.
@Suite("hs.hotkey.bindDoubleTap with real key monitors", .serialized)
@MainActor
struct HSHotkeyDoubleTapLiveTests {
    @Test("bindDoubleTap returns a binding for a valid modifier")
    func testBindReturns() {
        let harness = JSTestHarness()
        harness.loadModule(HSHotkeyModule.self, as: "hotkey")
        harness.eval("var hk = hs.hotkey.bindDoubleTap('shift', () => {})")
        #expect(harness.evalTypeOf("hk.unbind") == "function")
        #expect(harness.evalString("String(hk)") == "<HSDoubleTapHotkey: shift, bound>")
        harness.eval("hk.unbind()")
        #expect(!harness.hasException)
    }

    @Test("the returned binding unbinds without throwing")
    func testUnbind() {
        let harness = JSTestHarness()
        harness.loadModule(HSHotkeyModule.self, as: "hotkey")
        harness.eval("""
            const hk = hs.hotkey.bindDoubleTap('ctrl', () => {})
            hk.unbind()
        """)
        #expect(!harness.hasException)
    }
}

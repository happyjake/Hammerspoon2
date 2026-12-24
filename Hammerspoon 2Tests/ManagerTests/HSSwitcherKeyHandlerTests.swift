//
//  HSSwitcherKeyHandlerTests.swift
//  Hammerspoon 2Tests
//
//  Fork-only. What hs.switcher makes of each key while its picker is open, and which keys it
//  keeps from the focused application. The handler's event tap is never installed here: the
//  tests call `decide`, the function the tap calls for every event, with the event's parts.
//

import Testing
import AppKit
import Carbon
@testable import Hammerspoon_2

@Suite("HSSwitcher key handling")
@MainActor
struct HSSwitcherKeyHandlerTests {
    /// The intents a handler has sent
    @MainActor
    final class Intents {
        var all: [HSSwitcherKeyHandler.Intent] = []
    }

    /// A handler that isn't watching the keyboard. With the default delay, its commit timer
    /// doesn't fire within a test.
    private func makeHandler(commitDelayMs: Int = 60_000) -> (handler: HSSwitcherKeyHandler, intents: Intents) {
        let intents = Intents()
        let handler = HSSwitcherKeyHandler(commitDelayMs: commitDelayMs) { intents.all.append($0) }
        return (handler, intents)
    }

    /// Presses a key, and returns whether the handler kept it from the focused application
    private func press(_ handler: HSSwitcherKeyHandler, _ keyCode: Int, _ characters: String = "", flags: CGEventFlags = []) -> Bool {
        handler.decide(type: .keyDown, keyCode: keyCode, flags: flags, characters: characters)
    }

    // MARK: Cycling

    @Test("escape, return, keypad enter and the arrows are taken, and mean what they say")
    func testNavigationKeys() {
        let (handler, intents) = makeHandler()
        defer { handler.stop() }
        #expect(press(handler, kVK_Escape, "\u{1B}"))
        #expect(press(handler, kVK_Return, "\r"))
        #expect(press(handler, kVK_ANSI_KeypadEnter, "\u{03}"))
        #expect(press(handler, kVK_LeftArrow))
        #expect(press(handler, kVK_RightArrow))
        #expect(press(handler, kVK_UpArrow))
        #expect(press(handler, kVK_DownArrow))
        #expect(intents.all == [.cancel, .commit, .commit, .prevApp, .nextApp, .prevRow, .nextRow])
    }

    @Test("ctrl-tab goes to the next application, ctrl-shift-tab to the previous one")
    func testCtrlTab() {
        let (handler, intents) = makeHandler()
        defer { handler.stop() }
        #expect(press(handler, kVK_Tab, "\t", flags: .maskControl))
        #expect(press(handler, kVK_Tab, "\t", flags: [.maskControl, .maskShift]))
        #expect(intents.all == [.nextApp, .prevApp])
    }

    @Test("a plain tab while cycling is left to the focused application")
    func testPlainTabWhileCycling() {
        let (handler, intents) = makeHandler()
        defer { handler.stop() }
        #expect(!press(handler, kVK_Tab, "\t"))
        #expect(intents.all.isEmpty)
    }

    @Test("a letter, a digit or a space starts the filter")
    func testLettersEnterFilter() {
        let (handler, intents) = makeHandler()
        defer { handler.stop() }
        #expect(press(handler, kVK_ANSI_S, "s"))
        #expect(press(handler, kVK_ANSI_S, "S", flags: .maskShift))
        #expect(press(handler, kVK_ANSI_7, "7"))
        #expect(press(handler, kVK_Space, " "))
        #expect(intents.all == [.enterFilter("s"), .enterFilter("S"), .enterFilter("7"), .enterFilter(" ")])
    }

    @Test("while cycling, every other key goes on to the focused application")
    func testOtherKeysPassThroughWhileCycling() {
        let (handler, intents) = makeHandler()
        defer { handler.stop() }
        // cmd and option shortcuts
        #expect(!press(handler, kVK_ANSI_Q, "q", flags: .maskCommand))
        #expect(!press(handler, kVK_ANSI_S, "ß", flags: .maskAlternate))
        #expect(!press(handler, kVK_ANSI_S, "s", flags: [.maskAlternate, .maskCommand]))
        // A letter with ctrl held types a control character
        #expect(!press(handler, kVK_ANSI_G, "\u{07}", flags: .maskControl))
        // Punctuation, a character that isn't ASCII, a key that types nothing, delete
        #expect(!press(handler, kVK_ANSI_Period, "."))
        #expect(!press(handler, kVK_ANSI_E, "é"))
        #expect(!press(handler, kVK_ANSI_W, "微"))
        #expect(!press(handler, kVK_F5))
        #expect(!press(handler, kVK_Delete, "\u{7F}"))
        #expect(intents.all.isEmpty)
    }

    @Test("a modifier change is never kept back, and neither is an event that isn't a key press")
    func testNonKeyDownEventsPassThrough() {
        let (handler, intents) = makeHandler()
        defer { handler.stop() }
        handler.setFilterMode(true)
        #expect(!handler.decide(type: .flagsChanged, keyCode: kVK_Control, flags: .maskControl, characters: ""))
        #expect(!handler.decide(type: .flagsChanged, keyCode: kVK_Control, flags: [], characters: ""))
        #expect(!handler.decide(type: .keyUp, keyCode: kVK_Escape, flags: [], characters: "\u{1B}"))
        #expect(intents.all.isEmpty)
    }

    // MARK: Filtering

    @Test("while filtering, every key press is taken: letters are typed, delete deletes, tab hands off")
    func testFilterModeOwnsTheKeyboard() {
        let (handler, intents) = makeHandler()
        defer { handler.stop() }
        handler.setFilterMode(true)
        #expect(handler.modeIsFilter)
        #expect(press(handler, kVK_ANSI_A, "a"))
        #expect(press(handler, kVK_ANSI_Period, "."))
        #expect(press(handler, kVK_ANSI_W, "微"))
        #expect(press(handler, kVK_Space, " "))
        #expect(press(handler, kVK_Delete, "\u{7F}"))
        #expect(press(handler, kVK_Tab, "\t"))
        // Taken, but they mean nothing: a key that types nothing, and one that types a control character
        #expect(press(handler, kVK_F5))
        #expect(press(handler, kVK_ANSI_C, "\u{03}", flags: .maskControl))
        #expect(intents.all == [.filterAppend("a"), .filterAppend("."), .filterAppend("微"), .filterAppend(" "), .filterBackspace, .handoff])
    }

    @Test("while filtering, ctrl-tab still moves between applications, and return and escape still work")
    func testFilterModeKeepsNavigation() {
        let (handler, intents) = makeHandler()
        defer { handler.stop() }
        handler.setFilterMode(true)
        #expect(press(handler, kVK_Tab, "\t", flags: .maskControl))
        #expect(press(handler, kVK_DownArrow))
        #expect(press(handler, kVK_Return, "\r"))
        #expect(press(handler, kVK_Escape, "\u{1B}"))
        #expect(intents.all == [.nextApp, .nextRow, .commit, .cancel])
    }

    @Test("back in cycling mode, keys pass through again")
    func testLeavingFilterMode() {
        let (handler, intents) = makeHandler()
        defer { handler.stop() }
        handler.setFilterMode(true)
        handler.setFilterMode(false)
        #expect(!press(handler, kVK_ANSI_Period, "."))
        #expect(!press(handler, kVK_Tab, "\t"))
        #expect(intents.all.isEmpty)
    }

    // MARK: Letting go of ctrl

    private func releaseCtrl(_ handler: HSSwitcherKeyHandler) {
        _ = handler.decide(type: .flagsChanged, keyCode: kVK_Control, flags: [], characters: "")
    }

    private func pressCtrl(_ handler: HSSwitcherKeyHandler) {
        _ = handler.decide(type: .flagsChanged, keyCode: kVK_Control, flags: .maskControl, characters: "")
    }

    /// Waits until the handler has sent something, for at most five seconds
    private func waitForIntent(_ intents: Intents) async {
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(5)
        while intents.all.isEmpty, clock.now < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    @Test("letting go of ctrl commits, once, after the commit delay and not before")
    func testCtrlReleaseCommits() async {
        let (handler, intents) = makeHandler(commitDelayMs: 250)
        defer { handler.stop() }
        let clock = ContinuousClock()
        let released = clock.now
        releaseCtrl(handler)
        await waitForIntent(intents)
        #expect(intents.all == [.commit])
        #expect(clock.now - released >= .milliseconds(250))

        try? await Task.sleep(for: .milliseconds(350))
        #expect(intents.all == [.commit])
    }

    @Test("while ctrl stays down, nothing commits")
    func testNoCommitWhileCtrlHeld() async {
        // A new handler takes ctrl to be down, so the timer armed at its start commits nothing
        let (handler, intents) = makeHandler(commitDelayMs: 30)
        defer { handler.stop() }
        try? await Task.sleep(for: .milliseconds(200))
        #expect(intents.all.isEmpty)
    }

    @Test("pressing ctrl again before the delay is over calls the commit off")
    func testCtrlPressCancelsCommit() async {
        let (handler, intents) = makeHandler(commitDelayMs: 100)
        defer { handler.stop() }
        releaseCtrl(handler)
        pressCtrl(handler)
        try? await Task.sleep(for: .milliseconds(350))
        #expect(intents.all.isEmpty)

        // The next release starts the delay again
        releaseCtrl(handler)
        await waitForIntent(intents)
        #expect(intents.all == [.commit])
    }

    @Test("letting go of ctrl while filtering commits nothing")
    func testNoCommitWhileFiltering() async {
        let (handler, intents) = makeHandler(commitDelayMs: 30)
        defer { handler.stop() }
        handler.setFilterMode(true)
        releaseCtrl(handler)
        try? await Task.sleep(for: .milliseconds(200))
        #expect(intents.all.isEmpty)
    }

    @Test("a filter started during the delay calls the commit off")
    func testFilterStartedDuringDelay() async {
        let (handler, intents) = makeHandler(commitDelayMs: 100)
        defer { handler.stop() }
        releaseCtrl(handler)
        #expect(press(handler, kVK_ANSI_S, "s"))
        // The session answers the first letter by turning filter mode on
        handler.setFilterMode(true)
        try? await Task.sleep(for: .milliseconds(350))
        #expect(intents.all == [.enterFilter("s")])
    }

    @Test("a stopped handler commits nothing")
    func testStopCancelsCommit() async {
        let (handler, intents) = makeHandler(commitDelayMs: 30)
        releaseCtrl(handler)
        handler.stop()
        try? await Task.sleep(for: .milliseconds(200))
        #expect(intents.all.isEmpty)
    }
}

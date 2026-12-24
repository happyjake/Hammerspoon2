//
//  HSSwitcherHandoffTests.swift
//  Hammerspoon 2Tests
//
//  Fork-only. What a switcher session tells JavaScript: the launcher hand-off (tab while
//  filtering), the commit of a browser tab, and the options those callbacks come from. The
//  sessions here are never started, so there is no event tap and no panel, and nothing needs
//  the Accessibility permission.
//
//  No test commits a window row: that raises a real window and activates its application.
//

import Testing
import Foundation
import JavaScriptCore
@testable import Hammerspoon_2

@Suite("HSSwitcher Tab handoff")
@MainActor
struct HSSwitcherHandoffTests {
    /// A harness with hs.switcher loaded (the module owns the callbacks) and a global `cfg`
    /// whose callbacks record what they are called with.
    private func makeHarness() -> (harness: JSTestHarness, module: HSSwitcherModule) {
        let harness = JSTestHarness()
        let module = HSSwitcherModule(engineID: UUID())
        harness.loadModule(module, as: "switcher")
        harness.eval("""
            var handoffs = [], commits = [], cancels = 0
            var cfg = {
                onHandoff: (handoff) => handoffs.push(handoff),
                onCommit: (selection) => commits.push(selection),
                onCancel: () => cancels++,
            }
        """)
        return (harness, module)
    }

    private func makeConfig(_ harness: JSTestHarness, _ module: HSSwitcherModule, _ script: String = "cfg") throws -> HSSwitcherConfig {
        HSSwitcherConfig(jsValue: try #require(harness.evalValue(script)), owner: module)
    }

    // MARK: Options

    @Test("config parses onHandoff when provided")
    func testConfigParsesOnHandoff() throws {
        let (harness, module) = makeHarness()
        let config = try makeConfig(harness, module)
        #expect(config.onHandoff?.value?.isFunction == true)
        #expect(config.onCommit?.value?.isFunction == true)
        #expect(config.tabsProvider == nil)
    }

    @Test("config onHandoff is nil when absent")
    func testConfigOnHandoffNilWhenAbsent() throws {
        let (harness, module) = makeHarness()
        let config = try makeConfig(harness, module, "({ commitDelayMs: 100 })")
        #expect(config.onHandoff == nil)
        #expect(config.onCommit == nil)
        #expect(config.commitDelayMs == 100)
    }

    @Test("options that are missing, or of the wrong kind, get the defaults")
    func testConfigDefaults() throws {
        let (harness, module) = makeHarness()
        for script in ["({})", "undefined", "null", "'not an object'", "({ commitDelayMs: 'soon', filterPlaceholder: 7, onCommit: 'nope', onHandoff: null, tabsProvider: {} })"] {
            let config = try makeConfig(harness, module, script)
            #expect(config.commitDelayMs == 250, "\(script)")
            #expect(config.filterPlaceholder == "Type to filter…", "\(script)")
            #expect(config.onCommit == nil, "\(script)")
            #expect(config.onHandoff == nil, "\(script)")
            #expect(config.tabsProvider == nil, "\(script)")
        }
        let config = try makeConfig(harness, module, "({ commitDelayMs: 400, filterPlaceholder: '过滤…' })")
        #expect(config.commitDelayMs == 400)
        #expect(config.filterPlaceholder == "过滤…")
    }

    // MARK: Hand-off

    @Test("emitHandoff fires onHandoff with the current filter text")
    func testEmitHandoffCarriesFilterText() throws {
        let (harness, module) = makeHarness()
        var closed = 0
        let session = HSSwitcherSession(config: try makeConfig(harness, module), switchToASCIIInput: {}, onClose: { closed += 1 })
        session.state.mode = .filter
        session.state.filterText = "safari"

        session.emitHandoff()

        #expect(harness.evalString("JSON.stringify(handoffs)") == #"[{"query":"safari"}]"#)
        // The binding forgets its session through onClose
        #expect(closed == 1)
        #expect(harness.evalInt("commits.length") == 0)
    }

    @Test("emitHandoff fires at most once")
    func testEmitHandoffIdempotent() throws {
        let (harness, module) = makeHarness()
        var closed = 0
        let session = HSSwitcherSession(config: try makeConfig(harness, module), switchToASCIIInput: {}, onClose: { closed += 1 })
        session.state.filterText = "x"

        session.emitHandoff()
        session.emitHandoff()
        // Nor does anything else happen to a session that has closed
        session.commit()
        session.cancel()

        #expect(harness.evalInt("handoffs.length") == 1)
        #expect(harness.evalInt("commits.length") == 0)
        #expect(closed == 1)
    }

    @Test("the hand-off intent passes on what was typed, letter by letter")
    func testHandoffIntent() throws {
        let (harness, module) = makeHarness()
        let session = HSSwitcherSession(config: try makeConfig(harness, module), switchToASCIIInput: {}, onClose: {})
        session.state.apps = [HSSwitcherFixtures.app("Notes", pid: 100, windows: ["My Note"])]
        session.handle(intent: .enterFilter("s"))
        session.handle(intent: .filterAppend("l"))
        session.handle(intent: .handoff)
        #expect(harness.evalString("JSON.stringify(handoffs)") == #"[{"query":"sl"}]"#)
    }

    @Test("an exception thrown by onHandoff is contained, and the session still closes")
    func testHandoffExceptionIsContained() throws {
        let (harness, module) = makeHarness()
        var closed = 0
        let config = try makeConfig(harness, module, "({ onHandoff: () => { throw new Error('boom') } })")
        let session = HSSwitcherSession(config: config, switchToASCIIInput: {}, onClose: { closed += 1 })
        session.emitHandoff()
        #expect(closed == 1)
    }

    @Test("callbacks let go of by detach are not called")
    func testDetachedCallbacksAreNotCalled() throws {
        let (harness, module) = makeHarness()
        let config = try makeConfig(harness, module)
        let session = HSSwitcherSession(config: config, switchToASCIIInput: {}, onClose: {})
        session.state.filterText = "x"
        config.detach(from: module)
        session.emitHandoff()
        #expect(harness.evalInt("handoffs.length") == 0)
    }

    // MARK: Cancel

    @Test("cancel closes the session without calling anything in JavaScript")
    func testCancelCallsNothing() throws {
        let (harness, module) = makeHarness()
        var closed = 0
        let session = HSSwitcherSession(config: try makeConfig(harness, module), switchToASCIIInput: {}, onClose: { closed += 1 })
        session.state.apps = [HSSwitcherFixtures.app("Safari", pid: 100, bundleID: "com.apple.Safari", tabs: ["A"])]
        session.state.applyDefaultSelection()

        session.handle(intent: .cancel)
        session.cancel()

        #expect(closed == 1)
        #expect(harness.evalInt("commits.length") == 0)
        #expect(harness.evalInt("handoffs.length") == 0)
        // onCancel was dropped from the options: nothing calls it
        #expect(harness.evalInt("cancels") == 0)
    }

    // MARK: Commit

    @Test("committing a browser tab tells onCommit which tab, once, and closes the session")
    func testCommitTab() throws {
        let (harness, module) = makeHarness()
        var closed = 0
        let session = HSSwitcherSession(config: try makeConfig(harness, module), switchToASCIIInput: {}, onClose: { closed += 1 })
        let safari = HSSwitcherFixtures.app("Safari", pid: 4242, bundleID: "com.apple.Safari", windows: ["Gmail"])
        safari.switcherTabs = [
            HSSwitcherFixtures.tab("Docs", url: "https://docs.example/", windowIndex: 1, tabIndex: 1),
            HSSwitcherFixtures.tab("GitHub PRs", url: "https://github.example/pulls", windowIndex: 2, tabIndex: 7),
        ]
        session.state.apps = [HSSwitcherFixtures.app("Notes", pid: 100, windows: ["My Note"]), safari]
        // The second tab: row 2 of Safari, after its window and the first tab
        session.state.selectedAppIndex = 1
        session.state.selectedWindowIndex = 2

        session.commit()
        session.commit()

        #expect(harness.evalInt("commits.length") == 1)
        #expect(closed == 1)
        harness.eval("var c = commits[0]")
        #expect(harness.evalString("c.kind") == "tab")
        #expect(harness.evalString("c.bundleID") == "com.apple.Safari")
        #expect(harness.evalString("c.appName") == "Safari")
        #expect(harness.evalInt("c.appPid") == 4242)
        #expect(harness.evalString("c.tabTitle") == "GitHub PRs")
        #expect(harness.evalString("c.url") == "https://github.example/pulls")
        #expect(harness.evalInt("c.tabWindowIndex") == 2)
        #expect(harness.evalInt("c.tabIndex") == 7)
        #expect(harness.evalString("JSON.stringify(Object.keys(c).sort())")
            == #"["appName","appPid","bundleID","kind","tabIndex","tabTitle","tabWindowIndex","url"]"#)
    }

    @Test("the tab a filter selected is the tab that is committed")
    func testCommitFilteredTab() throws {
        let (harness, module) = makeHarness()
        let session = HSSwitcherSession(config: try makeConfig(harness, module), switchToASCIIInput: {}, onClose: {})
        session.state.apps = [
            HSSwitcherFixtures.app("Notes", pid: 100, windows: ["My Note"]),
            HSSwitcherFixtures.app("Safari", pid: 200, bundleID: "com.apple.Safari", windows: ["Apple"], tabs: ["Docs", "支付宝 - 首页"]),
        ]
        session.state.applyDefaultSelection()
        for letter in ["z", "h", "i", "f", "u"] {
            session.handle(intent: session.state.mode == .filter ? .filterAppend(letter) : .enterFilter(letter))
        }
        session.handle(intent: .commit)

        #expect(harness.evalString("commits[0].kind") == "tab")
        #expect(harness.evalString("commits[0].tabTitle") == "支付宝 - 首页")
        #expect(harness.evalInt("commits[0].tabIndex") == 2)
    }

    @Test("a commit with nothing selected closes the session without calling onCommit")
    func testCommitWithoutSelection() throws {
        let (harness, module) = makeHarness()
        var closed = 0
        let session = HSSwitcherSession(config: try makeConfig(harness, module), switchToASCIIInput: {}, onClose: { closed += 1 })
        session.state.apps = [HSSwitcherFixtures.app("Notes", pid: 100, windows: ["My Note"])]
        session.handle(intent: .enterFilter("q"))
        session.handle(intent: .filterAppend("z"))
        #expect(session.state.currentSelection() == nil)

        session.commit()

        #expect(closed == 1)
        #expect(harness.evalInt("commits.length") == 0)
    }

    @Test("what onCommit is told about a window, and about an application picked without one")
    func testWindowPayload() {
        let app = HSSwitcherFixtures.app("Ghostty", pid: 4242, bundleID: "com.mitchellh.ghostty", windows: ["zsh"])
        let withWindow = HSSwitcherSession.payload(app: app, window: app.windows[0])
        #expect(withWindow["kind"] as? String == "window")
        #expect(withWindow["appName"] as? String == "Ghostty")
        #expect(withWindow["appPid"] as? Int == 4242)
        #expect(withWindow["windowTitle"] as? String == "zsh")
        #expect(withWindow["windowID"] as? UInt64 == 424200)
        #expect(withWindow.keys.sorted() == ["appName", "appPid", "kind", "windowID", "windowTitle"])

        let withoutWindow = HSSwitcherSession.payload(app: app, window: nil)
        #expect(withoutWindow["windowTitle"] is NSNull)
        #expect(withoutWindow["windowID"] is NSNull)
        #expect(withoutWindow["appPid"] as? Int == 4242)
    }
}

/// Typing in the picker: the first letter starts the filter and asks for a Latin input source,
/// more letters narrow it, and deleting the last letter goes back to cycling.
@Suite("HSSwitcher typing a filter")
@MainActor
struct HSSwitcherTypingTests {
    @MainActor
    final class Counter {
        var count = 0
    }

    private func makeSession(asciiSwitches: Counter) -> HSSwitcherSession {
        let session = HSSwitcherSession(config: HSSwitcherFixtures.defaultConfig(), switchToASCIIInput: { asciiSwitches.count += 1 }, onClose: {})
        session.state.apps = [
            HSSwitcherFixtures.app("Notes", pid: 100, windows: ["My Note"]),
            HSSwitcherFixtures.app("微信", pid: 200, windows: [""]),
            HSSwitcherFixtures.app("Safari", pid: 300, bundleID: "com.apple.Safari", windows: ["Apple News"], tabs: ["Docs", "GitHub PRs"]),
        ]
        session.state.applyDefaultSelection()
        return session
    }

    @Test("the first letter starts the filter and asks once for a Latin input source")
    func testFirstLetterEntersFilter() {
        let switches = Counter()
        let session = makeSession(asciiSwitches: switches)
        #expect(session.state.mode == .cycle)
        #expect(switches.count == 0)

        session.handle(intent: .enterFilter("w"))
        #expect(session.state.mode == .filter)
        #expect(session.state.filterText == "w")
        #expect(switches.count == 1)

        // Later letters don't ask again
        for letter in ["e", "i", "x", "i", "n"] {
            session.handle(intent: .filterAppend(letter))
        }
        #expect(session.state.filterText == "weixin")
        #expect(switches.count == 1)
        #expect(session.state.filteredApps().map(\.name) == ["微信"])
        #expect(session.state.currentSelection()?.app.name == "微信")
    }

    @Test("each letter moves the selection to the filter's best match")
    func testSelectionFollowsFilter() {
        let session = makeSession(asciiSwitches: Counter())
        session.handle(intent: .enterFilter("g"))
        // "g" is in "GitHub PRs" only
        #expect(session.state.currentSelection()?.tab?.title == "GitHub PRs")

        session.handle(intent: .filterBackspace)
        session.handle(intent: .enterFilter("n"))
        session.handle(intent: .filterAppend("o"))
        // "no": Notes by name and by its window "My Note"; no tab matches
        #expect(session.state.currentSelection()?.window?.title == "My Note")
    }

    @Test("deleting the last letter goes back to cycling, with the selection inside the full list")
    func testBackspaceToEmpty() {
        let switches = Counter()
        let session = makeSession(asciiSwitches: switches)
        session.handle(intent: .enterFilter("g"))
        session.handle(intent: .filterAppend("i"))
        #expect(session.state.filteredApps().map(\.name) == ["Safari"])

        session.handle(intent: .filterBackspace)
        #expect(session.state.mode == .filter)
        #expect(session.state.filterText == "g")

        session.handle(intent: .filterBackspace)
        #expect(session.state.mode == .cycle)
        #expect(session.state.filterText.isEmpty)
        #expect(session.state.filteredApps().count == 3)
        #expect(session.state.currentSelection() != nil)

        // Nothing left to delete
        session.handle(intent: .filterBackspace)
        #expect(session.state.mode == .cycle)

        // Typing again starts a new filter, and asks for the input source again
        session.handle(intent: .enterFilter("d"))
        #expect(session.state.mode == .filter)
        #expect(switches.count == 2)
    }

    @Test("a filter that matches nothing leaves nothing selected, and deleting brings the list back")
    func testNoMatches() {
        let session = makeSession(asciiSwitches: Counter())
        session.handle(intent: .enterFilter("q"))
        session.handle(intent: .filterAppend("q"))
        #expect(session.state.filteredApps().isEmpty)
        #expect(session.state.selectedAppIndex == -1 && session.state.selectedWindowIndex == -1)

        session.handle(intent: .filterBackspace)
        session.handle(intent: .filterBackspace)
        #expect(session.state.selectedAppIndex == 0 && session.state.selectedWindowIndex == 0)
    }

    @Test("the arrow and ctrl-tab intents move the selection")
    func testMovementIntents() {
        let session = makeSession(asciiSwitches: Counter())
        // Opens on 微信, the application used before Notes
        #expect(session.state.currentSelection()?.app.name == "微信")
        session.handle(intent: .nextApp)
        #expect(session.state.currentSelection()?.app.name == "Safari")
        #expect(session.state.selectedWindowIndex == 0)
        session.handle(intent: .nextRow)
        #expect(session.state.currentSelection()?.tab?.title == "Docs")
        session.handle(intent: .prevRow)
        #expect(session.state.currentSelection()?.window?.title == "Apple News")
        session.handle(intent: .prevApp)
        session.handle(intent: .prevApp)
        #expect(session.state.currentSelection()?.app.name == "Notes")
    }
}

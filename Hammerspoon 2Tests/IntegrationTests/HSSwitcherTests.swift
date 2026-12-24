//
//  HSSwitcherTests.swift
//  Hammerspoon 2Tests
//
//  Fork-only. hs.switcher's JavaScript surface, in two suites:
//
//  - HSSwitcherTests: `enable()`, its `disable` and `updateTabs()`, with stand-ins for the
//    Accessibility check, the key monitors and the window registry. No picker opens: the
//    stand-in registry lists no applications.
//  - HSSwitcherLiveTests: `enable()` as it really runs. With the Accessibility permission it
//    starts the window registry (an Accessibility observer on every running application) and
//    key monitors on the keyboard of whoever is using the Mac. Kept apart so the first suite can
//    be run by name without either.
//

import Testing
import AppKit
import JavaScriptCore
@testable import Hammerspoon_2

@Suite("hs.switcher tests")
@MainActor
struct HSSwitcherTests {
    /// A harness with hs.switcher loaded and its system stood in for: Accessibility `trusted`
    /// or not, key events from the fake source returned, and no running applications.
    private func makeHarness(trusted: Bool = true) -> (harness: JSTestHarness, module: HSSwitcherModule, source: FakeDoubleTapEventSource) {
        let harness = JSTestHarness()
        let module = HSSwitcherModule(engineID: UUID())
        let source = FakeDoubleTapEventSource()
        module.system = HSSwitcherSystem(
            isAccessibilityTrusted: { trusted },
            makeTriggerSource: { source },
            applications: { [] }
        )
        harness.loadModule(module, as: "switcher")
        return (harness, module, source)
    }

    /// Lets the main queue run, so a queued double-tap callback has been called
    private func settle() async {
        try? await Task.sleep(for: .milliseconds(50))
    }

    @Test("hs.switcher registers itself on the module root, with enable and updateTabs and none of the dropped members")
    func testRegistered() {
        let harness = JSTestHarness()
        harness.loadModuleRoot()
        #expect(harness.evalString("String(hs.switcher)") == "hs.switcher")
        #expect(harness.evalTypeOf("hs.switcher.enable") == "function")
        #expect(harness.evalTypeOf("hs.switcher.updateTabs") == "function")
        for dropped in ["show", "debugState", "debugMove", "debugFilter", "debugCommit"] {
            #expect(harness.evalTypeOf("hs.switcher.\(dropped)") == "undefined")
        }
        #expect(!harness.hasException)
    }

    @Test("enable returns only { error: 'accessibility' } without the Accessibility permission, and watches nothing")
    func testEnableWithoutAccessibility() {
        let (harness, _, source) = makeHarness(trusted: false)
        harness.eval("var r = hs.switcher.enable({ onCommit: () => {} })")
        #expect(harness.evalString("r.error") == "accessibility")
        #expect(harness.evalTypeOf("r.disable") == "undefined")
        #expect(harness.evalString("JSON.stringify(Object.keys(r))") == #"["error"]"#)
        #expect(source.startCount == 0)
        #expect(!harness.hasException)
    }

    @Test("enable returns only { disable: function } when it can run, and watches for ctrl pressed twice")
    func testEnableShape() {
        let (harness, _, source) = makeHarness()
        harness.eval("var r = hs.switcher.enable({})")
        #expect(harness.evalTypeOf("r.disable") == "function")
        #expect(harness.evalTypeOf("r.error") == "undefined")
        #expect(harness.evalString("JSON.stringify(Object.keys(r))") == #"["disable"]"#)
        #expect(source.isRunning)
        #expect(!harness.hasException)
    }

    @Test("something that isn't an options object, or nothing at all, enables with the defaults")
    func testRobustToBadConfig() {
        let (harness, _, source) = makeHarness()
        #expect(harness.evalBool("typeof hs.switcher.enable('not an object').disable === 'function'") == true)
        #expect(harness.evalBool("typeof hs.switcher.enable().disable === 'function'") == true)
        #expect(harness.evalBool("typeof hs.switcher.enable({ onCommit: 42, commitDelayMs: 'soon' }).disable === 'function'") == true)
        #expect(source.startCount == 3)
        #expect(!harness.hasException)
    }

    @Test("disable stops watching, and calling it again does nothing")
    func testDisable() {
        let (harness, _, source) = makeHarness()
        harness.eval("var r = hs.switcher.enable({})")
        #expect(source.isRunning)
        harness.eval("r.disable()")
        #expect(!source.isRunning)
        harness.eval("r.disable()")
        #expect(!harness.hasException)
    }

    @Test("ctrl pressed twice asks tabsProvider for the tabs, also after its options object was collected")
    func testTriggerCallsTabsProvider() async {
        let (harness, _, source) = makeHarness()
        harness.eval("var asked = 0")
        autoreleasepool {
            _ = harness.eval("void hs.switcher.enable({ tabsProvider: () => { asked++; return [] } })")
        }
        harness.collectGarbage()

        source.doubleTap(.control)
        await settle()
        #expect(harness.evalInt("asked") == 1)

        // Another modifier pressed twice is not the switcher's
        source.doubleTap(.shift)
        await settle()
        #expect(harness.evalInt("asked") == 1)

        source.doubleTap(.control)
        await settle()
        #expect(harness.evalInt("asked") == 2)
        #expect(!harness.hasException)
    }

    @Test("an exception thrown by tabsProvider is contained")
    func testTabsProviderExceptionIsContained() async {
        let (harness, _, source) = makeHarness()
        harness.eval("var asked = 0; var r = hs.switcher.enable({ tabsProvider: () => { asked++; throw new Error('boom') } })")
        source.doubleTap(.control)
        await settle()
        source.doubleTap(.control)
        await settle()
        #expect(harness.evalInt("asked") == 2)
    }

    @Test("after disable, the callbacks are not called again")
    func testDisableReleasesCallbacks() throws {
        let (harness, module, _) = makeHarness()
        harness.eval("var asked = 0")
        // A binding triggered directly, as its detector would, so that only the released
        // callback can be what keeps the provider from being asked. (Through hs.switcher the
        // fake key source has stopped by then, which would hide it.)
        let options = try #require(harness.evalValue("({ tabsProvider: () => { asked++; return [] } })"))
        let config = HSSwitcherConfig(jsValue: options, owner: module)
        let binding = HSSwitcherBinding(config: config, owner: module, system: module.system)
        binding.triggerNow()
        #expect(harness.evalInt("asked") == 1)
        binding.disable()
        binding.triggerNow()
        #expect(harness.evalInt("asked") == 1)
        #expect(config.tabsProvider?.value == nil)
    }

    @Test("updateTabs returns false while the picker isn't open")
    func testUpdateTabsWithoutPicker() async {
        let (harness, _, source) = makeHarness()
        // Before enable
        #expect(harness.evalBool("hs.switcher.updateTabs([])") == false)
        harness.eval("var r = hs.switcher.enable({})")
        #expect(harness.evalBool("hs.switcher.updateTabs([{ bundleID: 'com.apple.Safari', title: 'A' }])") == false)
        // With nothing to list, ctrl pressed twice opens no picker
        source.doubleTap(.control)
        await settle()
        #expect(harness.evalBool("hs.switcher.updateTabs([])") == false)
        #expect(harness.evalBool("hs.switcher.updateTabs('not rows')") == false)
        #expect(!harness.hasException)
    }

    @Test("module shutdown disables every switcher that is still enabled")
    func testShutdownDisables() async {
        // Each enable() gets a key source of its own
        @MainActor final class Sources {
            var all: [FakeDoubleTapEventSource] = []
        }
        let harness = JSTestHarness()
        let module = HSSwitcherModule(engineID: UUID())
        let sources = Sources()
        module.system = HSSwitcherSystem(
            isAccessibilityTrusted: { true },
            makeTriggerSource: {
                let source = FakeDoubleTapEventSource()
                sources.all.append(source)
                return source
            },
            applications: { [] }
        )
        harness.loadModule(module, as: "switcher")
        harness.eval("var asked = 0; var provider = () => { asked++; return [] }")
        harness.eval("hs.switcher.enable({ tabsProvider: provider }); hs.switcher.enable({ tabsProvider: provider })")
        #expect(sources.all.count == 2)
        #expect(sources.all.allSatisfy { $0.isRunning })

        module.shutdown()
        #expect(sources.all.allSatisfy { !$0.isRunning })
        for source in sources.all {
            source.doubleTap(.control)
        }
        await settle()
        #expect(harness.evalInt("asked") == 0)
    }

    @Test("tab rows are read from JavaScript by browser, skipping rows without a bundleID or a title")
    func testParseTabRows() {
        let harness = JSTestHarness()
        let rows = harness.evalValue("""
            [
                { bundleID: 'com.apple.Safari', title: 'One', url: 'https://one.example/', windowIndex: 2, tabIndex: 5 },
                { bundleID: 'org.mozilla.firefox', title: 'Two' },
                { bundleID: 'com.apple.Safari', title: '', url: 'https://three.example/' },
                { title: 'No browser' },
                { bundleID: 'com.apple.Safari' },
                { bundleID: 7, title: 'Not a string' },
            ]
        """)
        let tabs = HSSwitcherBinding.parseTabRows(rows)
        #expect(tabs.keys.sorted() == ["com.apple.Safari", "org.mozilla.firefox"])
        let safari = tabs["com.apple.Safari"] ?? []
        #expect(safari.map(\.title) == ["One", ""])
        #expect(safari.first?.url == "https://one.example/")
        #expect(safari.first?.windowIndex == 2)
        #expect(safari.first?.tabIndex == 5)
        // The defaults
        let firefox = tabs["org.mozilla.firefox"]?.first
        #expect(firefox?.url == "")
        #expect(firefox?.windowIndex == 1)
        #expect(firefox?.tabIndex == 1)

        #expect(HSSwitcherBinding.parseTabRows(nil).isEmpty)
        #expect(HSSwitcherBinding.parseTabRows(harness.evalValue("'rows'")).isEmpty)
        #expect(HSSwitcherBinding.parseTabRows(harness.evalValue("({ bundleID: 'x', title: 'y' })")).isEmpty)
        #expect(HSSwitcherBinding.parseTabRows(harness.evalValue("[]")).isEmpty)
    }
}

/// `hs.switcher.enable()` with the real system behind it. Each passes with or without the
/// Accessibility permission, but with it the window registry starts observing every running
/// application for the rest of the test run, and the keyboard is watched while a test runs.
@Suite("hs.switcher with the real registry and key monitors", .serialized)
@MainActor
struct HSSwitcherLiveTests {
    @Test("enable returns exactly one of { disable: function } and { error: string }")
    func testEnableShape() {
        let harness = JSTestHarness()
        harness.loadModule(HSSwitcherModule.self, as: "switcher")
        harness.eval("var r = hs.switcher.enable({})")
        let hasDisable = harness.evalBool("typeof r.disable === 'function'")
        let hasError = harness.evalBool("typeof r.error === 'string'")
        #expect(hasDisable != hasError)
        harness.eval("if (typeof r.disable === 'function') r.disable()")
    }

    @Test("disable() does not throw")
    func testDisable() {
        let harness = JSTestHarness()
        harness.loadModule(HSSwitcherModule.self, as: "switcher")
        harness.eval("""
            const r = hs.switcher.enable({})
            if (typeof r.disable === 'function') r.disable()
        """)
        #expect(!harness.hasException)
    }

    @Test("an invalid config still gets an object back")
    func testRobustToBadConfig() {
        let harness = JSTestHarness()
        harness.loadModule(HSSwitcherModule.self, as: "switcher")
        harness.eval("var r = hs.switcher.enable('not an object')")
        #expect(harness.evalBool("typeof r === 'object' && r !== null") == true)
        harness.eval("if (typeof r.disable === 'function') r.disable()")
    }
}

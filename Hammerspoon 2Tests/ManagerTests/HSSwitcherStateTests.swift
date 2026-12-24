//
//  HSSwitcherStateTests.swift
//  Hammerspoon 2Tests
//
//  Fork-only. hs.switcher's selection logic: no Accessibility, no drawing, no events. The
//  window entries carry an element that the state never asks anything of.
//

import Testing
import Foundation
@testable import Hammerspoon_2

@Suite("HSSwitcherState linear navigation")
@MainActor
struct HSSwitcherStateLinearNavTests {
    /// Alpha (2 windows), Beta (none), Gamma (1 window). The rows in order are
    /// (0,0) (0,1) (1,-1) (2,0).
    private func makeState() -> HSSwitcherState {
        let state = HSSwitcherState()
        state.apps = [
            HSSwitcherFixtures.app("Alpha", pid: 100, windows: ["a1", "a2"]),
            HSSwitcherFixtures.app("Beta", pid: 200),
            HSSwitcherFixtures.app("Gamma", pid: 300, windows: ["g1"]),
        ]
        return state
    }

    @Test("down walks windows, windowless app headers, and wraps")
    func testDownTraversesFlatList() {
        let state = makeState()
        state.selectedAppIndex = 0
        state.selectedWindowIndex = 0

        state.moveLinearSelection(by: 1)
        #expect(state.selectedAppIndex == 0 && state.selectedWindowIndex == 1)

        // Into Beta, which has no windows
        state.moveLinearSelection(by: 1)
        #expect(state.selectedAppIndex == 1 && state.selectedWindowIndex == -1)

        // Into Gamma's first window
        state.moveLinearSelection(by: 1)
        #expect(state.selectedAppIndex == 2 && state.selectedWindowIndex == 0)

        // Round to the top
        state.moveLinearSelection(by: 1)
        #expect(state.selectedAppIndex == 0 && state.selectedWindowIndex == 0)
    }

    @Test("up from the first row wraps to the last row")
    func testUpWraps() {
        let state = makeState()
        state.selectedAppIndex = 0
        state.selectedWindowIndex = 0

        state.moveLinearSelection(by: -1)
        #expect(state.selectedAppIndex == 2 && state.selectedWindowIndex == 0)

        state.moveLinearSelection(by: -1)
        #expect(state.selectedAppIndex == 1 && state.selectedWindowIndex == -1)
    }

    @Test("unset selection lands on first row going down, last row going up")
    func testUnsetSelection() {
        let down = makeState()
        down.moveLinearSelection(by: 1)
        #expect(down.selectedAppIndex == 0 && down.selectedWindowIndex == 0)

        let up = makeState()
        up.moveLinearSelection(by: -1)
        #expect(up.selectedAppIndex == 2 && up.selectedWindowIndex == 0)
    }

    @Test("linear movement respects the active filter")
    func testFilterNarrowsTraversal() {
        let state = makeState()
        state.mode = .filter
        // Only Gamma matches, so index 0 of the filtered list is Gamma
        state.filterText = "gam"
        state.selectedAppIndex = 0
        state.selectedWindowIndex = 0

        // One row: moving goes round onto itself
        state.moveLinearSelection(by: 1)
        #expect(state.selectedAppIndex == 0 && state.selectedWindowIndex == 0)
        #expect(state.currentSelection()?.app.name == "Gamma")
    }

    @Test("empty app list is a no-op")
    func testEmptyList() {
        let state = HSSwitcherState()
        state.moveLinearSelection(by: 1)
        state.moveAppSelection(by: 1)
        #expect(state.selectedAppIndex == -1 && state.selectedWindowIndex == -1)
        #expect(state.currentSelection() == nil)
    }
}

@Suite("HSSwitcherState application cycling and the opening selection")
@MainActor
struct HSSwitcherStateAppCyclingTests {
    private func makeState() -> HSSwitcherState {
        let state = HSSwitcherState()
        state.apps = [
            HSSwitcherFixtures.app("Alpha", pid: 100, windows: ["a1", "a2"]),
            HSSwitcherFixtures.app("Beta", pid: 200),
            HSSwitcherFixtures.app("Gamma", pid: 300, windows: ["g1"]),
        ]
        return state
    }

    @Test("the picker opens on the previous application's most recent window, as Cmd-Tab does")
    func testDefaultSelection() {
        let state = makeState()
        state.applyDefaultSelection()
        // Beta is the application used before Alpha, and has no window to select
        #expect(state.selectedAppIndex == 1 && state.selectedWindowIndex == -1)

        state.apps = [
            HSSwitcherFixtures.app("Alpha", pid: 100, windows: ["a1"]),
            HSSwitcherFixtures.app("Gamma", pid: 300, windows: ["g1", "g2"]),
        ]
        state.applyDefaultSelection()
        #expect(state.selectedAppIndex == 1 && state.selectedWindowIndex == 0)
        #expect(state.currentSelection()?.window?.title == "g1")
    }

    @Test("with one application, the picker opens on its second window if it has one")
    func testDefaultSelectionSingleApp() {
        let state = HSSwitcherState()
        state.apps = [HSSwitcherFixtures.app("Alpha", pid: 100, windows: ["a1", "a2"])]
        state.applyDefaultSelection()
        #expect(state.selectedAppIndex == 0 && state.selectedWindowIndex == 1)

        state.apps = [HSSwitcherFixtures.app("Alpha", pid: 100, windows: ["a1"])]
        state.applyDefaultSelection()
        #expect(state.selectedAppIndex == 0 && state.selectedWindowIndex == 0)

        state.apps = [HSSwitcherFixtures.app("Alpha", pid: 100)]
        state.applyDefaultSelection()
        #expect(state.selectedAppIndex == 0 && state.selectedWindowIndex == -1)
    }

    @Test("moving between applications selects each one's first row and goes round at both ends")
    func testMoveAppSelection() {
        let state = makeState()
        state.selectedAppIndex = 0
        state.selectedWindowIndex = 1

        state.moveAppSelection(by: 1)
        #expect(state.selectedAppIndex == 1 && state.selectedWindowIndex == -1)
        state.moveAppSelection(by: 1)
        #expect(state.selectedAppIndex == 2 && state.selectedWindowIndex == 0)
        state.moveAppSelection(by: 1)
        #expect(state.selectedAppIndex == 0 && state.selectedWindowIndex == 0)
        state.moveAppSelection(by: -1)
        #expect(state.selectedAppIndex == 2 && state.selectedWindowIndex == 0)
    }

    @Test("moving between applications from no selection starts at the first")
    func testMoveAppSelectionFromUnset() {
        let state = makeState()
        state.moveAppSelection(by: -1)
        #expect(state.selectedAppIndex == 0 && state.selectedWindowIndex == 0)
    }

    @Test("the header of an application without rows is what's selected, as the application itself")
    func testHeaderSelection() {
        let state = makeState()
        state.selectedAppIndex = 1
        state.selectedWindowIndex = -1
        let selection = state.currentSelection()
        #expect(selection?.app.name == "Beta")
        #expect(selection?.window == nil)
        #expect(selection?.tab == nil)
    }
}

/// Browser tabs are rows after their application's windows: selection, movement, filtering and
/// the limit on how many are shown all treat them as rows like any other.
@Suite("HSSwitcherState browser-tab rows")
@MainActor
struct HSSwitcherStateTabTests {
    /// Safari (1 window, 2 tabs), Notes (1 window). The rows in order are
    /// (0,0) window, (0,1) tab 1, (0,2) tab 2, (1,0) window.
    private func makeState() -> HSSwitcherState {
        let state = HSSwitcherState()
        state.apps = [
            HSSwitcherFixtures.app("Safari", pid: 100, windows: ["Gmail"], tabs: ["Hacker News", "Docs"]),
            HSSwitcherFixtures.app("Notes", pid: 200, windows: ["My Note"]),
        ]
        return state
    }

    @Test("linear traversal walks windows, then tabs, then the next app")
    func testLinearWalksTabs() {
        let state = makeState()
        state.selectedAppIndex = 0
        state.selectedWindowIndex = 0

        state.moveLinearSelection(by: 1)
        #expect(state.selectedAppIndex == 0 && state.selectedWindowIndex == 1)
        state.moveLinearSelection(by: 1)
        #expect(state.selectedAppIndex == 0 && state.selectedWindowIndex == 2)
        state.moveLinearSelection(by: 1)
        #expect(state.selectedAppIndex == 1 && state.selectedWindowIndex == 0)
        state.moveLinearSelection(by: 1)
        #expect(state.selectedAppIndex == 0 && state.selectedWindowIndex == 0)
    }

    @Test("currentSelection returns the tab for tab rows")
    func testCurrentSelectionTab() {
        let state = makeState()
        state.selectedAppIndex = 0
        state.selectedWindowIndex = 1
        let selection = state.currentSelection()
        #expect(selection?.window == nil)
        #expect(selection?.tab?.title == "Hacker News")
        #expect(selection?.tab?.tabIndex == 1)
    }

    @Test("filter matches apps by tab title")
    func testFilterMatchesTabTitle() {
        let state = makeState()
        state.mode = .filter
        state.filterText = "hacker"
        let apps = state.filteredApps()
        #expect(apps.map(\.name) == ["Safari"])
        // While filtering, only the matching tab is a row
        #expect(state.visibleTabs(for: apps[0]).map(\.title) == ["Hacker News"])
    }

    @Test("app-name match keeps every tab visible while filtering")
    func testAppNameMatchShowsAllTabs() {
        let state = makeState()
        state.mode = .filter
        state.filterText = "safari"
        let apps = state.filteredApps()
        #expect(apps.map(\.name) == ["Safari"])
        #expect(state.visibleTabs(for: apps[0]).count == 2)
    }

    @Test("visible tabs are capped, but the filter searches every tab")
    func testVisibleCap() {
        let titles = (1...20).map { "Tab \($0)" }
        let app = HSSwitcherFixtures.app("Safari", pid: 100, windows: ["W"], tabs: titles)
        let state = HSSwitcherState()
        state.apps = [app]
        #expect(state.visibleTabs(for: app).count == HSSwitcherState.maxVisibleTabs)
        #expect(state.rowCount(for: app) == 1 + HSSwitcherState.maxVisibleTabs)

        // A tab past the cap is found by the filter, and is then the row that's shown
        state.mode = .filter
        state.filterText = "tab 17"
        #expect(state.visibleTabs(for: app).map(\.title) == ["Tab 17"])
        state.selectBestFilterMatch()
        #expect(state.currentSelection()?.tab?.title == "Tab 17")
    }

    @Test("default selection ignores tabs (MRU windows first)")
    func testDefaultSelection() {
        let state = makeState()
        state.applyDefaultSelection()
        #expect(state.selectedAppIndex == 1)
        #expect(state.selectedWindowIndex == 0)
        let selection = state.currentSelection()
        #expect(selection?.window != nil && selection?.tab == nil)
    }
}

/// Typing a filter puts the selection on what the user is naming: a tab first (going to the
/// page is worth more than raising a window), then a window title, then an application name.
@Suite("HSSwitcherState filter best-match selection")
@MainActor
struct HSSwitcherStateFilterSelectionTests {
    /// Notes (1 window), Safari (window "Apple News", tabs "Docs" and "GitHub PRs").
    private func makeState() -> HSSwitcherState {
        let state = HSSwitcherState()
        state.apps = [
            HSSwitcherFixtures.app("Notes", pid: 100, windows: ["My Note"]),
            HSSwitcherFixtures.app("Safari", pid: 200, windows: ["Apple News"], tabs: ["Docs", "GitHub PRs"]),
        ]
        state.mode = .filter
        return state
    }

    @Test("a filter naming a background tab selects that tab row")
    func testTabSelected() {
        let state = makeState()
        state.filterText = "github"
        state.selectBestFilterMatch()
        #expect(state.currentSelection()?.tab?.title == "GitHub PRs")
        // Safari is the only application listed, so index 0. While filtering only matching
        // tabs are rows, so "GitHub PRs" is tab 0: row 1, after the one window.
        #expect(state.selectedAppIndex == 0)
        #expect(state.selectedWindowIndex == 1)
    }

    @Test("a tab match beats a window-title match (tabs first)")
    func testTabBeatsWindow() {
        let state = HSSwitcherState()
        state.apps = [
            HSSwitcherFixtures.app("Editor", pid: 100, windows: ["github notes.md"]),
            HSSwitcherFixtures.app("Safari", pid: 200, windows: ["Apple"], tabs: ["GitHub PRs"]),
        ]
        state.mode = .filter
        state.filterText = "github"
        state.selectBestFilterMatch()
        let selection = state.currentSelection()
        #expect(selection?.tab?.title == "GitHub PRs")
        #expect(selection?.app.name == "Safari")
    }

    @Test("no tab match → first matching window row is selected")
    func testWindowFallback() {
        let state = makeState()
        state.filterText = "apple news"
        state.selectBestFilterMatch()
        let selection = state.currentSelection()
        #expect(selection?.tab == nil)
        #expect(selection?.window?.title == "Apple News")
    }

    @Test("app-name-only match selects the app's first row")
    func testAppNameFallback() {
        let state = makeState()
        state.filterText = "notes"
        state.selectBestFilterMatch()
        #expect(state.currentSelection()?.app.name == "Notes")
        #expect(state.selectedWindowIndex == 0)
    }

    @Test("an application matched by name alone, with no rows, is selected by its header")
    func testAppNameMatchWithoutRows() {
        let state = HSSwitcherState()
        state.apps = [
            HSSwitcherFixtures.app("Notes", pid: 100, windows: ["My Note"]),
            HSSwitcherFixtures.app("Calculator", pid: 200),
        ]
        state.mode = .filter
        state.filterText = "calc"
        state.selectBestFilterMatch()
        #expect(state.selectedAppIndex == 0 && state.selectedWindowIndex == -1)
        #expect(state.currentSelection()?.app.name == "Calculator")
    }

    @Test("empty filter is a no-op for best-match selection")
    func testEmptyFilterNoop() {
        let state = makeState()
        state.selectedAppIndex = 1
        state.selectedWindowIndex = 0
        state.filterText = ""
        state.selectBestFilterMatch()
        #expect(state.selectedAppIndex == 1 && state.selectedWindowIndex == 0)
    }

    @Test("no matches at all clears the selection")
    func testNoMatches() {
        let state = makeState()
        state.filterText = "zzzqqq"
        state.selectBestFilterMatch()
        #expect(state.selectedAppIndex == -1 && state.selectedWindowIndex == -1)
        #expect(state.filteredApps().isEmpty)
    }

    @Test("the filter ignores letter case")
    func testCaseInsensitive() {
        let state = makeState()
        state.filterText = "GITHUB"
        state.selectBestFilterMatch()
        #expect(state.currentSelection()?.tab?.title == "GitHub PRs")
    }
}

/// Chinese names and titles match what was typed on a Latin keyboard, by their pinyin.
@Suite("HSSwitcherState pinyin filter")
@MainActor
struct HSSwitcherStatePinyinFilterTests {
    private func makeState() -> HSSwitcherState {
        let state = HSSwitcherState()
        state.apps = [
            HSSwitcherFixtures.app("Notes", pid: 100, windows: ["购物清单"]),
            HSSwitcherFixtures.app("微信", pid: 200, windows: [""]),
            HSSwitcherFixtures.app("Safari", pid: 300, windows: ["Apple"], tabs: ["支付宝 - 首页", "Docs"]),
        ]
        state.mode = .filter
        return state
    }

    @Test("an application is found by the pinyin of its name")
    func testAppNameByPinyin() {
        let state = makeState()
        state.filterText = "weixin"
        #expect(state.filteredApps().map(\.name) == ["微信"])
        state.selectBestFilterMatch()
        #expect(state.currentSelection()?.app.name == "微信")
        // A partial spelling matches too
        state.filterText = "weix"
        #expect(state.filteredApps().map(\.name) == ["微信"])
    }

    @Test("a window is found by the pinyin of its title")
    func testWindowTitleByPinyin() {
        let state = makeState()
        state.filterText = "gouwu"
        #expect(state.filteredApps().map(\.name) == ["Notes"])
        state.selectBestFilterMatch()
        #expect(state.currentSelection()?.window?.title == "购物清单")
    }

    @Test("a tab is found by the pinyin of its title")
    func testTabTitleByPinyin() {
        let state = makeState()
        state.filterText = "zhifubao"
        #expect(state.filteredApps().map(\.name) == ["Safari"])
        state.selectBestFilterMatch()
        #expect(state.currentSelection()?.tab?.title == "支付宝 - 首页")
    }

    @Test("Chinese text typed as it is written still matches")
    func testLiteralChinese() {
        let state = makeState()
        state.filterText = "微信"
        #expect(state.filteredApps().map(\.name) == ["微信"])
    }

    @Test("pinyin that names nothing matches nothing")
    func testNoPinyinMatch() {
        let state = makeState()
        state.filterText = "taobao"
        #expect(state.filteredApps().isEmpty)
    }
}

/// `hs.switcher.updateTabs`: new rows replace the old ones, and an application without rows
/// loses its tabs.
@Suite("HSSwitcher tab push (updateTabs)")
@MainActor
struct HSSwitcherTabPushTests {
    private func makeSession(apps: [HSAppEntry]) -> HSSwitcherSession {
        let session = HSSwitcherSession(config: HSSwitcherFixtures.defaultConfig(), switchToASCIIInput: {}, onClose: {})
        session.state.apps = apps
        return session
    }

    @Test("apply gives each application the tabs of its bundle identifier and clears the rest")
    func testApplyReplacesAndClears() {
        let safari = HSSwitcherFixtures.app("Safari", pid: 100, bundleID: "com.apple.Safari", tabs: ["Old"])
        let chrome = HSSwitcherFixtures.app("Chrome", pid: 200, bundleID: "com.google.Chrome", tabs: ["Closed"])
        let unbundled = HSSwitcherFixtures.app("Tool", pid: 300, tabs: ["Stray"])

        HSSwitcherBinding.apply(
            tabs: ["com.apple.Safari": [HSSwitcherFixtures.tab("New", tabIndex: 2), HSSwitcherFixtures.tab("Newer", tabIndex: 3)]],
            to: [safari, chrome, unbundled]
        )
        #expect(safari.switcherTabs.map(\.title) == ["New", "Newer"])
        #expect(safari.switcherTabs.map(\.tabIndex) == [2, 3])
        // No rows for Chrome: it closed its tabs. An application without a bundle identifier
        // can't be given any.
        #expect(chrome.switcherTabs.isEmpty)
        #expect(unbundled.switcherTabs.isEmpty)

        HSSwitcherBinding.apply(tabs: [:], to: [safari, chrome, unbundled])
        #expect(safari.switcherTabs.isEmpty)
    }

    @Test("an application keeps far more tabs than it shows, for the filter to search")
    func testApplyKeepsUpToAThousandTabs() {
        let safari = HSSwitcherFixtures.app("Safari", pid: 100, bundleID: "com.apple.Safari")
        let tabs = (1...1200).map { HSSwitcherFixtures.tab("Tab \($0)", tabIndex: $0) }
        HSSwitcherBinding.apply(tabs: ["com.apple.Safari": tabs], to: [safari])
        #expect(safari.switcherTabs.count == 1000)
        #expect(safari.switcherTabs.last?.title == "Tab 1000")
    }

    @Test("a push that removes the selected tab brings the selection back within the rows")
    func testSelectionAfterShrink() {
        let safari = HSSwitcherFixtures.app("Safari", pid: 100, bundleID: "com.apple.Safari", windows: ["Win"], tabs: ["A", "B"])
        let session = makeSession(apps: [safari])
        // On tab "B"
        session.state.selectedAppIndex = 0
        session.state.selectedWindowIndex = 2
        let versionBefore = session.state.tabsVersion

        session.updateTabs(["com.apple.Safari": [HSSwitcherFixtures.tab("A")]])
        #expect(safari.switcherTabs.map(\.title) == ["A"])
        #expect(session.state.tabsVersion == versionBefore + 1)
        // Row 2 is gone: the selection returns to the application's first row
        #expect(session.state.selectedAppIndex == 0 && session.state.selectedWindowIndex == 0)
        #expect(session.state.currentSelection()?.window?.title == "Win")
    }

    @Test("a push leaves a selection that still exists where it is")
    func testSelectionKeptWhenStillValid() {
        let safari = HSSwitcherFixtures.app("Safari", pid: 100, bundleID: "com.apple.Safari", windows: ["Win"], tabs: ["A", "B"])
        let notes = HSSwitcherFixtures.app("Notes", pid: 200, windows: ["My Note"])
        let session = makeSession(apps: [notes, safari])
        // On tab "A"
        session.state.selectedAppIndex = 1
        session.state.selectedWindowIndex = 1

        session.updateTabs(["com.apple.Safari": [HSSwitcherFixtures.tab("A"), HSSwitcherFixtures.tab("B"), HSSwitcherFixtures.tab("C")]])
        #expect(session.state.selectedAppIndex == 1 && session.state.selectedWindowIndex == 1)
        #expect(session.state.currentSelection()?.tab?.title == "A")
    }

    @Test("a push that takes away an application's only row selects its header")
    func testSelectionWhenNoRowsLeft() {
        let safari = HSSwitcherFixtures.app("Safari", pid: 100, bundleID: "com.apple.Safari", tabs: ["A"])
        let session = makeSession(apps: [safari])
        session.state.selectedAppIndex = 0
        session.state.selectedWindowIndex = 0

        session.updateTabs([:])
        #expect(session.state.selectedAppIndex == 0 && session.state.selectedWindowIndex == -1)
    }

    @Test("while filtering, a push moves the selection to the filter's best match")
    func testPushReaimsFilterSelection() {
        let safari = HSSwitcherFixtures.app("Safari", pid: 100, bundleID: "com.apple.Safari", windows: ["Apple"], tabs: ["Docs"])
        let editor = HSSwitcherFixtures.app("Editor", pid: 200, windows: ["github notes.md"])
        let session = makeSession(apps: [editor, safari])
        session.state.mode = .filter
        session.state.filterText = "github"
        session.state.selectBestFilterMatch()
        #expect(session.state.currentSelection()?.window?.title == "github notes.md")

        // The first trigger after a reload: the tabs arrive once the picker is already open
        session.updateTabs(["com.apple.Safari": [HSSwitcherFixtures.tab("Docs"), HSSwitcherFixtures.tab("GitHub PRs", tabIndex: 2)]])
        let selection = session.state.currentSelection()
        #expect(selection?.app.name == "Safari")
        #expect(selection?.tab?.title == "GitHub PRs")
    }

    @Test("a push to a session that has closed changes nothing")
    func testPushAfterClose() {
        let safari = HSSwitcherFixtures.app("Safari", pid: 100, bundleID: "com.apple.Safari", tabs: ["A"])
        let session = makeSession(apps: [safari])
        session.cancel()
        session.updateTabs(["com.apple.Safari": [HSSwitcherFixtures.tab("B")]])
        #expect(safari.switcherTabs.map(\.title) == ["A"])
        #expect(session.state.tabsVersion == 0)
    }
}

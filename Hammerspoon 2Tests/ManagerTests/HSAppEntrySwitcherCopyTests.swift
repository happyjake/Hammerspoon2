//
//  HSAppEntrySwitcherCopyTests.swift
//  Hammerspoon 2Tests
//
//  Fork-only. The switcher must not list "(untitled)" ghost rows (the Finder desktop, an
//  application's helper surfaces). `switcherDisplayCopy()` leaves out windows without a usable
//  title, unless their subrole positively read as a standard window (WeChat's main window is
//  real, standard and untitled), and shares the registry's window entries so that a commit
//  still raises the real window.
//

import Testing
import Foundation
import AXSwift
@testable import Hammerspoon_2

@Suite("HSAppEntry switcher display copy")
@MainActor
struct HSAppEntrySwitcherCopyTests {
    private func app(_ titles: [String]) -> HSAppEntry {
        HSSwitcherFixtures.app("Ghostty", pid: 4242, bundleID: "com.mitchellh.ghostty", windows: titles)
    }

    @Test("untitled and whitespace-only windows are dropped, titled ones kept in order")
    func testDropsUntitled() {
        let copy = app(["Real One", "", "  ", "\n\t", "Real Two"]).switcherDisplayCopy()
        #expect(copy.windows.map(\.title) == ["Real One", "Real Two"])
    }

    @Test("an app whose only window is untitled (e.g. Finder desktop) becomes window-less")
    func testAllUntitledBecomesEmpty() {
        let copy = app([""]).switcherDisplayCopy()
        #expect(copy.windows.isEmpty)
    }

    @Test("an untitled window whose subrole positively read standard stays pickable (WeChat main window)")
    func testUntitledStandardWindowKept() {
        let wechat = HSAppEntry(testOnlyName: "WeChat", pid: 4243)
        wechat.windows = [
            HSSwitcherFixtures.window("", id: 200, subrole: .standardWindow),
            // A ghost: untitled, and its subrole was never read
            HSSwitcherFixtures.window("", id: 201),
        ]
        #expect(wechat.switcherDisplayCopy().windows.map(\.stableID) == [200])
    }

    @Test("a non-standard positively-read subrole does not rescue an untitled window")
    func testUntitledDialogStillDropped() {
        let ghostty = HSAppEntry(testOnlyName: "Ghostty", pid: 4244)
        ghostty.windows = [
            HSSwitcherFixtures.window("", id: 300, subrole: .dialog),
            HSSwitcherFixtures.window("", id: 301, subrole: .floatingWindow),
        ]
        #expect(ghostty.switcherDisplayCopy().windows.isEmpty)
    }

    @Test("a titled window is kept whatever its subrole, read or not")
    func testTitledKeptWhateverSubrole() {
        let ghostty = HSAppEntry(testOnlyName: "Ghostty", pid: 4245)
        ghostty.windows = [
            HSSwitcherFixtures.window("Settings", id: 400, subrole: .dialog),
            HSSwitcherFixtures.window("zsh", id: 401),
            HSSwitcherFixtures.window("Quick Terminal", id: 402, subrole: .floatingWindow),
        ]
        #expect(ghostty.switcherDisplayCopy().windows.map(\.stableID) == [400, 401, 402])
    }

    @Test("reuses the original window references so commit targets the real window")
    func testReusesWindowRefs() {
        let original = app(["Keep"])
        let copy = original.switcherDisplayCopy()
        #expect(copy.windows.count == 1)
        #expect(copy.windows.first?.stableID == original.windows[0].stableID)
        #expect(copy.windows.first === original.windows[0])
        // A title the registry learns later shows in the copy too
        original.windows[0].title = "Renamed"
        #expect(copy.windows.first?.title == "Renamed")
    }

    @Test("the copy leaves the registry's own entry as it was")
    func testOriginalUntouched() {
        let original = app(["Real", ""])
        let copy = original.switcherDisplayCopy()
        copy.switcherTabs = [HSSwitcherFixtures.tab("Docs")]
        #expect(copy !== original)
        #expect(original.windows.count == 2)
        #expect(original.switcherTabs.isEmpty)
    }

    @Test("app metadata is preserved")
    func testMetadataPreserved() {
        let copy = app(["x"]).switcherDisplayCopy()
        #expect(copy.name == "Ghostty")
        #expect(copy.pid == 4242)
        #expect(copy.bundleID == "com.mitchellh.ghostty")
        #expect(copy.isSwitchable == true)
    }

    @Test("Hammerspoon itself is never something to switch to")
    func testOwnProcessIsNotSwitchable() {
        let own = HSAppEntry(testOnlyName: "Hammerspoon 2", pid: ProcessInfo.processInfo.processIdentifier)
        #expect(own.isSwitchable == false)
        #expect(own.switcherDisplayCopy().isSwitchable == false)
    }
}

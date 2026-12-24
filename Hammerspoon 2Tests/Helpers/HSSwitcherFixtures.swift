//
//  HSSwitcherFixtures.swift
//  Hammerspoon 2Tests
//
//  Fork-only. Applications, windows and tabs for the hs.switcher tests, made without a running
//  application behind them.
//

import AXSwift
import ApplicationServices
import Foundation
import JavaScriptCore
@testable import Hammerspoon_2

@MainActor
enum HSSwitcherFixtures {
    /// A window entry. Its element is the system-wide one, which no test asks anything of.
    static func window(_ title: String, id: UInt64, subrole: UIElement.Role.Subrole? = nil) -> HSWindowEntry {
        HSWindowEntry(stableID: id, axElement: UIElement(AXUIElementCreateSystemWide()), title: title, subrole: subrole)
    }

    /// An application with a window for each title (IDs `pid * 100`, `pid * 100 + 1`, …) and a
    /// tab for each tab title (window 1, tab indexes 1, 2, …).
    static func app(_ name: String, pid: pid_t, bundleID: String? = nil, windows: [String] = [], tabs: [String] = []) -> HSAppEntry {
        let app = HSAppEntry(testOnlyName: name, pid: pid, bundleID: bundleID)
        app.windows = windows.enumerated().map { index, title in
            window(title, id: UInt64(pid) * 100 + UInt64(index))
        }
        app.switcherTabs = tabs.enumerated().map { index, title in
            tab(title, tabIndex: index + 1)
        }
        return app
    }

    static func tab(_ title: String, url: String? = nil, windowIndex: Int = 1, tabIndex: Int = 1) -> HSSwitcherTab {
        HSSwitcherTab(title: title, url: url ?? "https://example.com/\(tabIndex)", windowIndex: windowIndex, tabIndex: tabIndex)
    }

    /// The options of an `enable()` that was given none
    static func defaultConfig() -> HSSwitcherConfig {
        HSSwitcherConfig(jsValue: JSValue(undefinedIn: JSContext()), owner: NSObject())
    }
}

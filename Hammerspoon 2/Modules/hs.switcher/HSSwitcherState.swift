//
//  HSSwitcherState.swift
//  Hammerspoon 2
//
//  Fork-only. Part of hs.switcher.
//

import Foundation
import Observation

/// What one showing of the picker lists and what is selected in it. Data and selection logic
/// only: no Accessibility, no drawing, no events. The SwiftUI view observes it, and the session
/// changes it as keys are pressed.
@MainActor
@Observable
final class HSSwitcherState {
    enum Mode { case cycle, filter }

    /// The applications, as they were when the picker opened. What the registry learns
    /// afterwards doesn't rearrange an open picker.
    var apps: [HSAppEntry] = []

    /// Index into `filteredApps()`. -1 with no applications.
    var selectedAppIndex: Int = -1

    /// Index into the selected application's rows: its windows (`0..<windows.count`), then its
    /// visible browser tabs. -1 if it has no rows at all, and its header is what's selected.
    var selectedWindowIndex: Int = -1

    /// The most tab rows shown under one browser, so that a browser with hundreds of tabs
    /// doesn't bury the rest of the list
    static let maxVisibleTabs = 6

    /// Raised whenever the applications' `switcherTabs` are replaced while the picker is open
    /// (`hs.switcher.updateTabs`). An `HSAppEntry` is a plain class, whose changes Observation
    /// can't see, so everything that reads tabs below reads this as well, and SwiftUI draws
    /// again when it changes.
    var tabsVersion = 0

    /// Cycling until the first letter is typed, filtering from then on
    var mode: Mode = .cycle

    /// What has been typed. Empty while cycling.
    var filterText: String = ""

    /// The applications the picker lists: all of them while cycling, and while filtering those
    /// whose name, one of whose window titles, or one of whose tab titles matches (literally
    /// or by pinyin).
    func filteredApps() -> [HSAppEntry] {
        // New tabs can change which applications match
        _ = tabsVersion
        guard mode == .filter, !filterText.isEmpty else { return apps }
        let needle = filterText.lowercased()
        return apps.filter { app in
            if Self.matches(app.name, needle: needle) { return true }
            if app.windows.contains(where: { Self.matches($0.title, needle: needle) }) { return true }
            return app.switcherTabs.contains { Self.matches($0.title, needle: needle) }
        }
    }

    /// The tab rows shown under `app` now: all of its tabs while cycling, only the matching
    /// ones while filtering (unless none matches, as when the filter matched the application
    /// by name: then all of them), and never more than `maxVisibleTabs`.
    func visibleTabs(for app: HSAppEntry) -> [HSSwitcherTab] {
        _ = tabsVersion
        if app.switcherTabs.isEmpty { return [] }
        var tabs = app.switcherTabs
        if mode == .filter, !filterText.isEmpty {
            let needle = filterText.lowercased()
            let matching = tabs.filter { Self.matches($0.title, needle: needle) }
            if !matching.isEmpty { tabs = matching }
        }
        return Array(tabs.prefix(Self.maxVisibleTabs))
    }

    /// How many rows `app` has to select: its windows and its visible tabs.
    func rowCount(for app: HSAppEntry) -> Int {
        app.windows.count + visibleTabs(for: app).count
    }

    /// Whether `needle` (already lowercased) is part of `haystack`, or of its pinyin, so that
    /// typing "weixin" finds "微信".
    private static func matches(_ haystack: String, needle: String) -> Bool {
        let lowercased = haystack.lowercased()
        if lowercased.contains(needle) { return true }
        let pinyin = PinyinCache.shared.get(haystack)
        return !pinyin.isEmpty && pinyin != lowercased && pinyin.contains(needle)
    }

    /// Selects the next application (`delta` +1) or the one before (-1), going round at the ends.
    func moveAppSelection(by delta: Int) {
        let list = filteredApps()
        guard !list.isEmpty else { return }
        if selectedAppIndex < 0 {
            selectedAppIndex = 0
            selectedWindowIndex = rowCount(for: list[0]) == 0 ? -1 : 0
            return
        }
        let count = list.count
        let clamped = max(0, min(selectedAppIndex, count - 1))
        let next = ((clamped + delta) % count + count) % count
        selectedAppIndex = next
        selectedWindowIndex = rowCount(for: list[next]) == 0 ? -1 : 0
    }

    /// Every place the selection can be, in the order shown: one for each window and each
    /// visible tab, and one (row -1) for the header of an application with no rows.
    private func linearStops(in list: [HSAppEntry]) -> [(appIndex: Int, windowIndex: Int)] {
        var stops: [(appIndex: Int, windowIndex: Int)] = []
        for (appIndex, app) in list.enumerated() {
            let rows = rowCount(for: app)
            if rows == 0 {
                stops.append((appIndex, -1))
            } else {
                for row in 0..<rows {
                    stops.append((appIndex, row))
                }
            }
        }
        return stops
    }

    /// Moves the selection through the whole list, as ↑ and ↓ should in a vertical picker: row
    /// by row in the order shown, from one application into the next, going round at the ends.
    func moveLinearSelection(by delta: Int) {
        let stops = linearStops(in: filteredApps())
        guard !stops.isEmpty else { return }
        let next: Int
        if let current = stops.firstIndex(where: { $0.appIndex == selectedAppIndex && $0.windowIndex == selectedWindowIndex }) {
            let count = stops.count
            next = ((current + delta) % count + count) % count
        } else {
            // Nothing selected, or a selection that isn't in the list: start from the end the
            // movement comes from
            next = delta >= 0 ? 0 : stops.count - 1
        }
        (selectedAppIndex, selectedWindowIndex) = stops[next]
    }

    /// What is selected. For a row, exactly one of `window` and `tab` is set. Both are nil when
    /// the header of an application without rows is selected, which means the application itself.
    func currentSelection() -> (app: HSAppEntry, window: HSWindowEntry?, tab: HSSwitcherTab?)? {
        let list = filteredApps()
        guard selectedAppIndex >= 0, selectedAppIndex < list.count else { return nil }
        let app = list[selectedAppIndex]
        if selectedWindowIndex >= 0, selectedWindowIndex < app.windows.count {
            return (app, app.windows[selectedWindowIndex], nil)
        }
        let tabs = visibleTabs(for: app)
        let tabIndex = selectedWindowIndex - app.windows.count
        if tabIndex >= 0, tabIndex < tabs.count {
            return (app, nil, tabs[tabIndex])
        }
        return (app, nil, nil)
    }

    /// Puts the selection on what the filter names. In order: the first matching browser tab
    /// (going to the page is worth more than raising its window, and a browser window's title
    /// is usually its front tab's title anyway, so both lead to the same page), then the first
    /// matching window title, then the first row of the first listed application (a match by
    /// application name). Does nothing while the filter is empty.
    func selectBestFilterMatch() {
        guard mode == .filter, !filterText.isEmpty else { return }
        let list = filteredApps()
        guard !list.isEmpty else {
            selectedAppIndex = -1
            selectedWindowIndex = -1
            return
        }
        let needle = filterText.lowercased()
        for (appIndex, app) in list.enumerated() {
            if let tabIndex = visibleTabs(for: app).firstIndex(where: { Self.matches($0.title, needle: needle) }) {
                selectedAppIndex = appIndex
                selectedWindowIndex = app.windows.count + tabIndex
                return
            }
        }
        for (appIndex, app) in list.enumerated() {
            if let windowIndex = app.windows.firstIndex(where: { Self.matches($0.title, needle: needle) }) {
                selectedAppIndex = appIndex
                selectedWindowIndex = windowIndex
                return
            }
        }
        selectedAppIndex = 0
        selectedWindowIndex = rowCount(for: list[0]) == 0 ? -1 : 0
    }

    /// The selection the picker opens with, as Cmd-Tab's: the application used before the
    /// current one, and its most recent window. With a single application, its second most
    /// recent window if it has one.
    func applyDefaultSelection() {
        guard !apps.isEmpty else { return }
        if apps.count >= 2 {
            selectedAppIndex = 1
            selectedWindowIndex = apps[1].windows.isEmpty ? -1 : 0
        } else {
            selectedAppIndex = 0
            let windows = apps[0].windows
            selectedWindowIndex = windows.count >= 2 ? 1 : (windows.isEmpty ? -1 : 0)
        }
    }
}

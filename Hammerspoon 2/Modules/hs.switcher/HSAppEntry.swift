//
//  HSAppEntry.swift
//  Hammerspoon 2
//
//  Fork-only. Part of hs.switcher's window registry (see HSWindowRegistry.swift).
//

import AppKit
import AXSwift
import Foundation

/// One browser tab the switcher lists under its browser, after the browser's windows. Display
/// data only: tabs are attached to the switcher's display copies, never to the registry's own
/// entries, and committing one is left to JavaScript.
struct HSSwitcherTab {
    let title: String
    let url: String
    /// The browser's AppleScript index of the tab's window
    let windowIndex: Int
    /// The AppleScript index of the tab within that window
    let tabIndex: Int
}

/// One running application in the switcher's registry, with its windows and the Accessibility
/// observer that keeps them current.
final class HSAppEntry {
    let pid: pid_t
    let name: String
    let bundleID: String?
    let activationPolicy: NSApplication.ActivationPolicy
    var icon: NSImage?
    /// Most recently focused first
    var windows: [HSWindowEntry]
    /// Browser tabs, set by hs.switcher on a `switcherDisplayCopy()`. Always empty on the
    /// registry's own entries.
    var switcherTabs: [HSSwitcherTab] = []
    var lastActivatedAt: Date
    /// nil if no observer could be created for this process
    var observer: Observer?
    /// Set only when the registry polls this application instead of observing it
    var pollTimer: Timer?
    /// How many more times an empty window list is read again. An application whose
    /// Accessibility was cold answers the first read with nothing (Gecko builds its
    /// Accessibility tree lazily, on the first request), and that read is what warms it up, so
    /// a later one usually finds the windows.
    var seedRetriesLeft = 2

    init(runningApp: NSRunningApplication) {
        self.pid = runningApp.processIdentifier
        self.name = runningApp.localizedName ?? "Unknown"
        self.bundleID = runningApp.bundleIdentifier
        self.activationPolicy = runningApp.activationPolicy
        self.icon = runningApp.icon
        self.windows = []
        self.lastActivatedAt = Date()
    }

    /// Whether a Cmd-Tab style picker should list this application: regular applications only
    /// (no menu-bar utilities or system helpers such as loginwindow), and not Hammerspoon itself.
    var isSwitchable: Bool {
        activationPolicy == .regular && pid != ProcessInfo.processInfo.processIdentifier
    }

    /// A copy with the same identity and the windows given. It shares the original's
    /// `HSWindowEntry` objects, so a commit still raises the real window, and owns no observer
    /// or timer.
    private init(copyingMetadataFrom other: HSAppEntry, windows: [HSWindowEntry]) {
        self.pid = other.pid
        self.name = other.name
        self.bundleID = other.bundleID
        self.activationPolicy = other.activationPolicy
        self.icon = other.icon
        self.windows = windows
        self.lastActivatedAt = other.lastActivatedAt
        self.seedRetriesLeft = 0
    }

    /// A copy for the switcher to show, without the windows nobody would pick.
    ///
    /// Ghost surfaces (an application's helper windows, the Finder desktop) are untitled
    /// windows whose subrole was never read. A real main window can be untitled too (WeChat's
    /// is), but its subrole did read as `.standardWindow`. So a window is kept if it has a
    /// title, or a subrole that positively read as standard. This is decided here, when the
    /// picker opens, so reads that failed while the application was cold have had every chance
    /// to be healed first.
    func switcherDisplayCopy() -> HSAppEntry {
        let pickable = windows.filter {
            !$0.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                || $0.subrole == .standardWindow
        }
        return HSAppEntry(copyingMetadataFrom: self, windows: pickable)
    }

    #if DEBUG
    /// For tests of the switcher's logic, which need entries without a running application
    init(testOnlyName: String, pid: pid_t, bundleID: String? = nil) {
        self.pid = pid
        self.name = testOnlyName
        self.bundleID = bundleID
        self.activationPolicy = .regular
        self.icon = nil
        self.windows = []
        self.lastActivatedAt = Date()
    }
    #endif
}

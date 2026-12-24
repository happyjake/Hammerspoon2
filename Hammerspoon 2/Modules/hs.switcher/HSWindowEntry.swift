//
//  HSWindowEntry.swift
//  Hammerspoon 2
//
//  Fork-only. Part of hs.switcher's window registry (see HSWindowRegistry.swift).
//

import AXSwift
import Foundation

/// One window in the switcher's registry. A reference type, so the registry's Accessibility
/// callbacks can update `title` and `lastFocusedAt` in place, and so a display copy of an app
/// still points at the window the registry tracks.
final class HSWindowEntry {
    let stableID: UInt64
    let axElement: UIElement
    var title: String
    /// The subrole as last read. `nil` means the read failed (an application whose
    /// Accessibility was cold when it was first asked), which is not the same as a subrole that
    /// was read: the switcher keeps an untitled window only when this positively says
    /// `.standardWindow`.
    var subrole: UIElement.Role.Subrole?
    var lastFocusedAt: Date

    init(stableID: UInt64, axElement: UIElement, title: String,
         subrole: UIElement.Role.Subrole? = nil, lastFocusedAt: Date = Date()) {
        self.stableID = stableID
        self.axElement = axElement
        self.title = title
        self.subrole = subrole
        self.lastFocusedAt = lastFocusedAt
    }
}

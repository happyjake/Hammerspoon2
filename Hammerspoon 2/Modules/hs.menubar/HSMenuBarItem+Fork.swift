//
//  HSMenuBarItem+Fork.swift
//  Hammerspoon 2
//
//  Fork-only additions to HSMenuBarItem.
//

import AppKit
import JavaScriptCore

/// Fork additions to `HSMenuBarItem`. Every menu bar item that `hs.menubar.create()` returns has
/// these members as well as the ones listed under `HSMenuBarItem`.
///
/// - Typedef HSMenuBarItemFrame: Where a menu bar item's button is on screen, in AppKit's screen coordinates: points from the bottom-left corner of the primary display
///   - x: {number} The left edge
///   - y: {number} The bottom edge
///   - w: {number} The width
///   - h: {number} The height
@objc protocol HSMenuBarItemForkAPI: HSTypeAPI, JSExport {
    /// Where the item's button is on screen, so that a window can be placed under it.
    ///
    /// The rectangle is in AppKit's screen coordinates, whose origin is the bottom-left corner of
    /// the primary display, not the top-left one that `hs.screen` and `hs.window` frames use.
    /// The button is as wide as the item. Where the menu bar is taller than a button, as it is
    /// on a display with a camera housing, the button is centred in it, so `y` is a few points
    /// above the bottom of the menu bar.
    /// - Returns: {HSMenuBarItemFrame | null} The button's rectangle as `{x, y, w, h}`, or `null` if the item is not in the menu bar (it is hidden, or it was destroyed)
    /// - Example:
    /// ```js
    /// const item = hs.menubar.create()
    /// item.title = "Status"
    /// const f = item.frame()
    /// if (f) console.log(`The item is ${f.w} points wide, and starts ${f.x} points from the left`)
    /// ```
    @objc func frame() -> [String: Double]?
}

extension HSMenuBarItem: HSMenuBarItemForkAPI {
    @objc func frame() -> [String: Double]? {
        guard isVisible(), let button, let window = unsafe button.window else { return nil }
        let onScreen = window.convertToScreen(button.convert(button.bounds, to: nil))
        return ["x": onScreen.minX, "y": onScreen.minY, "w": onScreen.width, "h": onScreen.height]
    }
}

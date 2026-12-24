//
//  HSWebviewModule.swift
//  Hammerspoon 2
//
//  Fork-only module.
//

import AppKit
import Foundation
import JavaScriptCore

/// Host a web page in a window of its own: a panel, an overlay, a toast.
///
/// `hs.webview.create(rect)` returns an `HSWebview`, which is configured with a chain of calls
/// and then shown. The page talks to your configuration through named message handlers
/// (`window.webkit.messageHandlers.<name>.postMessage(body)` in the page, `setMessageHandler()`
/// here), and your configuration talks to the page with `evaluateJavaScript()`.
///
/// This is separate from `hs.ui.webview()`, which puts a web page inside an `hs.ui` window. Use
/// this module when the window itself has to behave like an overlay: click-through, never
/// activating Hammerspoon, on every Space, rendered before it is first shown.
///
/// Frames here are in AppKit screen coordinates: points, with `y` measured **up** from the
/// bottom of the primary screen. `hs.screen` frames measure `y` down from the top, so to place
/// a window from one, flip it: `y = primaryScreenHeight - frame.y - frame.h`.
@objc protocol HSWebviewModuleAPI: JSExport {
    /// Create a web view in a borderless window. Nothing is built or shown until `show()` or
    /// `prewarm()` is called on the result.
    /// - Parameter rect: {{x: number, y: number, w: number, h: number}} The window's frame in AppKit screen coordinates (`y` is measured up from the bottom of the primary screen). A missing `x` or `y` is 0, a missing `w` is 800 and a missing `h` is 600.
    /// - Returns: The web view, or null if `rect` is not an object
    /// - Example:
    /// ```js
    /// const wv = hs.webview.create({ x: 100, y: 100, w: 800, h: 600 })
    ///     .url('https://example.com')
    ///     .level('floating')
    ///     .show()
    /// ```
    @objc func create(_ rect: JSValue) -> HSWebview?
}

@_documentation(visibility: private)
@MainActor
@objc class HSWebviewModule: NSObject, HSModuleAPI, HSWebviewModuleAPI {
    var moduleName = "hs.webview"
    let engineID: UUID

    // A web view whose window has been built is kept alive by this tracker until it is closed,
    // whether or not JavaScript kept a reference to it. Internal so each web view can pin itself.
    let webviews = HSObjectTracker<HSWebview>()

    required init(engineID: UUID) {
        self.engineID = engineID
        super.init()
        AKGarbage("Init of \(moduleName): \(engineID)")
    }

    isolated deinit {
        AKGarbage("Deinit of \(moduleName): \(engineID)")
    }

    func shutdown() {
        webviews.shutdown()
    }

    @objc func toString() -> String {
        let count = webviews.activeCount
        return "<\(moduleName): \(count) window\(count == 1 ? "" : "s")>"
    }

    nonisolated override var description: String {
        MainActor.assumeIsolated { toString() }
    }

    @objc func create(_ rect: JSValue) -> HSWebview? {
        guard rect.isObject else {
            AKWarning("hs.webview.create: rect object {x, y, w, h} required")
            return nil
        }
        let frame = CGRect(x: rect.optionalNumber(forProperty: "x") ?? 0,
                           y: rect.optionalNumber(forProperty: "y") ?? 0,
                           width: rect.optionalNumber(forProperty: "w") ?? 800,
                           height: rect.optionalNumber(forProperty: "h") ?? 600)
        let webview = HSWebview(frame: frame, tracker: webviews)
        webviews.add(webview)
        return webview
    }
}

// MARK: - Registration

/// SKIP_DOCS
@objc protocol ModuleRootWebviewAPI: JSExport {
    @objc var webview: HSWebviewModule { get }
}

extension ModuleRoot: ModuleRootWebviewAPI {
    @objc var webview: HSWebviewModule { getOrCreate(name: "webview", type: HSWebviewModule.self) }
}

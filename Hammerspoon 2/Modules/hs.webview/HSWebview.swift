//
//  HSWebview.swift
//  Hammerspoon 2
//
//  Fork-only. One WKWebView hosted in a window of its own, configured with a chain of calls.
//
//  Bridge model: `setMessageHandler(name, fn)` registers a named handler. The page calls
//  `window.webkit.messageHandlers.<name>.postMessage(body)` and the handler is called with the
//  deserialized body. Replies go the other way with `evaluateJavaScript(code)`.
//

import AppKit
import Foundation
import JavaScriptCore
import SwiftUI
import WebKit

/// A web page hosted in a window of its own, created with `hs.webview.create()`.
///
/// Configure it with a chain of calls (each returns the web view), then `show()` it. Once its
/// window has been built, by `show()` or `prewarm()`, the web view stays alive with its handlers
/// until `close()`, whether or not you keep a reference to it.
@objc protocol HSWebviewAPI: HSTypeAPI, JSExport {

    // MARK: - Content loading

    /// Load a URL. Accepts `https://`, `http://` and `file://` URLs. A page loaded from a
    /// `file://` URL before the window is built may read other files under your home directory.
    /// - Parameter urlString: The URL to load. In a `file://` URL the path must be absolute; a leading `~` is expanded.
    /// - Returns: The web view, for chaining
    /// - Example:
    /// ```js
    /// hs.webview.create({x: 0, y: 0, w: 600, h: 400}).url('https://example.com').show()
    /// ```
    @objc func url(_ urlString: String) -> HSWebview

    /// Load HTML source directly.
    /// - Parameter html: The HTML source
    /// - Parameter baseURL?: {string | null} A URL to resolve relative references against. Leave it out, or pass null, for `about:blank`.
    /// - Returns: The web view, for chaining
    /// - Example:
    /// ```js
    /// wv.html('<h1>hi</h1>').show()
    /// ```
    @objc func html(_ html: String, _ baseURL: JSValue) -> HSWebview

    // MARK: - Window styling

    /// Configure the window's chrome. Call it before the window is built.
    /// - Parameter opts: {{titled?: boolean, closable?: boolean, resizable?: boolean, transparent?: boolean}} Which parts to change; a key left out keeps its value. The window is untitled (borderless) unless `titled` is true, and `closable` and `resizable` only apply to a titled window. `transparent: true` makes the window clear, so the page's own background is all that shows.
    /// - Returns: The web view, for chaining
    /// - Example:
    /// ```js
    /// wv.windowStyle({ titled: false, closable: false, transparent: true })
    /// ```
    @objc func windowStyle(_ opts: JSValue) -> HSWebview

    /// Set the window level by name. Call it before the window is built.
    /// - Parameter name: {"floating" | "status" | "screensaver"} The level. Any other name is logged and treated as `"floating"`, which is also the default.
    /// - Returns: The web view, for chaining
    /// - Example:
    /// ```js
    /// wv.level('status')
    /// ```
    @objc func level(_ name: String) -> HSWebview

    /// Set whether the window can become the key window, and so take keyboard input. The default
    /// is true. Call it before the window is built.
    /// - Parameter value: Whether the window can become key
    /// - Returns: The web view, for chaining
    /// - Example:
    /// ```js
    /// wv.canBecomeKey(false)
    /// ```
    @objc func canBecomeKey(_ value: Bool) -> HSWebview

    /// Never activate Hammerspoon 2 when this window is shown or clicked. The page is hosted in a
    /// non-activating panel: it still gets clicks and drags, but the frontmost app keeps focus
    /// throughout, which is what a toast or notification overlay needs.
    ///
    /// Neither AppKit nor WebKit deliver pointer movement to a window that is not key, so CSS
    /// `:hover` and `mouseenter`/`mouseleave` are dead in such a page. Instead, while the window
    /// is visible, the pointer is published to the page as `window.__hsPointer(x, y, inside)`:
    /// CSS pixel coordinates, about 40 times a second, with one `inside = false` call as the
    /// pointer leaves. Define that function and hit-test (for example with
    /// `document.elementFromPoint`) to drive hover effects yourself.
    ///
    /// Combine with `canBecomeKey(true)` for a Spotlight-style panel that takes keyboard input
    /// while the previous app stays active, or with `canBecomeKey(false)` so the page never
    /// captures the keyboard at all. Call it before the window is built.
    /// - Parameter value: True to host the page in a non-activating panel
    /// - Returns: The web view, for chaining
    /// - Example:
    /// ```js
    /// const toast = hs.webview.create({x: 100, y: 100, w: 400, h: 200})
    ///   .windowStyle({ titled: false, transparent: true })
    ///   .nonActivating(true)
    ///   .canBecomeKey(false)
    ///   .url('file://~/toast/index.html')
    ///   .show()  // appears without taking focus from the current app
    /// ```
    @objc func nonActivating(_ value: Bool) -> HSWebview

    /// Make the window click-through: mouse events pass to whatever is beneath it. A transparent
    /// overlay that covers the screen needs this so it never takes the user's input.
    ///
    /// The page of a click-through window never receives pointer movement either, so, as for
    /// `nonActivating(true)`, the pointer is published to the page as
    /// `window.__hsPointer(x, y, inside)` while the window is visible. Call it before the window
    /// is built.
    /// - Parameter value: True to ignore mouse events
    /// - Returns: The web view, for chaining
    /// - Example:
    /// ```js
    /// const hud = hs.webview.create({x: 0, y: 0, w: 800, h: 600})
    ///   .windowStyle({ titled: false, transparent: true })
    ///   .ignoresMouseEvents(true)
    ///   .url('file:///tmp/hud.html')  // the page may define window.__hsPointer(x, y, inside)
    ///   .show()
    /// ```
    @objc func ignoresMouseEvents(_ value: Bool) -> HSWebview

    /// Make the window appear on every Space and stay put when the Space changes. Call it before
    /// the window is built.
    /// - Parameter value: True to join all Spaces
    /// - Returns: The web view, for chaining
    /// - Example:
    /// ```js
    /// wv.canJoinAllSpaces(true)
    /// ```
    @objc func canJoinAllSpaces(_ value: Bool) -> HSWebview

    /// Control the system window shadow. If this is never called, the window's shadow is left
    /// entirely to AppKit. Turn it off for a transparent overlay whose page draws its own CSS
    /// shadows: the system shadow is computed from the window's opaque pixels, and shows up as a
    /// rectangular halo around translucent content.
    /// - Parameter value: False to turn the system window shadow off
    /// - Returns: The web view, for chaining
    /// - Example:
    /// ```js
    /// const hud = hs.webview.create({x: 0, y: 0, w: 400, h: 300})
    ///   .windowStyle({ titled: false, transparent: true })
    ///   .windowShadow(false)
    /// ```
    @objc func windowShadow(_ value: Bool) -> HSWebview

    /// SKIP_DOCS
    /// Verification hook: feed one hover sample through the path the hover monitors use
    /// (non-activating and click-through windows). Global AppKit screen points.
    @objc func _simulateHover(_ x: Double, _ y: Double)

    /// Round the window's corners. Call it before the window is built.
    /// - Parameter radius: The corner radius, in points
    /// - Returns: The web view, for chaining
    /// - Example:
    /// ```js
    /// wv.windowCornerRadius(12)
    /// ```
    @objc func windowCornerRadius(_ radius: Double) -> HSWebview

    /// Set the colour behind the page. It is what shows between the window appearing and the page
    /// painting its own background, so set it to the page's background colour to avoid a white
    /// flash on open. It also stops the web view painting an opaque background of its own.
    /// - Parameter color: {string | HSColor} A hex string such as `'#18181C'` (or `'#00000000'` for fully transparent), or an `HSColor`
    /// - Returns: The web view, for chaining
    /// - Example:
    /// ```js
    /// hs.webview.create({x: 0, y: 0, w: 600, h: 400}).backgroundColor('#18181C')
    /// ```
    @objc func backgroundColor(_ color: JSValue) -> HSWebview

    // MARK: - Lifecycle

    /// Keep the page rendering while its window is inactive or counted as not visible. By default
    /// WebKit suspends such a page, and a transparent click-through overlay is usually counted as
    /// not visible: after a few seconds, changes its scripts make stop being painted.
    /// - Parameter value: True to keep rendering
    /// - Returns: The web view, for chaining
    /// - Example:
    /// ```js
    /// const hud = hs.webview.create({x: 0, y: 0, w: 800, h: 600})
    ///   .windowStyle({ transparent: true })
    ///   .ignoresMouseEvents(true)
    ///   .keepsRenderingWhenInactive(true)
    /// ```
    @objc func keepsRenderingWhenInactive(_ value: Bool) -> HSWebview

    /// Allow "Inspect Element" in the page's context menu. Off by default. Call it before the
    /// window is built.
    /// - Parameter enabled: Whether to allow the Web Inspector
    /// - Returns: The web view, for chaining
    /// - Example:
    /// ```js
    /// wv.developerExtras(true)
    /// ```
    @objc func developerExtras(_ enabled: Bool) -> HSWebview

    /// Show the window, building it and loading the page first if that has not happened yet.
    /// Unless it is non-activating or cannot become key, this activates Hammerspoon 2 and makes
    /// the window key, on every call.
    /// - Returns: The web view, for chaining
    /// - Example:
    /// ```js
    /// wv.show()
    /// ```
    @objc func show() -> HSWebview

    /// Build the window and load the page without showing it, ready for an instant `show()`. The
    /// window is never ordered front and the app is never activated. Pair it with
    /// `keepsRenderingWhenInactive(true)` so the never-visible page paints.
    /// - Returns: The web view, for chaining
    /// - Example:
    /// ```js
    /// const wv = hs.webview.create(rect)
    ///   .keepsRenderingWhenInactive(true)
    ///   .url('file:///path/to/index.html')
    ///   .prewarm()      // built and rendered, hidden
    /// // later, on a hotkey:
    /// wv.show()         // no WebKit start-up, no first-paint gap
    /// ```
    @objc func prewarm() -> HSWebview

    /// Hide the window. The page stays loaded.
    /// - Returns: The web view, for chaining
    /// - Example:
    /// ```js
    /// wv.hide()
    /// ```
    @objc func hide() -> HSWebview

    /// Close the window and release the page and its message handlers. The `windowCallback()`
    /// function is called with `'closing'` first, while the window still exists.
    /// - Example:
    /// ```js
    /// wv.close()
    /// ```
    @objc func close()

    /// Order the window in front of every other window at its level, without activating the app.
    /// - Returns: The web view, for chaining
    /// - Example:
    /// ```js
    /// wv.bringToFront()
    /// ```
    @objc func bringToFront() -> HSWebview

    /// Get the window's current frame.
    /// - Returns: {{x: number, y: number, w: number, h: number} | null} The frame in AppKit screen coordinates (`y` is measured up from the bottom of the primary screen), or null if the window has not been built or has been closed
    /// - Example:
    /// ```js
    /// const frame = wv.currentFrame()
    /// if (frame) console.log(frame.w, frame.h)
    /// ```
    @objc func currentFrame() -> [String: Double]?

    /// Move and resize the window, at once and without animation.
    /// - Parameter rect: {{x?: number, y?: number, w?: number, h?: number}} The new frame in AppKit screen coordinates (`y` is measured up from the bottom of the primary screen). A key left out keeps its value.
    /// - Returns: The web view, for chaining
    /// - Example:
    /// ```js
    /// wv.setFrame({ x: 100, y: 100, w: 640, h: 480 })
    /// ```
    @objc func setFrame(_ rect: JSValue) -> HSWebview

    /// Render the page to a PNG file. The snapshot is taken by the web content process, so it
    /// shows the real page whether or not the window is on screen, and it needs no Screen
    /// Recording permission. It is asynchronous: pass a callback to learn when the file is written.
    /// - Parameter path: The absolute path to write
    /// - Parameter callback: {((ok: boolean, error: string | null) => void) | null} Called with `true` once the file is written, or with `false` and what went wrong. Pass null to skip it.
    /// - Example:
    /// ```js
    /// wv.snapshotToPNG('/tmp/page.png', (ok, err) => console.log('snapshot: ' + (ok ? 'ok' : err)))
    /// ```
    @objc func snapshotToPNG(_ path: String, _ callback: JSValue)

    // MARK: - Bridge

    /// Register a named handler for messages the page posts with
    /// `window.webkit.messageHandlers.<name>.postMessage(body)`.
    /// - Parameter name: The handler's name, as the page uses it
    /// - Parameter callback: {((body: any) => void) | null} Called with each message's body (an object, array, string or number). Pass null to remove the handler.
    /// - Returns: The web view, for chaining
    /// - Example:
    /// ```js
    /// wv.setMessageHandler('bridge', (msg) => {
    ///   const reply = JSON.stringify({ ok: true })
    ///   wv.evaluateJavaScript(`resolveRequest(${msg.id}, ${reply})`, null)
    /// })
    /// ```
    @objc func setMessageHandler(_ name: String, _ callback: JSValue) -> HSWebview

    /// Add a script that runs at the start of every page load in the main frame, before the page's
    /// own scripts. Use it to install a bridge client that is ready from the first line.
    /// - Parameter source: The JavaScript source
    /// - Returns: The web view, for chaining
    /// - Example:
    /// ```js
    /// wv.injectUserScript('window.__ready = true')
    /// ```
    @objc func injectUserScript(_ source: String) -> HSWebview

    /// Evaluate JavaScript in the page. Does nothing, apart from logging a warning, before the
    /// window has been built.
    /// - Parameter script: A JavaScript expression or statements
    /// - Parameter callback: {((result: any, error: string | null) => void) | null} Called with the script's result (null if it has none that can be passed back), or with null and what went wrong. Pass null to skip it.
    /// - Example:
    /// ```js
    /// wv.evaluateJavaScript('document.title', (title, err) => console.log(err ?? title))
    /// ```
    @objc func evaluateJavaScript(_ script: String, _ callback: JSValue)

    /// Set a function to call for window lifecycle events. The only event is `'closing'`, sent
    /// when the window is about to close.
    /// - Parameter callback: {((event: "closing") => void) | null} The function, or null to remove it
    /// - Returns: The web view, for chaining
    /// - Example:
    /// ```js
    /// wv.windowCallback((event) => { if (event === 'closing') console.log('closed') })
    /// ```
    @objc func windowCallback(_ callback: JSValue) -> HSWebview

    /// Take files dropped on the page natively. While a function is set, a drag of files from
    /// Finder is handled by the window and the function is called with their paths, so you can
    /// read the files from disk instead of passing their bytes through the page. The page's own
    /// HTML5 `drop` event does not fire for files then; other drags (text, images from other
    /// apps) reach the page unchanged. While files are dragged over the window, the page is told
    /// with `window.__hsFileDrag(active)`, so it can highlight a drop target.
    /// - Parameter callback: {((paths: string[]) => void) | null} Called with the absolute paths of the dropped files (folders are left out). Pass null to hand file drops back to the page.
    /// - Returns: The web view, for chaining
    /// - Example:
    /// ```js
    /// wv.onFileDrop((paths) => paths.forEach((path) => console.log('dropped ' + path)))
    /// // in the page: window.__hsFileDrag = (on) => dropZone.classList.toggle('over', on)
    /// ```
    @objc func onFileDrop(_ callback: JSValue) -> HSWebview
}

@_documentation(visibility: private)
@MainActor
@objc class HSWebview: NSObject, HSWebviewAPI, HSTrackedObject, NSWindowDelegate {
    @objc var typeName = "HSWebview"

    @objc func toString() -> String {
        guard let window = nsWindow else { return "<\(typeName): no window>" }
        let size = "\(Int(window.frame.width))x\(Int(window.frame.height))"
        return "<\(typeName): \(size), \(window.isVisible ? "shown" : "hidden")>"
    }

    nonisolated override var description: String {
        MainActor.assumeIsolated { toString() }
    }

    private weak var tracker: HSObjectTracker<HSWebview>?

    // Window and view state
    private var windowFrame: CGRect
    // A web view with a window is active: the window, its page and its handlers stay until
    // close(), even if the user dropped their reference. That covers a hidden or pre-warmed
    // window too, whose page keeps running and can still post messages.
    private var nsWindow: NSWindow? {
        didSet { tracker?.setActive(self, nsWindow != nil) }
    }
    private var webView: HSWebviewDropView?
    private let configuration = WKWebViewConfiguration()
    private var userScripts: [WKUserScript] = []
    // Every handler set with setMessageHandler(), and which of them the page's content
    // controller has been told about (none until the window is built)
    private var messageHandlers: [String: JSCallback] = [:]
    private var installedHandlerNames: Set<String> = []

    // Styling
    private var isBorderless = true
    private var isClosable = true
    private var isResizable = false
    private var isTransparent = false
    private var windowLevel: NSWindow.Level = .floating
    private var canBecomeKeyOverride = true
    private var isNonActivating = false
    private var ignoresMouseEventsValue = false
    private var keepsRenderingInactive = false
    private var joinAllSpaces = false
    // nil = never touch NSWindow.hasShadow. Even assigning it its default re-engages shadow
    // computation on a transparent window, which traces near-invisible content
    // (backdrop-filter regions) as a visible ring.
    private var hasShadowOverride: Bool?
    private var cornerRadius: CGFloat = 0
    private var bgColor: NSColor?

    // Hover feeding for windows that get no pointer movement (see installHoverMonitors)
    private var hoverMonitors: [Any] = []
    private var hoverInside = false
    private var lastHoverFeed: TimeInterval = 0

    // What to load once the web view exists
    private enum PendingContent {
        case url(URL)
        case html(String, URL?)
    }
    private var pendingContent: PendingContent?

    // Callbacks
    private var lifecycleCallback: JSCallback?
    private var fileDropCallback: JSCallback?
    // True while the 'closing' callback runs, so a close() it makes doesn't call it again
    private var isNotifyingClose = false

    /// The window and the web view in it, once built. Read by tests.
    var hostWindow: NSWindow? { nsWindow }
    var hostedWebView: WKWebView? { webView }

    init(frame: CGRect, tracker: HSObjectTracker<HSWebview>) {
        self.windowFrame = frame
        self.tracker = tracker
        super.init()
    }

    isolated deinit {
        // A web view with a window is pinned, so by now close() or destroy() has normally run
        // and this only lets go of callbacks set on a web view that was never shown.
        removeHoverMonitors()
        detachCallbacks()
        // This may be the collector finalizing the wrapper, with JavaScriptCore's lock held, so
        // whatever belongs to WebKit is let go on the next turn of the main queue (see
        // releaseOutsideJavaScript).
        releaseOutsideJavaScript(configuration)
        if let window = nsWindow {
            // Not expected: a web view with a window is pinned
            window.delegate = nil
            let webView = self.webView
            DispatchQueue.main.async {
                webView?.removeFromSuperview()
                window.close()
            }
        }
        AKGarbage("deinit of HSWebview")
    }

    // MARK: - HSTrackedObject

    /// Closes the window and releases every callback. Called at module shutdown.
    func destroy() {
        close()
        detachCallbacks()
    }

    private func detachCallbacks() {
        for handler in messageHandlers.values { handler.detach(from: self) }
        messageHandlers.removeAll()
        lifecycleCallback?.detach(from: self)
        lifecycleCallback = nil
        fileDropCallback?.detach(from: self)
        fileDropCallback = nil
    }

    // MARK: - Content loading

    @objc func url(_ urlString: String) -> HSWebview {
        guard let url = parseURL(urlString) else {
            AKWarning("hs.webview.url: could not parse '\(urlString)'")
            return self
        }
        if let webView {
            webView.load(URLRequest(url: url))
        } else {
            pendingContent = .url(url)
        }
        return self
    }

    @objc func html(_ html: String, _ baseURL: JSValue) -> HSWebview {
        var base: URL?
        if baseURL.isString, let string = baseURL.toString(), !string.isEmpty {
            base = parseURL(string)
        }
        if let webView {
            webView.loadHTMLString(html, baseURL: base)
        } else {
            pendingContent = .html(html, base)
        }
        return self
    }

    private func parseURL(_ string: String) -> URL? {
        // The path of a file:// URL may start with a tilde; expand it
        if string.hasPrefix("file://") {
            let path = String(string.dropFirst("file://".count))
            return URL(fileURLWithPath: NSString(string: path).expandingTildeInPath)
        }
        return URL(string: string)
    }

    // MARK: - Window styling

    @objc func windowStyle(_ opts: JSValue) -> HSWebview {
        guard opts.isObject else { return self }
        if let titled = bool(in: opts, "titled") { isBorderless = !titled }
        if let closable = bool(in: opts, "closable") { isClosable = closable }
        if let resizable = bool(in: opts, "resizable") { isResizable = resizable }
        if let transparent = bool(in: opts, "transparent") { isTransparent = transparent }
        return self
    }

    private func bool(in opts: JSValue, _ key: String) -> Bool? {
        guard let value = opts.forProperty(key), !value.isUndefined, !value.isNull else { return nil }
        return value.toBool()
    }

    @objc func level(_ name: String) -> HSWebview {
        switch name {
        case "floating": windowLevel = .floating
        case "status": windowLevel = .statusBar
        case "screensaver": windowLevel = .screenSaver
        default:
            AKWarning("hs.webview.level: unknown level '\(name)', using floating")
            windowLevel = .floating
        }
        return self
    }

    @objc func canBecomeKey(_ value: Bool) -> HSWebview {
        canBecomeKeyOverride = value
        return self
    }

    @objc func nonActivating(_ value: Bool) -> HSWebview {
        isNonActivating = value
        return self
    }

    @objc func ignoresMouseEvents(_ value: Bool) -> HSWebview {
        ignoresMouseEventsValue = value
        return self
    }

    @objc func canJoinAllSpaces(_ value: Bool) -> HSWebview {
        joinAllSpaces = value
        return self
    }

    @objc func windowShadow(_ value: Bool) -> HSWebview {
        hasShadowOverride = value
        nsWindow?.hasShadow = value
        return self
    }

    @objc func windowCornerRadius(_ radius: Double) -> HSWebview {
        cornerRadius = CGFloat(radius)
        return self
    }

    @objc func developerExtras(_ enabled: Bool) -> HSWebview {
        // Takes effect on the WKWebView made when the window is built
        configuration.preferences.setValue(enabled, forKey: "developerExtrasEnabled")
        return self
    }

    @objc func backgroundColor(_ color: JSValue) -> HSWebview {
        if let swiftColor = color.toColor() {
            bgColor = NSColor(swiftColor)
        }
        // If the window is already up, apply it now
        if let window = nsWindow, let bgColor {
            applyBackground(window: window, color: bgColor)
        }
        return self
    }

    private func applyBackground(window: NSWindow, color: NSColor) {
        // Paint the wrapper's layer, not the NSWindow. The window stays clear, so that anything
        // outside the wrapper's rounded-corner mask is transparent; a window background would
        // show as dark squares at the corners.
        window.backgroundColor = .clear
        window.isOpaque = false
        if let wrapper = window.contentView {
            wrapper.wantsLayer = true
            wrapper.layer?.backgroundColor = color.cgColor
            // The corner mask may not be in place yet if this ran before the window was built
            if cornerRadius > 0 {
                wrapper.layer?.cornerRadius = cornerRadius
                wrapper.layer?.masksToBounds = true
            }
        }
        // Make the web view transparent, so the wrapper's colour shows until the page paints.
        // That is what removes the default white flash.
        webView?.setValue(false, forKey: "drawsBackground")
        webView?.wantsLayer = true
        webView?.layer?.backgroundColor = color.cgColor
    }

    // MARK: - Hover feeding (non-activating and click-through windows)

    // AppKit routes continuous mouse-moved events only to key windows, and a non-activating
    // panel never becomes key, so its page would learn about the pointer only on clicks. A
    // click-through window is invisible to the pointer altogether. WKWebView also drops
    // .mouseMoved events injected from outside for a window that was never key (measured), so
    // the native hover pipeline cannot be revived. Instead, while the window is visible, NSEvent
    // monitors watch pointer movement (the global one while Hammerspoon is inactive, the local
    // one while it is active) and hand the position to the page as a plain call:
    //
    //     window.__hsPointer(x, y, inside)   // CSS pixels, top-left origin
    //
    // Throttled to about 40 Hz. Leaving the window always delivers one `inside = false` sample.
    private var wantsHoverFeed: Bool { isNonActivating || ignoresMouseEventsValue }

    private func installHoverMonitors() {
        guard hoverMonitors.isEmpty else { return }
        let mask: NSEvent.EventTypeMask = [.mouseMoved, .leftMouseDragged]
        let global = NSEvent.addGlobalMonitorForEvents(matching: mask) { [weak self] _ in
            MainActor.assumeIsolated { self?.feedHover(at: NSEvent.mouseLocation) }
        }
        let local = NSEvent.addLocalMonitorForEvents(matching: mask) { [weak self] event in
            MainActor.assumeIsolated { self?.feedHover(at: NSEvent.mouseLocation) }
            return event
        }
        hoverMonitors = [global, local].compactMap { $0 }
    }

    private func removeHoverMonitors() {
        hoverMonitors.forEach(NSEvent.removeMonitor)
        hoverMonitors.removeAll()
        hoverInside = false
    }

    private func feedHover(at screenPoint: NSPoint) {
        guard let window = nsWindow, let webView, window.isVisible else { return }
        let now = ProcessInfo.processInfo.systemUptime
        if window.frame.contains(screenPoint) {
            // Throttle moves to about 40 Hz; entering always goes through
            if hoverInside && (now - lastHoverFeed) < 0.025 { return }
            hoverInside = true
            lastHoverFeed = now
            let local = window.convertPoint(fromScreen: screenPoint)
            let content = window.contentView
            let point = content?.convert(local, from: nil) ?? local
            let cssX = Int(point.x)
            let cssY = Int((content?.bounds.height ?? window.frame.height) - point.y)
            webView.evaluateJavaScript("window.__hsPointer && window.__hsPointer(\(cssX), \(cssY), true)",
                                       completionHandler: nil)
        } else if hoverInside {
            hoverInside = false
            lastHoverFeed = now
            webView.evaluateJavaScript("window.__hsPointer && window.__hsPointer(-1, -1, false)",
                                       completionHandler: nil)
        }
    }

    @objc func _simulateHover(_ x: Double, _ y: Double) {
        feedHover(at: NSPoint(x: x, y: y))
    }

    // MARK: - Lifecycle

    @objc func keepsRenderingWhenInactive(_ value: Bool) -> HSWebview {
        keepsRenderingInactive = value
        // Applies to the WKWebView made when the window is built, and to a live one
        configuration.preferences.inactiveSchedulingPolicy = value ? .none : .suspend
        if let webView { applyOcclusionOptOut(webView) }
        return self
    }

    // WebKit suspends a page whose window it counts as not visible, and an always-on-top
    // transparent overlay usually is "not visible": the window server drops fully clear surfaces
    // from its visible set, so `NSApp.occlusionState` lacks `.visible` for a menu-bar app whose
    // only window is the overlay. The page then parks (visibilityState 'hidden', rAF stopped),
    // and changes its scripts make run but never paint. `inactiveSchedulingPolicy` does not
    // cover this case (measured). The only switch is WebKit's occlusion-detection SPI, from the
    // same private-KVC family as the long-standing `drawsBackground` above. It is guarded by
    // responds(to:), so a WebKit that removes the SPI gets the suspending behaviour back, not a
    // crash on KVC.
    private func applyOcclusionOptOut(_ webView: WKWebView) {
        guard keepsRenderingInactive else { return }
        if webView.responds(to: NSSelectorFromString("_setWindowOcclusionDetectionEnabled:")) {
            webView.setValue(false, forKey: "windowOcclusionDetectionEnabled")
        } else {
            AKWarning("hs.webview.keepsRenderingWhenInactive: occlusion-detection SPI unavailable; the page may suspend while its window counts as not visible")
        }
    }

    @objc func show() -> HSWebview {
        buildWindowIfNeeded()
        guard let window = nsWindow else { return self }
        // Activate and make key on every show, so a window brought back from hide(), or shown
        // for the first time after prewarm(), takes keyboard focus and not just the front.
        if canBecomeKeyOverride && !isNonActivating {
            NSApp.activate(ignoringOtherApps: true)
        }
        // A non-activating panel that can become key takes the keyboard here without activating
        // the app (Spotlight-style). A window that refuses key status is not asked: AppKit logs
        // a warning otherwise.
        if window.canBecomeKey {
            window.makeKeyAndOrderFront(nil)
        }
        window.orderFrontRegardless()
        if wantsHoverFeed { installHoverMonitors() }
        return self
    }

    @objc func prewarm() -> HSWebview {
        buildWindowIfNeeded()
        return self
    }

    /// Builds the window and the WKWebView, and starts loading the content. Does nothing once
    /// the window exists. Never orders the window front or activates the app; the caller owns
    /// presentation.
    private func buildWindowIfNeeded() {
        guard nsWindow == nil else { return }
        if keepsRenderingInactive {
            configuration.preferences.inactiveSchedulingPolicy = .none
        }

        // The content controller, with every handler and script set so far
        let contentController = WKUserContentController()
        for name in messageHandlers.keys {
            contentController.add(HSWebviewScriptMessageHandler(target: self), name: name)
            installedHandlerNames.insert(name)
        }
        for script in userScripts { contentController.addUserScript(script) }
        configuration.userContentController = contentController

        // The web view: a drop view, so native file drops can be intercepted (see onFileDrop)
        let webView = HSWebviewDropView(frame: CGRect(origin: .zero, size: windowFrame.size),
                                        configuration: configuration)
        webView.autoresizingMask = [.width, .height]
        if isTransparent {
            webView.setValue(false, forKey: "drawsBackground")
        }
        self.webView = webView
        wireDropHandlers()

        // The window
        var styleMask: NSWindow.StyleMask = isBorderless ? [.borderless] : [.titled]
        if !isBorderless {
            if isClosable { styleMask.insert(.closable) }
            if isResizable { styleMask.insert(.resizable) }
        }
        let window: NSWindow
        if isNonActivating {
            // .nonactivatingPanel needs an NSPanel: clicks reach the page without activating the
            // app, so the frontmost app keeps focus.
            styleMask.insert(.nonactivatingPanel)
            let panel = HSWebviewNonActivatingPanel(contentRect: windowFrame, styleMask: styleMask, backing: .buffered, defer: false)
            panel.allowKey = canBecomeKeyOverride
            // An NSPanel hides when its app deactivates by default, which would take a
            // background app's overlay away on every focus change.
            panel.hidesOnDeactivate = false
            panel.becomesKeyOnlyIfNeeded = true
            panel.acceptsMouseMovedEvents = true
            window = panel
        } else if canBecomeKeyOverride {
            window = HSWebviewKeyAcceptingWindow(contentRect: windowFrame, styleMask: styleMask, backing: .buffered, defer: false)
        } else {
            window = NSWindow(contentRect: windowFrame, styleMask: styleMask, backing: .buffered, defer: false)
        }
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.level = windowLevel
        window.ignoresMouseEvents = ignoresMouseEventsValue
        if joinAllSpaces { window.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle] }

        // The content view is a wrapper around the web view, so a corner radius can be applied
        // without fighting the web view's own layer.
        let wrapper = NSView(frame: NSRect(origin: .zero, size: windowFrame.size))
        wrapper.autoresizesSubviews = true
        wrapper.addSubview(webView)
        window.contentView = wrapper
        if let hasShadowOverride { window.hasShadow = hasShadowOverride }

        if isTransparent {
            window.backgroundColor = .clear
            window.isOpaque = false
        }
        if cornerRadius > 0 {
            wrapper.wantsLayer = true
            wrapper.layer?.cornerRadius = cornerRadius
            wrapper.layer?.masksToBounds = true
            window.backgroundColor = .clear
            window.isOpaque = false
            webView.layer?.cornerRadius = cornerRadius
            webView.layer?.masksToBounds = true
        }
        // Paint the background colour before the window can be ordered front, so there is no
        // white flash while the page loads.
        if let bgColor {
            applyBackground(window: window, color: bgColor)
        }

        switch pendingContent {
        case .url(let url):
            if url.isFileURL {
                // Read access to the whole home directory, so the page can show files outside
                // its own directory (an image cache under ~/Library/Application Support, say).
                webView.loadFileURL(url, allowingReadAccessTo: FileManager.default.homeDirectoryForCurrentUser)
            } else {
                webView.load(URLRequest(url: url))
            }
        case .html(let source, let base):
            webView.loadHTMLString(source, baseURL: base)
        case .none:
            break
        }

        nsWindow = window
        applyOcclusionOptOut(webView)
    }

    @objc func hide() -> HSWebview {
        removeHoverMonitors()
        nsWindow?.orderOut(nil)
        return self
    }

    @objc func close() {
        guard nsWindow != nil else { return }
        removeHoverMonitors()
        notifyClosing(context: "hs.webview close")
        tearDown(closingWindow: true)
    }

    /// Calls the lifecycle callback with 'closing', while the window still exists. The callback
    /// commonly calls close() itself; that call takes the window down without a second callback.
    private func notifyClosing(context: String) {
        guard !isNotifyingClose else { return }
        isNotifyingClose = true
        defer { isNotifyingClose = false }
        lifecycleCallback?.value?.callSafely(withArguments: ["closing"], context: context)
    }

    /// Releases the page, its handlers and the window. Safe to call when they are already gone.
    /// - Parameter closingWindow: False when the window is closing by itself
    private func tearDown(closingWindow: Bool) {
        if let webView {
            let contentController = webView.configuration.userContentController
            for name in installedHandlerNames {
                contentController.removeScriptMessageHandler(forName: name)
            }
            webView.onFileDrop = nil
            webView.onFileDragActive = nil
            if closingWindow { webView.removeFromSuperview() }
            // This is usually a call from JavaScript, and WebKit must not be torn down while
            // JavaScriptCore holds its lock (see releaseOutsideJavaScript)
            releaseOutsideJavaScript(webView)
        }
        installedHandlerNames.removeAll()
        for handler in messageHandlers.values { handler.detach(from: self) }
        messageHandlers.removeAll()
        fileDropCallback?.detach(from: self)
        fileDropCallback = nil
        webView = nil

        if let window = nsWindow {
            window.delegate = nil
            if closingWindow { window.close() }
            releaseOutsideJavaScript(window)
        }
        nsWindow = nil
    }

    @objc func bringToFront() -> HSWebview {
        nsWindow?.orderFrontRegardless()
        return self
    }

    @objc func currentFrame() -> [String: Double]? {
        guard let frame = nsWindow?.frame else { return nil }
        return ["x": frame.origin.x, "y": frame.origin.y, "w": frame.size.width, "h": frame.size.height]
    }

    @objc func setFrame(_ rect: JSValue) -> HSWebview {
        guard rect.isObject else { return self }
        windowFrame = CGRect(x: rect.optionalNumber(forProperty: "x") ?? windowFrame.origin.x,
                             y: rect.optionalNumber(forProperty: "y") ?? windowFrame.origin.y,
                             width: rect.optionalNumber(forProperty: "w") ?? windowFrame.size.width,
                             height: rect.optionalNumber(forProperty: "h") ?? windowFrame.size.height)
        nsWindow?.setFrame(windowFrame, display: true, animate: false)
        return self
    }

    @objc func snapshotToPNG(_ path: String, _ callback: JSValue) {
        let completion = JSCallback(value: callback, owner: self, silentOnUndefined: true)
        guard let webView else {
            finishSnapshot(completion, error: "no window yet: call show() or prewarm() first")
            return
        }
        // WebKit calls the completion handler on the main actor
        webView.takeSnapshot(with: nil) { [weak self] image, error in
            guard error == nil, let image else {
                self?.finishSnapshot(completion, error: error?.localizedDescription ?? "no image returned")
                return
            }
            guard let tiff = image.tiffRepresentation,
                  let bitmap = NSBitmapImageRep(data: tiff),
                  let png = bitmap.representation(using: .png, properties: [:]) else {
                self?.finishSnapshot(completion, error: "PNG encode failed")
                return
            }
            do {
                try png.write(to: URL(fileURLWithPath: path))
                self?.finishSnapshot(completion, error: nil)
            } catch {
                self?.finishSnapshot(completion, error: "write failed: \(error.localizedDescription)")
            }
        }
    }

    private func finishSnapshot(_ completion: JSCallback?, error: String?) {
        if let error { AKWarning("hs.webview.snapshotToPNG: \(error)") }
        completion?.value?.callSafely(withArguments: [error == nil, error ?? NSNull()],
                                      context: "hs.webview snapshotToPNG")
        completion?.detach(from: self)
    }

    // MARK: - Bridge

    @objc func setMessageHandler(_ name: String, _ callback: JSValue) -> HSWebview {
        if callback.isNull || callback.isUndefined {
            if installedHandlerNames.remove(name) != nil {
                webView?.configuration.userContentController.removeScriptMessageHandler(forName: name)
            }
            messageHandlers.removeValue(forKey: name)?.detach(from: self)
            return self
        }
        guard let handler = JSCallback(value: callback, owner: self) else {
            AKWarning("hs.webview.setMessageHandler: callback must be a function for '\(name)'")
            return self
        }
        messageHandlers.updateValue(handler, forKey: name)?.detach(from: self)
        // Before the window is built there is no content controller; buildWindowIfNeeded() adds it
        if let webView, !installedHandlerNames.contains(name) {
            webView.configuration.userContentController.add(HSWebviewScriptMessageHandler(target: self), name: name)
            installedHandlerNames.insert(name)
        }
        return self
    }

    @objc func injectUserScript(_ source: String) -> HSWebview {
        let script = WKUserScript(source: source, injectionTime: .atDocumentStart, forMainFrameOnly: true)
        userScripts.append(script)
        webView?.configuration.userContentController.addUserScript(script)
        return self
    }

    @objc func evaluateJavaScript(_ script: String, _ callback: JSValue) {
        guard let webView else {
            AKWarning("hs.webview.evaluateJavaScript: no window yet: call show() or prewarm() first")
            return
        }
        guard let completion = JSCallback(value: callback, owner: self, silentOnUndefined: true) else {
            webView.evaluateJavaScript(script, completionHandler: nil)
            return
        }
        // WebKit calls the completion handler on the main actor
        webView.evaluateJavaScript(script) { [weak self] result, error in
            completion.value?.callSafely(withArguments: [result ?? NSNull(), error?.localizedDescription ?? NSNull()],
                                         context: "hs.webview evaluateJavaScript")
            if let self { completion.detach(from: self) }
        }
    }

    @objc func windowCallback(_ callback: JSValue) -> HSWebview {
        lifecycleCallback?.detach(from: self)
        lifecycleCallback = JSCallback(value: callback, owner: self, silentOnUndefined: true)
        return self
    }

    @objc func onFileDrop(_ callback: JSValue) -> HSWebview {
        let isNullish = callback.isNull || callback.isUndefined
        guard isNullish || callback.isFunction else {
            AKWarning("hs.webview.onFileDrop: callback must be a function")
            return self
        }
        fileDropCallback?.detach(from: self)
        fileDropCallback = isNullish ? nil : JSCallback(value: callback, owner: self)
        wireDropHandlers()
        return self
    }

    /// Points the drop view's native handlers at the current file-drop callback, or clears them.
    /// A non-nil `onFileDrop` closure is also what the drop view checks to decide whether to
    /// intercept a file drag or leave it to WebKit. Called when the callback changes, and once
    /// the drop view is built.
    private func wireDropHandlers() {
        guard let webView else { return }
        guard fileDropCallback != nil else {
            webView.onFileDrop = nil
            webView.onFileDragActive = nil
            return
        }
        webView.onFileDrop = { [weak self] paths in
            self?.fileDropCallback?.value?.callSafely(withArguments: [paths], context: "hs.webview onFileDrop")
        }
        webView.onFileDragActive = { [weak self] active in
            self?.webView?.evaluateJavaScript("window.__hsFileDrag && window.__hsFileDrag(\(active))",
                                              completionHandler: nil)
        }
    }

    /// Delivers a message the page posted to the handler registered under its name.
    fileprivate func dispatchScriptMessage(_ message: WKScriptMessage) {
        guard let handler = messageHandlers[message.name]?.value else { return }
        // The body arrives already converted (dictionary, array, string, number or null)
        handler.callSafely(withArguments: [message.body], context: "hs.webview message handler \(message.name)")
    }

    // MARK: - NSWindowDelegate

    // The window is closing by itself (a titled window's close button). close() takes the
    // delegate away first, so this never runs for a close it makes.
    func windowWillClose(_ notification: Notification) {
        removeHoverMonitors()
        notifyClosing(context: "hs.webview windowWillClose")
        tearDown(closingWindow: false)
    }
}

// MARK: - Window classes

/// A borderless window refuses key status unless it says otherwise.
@MainActor
private final class HSWebviewKeyAcceptingWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

/// The host for `nonActivating(true)`. An NSPanel with `.nonactivatingPanel` lets the page take
/// mouse input (and the keyboard, when allowed) while the frontmost app stays active. Never
/// main: an overlay must not take the main-window role from real document windows.
@MainActor
private final class HSWebviewNonActivatingPanel: NSPanel {
    var allowKey = false
    override var canBecomeKey: Bool { allowKey }
    override var canBecomeMain: Bool { false }
}

/// WKUserContentController retains its script message handlers strongly. This weak holder stops
/// that being a cycle (web view, configuration, content controller, handler, web view).
@MainActor
private final class HSWebviewScriptMessageHandler: NSObject, WKScriptMessageHandler {
    weak var target: HSWebview?

    init(target: HSWebview) {
        self.target = target
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        target?.dispatchScriptMessage(message)
    }
}

// MARK: - Native file drop

/// A WKWebView that reports native file drops. WKWebView already registers as a destination for
/// file drags (for `<input type=file>` and editable content), so overriding the dragging
/// destination methods lets a file drop be intercepted and its real paths handed to JavaScript,
/// which can then read the file from disk; otherwise the page would have to pass the bytes
/// through the bridge. Only file drags are intercepted, and only while `onFileDrop` is set;
/// every other drag, and every drag when no handler is set, goes to WebKit through `super`.
@MainActor
private final class HSWebviewDropView: WKWebView {
    /// Set while JavaScript has a file-drop handler; nil means "behave like a plain WKWebView"
    var onFileDrop: (([String]) -> Void)?
    /// Called with true and false as a file drag enters and leaves, to drive the page's highlight
    var onFileDragActive: ((Bool) -> Void)?

    // Per-drag state. The drag pasteboard does not change during a drag, so it is read once on
    // entry and the result kept (draggingUpdated is called continuously). `didSignalActive`
    // pairs every highlight `true` with exactly one `false`, even if the handler is removed
    // during the drag.
    private var sessionFiles: [URL]?
    private var didSignalActive = false

    /// The regular files in the drag. Folders, promises and non-file drags are left out: the
    /// path is for reading a file from disk.
    private func filesForSession(_ sender: NSDraggingInfo) -> [URL] {
        if let sessionFiles { return sessionFiles }
        var files: [URL] = []
        if onFileDrop != nil {
            let options: [NSPasteboard.ReadingOptionKey: Any] = [.urlReadingFileURLsOnly: true]
            let urls = sender.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: options) as? [URL] ?? []
            files = urls.filter { (try? $0.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true }
        }
        sessionFiles = files
        return files
    }

    /// Ends the drag: sends the paired `false` if `true` was sent, and forgets the files.
    private func endSession() {
        if didSignalActive {
            onFileDragActive?(false)
            didSignalActive = false
        }
        sessionFiles = nil
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        // Make sure file URLs are a registered drag type, even on a WebKit that didn't register
        // them. Appended, so WebKit's own types are kept.
        if unsafe window != nil, !registeredDraggedTypes.contains(.fileURL) {
            registerForDraggedTypes(registeredDraggedTypes + [.fileURL])
        }
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        sessionFiles = nil
        if !filesForSession(sender).isEmpty {
            if !didSignalActive {
                onFileDragActive?(true)
                didSignalActive = true
            }
            return .copy
        }
        return super.draggingEntered(sender)
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        if !filesForSession(sender).isEmpty { return .copy }
        return super.draggingUpdated(sender)
    }

    override func draggingExited(_ sender: NSDraggingInfo?) {
        endSession()
        super.draggingExited(sender)
    }

    override func prepareForDragOperation(_ sender: NSDraggingInfo) -> Bool {
        if !filesForSession(sender).isEmpty { return true }
        return super.prepareForDragOperation(sender)
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let files = filesForSession(sender)
        guard !files.isEmpty else {
            endSession()
            return super.performDragOperation(sender)
        }
        let deliver = onFileDrop
        endSession() // clear the highlight before the handler runs, which may be slow
        deliver?(files.map(\.path))
        return true
    }
}

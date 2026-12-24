//
//  HSWebviewIntegrationTests.swift
//  Hammerspoon 2Tests
//
//  Tests for the fork's hs.webview module.
//
//  No test here puts a window in front of anything. Most build the window with prewarm(), which
//  never orders it in. The few that need a visible window show it far outside every screen, as a
//  window that cannot become key, so the app is never activated.
//

import Testing
import Foundation
import JavaScriptCore
import AppKit
import WebKit
@testable import Hammerspoon_2

/// A frame far outside every screen
private let offScreen = "x: -30000, y: -30000, w: 400, h: 300"

@MainActor
private func makeHarness() -> JSTestHarness {
    let harness = JSTestHarness()
    harness.loadModule(HSWebviewModule.self, as: "webview")
    return harness
}

/// The native object behind the JavaScript global `name`
@MainActor
private func webview(_ harness: JSTestHarness, _ name: String = "wv") -> HSWebview? {
    harness.evalValue(name)?.toObjectOf(HSWebview.self) as? HSWebview
}

/// A page that calls the `ready` message handler when its script has run, after `script`.
private func page(_ script: String) -> String {
    "'<!doctype html><html><body style=\"margin:0;background:#ff0000\"><script>\(script);"
        + "webkit.messageHandlers.ready.postMessage(1)</script></body></html>'"
}

/// Waits for the page to call its `ready` handler. Needs `.setMessageHandler('ready', onReady)`.
@MainActor
private func waitUntilReady(_ harness: JSTestHarness) async -> Bool {
    await harness.waitForAsync(timeout: 20.0) { harness.evalBool("ready") == true }
}

private let readyGlobals = "var ready = false; function onReady() { ready = true }"

@Suite("hs.webview")
@MainActor
struct HSWebviewIntegrationTests {

    // MARK: - The object

    @Suite("API")
    @MainActor
    struct APITests {
        @Test("create() returns a web view with every member that is in use, and none of the retired ones")
        func testMembers() {
            let harness = makeHarness()
            harness.eval("var wv = hs.webview.create({\(offScreen)})")
            let kept = ["url", "html", "windowStyle", "level", "canBecomeKey", "nonActivating",
                        "ignoresMouseEvents", "canJoinAllSpaces", "windowShadow", "windowCornerRadius",
                        "backgroundColor", "keepsRenderingWhenInactive", "developerExtras", "show",
                        "prewarm", "hide", "close", "bringToFront", "currentFrame", "setFrame",
                        "snapshotToPNG", "setMessageHandler", "injectUserScript", "evaluateJavaScript",
                        "windowCallback", "onFileDrop", "_simulateHover"]
            for member in kept {
                #expect(harness.evalTypeOf("wv.\(member)") == "function", "wv.\(member) should be a function")
            }
            for member in ["center", "reload", "_simulateFileDrop"] {
                #expect(harness.evalTypeOf("wv.\(member)") == "undefined", "wv.\(member) was retired")
            }
            #expect(harness.evalTypeOf("hs.webview.new") == "undefined")
            #expect(harness.evalString("wv.typeName") == "HSWebview")
            #expect(!harness.hasException)
        }

        @Test("create() without a rect returns null")
        func testCreateWithoutRect() {
            let harness = makeHarness()
            harness.expectTrue("hs.webview.create() === null")
            harness.expectTrue("hs.webview.create('nope') === null")
            #expect(!harness.hasException)
        }

        @Test("Every configuring call returns the web view, for chaining")
        func testChaining() {
            let harness = makeHarness()
            harness.eval("""
                var wv = hs.webview.create({\(offScreen)})
                var chained = [
                    wv.url('https://example.com'), wv.html('<p>hi</p>', null), wv.html('<p>hi</p>'),
                    wv.windowStyle({titled: false, closable: false, transparent: true}),
                    wv.level('status'), wv.canBecomeKey(false), wv.nonActivating(true),
                    wv.ignoresMouseEvents(true), wv.canJoinAllSpaces(true), wv.windowShadow(false),
                    wv.windowCornerRadius(12), wv.backgroundColor('#18181C'),
                    wv.keepsRenderingWhenInactive(true), wv.developerExtras(true),
                    wv.setFrame({x: -30000, y: -30000, w: 300, h: 200}),
                    wv.setMessageHandler('bridge', () => {}), wv.setMessageHandler('bridge', null),
                    wv.injectUserScript('window.__x = 1'), wv.windowCallback(() => {}),
                    wv.onFileDrop(() => {}), wv.onFileDrop(null), wv.hide(), wv.bringToFront()
                ]
                """)
            #expect(!harness.hasException)
            harness.expectTrue("chained.length === 23 && chained.every((value) => value === wv)")
        }

        @Test("Before a window is built there is no frame, evaluateJavaScript does nothing and snapshotToPNG reports why")
        func testBeforeWindow() {
            let harness = makeHarness()
            harness.eval("""
                var wv = hs.webview.create({\(offScreen)}).html('<p>hi</p>', null)
                var evaluated = false, snapshot = null
                wv.evaluateJavaScript('1 + 1', () => { evaluated = true })
                wv.snapshotToPNG('/nonexistent/never-written.png', (ok, error) => { snapshot = [ok, error] })
                """)
            #expect(!harness.hasException)
            harness.expectTrue("wv.currentFrame() === null")
            harness.expectFalse("evaluated")
            harness.expectTrue("snapshot[0] === false && /no window yet/.test(snapshot[1])")
            #expect(webview(harness)?.hostWindow == nil)
        }
    }

    // MARK: - The window

    @Suite("Window")
    @MainActor
    struct WindowTests {
        /// Builds `wv` with prewarm() after applying `configuration`, and returns its window.
        private func prewarmed(_ harness: JSTestHarness, _ configuration: String = "") throws -> NSWindow {
            harness.eval("var wv = hs.webview.create({\(offScreen)})\(configuration).html('<p>hi</p>', null).prewarm()")
            #expect(!harness.hasException)
            return try #require(webview(harness)?.hostWindow)
        }

        @Test("prewarm() builds a hidden, borderless, floating window with the frame asked for")
        func testPrewarmDefaults() throws {
            let harness = makeHarness()
            let window = try prewarmed(harness)
            #expect(!window.isVisible)
            #expect(window.frame == NSRect(x: -30000, y: -30000, width: 400, height: 300))
            #expect(!window.styleMask.contains(.titled))
            #expect(window.level == .floating)
            #expect(window.canBecomeKey)
            #expect(!window.ignoresMouseEvents)
            #expect(!window.collectionBehavior.contains(.canJoinAllSpaces))
            #expect(!(window is NSPanel))
            harness.eval("var frame = wv.currentFrame()")
            harness.expectTrue("frame.x === -30000 && frame.y === -30000 && frame.w === 400 && frame.h === 300")
            harness.expectTrue("Object.keys(frame).sort().join(',') === 'h,w,x,y'")
            harness.expectTrue("hs.webview.toString() === '<hs.webview: 1 window>'")
        }

        @Test("A rect with missing keys gets x and y of 0, a width of 800 and a height of 600")
        func testRectDefaults() {
            let harness = makeHarness()
            harness.eval("var wv = hs.webview.create({}).prewarm()")
            #expect(webview(harness)?.hostWindow?.frame == NSRect(x: 0, y: 0, width: 800, height: 600))
            #expect(webview(harness)?.hostWindow?.isVisible == false)
        }

        @Test("level() names map to window levels, and an unknown name means floating")
        func testLevels() throws {
            let levels: [(name: String, level: NSWindow.Level)] = [
                ("floating", .floating), ("status", .statusBar), ("screensaver", .screenSaver), ("nonsense", .floating)
            ]
            for (name, level) in levels {
                let harness = makeHarness()
                // Set another level first, so that the default is not what is being read
                let window = try prewarmed(harness, ".level('\(name == "status" ? "screensaver" : "status")').level('\(name)')")
                #expect(window.level == level, "level('\(name)')")
            }
        }

        @Test("nonActivating(true) hosts the page in a non-activating panel that stays when the app deactivates")
        func testNonActivatingPanel() throws {
            let harness = makeHarness()
            let window = try prewarmed(harness, ".nonActivating(true).canBecomeKey(false)")
            let panel = try #require(window as? NSPanel)
            #expect(panel.styleMask.contains(.nonactivatingPanel))
            #expect(!panel.hidesOnDeactivate)
            #expect(!panel.canBecomeKey)
            #expect(!panel.canBecomeMain)

            let other = makeHarness()
            let keyPanel = try prewarmed(other, ".nonActivating(true)")
            #expect(keyPanel is NSPanel)
            #expect(keyPanel.canBecomeKey, "A non-activating panel takes the keyboard unless canBecomeKey(false)")
        }

        @Test("canBecomeKey(false) makes a window that refuses key status")
        func testCannotBecomeKey() throws {
            let harness = makeHarness()
            let window = try prewarmed(harness, ".canBecomeKey(false)")
            #expect(!window.canBecomeKey)
            #expect(!(window is NSPanel))
        }

        @Test("ignoresMouseEvents(true) and canJoinAllSpaces(true) reach the window")
        func testClickThroughOnAllSpaces() throws {
            let harness = makeHarness()
            let window = try prewarmed(harness, ".ignoresMouseEvents(true).canJoinAllSpaces(true)")
            #expect(window.ignoresMouseEvents)
            #expect(window.collectionBehavior.isSuperset(of: [.canJoinAllSpaces, .stationary, .ignoresCycle]))
        }

        @Test("windowShadow(false) turns the system shadow off, before and after the window is built")
        func testWindowShadow() throws {
            let harness = makeHarness()
            let window = try prewarmed(harness, ".windowShadow(false)")
            #expect(!window.hasShadow)
            harness.eval("wv.windowShadow(true)")
            #expect(window.hasShadow)
            harness.eval("wv.windowShadow(false)")
            #expect(!window.hasShadow)
        }

        @Test("A transparent window is clear, and so is its web view")
        func testTransparent() throws {
            let harness = makeHarness()
            let window = try prewarmed(harness, ".windowStyle({titled: false, closable: false, transparent: true})")
            #expect(!window.isOpaque)
            #expect(window.backgroundColor == .clear)
            #expect(webview(harness)?.hostedWebView?.value(forKey: "drawsBackground") as? Bool == false)
        }

        @Test("windowStyle({titled, closable, resizable}) makes a titled window")
        func testTitledStyle() throws {
            let harness = makeHarness()
            let window = try prewarmed(harness, ".windowStyle({titled: true, closable: true, resizable: true})")
            #expect(window.styleMask.isSuperset(of: [.titled, .closable, .resizable]))

            let other = makeHarness()
            let plain = try prewarmed(other, ".windowStyle({titled: true, closable: false})")
            #expect(plain.styleMask.contains(.titled))
            #expect(!plain.styleMask.contains(.closable))
            #expect(!plain.styleMask.contains(.resizable))
        }

        @Test("backgroundColor() and windowCornerRadius() style the layer behind the page")
        func testBackgroundAndCorners() throws {
            let harness = makeHarness()
            let window = try prewarmed(harness, ".backgroundColor('#18181C').windowCornerRadius(12)")
            let layer = try #require(window.contentView?.layer)
            #expect(layer.cornerRadius == 12)
            #expect(layer.masksToBounds)
            #expect(window.backgroundColor == .clear, "The window stays clear so the rounded corners show through")
            func components(_ color: CGColor?) -> [Int] {
                let srgb = color?.converted(to: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(), intent: .defaultIntent, options: nil)
                return (srgb?.components ?? []).map { Int(($0 * 255).rounded()) }
            }
            #expect(components(layer.backgroundColor) == [0x18, 0x18, 0x1C, 255])

            // On a live window too
            harness.eval("wv.backgroundColor('#00000000')")
            #expect(components(layer.backgroundColor) == [0, 0, 0, 0])
        }

        @Test("keepsRenderingWhenInactive(true) and developerExtras(true) configure the web view")
        func testWebViewPreferences() throws {
            let harness = makeHarness()
            _ = try prewarmed(harness, ".keepsRenderingWhenInactive(true).developerExtras(true)")
            let preferences = try #require(webview(harness)?.hostedWebView?.configuration.preferences)
            #expect(preferences.inactiveSchedulingPolicy == .none)
            #expect(preferences.value(forKey: "developerExtrasEnabled") as? Bool == true)

            let other = makeHarness()
            _ = try prewarmed(other)
            let defaults = try #require(webview(other)?.hostedWebView?.configuration.preferences)
            #expect(defaults.inactiveSchedulingPolicy != .none)
            #expect(defaults.value(forKey: "developerExtrasEnabled") as? Bool == false)
        }

        @Test("setFrame() moves and resizes the window, keeping what it is not given")
        func testSetFrame() throws {
            let harness = makeHarness()
            let window = try prewarmed(harness)
            harness.eval("wv.setFrame({x: -31000, y: -29000, w: 640, h: 480})")
            #expect(window.frame == NSRect(x: -31000, y: -29000, width: 640, height: 480))
            harness.eval("wv.setFrame({w: 320})")
            #expect(window.frame == NSRect(x: -31000, y: -29000, width: 320, height: 480))
            harness.expectTrue("wv.currentFrame().w === 320 && wv.currentFrame().y === -29000")
            #expect(!harness.hasException)
        }

        @Test("setFrame() before the window is built sets the frame it is built with")
        func testSetFrameBeforeBuild() {
            let harness = makeHarness()
            harness.eval("var wv = hs.webview.create({\(offScreen)}).setFrame({x: -32000, h: 111}).prewarm()")
            #expect(webview(harness)?.hostWindow?.frame == NSRect(x: -32000, y: -30000, width: 400, height: 111))
        }

        @Test("show(), hide() and bringToFront() order a window that cannot become key in and out")
        func testShowHide() throws {
            let harness = makeHarness()
            let window = try prewarmed(harness, ".nonActivating(true).canBecomeKey(false)")
            let wasActive = NSApp.isActive
            harness.eval("wv.show()")
            #expect(window.isVisible)
            #expect(!window.isKeyWindow)
            #expect(window.frame.origin == NSPoint(x: -30000, y: -30000), "The window must stay where it was put")
            harness.eval("wv.hide()")
            #expect(!window.isVisible)
            harness.eval("wv.show().bringToFront()")
            #expect(window.isVisible)
            #expect(NSApp.isActive == wasActive, "Showing a non-activating window must not activate the app")
            harness.eval("wv.close()")
            #expect(!window.isVisible)
            #expect(!harness.hasException)
        }

        @Test("close() calls the window callback once, while the window still exists, then takes the window down")
        func testClose() throws {
            let harness = makeHarness()
            harness.eval("""
                var events = [], frameInCallback = null
                var wv = hs.webview.create({\(offScreen)})
                    .windowCallback((event) => {
                        events.push(event)
                        frameInCallback = wv.currentFrame()
                        wv.close()   // as a window callback commonly does
                    })
                    .setMessageHandler('bridge', () => {})
                    .prewarm()
                """)
            let object = try #require(webview(harness))
            #expect(object.hostWindow != nil)
            harness.eval("wv.close()")
            #expect(!harness.hasException)
            harness.expectTrue("events.length === 1 && events[0] === 'closing'")
            harness.expectTrue("frameInCallback !== null && frameInCallback.w === 400")
            harness.expectTrue("wv.currentFrame() === null")
            #expect(object.hostWindow == nil)
            #expect(object.hostedWebView == nil)
            harness.expectTrue("hs.webview.toString() === '<hs.webview: 0 windows>'")

            harness.eval("wv.close()")
            harness.expectTrue("events.length === 1")
            #expect(!harness.hasException)
        }

        @Test("A window that AppKit closes calls the window callback and is forgotten")
        func testClosedByAppKit() throws {
            let harness = makeHarness()
            harness.eval("""
                var events = []
                var wv = hs.webview.create({\(offScreen)})
                    .windowStyle({titled: true, closable: true})
                    .windowCallback((event) => { events.push(event) })
                    .prewarm()
                """)
            let object = try #require(webview(harness))
            let window = try #require(object.hostWindow)
            window.close()
            harness.expectTrue("events.length === 1 && events[0] === 'closing'")
            harness.expectTrue("wv.currentFrame() === null")
            #expect(object.hostWindow == nil)
            harness.expectTrue("hs.webview.toString() === '<hs.webview: 0 windows>'")
            #expect(!harness.hasException)
        }
    }

    // MARK: - The page

    /// These load real pages, so they need the web content process to start in the test host.
    @Suite("Page")
    @MainActor
    struct PageTests {
        @Test("A message the page posts reaches its handler, with its body")
        func testMessageHandler() async {
            let harness = makeHarness()
            harness.eval("""
                var messages = []
                var wv = hs.webview.create({\(offScreen)})
                    .setMessageHandler('bridge', (body) => { messages.push(body) })
                    .html('<script>webkit.messageHandlers.bridge.postMessage({text: "hello", n: 41, list: [1, "two"]})</script>', null)
                    .prewarm()
                """)
            #expect(!harness.hasException)
            #expect(await harness.waitForAsync(timeout: 20.0) { harness.evalInt("messages.length") == 1 })
            harness.expectTrue("messages[0].text === 'hello' && messages[0].n === 41 && messages[0].list[1] === 'two'")
        }

        @Test("A handler can be added, replaced and removed after the window is built")
        func testHandlersOnALiveWindow() async {
            let harness = makeHarness()
            harness.eval("""
                \(readyGlobals)
                var first = [], second = [], types = []
                var wv = hs.webview.create({\(offScreen)})
                    .setMessageHandler('ready', onReady)
                    .html(\(page("")), null)
                    .prewarm()
                """)
            #expect(await waitUntilReady(harness))

            harness.eval("""
                wv.setMessageHandler('late', (body) => { first.push(body) })
                wv.evaluateJavaScript('webkit.messageHandlers.late.postMessage("one")', null)
                """)
            #expect(await harness.waitForAsync(timeout: 10.0) { harness.evalInt("first.length") == 1 })

            harness.eval("""
                wv.setMessageHandler('late', (body) => { second.push(body) })
                wv.evaluateJavaScript('webkit.messageHandlers.late.postMessage("two")', null)
                """)
            #expect(await harness.waitForAsync(timeout: 10.0) { harness.evalInt("second.length") == 1 })
            harness.expectTrue("first.length === 1 && second[0] === 'two'")

            harness.eval("""
                wv.setMessageHandler('late', null)
                wv.evaluateJavaScript('typeof webkit.messageHandlers.late', (type) => { types.push(type) })
                """)
            #expect(await harness.waitForAsync(timeout: 10.0) { harness.evalInt("types.length") == 1 })
            harness.expectTrue("types[0] === 'undefined'")
            #expect(!harness.hasException)
        }

        @Test("An injected user script runs before the page's own scripts")
        func testUserScript() async {
            let harness = makeHarness()
            harness.eval("""
                var messages = []
                var wv = hs.webview.create({\(offScreen)})
                    .injectUserScript('window.__early = "set before the page ran"')
                    .setMessageHandler('bridge', (body) => { messages.push(body) })
                    .html('<script>webkit.messageHandlers.bridge.postMessage(String(window.__early))</script>', null)
                    .prewarm()
                """)
            #expect(await harness.waitForAsync(timeout: 20.0) { harness.evalInt("messages.length") == 1 })
            harness.expectTrue("messages[0] === 'set before the page ran'")
        }

        @Test("evaluateJavaScript() calls back with the result, or with what went wrong")
        func testEvaluateJavaScript() async {
            let harness = makeHarness()
            harness.eval("""
                \(readyGlobals)
                var results = {}
                var wv = hs.webview.create({\(offScreen)})
                    .setMessageHandler('ready', onReady)
                    .html(\(page("window.answer = 6 * 7")), null)
                    .prewarm()
                """)
            #expect(await waitUntilReady(harness))
            harness.eval("""
                wv.evaluateJavaScript('window.answer', (result, error) => { results.value = [result, error] })
                wv.evaluateJavaScript('nope.nope.nope', (result, error) => { results.failure = [result, error] })
                wv.evaluateJavaScript('void 0', (result, error) => { results.nothing = [result, error] })
                wv.evaluateJavaScript('window.answer = 43', null)
                wv.evaluateJavaScript('window.answer', (result) => { results.later = result })
                """)
            #expect(!harness.hasException)
            #expect(await harness.waitForAsync(timeout: 10.0) { harness.evalInt("Object.keys(results).length") == 4 })
            harness.expectTrue("results.value[0] === 42 && results.value[1] === null")
            harness.expectTrue("results.failure[0] === null && typeof results.failure[1] === 'string' && results.failure[1].length > 0")
            harness.expectTrue("results.nothing[0] === null && results.nothing[1] === null")
            harness.expectTrue("results.later === 43")
        }

        @Test("url() loads a file under the home directory, written with a tilde")
        func testFileURL() async throws {
            let name = "hs2-webview-test-\(UUID().uuidString).html"
            let caches = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Caches")
            let file = caches.appendingPathComponent(name)
            try "<script>webkit.messageHandlers.bridge.postMessage(location.protocol)</script>"
                .write(to: file, atomically: true, encoding: .utf8)
            defer { try? FileManager.default.removeItem(at: file) }

            let harness = makeHarness()
            harness.eval("""
                var messages = []
                var wv = hs.webview.create({\(offScreen)})
                    .setMessageHandler('bridge', (body) => { messages.push(body) })
                    .url('file://~/Library/Caches/\(name)')
                    .prewarm()
                """)
            #expect(await harness.waitForAsync(timeout: 20.0) { harness.evalInt("messages.length") == 1 })
            harness.expectTrue("messages[0] === 'file:'")
        }

        @Test("The pointer over a non-activating window is published to the page as __hsPointer(x, y, inside)")
        func testHoverFeed() async throws {
            let harness = makeHarness()
            harness.eval("""
                \(readyGlobals)
                var samples = []
                var wv = hs.webview.create({\(offScreen)})
                    .nonActivating(true)
                    .canBecomeKey(false)
                    .setMessageHandler('ready', onReady)
                    .setMessageHandler('hover', (sample) => { samples.push(sample) })
                    .html(\(page("window.__hsPointer = (x, y, inside) => webkit.messageHandlers.hover.postMessage({x: x, y: y, inside: inside})")), null)
                    .show()
                """)
            #expect(await waitUntilReady(harness))
            #expect(webview(harness)?.hostWindow?.isVisible == true)

            // 100 points from the left edge and 250 up from the bottom of a window 300 high is
            // (100, 50) in the page, whose y is measured down from the top
            harness.eval("wv._simulateHover(-30000 + 100, -30000 + 250)")
            #expect(await harness.waitForAsync(timeout: 10.0) {
                harness.evalBool("samples.some((s) => s.inside === true && s.x === 100 && s.y === 50)") == true
            })

            harness.eval("wv._simulateHover(0, 0)")
            #expect(await harness.waitForAsync(timeout: 10.0) {
                harness.evalBool("samples.some((s) => s.inside === false && s.x === -1 && s.y === -1)") == true
            })

            // A hidden window gets nothing
            harness.eval("wv.hide(); samples.length = 0; wv._simulateHover(-30000 + 100, -30000 + 250)")
            _ = await harness.waitForAsync(timeout: 0.5) { false }
            harness.expectTrue("samples.length === 0")
            harness.eval("wv.close()")
            #expect(!harness.hasException)
        }

        @Test("Files dragged onto the page are delivered as paths, and the page is told while they are over it")
        func testFileDrop() async throws {
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent("hs2-webview-drop-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: folder.appendingPathComponent("a folder"), withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: folder) }
            let files = [folder.appendingPathComponent("a.txt"), folder.appendingPathComponent("picture.png")]
            for file in files { try Data("x".utf8).write(to: file) }

            let pasteboard = NSPasteboard.withUniqueName()
            defer { pasteboard.releaseGlobally() }
            pasteboard.clearContents()
            #expect(pasteboard.writeObjects((files + [folder.appendingPathComponent("a folder")]).map { $0 as NSURL }))
            let drag = FakeDrag(pasteboard: pasteboard)

            let harness = makeHarness()
            harness.eval("""
                \(readyGlobals)
                var dropped = null, replaced = null, drags = []
                var wv = hs.webview.create({\(offScreen)})
                    .canBecomeKey(false)
                    .onFileDrop((paths) => { dropped = paths })
                    .setMessageHandler('ready', onReady)
                    .setMessageHandler('drag', (active) => { drags.push(active) })
                    .html(\(page("window.__hsFileDrag = (active) => webkit.messageHandlers.drag.postMessage(active)")), null)
                    .prewarm()
                """)
            #expect(await waitUntilReady(harness))
            let view = try #require(webview(harness)?.hostedWebView)

            #expect(view.draggingEntered(drag) == .copy)
            #expect(view.draggingUpdated(drag) == .copy)
            #expect(await harness.waitForAsync(timeout: 10.0) { harness.evalInt("drags.length") == 1 })
            harness.expectTrue("drags[0] === true")
            harness.expectTrue("dropped === null")

            #expect(view.prepareForDragOperation(drag))
            #expect(view.performDragOperation(drag))
            let dropped = (harness.eval("dropped") as? [String] ?? []).map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path }
            #expect(dropped == files.map { $0.resolvingSymlinksInPath().path }, "Only the regular files, in order")
            #expect(await harness.waitForAsync(timeout: 10.0) { harness.evalInt("drags.length") == 2 })
            harness.expectTrue("drags[1] === false")

            // A drag that leaves without a drop clears the highlight and delivers nothing
            harness.eval("dropped = null; wv.onFileDrop((paths) => { replaced = paths })")
            #expect(view.draggingEntered(drag) == .copy)
            view.draggingExited(drag)
            #expect(await harness.waitForAsync(timeout: 10.0) { harness.evalInt("drags.length") == 4 })
            harness.expectTrue("drags[2] === true && drags[3] === false && dropped === null && replaced === null")

            // The replacement handler gets the next drop
            #expect(view.draggingEntered(drag) == .copy)
            #expect(view.performDragOperation(drag))
            harness.expectTrue("dropped === null && Array.isArray(replaced) && replaced.length === 2")
            #expect(!harness.hasException)
        }

        @Test("snapshotToPNG() writes the rendered page of a window that was never shown")
        func testSnapshot() async throws {
            let path = NSTemporaryDirectory() + "hs2-webview-snapshot-\(UUID().uuidString).png"
            defer { try? FileManager.default.removeItem(atPath: path) }
            let harness = makeHarness()
            harness.context.setObject(path, forKeyedSubscript: "snapshotPath" as NSString)
            harness.eval("""
                \(readyGlobals)
                var snapshot = null
                var wv = hs.webview.create({\(offScreen)})
                    .setMessageHandler('ready', onReady)
                    .html(\(page("")), null)
                    .prewarm()
                """)
            #expect(await waitUntilReady(harness))
            harness.eval("wv.snapshotToPNG(snapshotPath, (ok, error) => { snapshot = [ok, error] })")
            #expect(await harness.waitForAsync(timeout: 20.0) { harness.evalBool("snapshot !== null") == true })
            harness.expectTrue("snapshot[0] === true && snapshot[1] === null")

            let bitmap = try #require(NSBitmapImageRep(data: try Data(contentsOf: URL(fileURLWithPath: path))))
            #expect(bitmap.pixelsWide % 400 == 0 && bitmap.pixelsWide >= 400)
            #expect(bitmap.pixelsHigh % 300 == 0 && bitmap.pixelsHigh >= 300)
            // The page's background is pure red. The pixel is read as it is stored: converting
            // it to another colour space would move it off pure red.
            let centre = try #require(bitmap.colorAt(x: bitmap.pixelsWide / 2, y: bitmap.pixelsHigh / 2))
            try #require(centre.colorSpace.colorSpaceModel == .rgb)
            #expect(centre.redComponent > 0.9 && centre.greenComponent < 0.1 && centre.blueComponent < 0.1,
                    "The centre of the snapshot is \(centre)")

            harness.eval("snapshot = null; wv.snapshotToPNG('/nonexistent-folder/x.png', (ok, error) => { snapshot = [ok, error] })")
            #expect(await harness.waitForAsync(timeout: 20.0) { harness.evalBool("snapshot !== null") == true })
            harness.expectTrue("snapshot[0] === false && /write failed/.test(snapshot[1])")
        }
    }

    // MARK: - Lifetime

    @Suite("Lifetime")
    @MainActor
    struct LifetimeTests {
        @Test("A web view that never got a window is collected once JavaScript drops it")
        func testUnbuiltIsCollected() {
            let harness = makeHarness()
            weak var object: HSWebview?
            autoreleasepool {
                harness.eval("var wv = hs.webview.create({\(offScreen)}).setMessageHandler('bridge', () => {}).html('<p>hi</p>', null); void 0")
                object = webview(harness)
                harness.eval("wv = null; void 0")
            }
            #expect(object != nil)
            harness.collectGarbage()
            #expect(object == nil)
        }

        @Test("A web view with a window stays alive with its handlers when JavaScript drops it, until it is closed")
        func testWindowKeepsItAlive() async throws {
            let harness = makeHarness()
            weak var object: HSWebview?
            autoreleasepool {
                harness.eval("""
                    \(readyGlobals)
                    var messages = []
                    var wv = hs.webview.create({\(offScreen)})
                        .setMessageHandler('ready', onReady)
                        .setMessageHandler('bridge', (body) => { messages.push(body) })
                        .html(\(page("")), null)
                        .prewarm()
                    void 0
                    """)
                object = webview(harness)
                harness.eval("wv = null; void 0")
            }
            harness.collectGarbage()
            try #require(object != nil, "A web view with a window must survive garbage collection")
            #expect(await waitUntilReady(harness))

            // Its page can still reach the handler set before the reference was dropped
            harness.collectGarbage()
            func post(from view: WKWebView?) {
                view?.evaluateJavaScript("webkit.messageHandlers.bridge.postMessage('after collection')", completionHandler: nil)
            }
            post(from: object?.hostedWebView)
            #expect(await harness.waitForAsync(timeout: 10.0) { harness.evalInt("messages.length") == 1 })
            harness.expectTrue("messages[0] === 'after collection'")

            autoreleasepool { object?.close() }
            #expect(await harness.waitForAsync(timeout: 5.0) {
                harness.collectGarbage()
                return object == nil
            }, "Once closed, a web view nobody refers to is garbage")
        }

        @Test("close() from JavaScript frees the WKWebView after the call, not during it")
        func testWebKitIsReleasedOutsideJavaScript() async throws {
            let harness = makeHarness()
            weak var view: WKWebView?
            autoreleasepool {
                harness.eval("var wv = hs.webview.create({\(offScreen)}).html('<p>hi</p>', null).prewarm(); void 0")
                view = webview(harness)?.hostedWebView
            }
            try #require(view != nil)
            autoreleasepool { _ = harness.eval("wv.close(); void 0") }
            #expect(view != nil, "The WKWebView must not be freed during the call from JavaScript")
            #expect(await harness.waitForAsync(timeout: 5.0) { view == nil })
        }

        @Test("Module shutdown closes every window, telling each window callback")
        func testShutdownClosesWindows() throws {
            let harness = JSTestHarness()
            let module = HSWebviewModule(engineID: UUID())
            harness.loadModule(module, as: "webview")
            harness.eval("""
                var events = []
                var one = hs.webview.create({\(offScreen)}).windowCallback((event) => { events.push('one ' + event) }).prewarm()
                var two = hs.webview.create({\(offScreen)}).windowCallback((event) => { events.push('two ' + event) }).prewarm()
                var never = hs.webview.create({\(offScreen)}).windowCallback((event) => { events.push('never ' + event) })
                """)
            let one = try #require(webview(harness, "one"))
            let two = try #require(webview(harness, "two"))
            #expect(module.webviews.activeCount == 2)

            module.shutdown()
            #expect(one.hostWindow == nil && two.hostWindow == nil)
            #expect(module.webviews.activeCount == 0)
            harness.expectTrue("events.slice().sort().join(',') === 'one closing,two closing'")
            #expect(!harness.hasException)
        }
    }
}

// MARK: - A drag, without the mouse

/// The dragging information AppKit hands a destination, carrying a pasteboard of the test's own.
/// Only the pasteboard is ever read by the code under test.
@MainActor
private final class FakeDrag: NSObject, NSDraggingInfo {
    let draggingPasteboard: NSPasteboard

    init(pasteboard: NSPasteboard) {
        draggingPasteboard = pasteboard
    }

    var draggingDestinationWindow: NSWindow? { nil }
    var draggingSourceOperationMask: NSDragOperation { .copy }
    var draggingLocation: NSPoint { .zero }
    var draggedImageLocation: NSPoint { .zero }
    var draggedImage: NSImage? { nil }
    var draggingSource: Any? { nil }
    var draggingSequenceNumber: Int { 1 }
    var draggingFormation: NSDraggingFormation = .default
    var animatesToDestination = false
    var numberOfValidItemsForDrop = 0
    var springLoadingHighlight: NSSpringLoadingHighlight { .none }

    func slideDraggedImage(to screenPoint: NSPoint) {}
    func resetSpringLoading() {}
    func enumerateDraggingItems(options enumOpts: NSDraggingItemEnumerationOptions, for view: NSView?,
                                classes classArray: [AnyClass], searchOptions: [NSPasteboard.ReadingOptionKey: Any],
                                using block: @escaping (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void) {}
}

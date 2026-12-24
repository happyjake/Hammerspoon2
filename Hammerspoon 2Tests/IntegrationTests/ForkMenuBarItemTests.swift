//
//  ForkMenuBarItemTests.swift
//  Hammerspoon 2Tests
//
//  Fork-only: tests of the fork's addition to menu bar items (frame()), and of the two ways the
//  fleet's config puts a coloured icon in the menu bar using nothing but upstream's API.
//  Each test puts a status item in the test host's menu bar for a moment. Nothing is clicked.
//

import AppKit
import JavaScriptCore
import Testing
@testable import Hammerspoon_2

@Suite("hs.menubar fork tests", .serialized)
@MainActor
struct ForkMenuBarItemTests {
    private func makeHarness() -> JSTestHarness {
        let harness = JSTestHarness()
        harness.loadModule(HSMenuBarModule.self, as: "menubar")
        return harness
    }

    private func item(in harness: JSTestHarness) throws -> HSMenuBarItem {
        try #require(harness.evalValue("item")?.toObjectOf(HSMenuBarItem.self) as? HSMenuBarItem)
    }

    /// `image` drawn into a bitmap of `side` by `side` pixels
    private func bitmap(of image: NSImage, side: Int) throws -> NSBitmapImageRep {
        let rep = try #require(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: side, pixelsHigh: side, bitsPerSample: 8, samplesPerPixel: 4,
            hasAlpha: true, isPlanar: false, colorSpaceName: .calibratedRGB, bytesPerRow: 0, bitsPerPixel: 0
        ))
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        image.draw(in: NSRect(x: 0, y: 0, width: side, height: side), from: .zero, operation: .copy, fraction: 1)
        return rep
    }

    /// Whether `color` is within a tenth of `red`/`green`/`blue` in sRGB
    private func isNear(_ color: NSColor?, red: Double, green: Double, blue: Double) -> Bool {
        guard let color = color?.usingColorSpace(.sRGB) else { return false }
        return abs(color.redComponent - red) < 0.1 && abs(color.greenComponent - green) < 0.1
            && abs(color.blueComponent - blue) < 0.1
    }

    // MARK: - frame()

    @Test("frame() is where the item is on screen, measured from the bottom-left of the primary display")
    func testFrame() async throws {
        let harness = makeHarness()
        harness.eval("""
            var item = hs.menubar.create()
            item.title = 'HS2 Frame Test'
            """)
        let item = try item(in: harness)
        defer { item.destroy() }
        // Let the new status item settle into the menu bar
        try await Task.sleep(for: .milliseconds(250))

        // Upstream's own measure of the item: its window in the menu bar, which has its origin at
        // the top-left. The button is as wide as that window and sits inside its height (the
        // menu bar is taller than a button on a display with a camera housing).
        let topLeft = try #require(item.itemScreenFrame())
        let primaryHeight = try #require(NSScreen.screens.first?.frame.height)
        let button = try #require(item.button)

        #expect(harness.evalString("Object.keys(item.frame()).sort().join(',')") == "h,w,x,y")
        let x = try #require(harness.evalDouble("item.frame().x"))
        let y = try #require(harness.evalDouble("item.frame().y"))
        let width = try #require(harness.evalDouble("item.frame().w"))
        let height = try #require(harness.evalDouble("item.frame().h"))
        #expect(abs(x - topLeft.minX) < 0.5, "x is \(x), the item starts at \(topLeft.minX)")
        #expect(abs(width - topLeft.width) < 0.5, "w is \(width), the item is \(topLeft.width) wide")
        #expect(width > 0 && abs(height - button.frame.height) < 0.5, "h is \(height), the button is \(button.frame.height) high")
        // Counted up from the bottom of the primary display, the item's window runs from
        // windowBottom to windowBottom + its height, and the button's bottom edge is y
        let windowBottom = primaryHeight - topLeft.maxY
        #expect(y >= windowBottom - 0.5 && y + height <= windowBottom + topLeft.height + 0.5,
                "y is \(y) and h is \(height), outside the item's window from \(windowBottom) to \(windowBottom + topLeft.height)")
        #expect(!harness.hasException)
    }

    @Test("frame() is null while the item is hidden, and after it is destroyed")
    func testFrameWithoutItem() async throws {
        let harness = makeHarness()
        harness.eval("""
            var item = hs.menubar.create(true)
            item.title = 'HS2 Frame Test'
            """)
        let item = try item(in: harness)
        defer { item.destroy() }
        harness.expectTrue("item.frame() === null")

        harness.eval("item.show()")
        try await Task.sleep(for: .milliseconds(250))
        harness.expectTrue("item.frame() !== null && item.frame().w > 0")

        harness.eval("item.destroy()")
        harness.expectTrue("item.frame() === null")
        #expect(!harness.hasException)
    }

    // MARK: - Coloured icons with upstream's API

    // What the fleet's config did with the old fork's setSVG(svg, {template: false})
    @Test("An SVG keeps its own colours and size as the item's icon")
    func testSVGIcon() throws {
        let harness = makeHarness()
        harness.eval("""
            var svg = '<svg xmlns="http://www.w3.org/2000/svg" width="18" height="18" viewBox="0 0 24 24">' +
                '<circle cx="12" cy="12" r="8.5" fill="none" stroke="#22C55E" stroke-width="2.4"/>' +
                '<circle cx="12" cy="12" r="3.1" fill="#22C55E"/></svg>'
            var icon = HSImage.fromUint8Array(Uint8Array.from(svg, c => c.charCodeAt(0)))
            var item = hs.menubar.create()
            item.setIcon(icon)
            """)
        #expect(!harness.hasException, "\(harness.exceptionMessage ?? "")")
        let item = try item(in: harness)
        defer { item.destroy() }

        harness.expectTrue("icon !== null && icon.template === false")
        #expect(harness.evalDouble("icon.size.w") == 18)
        #expect(harness.evalDouble("icon.size.h") == 18)

        let button = try #require(item.button)
        let shown = try #require(button.image)
        #expect(!shown.isTemplate)
        #expect(shown.size == NSSize(width: 18, height: 18))
        #expect(button.title.isEmpty)
        // Still a vector, so it's sharp at any scale
        #expect(!shown.representations.contains { $0 is NSBitmapImageRep })

        let pixels = try bitmap(of: shown, side: 36)
        // The dot in the middle is the SVG's green, the gap around it and the corners are clear
        #expect(isNear(pixels.colorAt(x: 18, y: 18), red: 0x22 / 255.0, green: 0xC5 / 255.0, blue: 0x5E / 255.0),
                "The middle of the icon is \(String(describing: pixels.colorAt(x: 18, y: 18)))")
        #expect((pixels.colorAt(x: 18, y: 10)?.alphaComponent ?? 1) < 0.1)
        #expect((pixels.colorAt(x: 1, y: 1)?.alphaComponent ?? 1) < 0.1)
    }

    // What the fleet's config did with the old fork's setIcon(symbolName, {color}): upstream has
    // no tint, so the symbol is coloured by drawing it on a canvas and filling over its shape
    @Test("A canvas colours an SF Symbol, and the result keeps the colour as the item's icon")
    func testTintedSymbolIcon() throws {
        let harness = makeHarness()
        harness.loadModule(HSCanvasModule.self, as: "canvas")
        harness.eval("""
            var canvas = hs.canvas.create({ x: 0, y: 0, w: 18, h: 18 })
            canvas.appendElements([
                { type: 'image', image: HSImage.fromSymbol('arrow.right.circle.fill') },
                { type: 'rectangle', action: 'fill', fillColor: { hex: '#7B9CFF' }, compositeRule: 'sourceAtop' },
            ])
            var icon = canvas.imageFromCanvas()
            canvas.destroy()
            var item = hs.menubar.create()
            item.setIcon(icon)
            """)
        #expect(!harness.hasException, "\(harness.exceptionMessage ?? "")")
        let item = try item(in: harness)
        defer { item.destroy() }

        harness.expectTrue("icon !== null && icon.template === false")
        let shown = try #require(item.button?.image)
        #expect(!shown.isTemplate)
        #expect(shown.size == NSSize(width: 18, height: 18))

        let pixels = try bitmap(of: shown, side: 36)
        var solid = 0
        var clear = 0
        var offColour = 0
        for y in 0..<36 {
            for x in 0..<36 {
                guard let color = pixels.colorAt(x: x, y: y) else { continue }
                if color.alphaComponent > 0.95 {
                    solid += 1
                    if !isNear(color, red: 0x7B / 255.0, green: 0x9C / 255.0, blue: 0xFF / 255.0) { offColour += 1 }
                } else if color.alphaComponent < 0.05 {
                    clear += 1
                }
            }
        }
        // A filled circle with an arrow cut out of it: mostly solid, with clear corners
        #expect(solid > 300, "Only \(solid) of 1296 pixels are solid")
        #expect(clear > 100, "Only \(clear) of 1296 pixels are clear: the fill covered more than the symbol")
        #expect(offColour == 0, "\(offColour) solid pixels are not the tint colour")
    }

    // The old fork's setIcon took a symbol name. Upstream's takes an HSImage, and JavaScriptCore
    // refuses anything else with a TypeError before the call is made, so the item is left as it was
    @Test("A symbol name is not an icon: setIcon() takes an HSImage")
    func testSymbolNameIsNotAnIcon() throws {
        let harness = makeHarness()
        harness.eval("var item = hs.menubar.create()")
        let item = try item(in: harness)
        defer { item.destroy() }
        let button = try #require(item.button)

        harness.eval("item.setIcon('eye.fill', { color: '#22C55E' })")
        #expect(harness.exceptionMessage?.contains("TypeError") == true, "setIcon threw \(harness.exceptionMessage ?? "nothing")")
        #expect(button.image == nil)

        harness.eval("item.setIcon(HSImage.fromSymbol('eye.fill'))")
        #expect(!harness.hasException)
        #expect(button.image?.isTemplate == true)
    }
}

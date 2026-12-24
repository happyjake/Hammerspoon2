//
//  HSVisionIntegrationTests.swift
//  Hammerspoon 2Tests
//
//  Fork-only: integration tests for hs.vision — on-device OCR via the Vision framework.
//  Recognition runs fully offline with no permission prompts, so the behaviour
//  suite renders its own fixture images and asserts on real recognition output.
//

import Testing
import JavaScriptCore
import AppKit
@testable import Hammerspoon_2

// MARK: - Fixture rendering

/// Draws lines of large black-on-white text into a PNG and returns its path.
/// Each entry in `lines` is (text, baselineY) in the 480×240 point canvas —
/// remember AppKit drawing is bottom-left origin, so larger y = higher up.
@MainActor
private func makeTextFixture(_ lines: [(text: String, y: CGFloat)]) -> String? {
    let size = NSSize(width: 480, height: 240)
    let image = NSImage(size: size)
    image.lockFocus()
    NSColor.white.setFill()
    NSRect(origin: .zero, size: size).fill()
    let attrs: [NSAttributedString.Key: Any] = [
        .font: NSFont.systemFont(ofSize: 42, weight: .bold),
        .foregroundColor: NSColor.black,
    ]
    for line in lines {
        (line.text as NSString).draw(at: NSPoint(x: 24, y: line.y), withAttributes: attrs)
    }
    image.unlockFocus()

    guard let tiff = image.tiffRepresentation,
          let rep = NSBitmapImageRep(data: tiff),
          let png = rep.representation(using: .png, properties: [:]) else { return nil }
    let path = NSTemporaryDirectory() + "hsvision-test-\(UUID().uuidString).png"
    do {
        try png.write(to: URL(fileURLWithPath: path))
        return path
    } catch {
        return nil
    }
}

/// Draws one horizontal line plus one 90°-rotated line (reading top-to-bottom)
/// into a PNG — the fixture for rotated-text quad geometry.
@MainActor
private func makeRotatedTextFixture() -> String? {
    let size = NSSize(width: 400, height: 300)
    let image = NSImage(size: size)
    image.lockFocus()
    NSColor.white.setFill()
    NSRect(origin: .zero, size: size).fill()
    let attrs: [NSAttributedString.Key: Any] = [
        .font: NSFont.systemFont(ofSize: 36, weight: .bold),
        .foregroundColor: NSColor.black,
    ]
    ("ALPHA" as NSString).draw(at: NSPoint(x: 30, y: 240), withAttributes: attrs)
    if let ctx = NSGraphicsContext.current?.cgContext {
        ctx.saveGState()
        ctx.translateBy(x: 330, y: 220)
        ctx.rotate(by: -.pi / 2)
        ("BRAVO" as NSString).draw(at: NSPoint(x: 0, y: 0), withAttributes: attrs)
        ctx.restoreGState()
    }
    image.unlockFocus()

    guard let tiff = image.tiffRepresentation,
          let rep = NSBitmapImageRep(data: tiff),
          let png = rep.representation(using: .png, properties: [:]) else { return nil }
    let path = NSTemporaryDirectory() + "hsvision-rot-\(UUID().uuidString).png"
    do {
        try png.write(to: URL(fileURLWithPath: path))
        return path
    } catch {
        return nil
    }
}

// MARK: - Suite 1: API structure

@Suite("hs.vision API structure tests")
@MainActor
struct HSVisionStructureTests {
    private func makeHarness() -> JSTestHarness {
        let harness = JSTestHarness()
        harness.loadModule(HSVisionModule.self, as: "vision")
        return harness
    }

    @Test("hs.vision is registered on the module root")
    func testModuleRootRegistration() {
        let harness = JSTestHarness()
        harness.loadModuleRoot()
        harness.expectTrue("typeof hs.vision === 'object'")
        #expect(harness.evalString("hs.vision.toString()")?.hasPrefix("<hs.vision: ") == true)
    }

    @Test("recognizeText is a function")
    func testRecognizeTextIsFunction() {
        makeHarness().expectTrue("typeof hs.vision.recognizeText === 'function'")
    }

    // The old fork's language list had no caller and did not come over: hs.ocr.supportedLanguages() has it
    @Test("recognizeText is the module's only function")
    func testOnlyRecognizeText() {
        #expect(makeHarness().evalString("typeof hs.vision.supportedTextLanguages") == "undefined")
    }

    @Test("recognizeText returns a thenable Promise")
    func testRecognizeTextReturnsPromise() {
        let harness = makeHarness()
        // Missing file still returns a (rejected) Promise, not null.
        harness.eval("var p = hs.vision.recognizeText('/nonexistent/nope.png'); p.catch(() => {})")
        harness.expectTrue("typeof p === 'object' && typeof p.then === 'function'")
        #expect(!harness.hasException)
    }

    @Test("recognizeText rejects on a missing file")
    func testRecognizeTextRejectsMissingFile() async {
        let harness = makeHarness()
        var rejected = false
        harness.registerCallback("onReject") { rejected = true }
        harness.eval("""
        var err;
        hs.vision.recognizeText('/nonexistent/nope.png').catch(function(e) {
            err = String(e);
            __test_callback('onReject');
        });
        """)
        let completed = await harness.waitForAsync(timeout: 5.0) { rejected }
        #expect(completed, "Promise should reject for a missing file")
        harness.expectTrue("err.indexOf('no file at') !== -1")
    }

    @Test("recognizeText rejects on invalid input type")
    func testRecognizeTextRejectsInvalidInput() async {
        let harness = makeHarness()
        var rejected = false
        harness.registerCallback("onReject") { rejected = true }
        harness.eval("hs.vision.recognizeText(42).catch(() => __test_callback('onReject'))")
        let completed = await harness.waitForAsync(timeout: 5.0) { rejected }
        #expect(completed, "Promise should reject for a numeric input")
    }

}

// MARK: - Suite 2: recognition behaviour

@Suite("hs.vision text recognition tests", .serialized)
@MainActor
struct HSVisionRecognitionTests {
    /// How long a recognition may take. The first one after the system last started loads the
    /// recognition models, which took over half a minute on a Mac busy with other builds, and
    /// Vision runs requests one at a time, so the tests behind it wait as well.
    private let recognitionTimeout: TimeInterval = 120

    private func makeHarness() -> JSTestHarness {
        let harness = JSTestHarness()
        harness.loadModule(HSVisionModule.self, as: "vision")
        return harness
    }

    @Test("recognizes rendered text from a file path with sane geometry")
    func testRecognizeFromPath() async throws {
        let path = try #require(await makeTextFixture([("HELLO WORLD 42", 100)]))
        defer { try? FileManager.default.removeItem(atPath: path) }

        let harness = makeHarness()
        var resolved = false
        harness.registerCallback("onResolve") { resolved = true }
        harness.eval("""
        var r;
        hs.vision.recognizeText('\(path)').then(function(result) {
            r = result;
            __test_callback('onResolve');
        }).catch(function(e) {
            r = { error: String(e) };
            __test_callback('onResolve');
        });
        """)

        // First call loads the recognition model — allow generous headroom.
        let completed = await harness.waitForAsync(timeout: recognitionTimeout) { resolved }
        #expect(completed, "recognizeText should settle")
        harness.expectTrue("r && !r.error")
        harness.expectTrue("r.text.indexOf('HELLO') !== -1")
        harness.expectTrue("r.text.indexOf('42') !== -1")
        harness.expectTrue("Array.isArray(r.lines) && r.lines.length >= 1")
        harness.expectTrue("typeof r.width === 'number' && r.width > 0")
        harness.expectTrue("typeof r.height === 'number' && r.height > 0")
        // Geometry: percentages with a top-left origin, sane confidence.
        harness.expectTrue("""
        r.lines.every(function(l) {
            return l.x >= 0 && l.x <= 100 && l.y >= 0 && l.y <= 100 &&
                   l.w > 0 && l.w <= 100 && l.h > 0 && l.h <= 100 &&
                   l.confidence >= 0 && l.confidence <= 1 &&
                   typeof l.text === 'string' && l.text.length > 0;
        })
        """)
        #expect(!harness.hasException)
    }

    @Test("two stacked lines come out in top-to-bottom order (upper-left origin)")
    func testCoordinateOriginIsTopLeft() async throws {
        // AppKit draw() is bottom-left origin: y=160 is the UPPER line.
        let path = try #require(await makeTextFixture([
            ("FIRST TITLE LINE", 160),
            ("second body line", 50),
        ]))
        defer { try? FileManager.default.removeItem(atPath: path) }

        let harness = makeHarness()
        var resolved = false
        harness.registerCallback("onResolve") { resolved = true }
        harness.eval("""
        var r;
        hs.vision.recognizeText('\(path)').then(function(result) {
            r = result;
            __test_callback('onResolve');
        }).catch(function(e) {
            r = { error: String(e), lines: [] };
            __test_callback('onResolve');
        });
        """)

        let completed = await harness.waitForAsync(timeout: recognitionTimeout) { resolved }
        #expect(completed, "recognizeText should settle")
        harness.expectTrue("r && !r.error")
        harness.expectTrue("r.lines.length >= 2")
        // The FIRST line (drawn higher on the canvas) must have the smaller y.
        harness.expectTrue("""
        (function() {
            var first = r.lines.filter(function(l) { return l.text.indexOf('FIRST') !== -1; })[0];
            var second = r.lines.filter(function(l) { return l.text.indexOf('second') !== -1; })[0];
            return first && second && first.y < second.y;
        })()
        """)
        #expect(!harness.hasException)
    }

    @Test("accepts an HSImage as input")
    func testRecognizeFromHSImage() async throws {
        let path = try #require(await makeTextFixture([("BRIDGE INPUT", 100)]))
        defer { try? FileManager.default.removeItem(atPath: path) }

        let harness = makeHarness()
        var resolved = false
        harness.registerCallback("onResolve") { resolved = true }
        harness.eval("""
        var r;
        var img = HSImage.fromPath('\(path)');
        hs.vision.recognizeText(img).then(function(result) {
            r = result;
            __test_callback('onResolve');
        }).catch(function(e) {
            r = { error: String(e) };
            __test_callback('onResolve');
        });
        """)

        let completed = await harness.waitForAsync(timeout: recognitionTimeout) { resolved }
        #expect(completed, "recognizeText should settle")
        harness.expectTrue("r && !r.error")
        harness.expectTrue("r.text.indexOf('BRIDGE') !== -1")
        #expect(!harness.hasException)
    }

    @Test("rotated text carries its true geometry in quad + angle")
    func testRotatedTextQuad() async throws {
        let path = try #require(await makeRotatedTextFixture())
        defer { try? FileManager.default.removeItem(atPath: path) }

        let harness = makeHarness()
        var resolved = false
        harness.registerCallback("onResolve") { resolved = true }
        harness.eval("""
        var r;
        hs.vision.recognizeText('\(path)').then(function(result) {
            r = result;
            __test_callback('onResolve');
        }).catch(function(e) {
            r = { error: String(e), lines: [] };
            __test_callback('onResolve');
        });
        """)

        let completed = await harness.waitForAsync(timeout: recognitionTimeout) { resolved }
        #expect(completed, "recognizeText should settle")
        harness.expectTrue("r && !r.error")
        harness.expectTrue("r.lines.length >= 2")
        // Every line ships a quad with the four corners.
        harness.expectTrue("""
        r.lines.every(function(l) {
            return l.quad && ['tl','tr','br','bl'].every(function(k) {
                return typeof l.quad[k].x === 'number' && typeof l.quad[k].y === 'number';
            }) && typeof l.angle === 'number';
        })
        """)
        // The horizontal line is ~0°. The other one reads from top to bottom, which is 90°
        // clockwise, and its top edge (tl→tr, the reading direction) runs down the image.
        harness.eval("""
        var alpha = r.lines.filter(function(l) { return l.text.indexOf('ALPHA') !== -1; })[0];
        var bravo = r.lines.filter(function(l) { return l.text.indexOf('BRAVO') !== -1; })[0];
        """)
        let alphaAngle = try #require(harness.evalDouble("alpha.angle"))
        let bravoAngle = try #require(harness.evalDouble("bravo.angle"))
        #expect(abs(alphaAngle) < 10, "ALPHA's angle is \(alphaAngle)")
        #expect(abs(bravoAngle - 90) < 10, "BRAVO's angle is \(bravoAngle)")
        let across = try #require(harness.evalDouble("bravo.quad.tr.x - bravo.quad.tl.x"))
        let down = try #require(harness.evalDouble("bravo.quad.tr.y - bravo.quad.tl.y"))
        #expect(down > abs(across), "BRAVO's top edge runs \(across) across and \(down) down")
        #expect(!harness.hasException)
    }

    @Test("minConfidence: 1.1 threshold filters every line out")
    func testMinConfidenceFilters() async throws {
        let path = try #require(await makeTextFixture([("FILTER ME OUT", 100)]))
        defer { try? FileManager.default.removeItem(atPath: path) }

        let harness = makeHarness()
        var resolved = false
        harness.registerCallback("onResolve") { resolved = true }
        harness.eval("""
        var r;
        hs.vision.recognizeText('\(path)', { minConfidence: 1.1 }).then(function(result) {
            r = result;
            __test_callback('onResolve');
        }).catch(function(e) {
            r = { error: String(e) };
            __test_callback('onResolve');
        });
        """)

        let completed = await harness.waitForAsync(timeout: recognitionTimeout) { resolved }
        #expect(completed, "recognizeText should settle")
        harness.expectTrue("r && !r.error")
        harness.expectTrue("r.lines.length === 0")
        harness.expectTrue("r.text === ''")
        #expect(!harness.hasException)
    }
}

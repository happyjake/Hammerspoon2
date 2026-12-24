//
//  HSImageBase64IntegrationTests.swift
//  Hammerspoon 2Tests
//
//  Tests for the fork's HSImage.fromBase64() and encode(): image data in and out of JavaScript
//  as base64 strings.
//

import Testing
import Foundation
import JavaScriptCore
import AppKit
@testable import Hammerspoon_2

@Suite("HSImage.fromBase64 and encode")
@MainActor
struct HSImageBase64IntegrationTests {
    /// A harness with `b64`, the PNG data of an image of this size, as base64
    private func makeHarness(width: Int, height: Int, detailed: Bool = false) throws -> JSTestHarness {
        let url = try ForkImageFixture.write("png", width: width, height: height, detailed: detailed)
        defer { try? FileManager.default.removeItem(at: url) }
        let harness = JSTestHarness()
        harness.context.setObject(try Data(contentsOf: url).base64EncodedString(), forKeyedSubscript: "b64" as NSString)
        return harness
    }

    private func data(_ harness: JSTestHarness, _ expression: String) throws -> Data {
        let base64 = try #require(harness.evalString(expression))
        return try #require(Data(base64Encoded: base64))
    }

    @Test("fromBase64() decodes an image and keeps its size")
    func testFromBase64() throws {
        let harness = try makeHarness(width: 30, height: 20)
        harness.eval("var img = HSImage.fromBase64(b64)")
        harness.expectTrue("img !== null && img.typeName === 'HSImage'")
        harness.expectEqual("img.size.w", 30.0)
        harness.expectEqual("img.size.h", 20.0)
        #expect(!harness.hasException)
    }

    @Test("fromBase64() ignores line breaks in the string")
    func testFromBase64IgnoresWhitespace() throws {
        let harness = try makeHarness(width: 30, height: 20)
        harness.eval("var img = HSImage.fromBase64(b64.slice(0, 40) + '\\n' + b64.slice(40, 80) + '\\r\\n ' + b64.slice(80))")
        harness.expectTrue("img !== null")
        harness.expectEqual("img.size.w", 30.0)
    }

    @Test("fromBase64() returns null for a string that is not base64, and for data that is not an image")
    func testFromBase64Invalid() throws {
        let harness = try makeHarness(width: 2, height: 2)
        harness.expectTrue("HSImage.fromBase64('') === null")
        harness.expectTrue("HSImage.fromBase64('!!!not base64!!!') === null")
        harness.context.setObject(Data("just some text, not an image".utf8).base64EncodedString(), forKeyedSubscript: "textB64" as NSString)
        harness.expectTrue("HSImage.fromBase64(textB64) === null")
        #expect(!harness.hasException)
    }

    @Test("encode('png') gives PNG data that fromBase64() reads back")
    func testEncodePNG() throws {
        let harness = try makeHarness(width: 30, height: 20)
        harness.eval("""
            var encoded = HSImage.fromBase64(b64).encode('png', 1.0)
            var back = HSImage.fromBase64(encoded)
            """)
        #expect(Array(try data(harness, "encoded").prefix(4)) == ForkImageFixture.pngSignature)
        harness.expectEqual("back.size.w", 30.0)
        harness.expectEqual("back.size.h", 20.0)
        let bitmap = try #require(NSBitmapImageRep(data: try data(harness, "encoded")))
        let left = try #require(bitmap.colorAt(x: 2, y: 10)?.usingColorSpace(.sRGB))
        let right = try #require(bitmap.colorAt(x: 27, y: 10)?.usingColorSpace(.sRGB))
        #expect(left.redComponent > 0.9 && left.blueComponent < 0.1, "The left half of the fixture is red")
        #expect(right.blueComponent > 0.9 && right.redComponent < 0.1, "The right half of the fixture is blue")
    }

    @Test("encode('jpeg', quality) gives JPEG data, smaller at a lower quality")
    func testEncodeJPEG() throws {
        let harness = try makeHarness(width: 240, height: 180, detailed: true)
        harness.eval("""
            var img = HSImage.fromBase64(b64)
            var best = img.encode('jpeg', 1.0), worst = img.encode('JPEG', 0.1)
            """)
        let best = try data(harness, "best")
        let worst = try data(harness, "worst")
        #expect(Array(best.prefix(3)) == ForkImageFixture.jpegSignature)
        #expect(Array(worst.prefix(3)) == ForkImageFixture.jpegSignature)
        #expect(worst.count < best.count / 2, "quality 0.1 made \(worst.count) bytes, quality 1.0 made \(best.count)")
    }

    @Test("encode() with any other format name gives PNG")
    func testEncodeUnknownFormat() throws {
        let harness = try makeHarness(width: 30, height: 20)
        harness.eval("var encoded = HSImage.fromBase64(b64).encode('webp', 0.5)")
        #expect(Array(try data(harness, "encoded").prefix(4)) == ForkImageFixture.pngSignature)
    }
}

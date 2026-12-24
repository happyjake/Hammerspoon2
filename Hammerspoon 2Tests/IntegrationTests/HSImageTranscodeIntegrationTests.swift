//
//  HSImageTranscodeIntegrationTests.swift
//  Hammerspoon 2Tests
//
//  Tests for the fork's HSImage.transcodeToFileAsync() and transcodeToBase64Async(): decoding,
//  scaling and encoding an image off the main thread, so that a large clipboard image never
//  blocks the app. They go through the JavaScript promise, with real files on disk.
//

import Testing
import Foundation
import JavaScriptCore
import AppKit
import ImageIO
import UniformTypeIdentifiers
@testable import Hammerspoon_2

/// Image files of an exact pixel size, for the HSImage fork tests. Drawn into a bitmap context,
/// so the display's scale has no say in their size.
nonisolated enum ForkImageFixture {
    /// Writes an image, red in its left half and blue in its right, to a new temporary file.
    /// - Parameters:
    ///   - ext: The file extension, which chooses the format
    ///   - orientation: The EXIF orientation to record
    ///   - detailed: True for a picture of many small squares of different colours, which a
    ///     lossy format has to work at
    static func write(_ ext: String, width: Int = 120, height: Int = 80, dpi: Double = 72, dpiY: Double? = nil,
                      orientation: Int = 1, detailed: Bool = false) throws -> URL {
        let context = try #require(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ))
        context.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width / 2, height: height))
        context.setFillColor(CGColor(red: 0, green: 0, blue: 1, alpha: 1))
        context.fill(CGRect(x: width / 2, y: 0, width: width - width / 2, height: height))
        if detailed {
            var seed: UInt32 = 12345
            func next() -> CGFloat {
                seed = seed &* 1_664_525 &+ 1_013_904_223
                return CGFloat(seed >> 24) / 255
            }
            for y in stride(from: 0, to: height, by: 3) {
                for x in stride(from: 0, to: width, by: 3) {
                    context.setFillColor(CGColor(red: next(), green: next(), blue: next(), alpha: 1))
                    context.fill(CGRect(x: x, y: y, width: 3, height: 3))
                }
            }
        }
        let image = try #require(context.makeImage())
        let type = try #require(UTType(filenameExtension: ext))
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("hs2-image-\(UUID().uuidString)").appendingPathExtension(ext)
        let destination = try #require(CGImageDestinationCreateWithURL(url as CFURL, type.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, [
            kCGImagePropertyDPIWidth: dpi,
            kCGImagePropertyDPIHeight: dpiY ?? dpi,
            kCGImagePropertyOrientation: orientation
        ] as CFDictionary)
        let finalized = CGImageDestinationFinalize(destination)
        if !finalized { try? FileManager.default.removeItem(at: url) }
        try #require(finalized)
        return url
    }

    static func temporaryPath(_ ext: String) -> String {
        NSTemporaryDirectory() + "hs2-image-out-\(UUID().uuidString).\(ext)"
    }

    /// A new file name in the home directory's caches folder, written with a tilde and in full.
    /// A path has to be under the home directory to show that its tilde was expanded: one that
    /// climbs out of it with `..` reaches the same file with the tilde left as it is.
    static func homePath(_ ext: String) -> (tilde: String, url: URL) {
        let name = "hs2-image-test-\(UUID().uuidString).\(ext)"
        let url = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Caches/\(name)")
        return ("~/Library/Caches/\(name)", url)
    }

    static let pngSignature: [UInt8] = [0x89, 0x50, 0x4E, 0x47]
    static let jpegSignature: [UInt8] = [0xFF, 0xD8, 0xFF]
}

/// Runs `call` (a JavaScript expression that makes a promise) and waits for it to settle. The
/// result is left in the global `res`, or the rejection, as a string, in `errv`.
@MainActor
private func settle(_ harness: JSTestHarness, _ call: String) async -> Bool {
    var done = false
    harness.registerCallback("onDone") { done = true }
    harness.eval("""
        var res = undefined, errv = undefined
        \(call).then(function (r) { res = r; __test_callback('onDone') },
                     function (e) { errv = String(e); __test_callback('onDone') })
        """)
    return await harness.waitForAsync(timeout: 10.0) { done }
}

@Suite("HSImage.transcodeToFileAsync")
@MainActor
struct HSImageTranscodeIntegrationTests {
    @Test("Scales a file down to maxEdge and resolves with the path, the size written and the bytes")
    func testDownscaleFromPath() async throws {
        let harness = JSTestHarness()
        let source = try ForkImageFixture.write("png", width: 400, height: 200)
        let destination = ForkImageFixture.temporaryPath("jpg")
        defer { try? FileManager.default.removeItem(at: source) }
        defer { try? FileManager.default.removeItem(atPath: destination) }

        #expect(await settle(harness, """
            HSImage.transcodeToFileAsync({
                src: { path: '\(source.path)' }, dest: '\(destination)', maxEdge: 64, format: 'jpeg', quality: 0.8
            })
            """), "The promise should settle")
        harness.expectTrue("errv === undefined")
        // The longer side becomes 64, and the shape is kept: 400x200 becomes 64x32
        harness.expectTrue("res.width === 64 && res.height === 32")
        harness.expectEqual("res.path", destination)
        harness.expectTrue("Object.keys(res).sort().join(',') === 'bytes,height,path,width'")

        let written = try Data(contentsOf: URL(fileURLWithPath: destination))
        #expect(Array(written.prefix(3)) == ForkImageFixture.jpegSignature)
        #expect(harness.evalInt("res.bytes") == written.count)
        let bitmap = try #require(NSBitmapImageRep(data: written))
        #expect(bitmap.pixelsWide == 64 && bitmap.pixelsHigh == 32)
    }

    @Test("Without maxEdge the image keeps its size, from base64 data")
    func testFullSizeFromData() async throws {
        let harness = JSTestHarness()
        let source = try ForkImageFixture.write("png", width: 120, height: 90)
        let base64 = try Data(contentsOf: source).base64EncodedString()
        let destination = ForkImageFixture.temporaryPath("png")
        defer { try? FileManager.default.removeItem(at: source) }
        defer { try? FileManager.default.removeItem(atPath: destination) }

        #expect(await settle(harness, "HSImage.transcodeToFileAsync({ src: { dataB64: '\(base64)' }, dest: '\(destination)', format: 'png' })"))
        harness.expectTrue("errv === undefined")
        harness.expectTrue("res.width === 120 && res.height === 90 && res.bytes > 0")
        let written = try Data(contentsOf: URL(fileURLWithPath: destination))
        #expect(Array(written.prefix(4)) == ForkImageFixture.pngSignature)
    }

    @Test("The work is not done during the call: the promise settles later")
    func testSettlesLater() async throws {
        let harness = JSTestHarness()
        let source = try ForkImageFixture.write("png")
        let destination = ForkImageFixture.temporaryPath("png")
        defer { try? FileManager.default.removeItem(at: source) }
        defer { try? FileManager.default.removeItem(atPath: destination) }

        var done = false
        harness.registerCallback("onDone") { done = true }
        harness.eval("""
            var res = undefined
            HSImage.transcodeToFileAsync({ src: { path: '\(source.path)' }, dest: '\(destination)' })
                .then(function (r) { res = r; __test_callback('onDone') })
            """)
        #expect(!done)
        #expect(!FileManager.default.fileExists(atPath: destination), "Nothing is written before the call returns")
        #expect(await harness.waitForAsync(timeout: 10.0) { done })
        #expect(FileManager.default.fileExists(atPath: destination))
    }

    @Test("Without a format, the extension of dest decides, and PNG is the default",
          arguments: [("jpg", ForkImageFixture.jpegSignature), ("JPEG", ForkImageFixture.jpegSignature),
                      ("png", ForkImageFixture.pngSignature), ("dat", ForkImageFixture.pngSignature)])
    func testFormatFromExtension(ext: String, signature: [UInt8]) async throws {
        let harness = JSTestHarness()
        let source = try ForkImageFixture.write("png")
        let destination = ForkImageFixture.temporaryPath(ext)
        defer { try? FileManager.default.removeItem(at: source) }
        defer { try? FileManager.default.removeItem(atPath: destination) }

        #expect(await settle(harness, "HSImage.transcodeToFileAsync({ src: { path: '\(source.path)' }, dest: '\(destination)' })"))
        harness.expectTrue("errv === undefined")
        let written = try Data(contentsOf: URL(fileURLWithPath: destination))
        #expect(Array(written.prefix(signature.count)) == signature)
    }

    @Test("An explicit format wins over the extension of dest")
    func testFormatOverExtension() async throws {
        let harness = JSTestHarness()
        let source = try ForkImageFixture.write("png")
        let destination = ForkImageFixture.temporaryPath("png")
        defer { try? FileManager.default.removeItem(at: source) }
        defer { try? FileManager.default.removeItem(atPath: destination) }

        #expect(await settle(harness, "HSImage.transcodeToFileAsync({ src: { path: '\(source.path)' }, dest: '\(destination)', format: 'JPG' })"))
        let written = try Data(contentsOf: URL(fileURLWithPath: destination))
        #expect(Array(written.prefix(3)) == ForkImageFixture.jpegSignature)
    }

    @Test("The EXIF orientation is applied, so a rotated photo comes out upright")
    func testOrientationApplied() async throws {
        let harness = JSTestHarness()
        // Stored 120x80 with orientation 6: shown upright it is 80x120
        let source = try ForkImageFixture.write("jpeg", orientation: 6)
        let destination = ForkImageFixture.temporaryPath("png")
        defer { try? FileManager.default.removeItem(at: source) }
        defer { try? FileManager.default.removeItem(atPath: destination) }

        #expect(await settle(harness, "HSImage.transcodeToFileAsync({ src: { path: '\(source.path)' }, dest: '\(destination)', maxEdge: 60 })"))
        harness.expectTrue("errv === undefined")
        harness.expectTrue("res.width === 40 && res.height === 60")
        let imageSource = try #require(CGImageSourceCreateWithURL(URL(fileURLWithPath: destination) as CFURL, nil))
        let properties = CGImageSourceCopyPropertiesAtIndex(imageSource, 0, nil) as? [CFString: Any]
        #expect((properties?[kCGImagePropertyOrientation] as? Int ?? 1) == 1, "The rotation is in the pixels, not in the metadata")
    }

    @Test("A leading tilde in src.path and dest is expanded")
    func testTildeExpansion() async throws {
        let harness = JSTestHarness()
        let fixture = try ForkImageFixture.write("png")
        defer { try? FileManager.default.removeItem(at: fixture) }
        let source = ForkImageFixture.homePath("png")
        let destination = ForkImageFixture.homePath("png")
        try FileManager.default.copyItem(at: fixture, to: source.url)
        defer { try? FileManager.default.removeItem(at: source.url) }
        defer { try? FileManager.default.removeItem(at: destination.url) }

        #expect(await settle(harness, "HSImage.transcodeToFileAsync({ src: { path: '\(source.tilde)' }, dest: '\(destination.tilde)' })"))
        harness.expectTrue("errv === undefined")
        harness.expectTrue("res.width === 120 && res.height === 80")
        harness.expectEqual("res.path", destination.url.path)
        #expect(FileManager.default.fileExists(atPath: destination.url.path))
    }

    @Test("Rejects when options is not an object, dest is missing, or src is neither data nor a path")
    func testRejectsBadOptions() async {
        let harness = JSTestHarness()
        #expect(await settle(harness, "HSImage.transcodeToFileAsync('nope')"))
        harness.expectTrue("res === undefined && /options must be an object/.test(errv)")

        #expect(await settle(harness, "HSImage.transcodeToFileAsync({ src: { path: '/tmp/whatever.png' } })"))
        harness.expectTrue("res === undefined && /missing dest/.test(errv)")

        #expect(await settle(harness, "HSImage.transcodeToFileAsync({ src: { nothing: 1 }, dest: '/tmp/never-written.png' })"))
        harness.expectTrue("res === undefined && /src must be/.test(errv)")
    }

    @Test("Rejects when the source cannot be read, or is not an image")
    func testRejectsUnreadableSource() async throws {
        let harness = JSTestHarness()
        let destination = ForkImageFixture.temporaryPath("png")
        let notAnImage = FileManager.default.temporaryDirectory.appendingPathComponent("hs2-image-\(UUID().uuidString).png")
        try "not an image".write(to: notAnImage, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: notAnImage) }
        defer { try? FileManager.default.removeItem(atPath: destination) }

        #expect(await settle(harness, "HSImage.transcodeToFileAsync({ src: { path: '/nonexistent/nope.png' }, dest: '\(destination)' })"))
        harness.expectTrue("res === undefined && /source image/.test(errv)")
        #expect(await settle(harness, "HSImage.transcodeToFileAsync({ src: { path: '\(notAnImage.path)' }, dest: '\(destination)' })"))
        harness.expectTrue("res === undefined && /source image/.test(errv)")
        #expect(!FileManager.default.fileExists(atPath: destination))
    }

    @Test("Rejects when the destination cannot be written")
    func testRejectsUnwritableDestination() async throws {
        let harness = JSTestHarness()
        let source = try ForkImageFixture.write("png")
        defer { try? FileManager.default.removeItem(at: source) }
        #expect(await settle(harness, "HSImage.transcodeToFileAsync({ src: { path: '\(source.path)' }, dest: '/nonexistent-folder/out.png' })"))
        harness.expectTrue("res === undefined && typeof errv === 'string' && /nonexistent-folder/.test(errv)")
    }
}

@Suite("HSImage.transcodeToBase64Async")
@MainActor
struct HSImageTranscodeBase64IntegrationTests {
    @Test("Scales down and resolves with the encoded image as base64, its size and its bytes")
    func testDownscaleToBase64() async throws {
        let harness = JSTestHarness()
        let source = try ForkImageFixture.write("png", width: 400, height: 200)
        let base64 = try Data(contentsOf: source).base64EncodedString()
        defer { try? FileManager.default.removeItem(at: source) }

        #expect(await settle(harness, "HSImage.transcodeToBase64Async({ src: { dataB64: '\(base64)' }, maxEdge: 64, format: 'jpeg', quality: 0.8 })"))
        harness.expectTrue("errv === undefined")
        harness.expectTrue("res.width === 64 && res.height === 32")
        harness.expectTrue("Object.keys(res).sort().join(',') === 'b64,bytes,height,width'")

        let base64Result = try #require(harness.evalString("res.b64"))
        let encoded = try #require(Data(base64Encoded: base64Result))
        #expect(Array(encoded.prefix(3)) == ForkImageFixture.jpegSignature)
        #expect(harness.evalInt("res.bytes") == encoded.count)
        let bitmap = try #require(NSBitmapImageRep(data: encoded))
        #expect(bitmap.pixelsWide == 64 && bitmap.pixelsHigh == 32)
        // The left half of the picture is still red, and the right blue
        let left = try #require(bitmap.colorAt(x: 8, y: 16)?.usingColorSpace(.sRGB))
        let right = try #require(bitmap.colorAt(x: 56, y: 16)?.usingColorSpace(.sRGB))
        #expect(left.redComponent > 0.8 && left.blueComponent < 0.2)
        #expect(right.blueComponent > 0.8 && right.redComponent < 0.2)
    }

    @Test("Reads a file too, and PNG is the default format")
    func testFromPathDefaultsToPNG() async throws {
        let harness = JSTestHarness()
        let source = try ForkImageFixture.write("jpeg")
        defer { try? FileManager.default.removeItem(at: source) }

        #expect(await settle(harness, "HSImage.transcodeToBase64Async({ src: { path: '\(source.path)' } })"))
        harness.expectTrue("errv === undefined")
        harness.expectTrue("res.width === 120 && res.height === 80")
        let base64Result = try #require(harness.evalString("res.b64"))
        let encoded = try #require(Data(base64Encoded: base64Result))
        #expect(Array(encoded.prefix(4)) == ForkImageFixture.pngSignature)
    }

    @Test("A lower JPEG quality makes fewer bytes")
    func testQuality() async throws {
        let harness = JSTestHarness()
        // A picture with detail in it, so that the quality matters
        let source = try ForkImageFixture.write("png", width: 240, height: 180, detailed: true)
        defer { try? FileManager.default.removeItem(at: source) }

        #expect(await settle(harness, "HSImage.transcodeToBase64Async({ src: { path: '\(source.path)' }, format: 'jpeg', quality: 1.0 })"))
        let best = try #require(harness.evalInt("res.bytes"))
        #expect(await settle(harness, "HSImage.transcodeToBase64Async({ src: { path: '\(source.path)' }, format: 'jpeg', quality: 0.1 })"))
        let worst = try #require(harness.evalInt("res.bytes"))
        #expect(worst < best / 2, "quality 0.1 made \(worst) bytes, quality 1.0 made \(best)")
    }

    @Test("Rejects when src is missing")
    func testRejectsMissingSource() async {
        let harness = JSTestHarness()
        #expect(await settle(harness, "HSImage.transcodeToBase64Async({ maxEdge: 64 })"))
        harness.expectTrue("res === undefined && /src must be/.test(errv)")
    }
}

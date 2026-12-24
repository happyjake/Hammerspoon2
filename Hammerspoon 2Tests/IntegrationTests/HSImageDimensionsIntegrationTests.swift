//
//  HSImageDimensionsIntegrationTests.swift
//  Hammerspoon 2Tests
//
//  Tests for the fork's HSImage.dimensionsOfFile(): the pixel size of an image file, read from
//  its metadata without decoding the image.
//

import Testing
import Foundation
import JavaScriptCore
import AppKit
@testable import Hammerspoon_2

@Suite("HSImage.dimensionsOfFile")
@MainActor
struct HSImageDimensionsIntegrationTests {
    private func makeHarness(path: String) -> JSTestHarness {
        let harness = JSTestHarness()
        harness.context.setObject(path, forKeyedSubscript: "imagePath" as NSString)
        return harness
    }

    private func expectDimensions(_ harness: JSTestHarness, width: Int, height: Int,
                                  sourceLocation: SourceLocation = #_sourceLocation) {
        harness.eval("var dimensions = HSImage.dimensionsOfFile(imagePath)")
        harness.expectTrue("dimensions !== null && typeof dimensions === 'object'", sourceLocation: sourceLocation)
        harness.expectTrue("Object.keys(dimensions).sort().join(',') === 'h,w'", sourceLocation: sourceLocation)
        #expect(harness.evalInt("dimensions.w") == width, sourceLocation: sourceLocation)
        #expect(harness.evalInt("dimensions.h") == height, sourceLocation: sourceLocation)
        harness.expectTrue("Number.isInteger(dimensions.w) && Number.isInteger(dimensions.h)", sourceLocation: sourceLocation)
        #expect(!harness.hasException, sourceLocation: sourceLocation)
    }

    @Test("Reads the size of each raster format", arguments: ["png", "jpeg", "heic", "tiff", "bmp"])
    func supportedFormats(_ ext: String) throws {
        let url = try ForkImageFixture.write(ext)
        defer { try? FileManager.default.removeItem(at: url) }
        expectDimensions(makeHarness(path: url.path), width: 120, height: 80)
    }

    @Test("Gives the size of the image as shown: orientations 5 to 8 exchange width and height", arguments: [
        (1, 120, 80), (2, 120, 80), (3, 120, 80), (4, 120, 80),
        (5, 80, 120), (6, 80, 120), (7, 80, 120), (8, 80, 120)
    ])
    func jpegOrientation(orientation: Int, width: Int, height: Int) throws {
        let url = try ForkImageFixture.write("jpeg", orientation: orientation)
        defer { try? FileManager.default.removeItem(at: url) }
        expectDimensions(makeHarness(path: url.path), width: width, height: height)
    }

    @Test("Gives pixels whatever the DPI says", arguments: [144.0, 300.0])
    func pngResolution(dpi: Double) throws {
        let url = try ForkImageFixture.write("png", dpi: dpi)
        defer { try? FileManager.default.removeItem(at: url) }
        expectDimensions(makeHarness(path: url.path), width: 120, height: 80)
    }

    @Test("Applies the orientation without scaling by DPI, equal or not", arguments: ["png", "jpeg", "tiff"])
    func rotatedWithUnequalResolution(_ ext: String) throws {
        let url = try ForkImageFixture.write(ext, dpi: 144, dpiY: 300, orientation: 6)
        defer { try? FileManager.default.removeItem(at: url) }
        expectDimensions(makeHarness(path: url.path), width: 80, height: 120)
    }

    @Test("Expands a leading tilde")
    func expandsTilde() throws {
        let fixture = try ForkImageFixture.write("png")
        defer { try? FileManager.default.removeItem(at: fixture) }
        let home = ForkImageFixture.homePath("png")
        try FileManager.default.copyItem(at: fixture, to: home.url)
        defer { try? FileManager.default.removeItem(at: home.url) }
        expectDimensions(makeHarness(path: home.tilde), width: 120, height: 80)
    }

    @Test("Returns null for a missing file and for a file that is not an image")
    func invalidFiles() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("hs2-image-\(UUID().uuidString)").appendingPathExtension("png")
        defer { try? FileManager.default.removeItem(at: url) }
        let harness = makeHarness(path: url.path)
        harness.expectTrue("HSImage.dimensionsOfFile(imagePath) === null")
        try "not an image".write(to: url, atomically: true, encoding: .utf8)
        harness.expectTrue("HSImage.dimensionsOfFile(imagePath) === null")
        #expect(!harness.hasException)
    }
}

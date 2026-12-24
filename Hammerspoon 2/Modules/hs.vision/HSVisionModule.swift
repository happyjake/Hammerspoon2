//
//  HSVisionModule.swift
//  Hammerspoon 2
//
//  Fork-only module. On-device text recognition (OCR) via Apple's Vision framework, the same
//  engine that powers macOS Live Text. Recognition runs entirely on-device; no network access
//  and no TCC prompt.
//
//  Upstream's hs.ocr reports each line as an axis-aligned box. This reports the rotated corner
//  points and the angle as well, takes an HSImage as well as a path, and detects the language
//  unless told not to.
//

import Foundation
import JavaScriptCore
import Vision
import AppKit
import ImageIO

/// Recognize the text in an image, with where each line is and how it is rotated.
///
/// - Typedef HSVisionPoint: A point in an image, in percent of its size from the top-left corner
///   - x: {number} Percent of the image's width, from the left
///   - y: {number} Percent of the image's height, from the top
/// - Typedef HSVisionQuad: The four corners of a line of text, which form a rotated rectangle when the text is rotated. `tl` to `tr` runs along the reading direction
///   - tl: {HSVisionPoint} Where the line starts, at the top of its letters
///   - tr: {HSVisionPoint} Where the line ends, at the top of its letters
///   - br: {HSVisionPoint} Where the line ends, at the bottom of its letters
///   - bl: {HSVisionPoint} Where the line starts, at the bottom of its letters
/// - Typedef HSVisionLine: One recognized line of text
///   - text: {string} The text
///   - confidence: {number} How sure the recognizer is, from `0` to `1`
///   - x: {number} The left edge of the line's axis-aligned bounding box, in percent of the image's width
///   - y: {number} The top edge of that box, in percent of the image's height
///   - w: {number} The width of that box, in percent of the image's width
///   - h: {number} The height of that box, in percent of the image's height
///   - angle: {number} The text's rotation in degrees, clockwise. `0` is horizontal, `90` reads top to bottom
///   - quad: {HSVisionQuad} The line's true corners
/// - Typedef HSVisionText: The text recognized in an image
///   - text: {string} Every recognized line, joined with newlines
///   - width: {number} The image's width in pixels, or `0` if it could not be read
///   - height: {number} The image's height in pixels, or `0` if it could not be read
///   - lines: {HSVisionLine[]} The recognized lines
/// - Typedef HSVisionTextOptions: Settings for `hs.vision.recognizeText()`
///   - level?: {"accurate" | "fast"} How thorough to be. Defaults to `"accurate"`
///   - languages?: {string[]} Language identifiers to look for, e.g. `["en-US", "zh-Hans"]`. When left out, the language is detected
///   - autoDetectLanguage?: {boolean} Detect the language. Defaults to `true`, or to `false` when `languages` is given
///   - correction?: {boolean} Correct the result with a language model. Defaults to `true`
///   - minConfidence?: {number} Drop lines the recognizer is less sure of than this, from `0` to `1`. Defaults to `0`
///   - minTextHeight?: {number} The smallest text to recognize, as a fraction of the image's height from `0` to `1`. Defaults to `0`
///   - customWords?: {string[]} Words to recognize that are not in the dictionary, such as product names
@objc protocol HSVisionModuleAPI: JSExport {
    /// Recognize text in an image (OCR), returning each detected line of text with its
    /// position inside the image.
    ///
    /// The position of each line is reported as percentages of the image's size with a
    /// top-left origin — i.e. `x`/`y`/`w`/`h` can be used directly as CSS
    /// `left`/`top`/`width`/`height` percentage values for a Live Text-style overlay.
    ///
    /// Rotated or vertical text (e.g. a photo taken sideways) keeps its true geometry:
    /// `x`/`y`/`w`/`h` is only the axis-aligned bounding box, while `quad` carries the
    /// rotated corner points (`tl`/`tr`/`br`/`bl`, each `{x, y}` in the same percent space,
    /// with `tl→tr` running along the reading direction) and `angle` is the text's rotation
    /// in degrees (clockwise, `0` = horizontal, `90` = reading top-to-bottom).
    ///
    /// - Parameters:
    ///   - image: {string | HSImage} The image to analyse: either a file path string (`~` is expanded) or an `HSImage` object
    ///   - options?: {HSVisionTextOptions | null} Optional settings: `level`, `languages`, `autoDetectLanguage`, `correction`, `minConfidence`, `minTextHeight` and `customWords`
    /// - Returns: {Promise<HSVisionText>} A Promise resolving to `{ text, width, height, lines }` where `text` is every recognized line joined with newlines, `width`/`height` are the image's pixel dimensions, and `lines` is an array of `{ text, confidence, x, y, w, h, angle, quad }` with coordinates in percent of the image size (top-left origin). It rejects when the file is missing, the image cannot be read, or recognition fails
    /// - Example:
    /// ```js
    /// const result = await hs.vision.recognizeText('~/Desktop/screenshot.png')
    /// console.log(`Found ${result.lines.length} lines of text`)
    /// for (const line of result.lines) {
    ///     console.log(`${line.text} @ ${line.x}%,${line.y}% rotated ${line.angle}°`)
    /// }
    /// ```
    @objc func recognizeText(_ image: JSValue, _ options: JSValue) -> JSPromise?
}

@_documentation(visibility: private)
@MainActor
@objc class HSVisionModule: NSObject, HSModuleAPI, HSVisionModuleAPI {
    var moduleName = "hs.vision"
    let engineID: UUID

    required init(engineID: UUID) {
        self.engineID = engineID
        super.init()
        AKGarbage("Init of \(moduleName): \(engineID)")
    }

    func shutdown() {}

    isolated deinit {
        AKGarbage("Deinit of \(moduleName): \(engineID)")
    }

    @objc func toString() -> String {
        "<\(moduleName): text recognition with line geometry>"
    }

    nonisolated override var description: String {
        MainActor.assumeIsolated { toString() }
    }

    // What we hand to Vision. Both payloads are Sendable, so the actual
    // recognition can run off the main actor without ceremony.
    private enum VisionInput {
        case url(URL)
        case data(Data)
    }

    // MARK: - HSVisionModuleAPI

    @objc func recognizeText(_ image: JSValue, _ options: JSValue) -> JSPromise? {
        guard let context = JSContext.current() else { return nil }

        let input: VisionInput
        if image.isString, let path = image.toString() {
            let expanded = NSString(string: path).expandingTildeInPath
            guard FileManager.default.fileExists(atPath: expanded) else {
                AKError("hs.vision.recognizeText: no file at \(expanded)")
                return context.createRejectedPromise(with: "hs.vision.recognizeText: no file at \(expanded)")
            }
            input = .url(URL(fileURLWithPath: expanded))
        } else if let hsImage = image.toObjectOf(HSImage.self) as? HSImage {
            // TIFF data rather than a CGImage: Data is Sendable, so it crosses
            // into Vision's executor without concurrency friction.
            guard let tiff = hsImage.image.tiffRepresentation else {
                AKError("hs.vision.recognizeText: could not read bitmap data from HSImage")
                return context.createRejectedPromise(with: "hs.vision.recognizeText: could not read bitmap data from HSImage")
            }
            input = .data(tiff)
        } else {
            AKError("hs.vision.recognizeText: expected a file path string or an HSImage")
            return context.createRejectedPromise(with: "hs.vision.recognizeText: expected a file path string or an HSImage")
        }

        let request = Self.makeRequest(options: options)
        let minConfidence = Self.doubleOption(options, "minConfidence") ?? 0
        let visionInput = input

        return wrapAsyncInJSPromise(in: context) { holder in
            Task { @MainActor in
                do {
                    // perform() is nonisolated async — it hops off the main actor
                    // for the heavy lifting, so JS keeps running while we await.
                    let observations: [RecognizedTextObservation]
                    switch visionInput {
                    case .url(let url):   observations = try await request.perform(on: url)
                    case .data(let data): observations = try await request.perform(on: data)
                    }

                    let dimensions = Self.pixelDimensions(of: visionInput)
                    let pctSpace = CGSize(width: 100, height: 100)
                    // Angles must be measured in pixel space — percent space
                    // distorts them on non-square images. Fall back to percent
                    // space only when the dimensions couldn't be read.
                    let angleSpace = dimensions == .zero ? pctSpace : dimensions

                    var lines: [[String: Any]] = []
                    for observation in observations {
                        guard let candidate = observation.topCandidates(1).first else { continue }
                        guard Double(candidate.confidence) >= minConfidence else { continue }
                        // Project the normalized box into a 100×100 space with an
                        // upper-left origin: the result *is* CSS-ready percentages.
                        let box = observation.boundingBox.toImageCoordinates(pctSpace, origin: .upperLeft)
                        // Rotated/vertical text: the quadrilateral keeps the true
                        // geometry that the axis-aligned box flattens away.
                        let tl = observation.topLeft.toImageCoordinates(pctSpace, origin: .upperLeft)
                        let tr = observation.topRight.toImageCoordinates(pctSpace, origin: .upperLeft)
                        let br = observation.bottomRight.toImageCoordinates(pctSpace, origin: .upperLeft)
                        let bl = observation.bottomLeft.toImageCoordinates(pctSpace, origin: .upperLeft)
                        let tlPx = observation.topLeft.toImageCoordinates(angleSpace, origin: .upperLeft)
                        let trPx = observation.topRight.toImageCoordinates(angleSpace, origin: .upperLeft)
                        let angle = atan2(Double(trPx.y - tlPx.y), Double(trPx.x - tlPx.x)) * 180 / .pi
                        lines.append([
                            "text": candidate.string,
                            "confidence": (Double(candidate.confidence) * 100).rounded() / 100,
                            "x": Self.pct(box.origin.x),
                            "y": Self.pct(box.origin.y),
                            "w": Self.pct(box.width),
                            "h": Self.pct(box.height),
                            "angle": (angle * 100).rounded() / 100,
                            "quad": [
                                "tl": ["x": Self.pct(tl.x), "y": Self.pct(tl.y)],
                                "tr": ["x": Self.pct(tr.x), "y": Self.pct(tr.y)],
                                "br": ["x": Self.pct(br.x), "y": Self.pct(br.y)],
                                "bl": ["x": Self.pct(bl.x), "y": Self.pct(bl.y)],
                            ],
                        ])
                    }

                    holder.resolveWith([
                        "text": lines.compactMap { $0["text"] as? String }.joined(separator: "\n"),
                        "width": Int(dimensions.width),
                        "height": Int(dimensions.height),
                        "lines": lines,
                    ] as [String: Any])
                } catch {
                    AKError("hs.vision.recognizeText: \(error.localizedDescription)")
                    holder.rejectWithMessage("hs.vision.recognizeText: \(error.localizedDescription)")
                }
            }
        }
    }

    // MARK: - Helpers

    private static func makeRequest(options: JSValue) -> RecognizeTextRequest {
        var request = RecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = true
        request.automaticallyDetectsLanguage = true

        guard options.isObject else { return request }

        if let level = stringOption(options, "level"), level.lowercased() == "fast" {
            request.recognitionLevel = .fast
        }
        if let correction = boolOption(options, "correction") {
            request.usesLanguageCorrection = correction
        }
        if let autoDetect = boolOption(options, "autoDetectLanguage") {
            request.automaticallyDetectsLanguage = autoDetect
        }
        if let languages = options.objectForKeyedSubscript("languages")?.toArray() as? [String],
           !languages.isEmpty {
            request.recognitionLanguages = languages.map { Locale.Language(identifier: $0) }
            // An explicit language list overrides auto-detection unless the
            // caller also asked for it explicitly.
            if boolOption(options, "autoDetectLanguage") == nil {
                request.automaticallyDetectsLanguage = false
            }
        }
        if let minHeight = doubleOption(options, "minTextHeight") {
            request.minimumTextHeightFraction = Float(min(max(minHeight, 0), 1))
        }
        if let words = options.objectForKeyedSubscript("customWords")?.toArray() as? [String],
           !words.isEmpty {
            request.customWords = words
        }
        return request
    }

    private static func stringOption(_ options: JSValue, _ key: String) -> String? {
        guard options.isObject, let value = options.objectForKeyedSubscript(key), value.isString else { return nil }
        return value.toString()
    }

    private static func boolOption(_ options: JSValue, _ key: String) -> Bool? {
        guard options.isObject, let value = options.objectForKeyedSubscript(key), value.isBoolean else { return nil }
        return value.toBool()
    }

    private static func doubleOption(_ options: JSValue, _ key: String) -> Double? {
        guard options.isObject, let value = options.objectForKeyedSubscript(key), value.isNumber else { return nil }
        return value.toDouble()
    }

    private static func pct(_ value: CGFloat) -> Double {
        (Double(value) * 100).rounded() / 100
    }

    /// Pixel dimensions read from image metadata (no full decode), honoring
    /// EXIF orientation so they match the space Vision reports boxes in.
    private static func pixelDimensions(of input: VisionInput) -> CGSize {
        let source: CGImageSource?
        switch input {
        case .url(let url):   source = CGImageSourceCreateWithURL(url as CFURL, nil)
        case .data(let data): source = CGImageSourceCreateWithData(data as CFData, nil)
        }
        guard let source,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Double,
              let height = properties[kCGImagePropertyPixelHeight] as? Double else {
            return .zero
        }
        // EXIF orientations 5–8 are 90° rotations: width and height swap.
        if let orientation = properties[kCGImagePropertyOrientation] as? UInt32, orientation >= 5 {
            return CGSize(width: height, height: width)
        }
        return CGSize(width: width, height: height)
    }
}

// MARK: - Registration

/// SKIP_DOCS
@objc protocol ModuleRootVisionAPI: JSExport {
    @objc var vision: HSVisionModule { get }
}

extension ModuleRoot: ModuleRootVisionAPI {
    @objc var vision: HSVisionModule { getOrCreate(name: "vision", type: HSVisionModule.self) }
}

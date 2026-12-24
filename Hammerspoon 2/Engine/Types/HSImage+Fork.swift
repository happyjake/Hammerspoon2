//
//  HSImage+Fork.swift
//  Hammerspoon 2
//
//  Fork-only additions to HSImage: base64 in and out, the pixel size of an image file without
//  decoding it, and decoding, scaling and encoding an image off the main thread.
//

import AppKit
import Foundation
import ImageIO
import JavaScriptCore
import UniformTypeIdentifiers

// The documentation generator makes a type of every protocol in Engine/Types, named after the
// protocol, so documenting this one would add a type called "HSImageFork" to the reference and
// to the TypeScript definitions, and leave HSImage itself without these members. Until the
// generator can add a second protocol's members to an existing type, the protocol is left out
// of the generated documentation, and the comments below are the reference.
/// SKIP_DOCS
@objc protocol HSImageForkAPI: JSExport {
    /// Create an image from base64-encoded image data (PNG, JPEG, TIFF, GIF and so on). Any
    /// string made by `encode()` can be read back with this. Whitespace in the string is ignored.
    /// - Parameter base64: The image file's data, base64-encoded
    /// - Returns: An HSImage, or null if the string is not valid base64 or the data is not an image
    /// - Example:
    /// ```js
    /// const img = HSImage.fromBase64(b64)
    /// if (img) hs.pasteboard.writeImage(img)
    /// ```
    @objc static func fromBase64(_ base64: String) -> HSImage?

    /// Read the size of an image file, in pixels, from its metadata, without decoding the image.
    /// The size is the one the image has when shown upright: for EXIF orientations 5 to 8 the
    /// stored width and height are exchanged. DPI metadata is ignored, so unlike
    /// `HSImage.fromPath(path).size` these are pixels, not points.
    /// - Parameter path: The path of the image file. A leading `~` is expanded.
    /// - Returns: {{w: number, h: number} | null} The width and height in pixels, or null if the file cannot be read or is not an image
    /// - Example:
    /// ```js
    /// const dimensions = HSImage.dimensionsOfFile("/path/to/image.png")
    /// if (dimensions) console.log(dimensions.w, dimensions.h)
    /// ```
    @objc static func dimensionsOfFile(_ path: String) -> [String: Int]?

    /// Decode an image, from data or from a file, optionally scale it down, and write it to a
    /// file as JPEG or PNG, all off the main thread.
    ///
    /// Use this for any image that may be large. `saveToFile()` and `encode()` decode the whole
    /// bitmap and encode it on the main thread: one large photo can block Hammerspoon for
    /// seconds and take gigabytes of memory. This runs on a background queue, and with `maxEdge`
    /// set the image is scaled down while it is decoded, so the full-size bitmap never exists.
    /// The image's EXIF orientation is applied, so a rotated photo comes out upright.
    ///
    /// - Parameter options: {{src: {dataB64: string} | {path: string}, dest: string, maxEdge?: number, format?: "jpeg" | "png", quality?: number}} `src` is the image, as base64-encoded file data or as a path. `dest` is the path of the file to write. `maxEdge` is the most pixels the longer side may have; leave it out, or pass 0, to keep the image's size. `format` defaults to what the extension of `dest` says, and to PNG otherwise. `quality` is the JPEG quality from 0.0 to 1.0, 0.8 by default.
    /// - Returns: {Promise<{path: string, width: number, height: number, bytes: number}>} Resolves to the path written, the size of the image written in pixels, and the size of the file in bytes. Rejects with a message if the image cannot be read or the file cannot be written.
    /// - Example:
    /// ```js
    /// // A 512 pixel thumbnail of a large image, without blocking anything
    /// const info = await HSImage.transcodeToFileAsync({
    ///   src: { path: '~/Pictures/photo.heic' },
    ///   dest: '/tmp/thumb.jpg', maxEdge: 512, format: 'jpeg', quality: 0.85,
    /// })
    /// console.log(info.width, info.height, info.bytes)
    /// ```
    @objc static func transcodeToFileAsync(_ options: JSValue) -> JSPromise?

    /// Decode an image, from data or from a file, optionally scale it down, and encode it as JPEG
    /// or PNG to a base64 string, all off the main thread.
    ///
    /// This is `transcodeToFileAsync()` without the file, for when the data is wanted in memory:
    /// a `data:` URL for a web view, or the body of a network request.
    ///
    /// - Parameter options: {{src: {dataB64: string} | {path: string}, maxEdge?: number, format?: "jpeg" | "png", quality?: number}} As for `transcodeToFileAsync()`, without `dest`. `format` defaults to PNG.
    /// - Returns: {Promise<{b64: string, width: number, height: number, bytes: number}>} Resolves to the encoded image as base64, its size in pixels, and the size of the encoded data in bytes. Rejects with a message if the image cannot be read.
    /// - Example:
    /// ```js
    /// const info = await HSImage.transcodeToBase64Async({
    ///   src: { path: '~/Pictures/photo.heic' }, maxEdge: 600, format: 'jpeg', quality: 0.82,
    /// })
    /// const url = 'data:image/jpeg;base64,' + info.b64
    /// ```
    @objc static func transcodeToBase64Async(_ options: JSValue) -> JSPromise?

    /// Encode the image as JPEG or PNG data, base64-encoded. This decodes and encodes on the
    /// main thread; for a large image use `HSImage.transcodeToBase64Async()`.
    /// - Parameter format: {"jpeg" | "png"} The format. Anything other than `"jpeg"`, in any case, means PNG.
    /// - Parameter quality: The JPEG quality, from 0.0 (smallest) to 1.0 (best). Ignored for PNG.
    /// - Returns: {string | null} The encoded image as base64, or null if it could not be encoded
    /// - Example:
    /// ```js
    /// const b64 = img.encode('jpeg', 0.8)
    /// ```
    @objc func encode(_ format: String, _ quality: Double) -> String?
}

extension HSImage: HSImageForkAPI {
    @objc static func fromBase64(_ base64: String) -> HSImage? {
        guard let data = Data(base64Encoded: base64, options: .ignoreUnknownCharacters) else {
            AKError("HSImage.fromBase64: the string is not valid base64")
            return nil
        }
        guard let image = NSImage(data: data) else {
            AKError("HSImage.fromBase64: the data is not an image (\(data.count) bytes)")
            return nil
        }
        return image.toBridge()
    }

    @objc static func dimensionsOfFile(_ path: String) -> [String: Int]? {
        let url = URL(fileURLWithPath: NSString(string: path).expandingTildeInPath)
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithURL(url as CFURL, options),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, options) as? [CFString: Any],
              let width = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
              let height = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue,
              width > 0, height > 0 else { return nil }
        let orientation = (properties[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1
        return (5...8).contains(orientation) ? ["w": height, "h": width] : ["w": width, "h": height]
    }

    @objc func encode(_ format: String, _ quality: Double) -> String? {
        let fileType: NSBitmapImageRep.FileType = format.lowercased() == "jpeg" ? .jpeg : .png
        let properties: [NSBitmapImageRep.PropertyKey: Any] = fileType == .jpeg ? [.compressionFactor: quality] : [:]
        guard let tiff = image.tiffRepresentation,
              let bitmap = NSBitmapImageRep(data: tiff),
              let data = bitmap.representation(using: fileType, properties: properties) else {
            AKError("HSImage.encode: failed to encode the image as \(format)")
            return nil
        }
        return data.base64EncodedString()
    }

    // MARK: - Transcoding off the main thread

    @objc static func transcodeToFileAsync(_ options: JSValue) -> JSPromise? {
        transcode(options, toFile: true, name: "transcodeToFileAsync")
    }

    @objc static func transcodeToBase64Async(_ options: JSValue) -> JSPromise? {
        transcode(options, toFile: false, name: "transcodeToBase64Async")
    }

    /// What to transcode, read from the options object on the main thread: a JSValue must not
    /// leave it, and only this goes to the background queue.
    private struct TranscodeRequest: Sendable {
        var data: Data?
        var url: URL?
        /// Nil to return the encoded data as base64
        var destination: String?
        var maxEdge = 0
        var isJPEG = false
        var quality = 0.8
    }

    private enum TranscodeResult: Sendable {
        /// `path` for a file, `b64` for data, and `width`, `height` and `bytes` for both
        case success(file: String?, base64: String?, width: Int, height: Int, bytes: Int)
        case failure(String)
    }

    /// The promise is made in the caller's context, so that it is a real promise there
    /// whichever context that is.
    private static func transcode(_ options: JSValue, toFile: Bool, name: String) -> JSPromise? {
        guard let context = options.context ?? JSContext.current() else { return nil }
        guard options.isObject else {
            return context.createRejectedPromise(with: "\(name): options must be an object")
        }
        // A property that is missing reads as undefined, whose toString() is "undefined", so
        // only a real string is taken.
        func string(_ object: JSValue, _ key: String) -> String? {
            guard let value = object.forProperty(key), value.isString else { return nil }
            return value.toString()
        }

        var request = TranscodeRequest()
        if toFile {
            guard let destination = string(options, "dest"), !destination.isEmpty else {
                return context.createRejectedPromise(with: "\(name): missing dest")
            }
            request.destination = NSString(string: destination).expandingTildeInPath
        }
        if let source = options.forProperty("src"), source.isObject {
            if let base64 = string(source, "dataB64"),
               let data = Data(base64Encoded: base64, options: .ignoreUnknownCharacters) {
                request.data = data
            } else if let path = string(source, "path"), !path.isEmpty {
                request.url = URL(fileURLWithPath: NSString(string: path).expandingTildeInPath)
            }
        }
        guard request.data != nil || request.url != nil else {
            return context.createRejectedPromise(with: "\(name): src must be { dataB64 } or { path }")
        }
        request.maxEdge = Int(options.forProperty("maxEdge")?.toInt32() ?? 0)
        request.quality = options.optionalNumber(forProperty: "quality") ?? 0.8
        if let format = string(options, "format")?.lowercased(), !format.isEmpty {
            request.isJPEG = format == "jpeg" || format == "jpg"
        } else if let destination = request.destination?.lowercased() {
            request.isJPEG = destination.hasSuffix(".jpg") || destination.hasSuffix(".jpeg")
        }

        let job = request
        return wrapAsyncInJSPromise(in: context) { holder in
            Task { @MainActor in
                let result: TranscodeResult = await withCheckedContinuation { continuation in
                    DispatchQueue.global(qos: .userInitiated).async {
                        continuation.resume(returning: transcodeOffMain(job))
                    }
                }
                switch result {
                case .success(let file, let base64, let width, let height, let bytes):
                    var value: [String: Any] = ["width": width, "height": height, "bytes": bytes]
                    if let file { value["path"] = file }
                    if let base64 { value["b64"] = base64 }
                    holder.resolveWith(value)
                case .failure(let message):
                    AKError("HSImage.\(name): \(message)")
                    holder.rejectWithMessage(message)
                }
            }
        }
    }

    /// Decodes, scales and encodes. Runs on a background queue.
    ///
    /// The image is decoded as a thumbnail: that applies the source's EXIF orientation to the
    /// pixels, and scales the image down while decoding it, so that a huge source never becomes
    /// a full-size bitmap. Without `maxEdge` the thumbnail is as large as the source.
    private nonisolated static func transcodeOffMain(_ request: TranscodeRequest) -> TranscodeResult {
        let imageSource: CGImageSource?
        if let data = request.data {
            imageSource = CGImageSourceCreateWithData(data as CFData, nil)
        } else if let url = request.url {
            imageSource = CGImageSourceCreateWithURL(url as CFURL, nil)
        } else {
            imageSource = nil
        }
        guard let imageSource, CGImageSourceGetCount(imageSource) > 0 else {
            return .failure("could not read source image")
        }
        var decodeOptions: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true
        ]
        var longestEdge = request.maxEdge
        if longestEdge <= 0 {
            let properties = CGImageSourceCopyPropertiesAtIndex(imageSource, 0, nil) as? [CFString: Any]
            longestEdge = max(properties?[kCGImagePropertyPixelWidth] as? Int ?? 0,
                              properties?[kCGImagePropertyPixelHeight] as? Int ?? 0)
        }
        if longestEdge > 0 {
            decodeOptions[kCGImageSourceThumbnailMaxPixelSize] = longestEdge
        }
        guard let image = CGImageSourceCreateThumbnailAtIndex(imageSource, 0, decodeOptions as CFDictionary) else {
            return .failure("could not decode source image")
        }

        let type = (request.isJPEG ? UTType.jpeg : UTType.png).identifier as CFString
        var encodeOptions: [CFString: Any] = [:]
        if request.isJPEG {
            encodeOptions[kCGImageDestinationLossyCompressionQuality] = max(0.0, min(1.0, request.quality))
        }

        if let path = request.destination {
            // Written straight to the file, so the encoded image is never held in memory
            guard let destination = CGImageDestinationCreateWithURL(URL(fileURLWithPath: path) as CFURL, type, 1, nil) else {
                return .failure("could not create destination at \(path)")
            }
            CGImageDestinationAddImage(destination, image, encodeOptions as CFDictionary)
            guard CGImageDestinationFinalize(destination) else {
                return .failure("could not write \(path)")
            }
            let bytes = (try? FileManager.default.attributesOfItem(atPath: path)[.size]) as? Int ?? 0
            return .success(file: path, base64: nil, width: image.width, height: image.height, bytes: bytes)
        }

        let encoded = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(encoded as CFMutableData, type, 1, nil) else {
            return .failure("could not create image destination")
        }
        CGImageDestinationAddImage(destination, image, encodeOptions as CFDictionary)
        guard CGImageDestinationFinalize(destination) else {
            return .failure("could not encode image")
        }
        return .success(file: nil, base64: encoded.base64EncodedString(), width: image.width, height: image.height, bytes: encoded.length)
    }
}

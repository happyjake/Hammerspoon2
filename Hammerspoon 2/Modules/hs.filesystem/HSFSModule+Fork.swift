//
//  HSFSModule+Fork.swift
//  Hammerspoon 2
//
//  Fork-only additions to hs.fs.
//

import Compression
import Darwin
import Foundation
import JavaScriptCore

@objc protocol HSFSModuleForkAPI: JSExport {
    /// Copy the contents of a file to another path, and nothing else.
    ///
    /// `hs.fs.copy()` copies a file with its metadata (permissions, extended attributes, access
    /// control lists). macOS refuses that for some protected files whose contents it does let
    /// Hammerspoon read: with Full Disk Access, the files under `~/Library/Safari` are readable,
    /// but copying them with their metadata is denied. This reads the source and writes what it
    /// read, so it works wherever reading does. The copy gets the permissions of a newly created
    /// file and none of the source's extended attributes.
    ///
    /// A file already at `destination` is replaced, so this can follow a failed `hs.fs.copy()`,
    /// which can leave part of a file behind. Only a file is copied, not a directory; a
    /// symbolic link to a file is followed.
    ///
    /// A failure is logged. It does not set `hs.fs.lastError`.
    ///
    /// - Parameters:
    ///   - source: Path to the file to read. `~` is expanded.
    ///   - destination: Path of the file to write. `~` is expanded.
    /// - Returns: `true` if all of the source's contents were written, `false` if not. A destination that could only be written in part is removed
    /// - Example:
    /// ```js
    /// const from = "~/Library/Safari/History.db"
    /// const to = "/tmp/history.db"
    /// if (!hs.fs.copy(from, to) && !hs.fs.copyContents(from, to)) console.log("Could not copy")
    /// ```
    func copyContents(_ source: String, _ destination: String) -> Bool

    /// Read a mozLz4 file and return its decompressed contents as a string.
    ///
    /// mozLz4 is Mozilla's LZ4 container: the 8 bytes `mozLz40\0`, the decompressed size as a
    /// little-endian 32-bit integer, then one raw LZ4 block. Firefox writes its session store
    /// (`sessionstore-backups/recovery.jsonlz4`, every open window and tab) and its bookmark
    /// backups (`bookmarkbackups/*.jsonlz4`) this way.
    ///
    /// A failure is logged. It does not set `hs.fs.lastError`.
    ///
    /// - Parameter path: Path to the `.jsonlz4` or `.baklz4` file. `~` is expanded.
    /// - Returns: The decompressed contents as a UTF-8 string, or `null` if the file cannot be read, is not mozLz4, or does not decompress
    /// - Example:
    /// ```js
    /// const raw = hs.fs.readMozLz4(profile + "/sessionstore-backups/recovery.jsonlz4")
    /// const session = JSON.parse(raw)
    /// console.log(session.windows.length, "windows")
    /// ```
    func readMozLz4(_ path: String) -> String?
}

extension HSFSModule: HSFSModuleForkAPI {
    private static let forkCopyChunkSize = 4 << 20

    // Upstream's `expand(_:)` is private to its file.
    private func forkExpand(_ path: String) -> String {
        (path as NSString).expandingTildeInPath
    }

    func copyContents(_ source: String, _ destination: String) -> Bool {
        let sourcePath = forkExpand(source)
        let destinationPath = forkExpand(destination)

        var sourceStat = Darwin.stat()
        guard unsafe stat(sourcePath, &sourceStat) == 0 else {
            AKError("hs.fs.copyContents: \(source): \(unsafe String(cString: strerror(errno)))")
            return false
        }
        // Not a directory, and not a pipe or a device, which could be read without end
        guard (sourceStat.st_mode & S_IFMT) == S_IFREG else {
            AKError("hs.fs.copyContents: \(source) is not a file")
            return false
        }
        // Opening the destination empties it, which would empty the source if they are one file
        var destinationStat = Darwin.stat()
        if unsafe stat(destinationPath, &destinationStat) == 0,
           destinationStat.st_dev == sourceStat.st_dev, destinationStat.st_ino == sourceStat.st_ino {
            AKError("hs.fs.copyContents: \(source) and \(destination) are the same file")
            return false
        }

        guard let input = FileHandle(forReadingAtPath: sourcePath) else {
            AKError("hs.fs.copyContents: could not open \(source) for reading")
            return false
        }
        defer { try? input.close() }
        // Creates the file, or empties the one that is there
        // (`Darwin.`, because inside this class `open` is hs.fs.open())
        let descriptor = unsafe Darwin.open(destinationPath, O_WRONLY | O_CREAT | O_TRUNC, 0o666)
        guard descriptor >= 0 else {
            AKError("hs.fs.copyContents: \(destination): \(unsafe String(cString: strerror(errno)))")
            return false
        }
        let output = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? output.close() }

        do {
            // In chunks, so that a browser history database of several hundred megabytes is
            // never in memory at once
            while let chunk = try input.read(upToCount: Self.forkCopyChunkSize), !chunk.isEmpty {
                try output.write(contentsOf: chunk)
            }
            return true
        } catch {
            AKError("hs.fs.copyContents: \(error.localizedDescription)")
            // Part of a file must not pass for a copy
            try? FileManager.default.removeItem(atPath: destinationPath)
            return false
        }
    }

    func readMozLz4(_ path: String) -> String? {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: forkExpand(path))) else {
            AKError("hs.fs.readMozLz4: could not read \(path)")
            return nil
        }
        let magic = Data("mozLz40\0".utf8)
        let headerLength = magic.count + MemoryLayout<UInt32>.size
        guard data.count > headerLength, data.prefix(magic.count) == magic else {
            AKError("hs.fs.readMozLz4: \(path) is not a mozLz4 file")
            return nil
        }
        let declared = data.subdata(in: magic.count..<headerLength).enumerated().reduce(UInt32(0)) { size, byte in
            size | UInt32(byte.element) << UInt32(8 * byte.offset)
        }
        // A session store is a few megabytes; a file that claims gigabytes is corrupt.
        guard declared > 0, declared < 512 * 1024 * 1024 else {
            AKError("hs.fs.readMozLz4: implausible decompressed size \(declared) in \(path)")
            return nil
        }
        var output = Data(count: Int(declared))
        let written = unsafe output.withUnsafeMutableBytes { (destination: UnsafeMutableRawBufferPointer) -> Int in
            unsafe data.suffix(from: headerLength).withUnsafeBytes { (block: UnsafeRawBufferPointer) -> Int in
                guard let destinationBytes = unsafe destination.bindMemory(to: UInt8.self).baseAddress,
                      let blockBytes = unsafe block.bindMemory(to: UInt8.self).baseAddress else { return 0 }
                return unsafe compression_decode_buffer(destinationBytes, destination.count, blockBytes, block.count,
                                                        nil, COMPRESSION_LZ4_RAW)
            }
        }
        guard written > 0 else {
            AKError("hs.fs.readMozLz4: LZ4 decompression failed for \(path)")
            return nil
        }
        return String(data: output.prefix(written), encoding: .utf8)
    }
}

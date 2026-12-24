//
//  HSFSForkTests.swift
//  Hammerspoon 2Tests
//
//  Fork-only. Tests for the fork's additions to hs.fs: copyContents() and readMozLz4().
//

import Testing
import JavaScriptCore
import Foundation
import Compression
@testable import Hammerspoon_2

/// A directory of its own for one test, removed when the test ends
private final class ScratchDirectory {
    let path: String

    init() throws {
        // Resolved, so that paths compare equal to what the file system reports
        let base = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
        path = base.appendingPathComponent("hs-fs-fork-\(UUID().uuidString)").path
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
    }

    deinit {
        try? FileManager.default.removeItem(atPath: path)
    }

    func file(_ name: String) -> String { path + "/" + name }

    func write(_ name: String, _ data: Data) throws -> String {
        try data.write(to: URL(fileURLWithPath: file(name)))
        return file(name)
    }
}

@MainActor
private func makeFSHarness(_ paths: [String: String] = [:]) -> JSTestHarness {
    let harness = JSTestHarness()
    harness.loadModule(HSFSModule.self, as: "fs")
    for (name, path) in paths {
        harness.context.setObject(path, forKeyedSubscript: name as NSString)
    }
    return harness
}

@Suite("hs.fs.copyContents")
@MainActor
struct HSFSCopyContentsTests {
    private func contents(_ path: String) -> Data? {
        FileManager.default.contents(atPath: path)
    }

    /// Deny everyone the right to read the file's extended attributes. Its data stays readable,
    /// but a copy that takes the metadata along is refused: what macOS does, by other means, for
    /// the protected files this method exists for.
    private func denyReadingExtendedAttributes(_ path: String) throws {
        let chmod = Process()
        chmod.executableURL = URL(fileURLWithPath: "/bin/chmod")
        chmod.arguments = ["+a", "everyone deny readextattr", path]
        try chmod.run()
        chmod.waitUntilExit()
        try #require(chmod.terminationStatus == 0)
    }

    @Test("Both additions are registered on hs.fs")
    func testRegistered() {
        let harness = JSTestHarness()
        harness.loadModuleRoot()
        #expect(harness.evalTypeOf("hs.fs.copyContents") == "function")
        #expect(harness.evalTypeOf("hs.fs.readMozLz4") == "function")
        #expect(!harness.hasException)
    }

    @Test("A file that copy() refuses for its metadata is copied by its contents")
    func testCopiesWhatCopyRefuses() throws {
        let scratch = try ScratchDirectory()
        let payload = Data("SQLite format 3\0 and the rest of a history database".utf8)
        let source = try scratch.write("History.db", payload)
        try denyReadingExtendedAttributes(source)
        let harness = makeFSHarness(["source": source, "destination": scratch.file("copy.db")])

        // The situation itself: upstream's copy() fails, though the data can be read. If this
        // stops failing, copy() handles such files and copyContents() may no longer be needed.
        harness.expectTrue("hs.fs.copy(source, destination) === false")
        #expect(contents(source) == payload)

        harness.expectTrue("hs.fs.copyContents(source, destination) === true")
        #expect(contents(scratch.file("copy.db")) == payload)
        #expect(!harness.hasException)
    }

    @Test("copy() || copyContents() leaves a whole file, also over what a failed copy() left behind")
    func testFallbackExpression() throws {
        let scratch = try ScratchDirectory()
        let payload = Data(repeating: 0x5a, count: 100_000)
        let plain = try scratch.write("plain", payload)
        let protected = try scratch.write("protected", payload)
        try denyReadingExtendedAttributes(protected)
        let harness = makeFSHarness(["plain": plain, "protectedFile": protected,
                                     "first": scratch.file("first"), "second": scratch.file("second")])
        harness.eval("var copyFile = (from, to) => hs.fs.copy(from, to) || hs.fs.copyContents(from, to)")

        harness.expectTrue("copyFile(plain, first) === true")
        #expect(contents(scratch.file("first")) == payload)
        harness.expectTrue("copyFile(protectedFile, second) === true")
        #expect(contents(scratch.file("second")) == payload)
        #expect(!harness.hasException)
    }

    @Test("Every byte is copied, whatever the bytes and however many chunks they take",
          arguments: [0, 1, 4 << 20, (9 << 20) + 3])
    func testCopiesBytes(count: Int) throws {
        let scratch = try ScratchDirectory()
        // Not text: every byte value, with a period that is not a divisor of the chunk size
        let payload = Data((0..<count).map { UInt8(truncatingIfNeeded: $0 % 251) })
        let source = try scratch.write("source.bin", payload)
        let harness = makeFSHarness(["source": source, "destination": scratch.file("destination.bin")])

        harness.expectTrue("hs.fs.copyContents(source, destination) === true")
        #expect(contents(scratch.file("destination.bin")) == payload)
        #expect(contents(source) == payload)
        #expect(!harness.hasException)
    }

    @Test("Only the contents are copied: not the permissions, not the extended attributes")
    func testCopiesNoMetadata() throws {
        let scratch = try ScratchDirectory()
        let source = try scratch.write("source", Data("secret".utf8))
        // Execute bits, which no newly created file has, whatever the umask
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: source)
        #expect(setxattr(source, "net.tenshu.test", "value", 5, 0, 0) == 0)
        let fresh = try scratch.write("fresh", Data())
        let harness = makeFSHarness(["source": source, "destination": scratch.file("destination")])

        harness.expectTrue("hs.fs.copyContents(source, destination) === true")
        let destination = scratch.file("destination")
        #expect(contents(destination) == Data("secret".utf8))
        let permissions = try FileManager.default.attributesOfItem(atPath: destination)[.posixPermissions] as? Int
        let freshPermissions = try FileManager.default.attributesOfItem(atPath: fresh)[.posixPermissions] as? Int
        #expect(permissions == freshPermissions)
        #expect(getxattr(destination, "net.tenshu.test", nil, 0, 0, 0) == -1)
    }

    @Test("A file at the destination is replaced, with nothing of it left")
    func testReplacesDestination() throws {
        let scratch = try ScratchDirectory()
        let source = try scratch.write("source", Data("short".utf8))
        let destination = try scratch.write("destination", Data(repeating: 0x41, count: 5000))
        let harness = makeFSHarness(["source": source, "destination": destination])

        harness.expectTrue("hs.fs.copyContents(source, destination) === true")
        #expect(contents(destination) == Data("short".utf8))
    }

    @Test("A symbolic link is followed: the copy is a file with the target's contents")
    func testFollowsSymlink() throws {
        let scratch = try ScratchDirectory()
        let target = try scratch.write("target", Data("target contents".utf8))
        try FileManager.default.createSymbolicLink(atPath: scratch.file("link"), withDestinationPath: target)
        let harness = makeFSHarness(["source": scratch.file("link"), "destination": scratch.file("destination")])

        harness.expectTrue("hs.fs.copyContents(source, destination) === true")
        #expect(contents(scratch.file("destination")) == Data("target contents".utf8))
        let type = try FileManager.default.attributesOfItem(atPath: scratch.file("destination"))[.type] as? FileAttributeType
        #expect(type == .typeRegular)
    }

    @Test("~ is expanded in both paths")
    func testTildeExpansion() throws {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let caches = try #require(FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first).path
        try #require(caches.hasPrefix(home + "/"))
        let directory = caches + "/hs-fs-fork-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: directory) }
        try Data("tilde".utf8).write(to: URL(fileURLWithPath: directory + "/source"))
        let tilde = "~" + directory.dropFirst(home.count)
        let harness = makeFSHarness(["source": tilde + "/source", "destination": tilde + "/destination"])

        harness.expectTrue("hs.fs.copyContents(source, destination) === true")
        #expect(contents(directory + "/destination") == Data("tilde".utf8))
    }

    @Test("What cannot be copied returns false, without throwing, and writes nothing")
    func testRefusals() throws {
        let scratch = try ScratchDirectory()
        let source = try scratch.write("source", Data("contents".utf8))
        try FileManager.default.createDirectory(atPath: scratch.file("directory"), withIntermediateDirectories: false)
        let harness = makeFSHarness(["source": source, "missing": scratch.file("missing"),
                                     "directory": scratch.file("directory"), "destination": scratch.file("destination"),
                                     "nowhere": scratch.file("no/such/directory/file")])

        // The source is not there
        harness.expectTrue("hs.fs.copyContents(missing, destination) === false")
        // The source is a directory
        harness.expectTrue("hs.fs.copyContents(directory, destination) === false")
        // The source is a pipe, which nothing writes to: reading it would never return
        #expect(mkfifo(scratch.file("pipe"), 0o600) == 0)
        harness.context.setObject(scratch.file("pipe"), forKeyedSubscript: "pipe" as NSString)
        harness.expectTrue("hs.fs.copyContents(pipe, destination) === false")
        #expect(!FileManager.default.fileExists(atPath: scratch.file("destination")))
        // The destination is a directory, or in a directory that is not there
        harness.expectTrue("hs.fs.copyContents(source, directory) === false")
        harness.expectTrue("hs.fs.copyContents(source, nowhere) === false")
        #expect(try FileManager.default.contentsOfDirectory(atPath: scratch.file("directory")).isEmpty)
        #expect(contents(source) == Data("contents".utf8))
        #expect(!harness.hasException)
    }

    @Test("A file is not copied onto itself, which would empty it",
          arguments: ["path", "hard link", "symbolic link"])
    func testSameFile(by how: String) throws {
        let scratch = try ScratchDirectory()
        let source = try scratch.write("source", Data("keep me".utf8))
        var destination = source
        switch how {
        case "hard link":
            destination = scratch.file("hard")
            try FileManager.default.linkItem(atPath: source, toPath: destination)
        case "symbolic link":
            destination = scratch.file("soft")
            try FileManager.default.createSymbolicLink(atPath: destination, withDestinationPath: source)
        default:
            break
        }
        let harness = makeFSHarness(["source": source, "destination": destination])

        harness.expectTrue("hs.fs.copyContents(source, destination) === false")
        harness.expectTrue("hs.fs.copyContents(destination, source) === false")
        #expect(contents(source) == Data("keep me".utf8))
        #expect(!harness.hasException)
    }
}

@Suite("hs.fs.readMozLz4")
@MainActor
struct HSFSMozLz4Tests {
    /// Build a valid mozLz4 file the way Firefox writes them: magic + LE
    /// uint32 decompressed size + raw LZ4 block.
    private func mozLz4(_ content: Data, declaredSize: UInt32? = nil) -> Data {
        var block = Data(count: content.count + 4096)
        let written = block.withUnsafeMutableBytes { (destination: UnsafeMutableRawBufferPointer) in
            content.withUnsafeBytes { (source: UnsafeRawBufferPointer) in
                compression_encode_buffer(
                    destination.bindMemory(to: UInt8.self).baseAddress!, destination.count,
                    source.bindMemory(to: UInt8.self).baseAddress!, source.count,
                    nil, COMPRESSION_LZ4_RAW)
            }
        }
        var file = Data("mozLz40\0".utf8)
        withUnsafeBytes(of: (declaredSize ?? UInt32(content.count)).littleEndian) { file.append(contentsOf: $0) }
        file.append(block.prefix(written))
        return file
    }

    @Test("round-trips a Firefox-style session JSON")
    func testRoundTrip() throws {
        let scratch = try ScratchDirectory()
        let json = #"{"windows":[{"tabs":[{"entries":[{"url":"https://x.example/","title":"Ünïcödé 日本語"}],"index":1}]}]}"#
        let path = try scratch.write("recovery.jsonlz4", mozLz4(Data(json.utf8)))
        let harness = makeFSHarness(["path": path])
        harness.eval("var raw = hs.fs.readMozLz4(path)")
        #expect(harness.evalString("raw") == json)
        harness.expectTrue("JSON.parse(raw).windows[0].tabs[0].entries[0].url === 'https://x.example/'")
        #expect(!harness.hasException)
    }

    @Test("multi-megabyte payloads survive intact")
    func testLargePayload() throws {
        let scratch = try ScratchDirectory()
        // ~4.8 MB, with a counter in it so that a block decoded out of place does not go unseen
        let blob = (0..<300_000).map { "abcdefgh\(String(format: "%08d", $0))" }.joined()
        let path = try scratch.write("large.jsonlz4", mozLz4(Data(blob.utf8)))
        let harness = makeFSHarness(["path": path])
        harness.context.setObject(blob, forKeyedSubscript: "expected" as NSString)
        harness.eval("var raw = hs.fs.readMozLz4(path)")
        harness.expectEqual("raw.length", 4_800_000)
        harness.expectTrue("raw === expected")
        #expect(!harness.hasException)
    }

    @Test("~ in the path is expanded")
    func testTildeExpansion() throws {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let caches = try #require(FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first).path
        try #require(caches.hasPrefix(home + "/"))
        let name = "hs-mozlz4-\(UUID().uuidString).jsonlz4"
        try mozLz4(Data("{}".utf8)).write(to: URL(fileURLWithPath: caches + "/" + name))
        defer { try? FileManager.default.removeItem(atPath: caches + "/" + name) }
        let harness = makeFSHarness(["path": "~" + caches.dropFirst(home.count) + "/" + name])
        #expect(harness.evalString("hs.fs.readMozLz4(path)") == "{}")
    }

    @Test("non-mozLz4, damaged and missing files return null")
    func testBadInputs() throws {
        let scratch = try ScratchDirectory()
        let good = mozLz4(Data(String(repeating: "session ", count: 200).utf8))
        let harness = makeFSHarness([
            "plain": try scratch.write("plain.txt", Data("just text, and more than twelve bytes of it".utf8)),
            "headerOnly": try scratch.write("header.jsonlz4", good.prefix(12)),
            "zeroSize": try scratch.write("zero.jsonlz4", mozLz4(Data("x".utf8), declaredSize: 0)),
            "hugeSize": try scratch.write("huge.jsonlz4", mozLz4(Data("x".utf8), declaredSize: 0xffff_ffff)),
            "garbage": try scratch.write("garbage.jsonlz4", good.prefix(12) + Data(repeating: 0xff, count: 64)),
            "good": try scratch.write("good.jsonlz4", good),
            "missing": scratch.file("nope.jsonlz4"),
        ])
        for name in ["plain", "headerOnly", "zeroSize", "hugeSize", "garbage", "missing"] {
            #expect(harness.evalBool("hs.fs.readMozLz4(\(name)) === null") == true, "\(name)")
        }
        // The file the damaged ones were made from does read
        harness.expectTrue("hs.fs.readMozLz4(good).length === 1600")
        #expect(!harness.hasException)
    }
}

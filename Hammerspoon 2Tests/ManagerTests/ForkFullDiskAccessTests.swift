//
//  ForkFullDiskAccessTests.swift
//  Hammerspoon 2Tests
//
//  Fork-only: tests of the Full Disk Access check behind hs.permissions.checkFullDiskAccess().
//  Every probe here is of a file the test makes, never of a file macOS protects.
//

import Foundation
import Testing
@testable import Hammerspoon_2

@Suite("Full Disk Access check tests", .serialized)
@MainActor
struct ForkFullDiskAccessTests {
    /// A directory holding one file that opens (`readable`), one that exists and doesn't
    /// (`unreadable`), and the path of one that isn't there (`missing`)
    private struct Fixture {
        let directory: URL
        let readable: String
        let unreadable: String
        let missing: String

        init() throws {
            directory = FileManager.default.temporaryDirectory.appendingPathComponent("hs2-fda-test-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            readable = directory.appendingPathComponent("readable-probe.plist").path
            unreadable = directory.appendingPathComponent("unreadable.db").path
            missing = directory.appendingPathComponent("does-not-exist.db").path
            try Data("ok".utf8).write(to: URL(fileURLWithPath: readable))
            try Data("secret".utf8).write(to: URL(fileURLWithPath: unreadable))
            try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: unreadable)
        }

        func remove() {
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: unreadable)
            try? FileManager.default.removeItem(at: directory)
        }
    }

    @Test("The probe paths include the user's TCC.db, the system TCC.db, Safari's bookmarks and Time Machine's preferences")
    func testProbePaths() {
        let paths = ForkFullDiskAccess.probePaths(homeDirectory: "/Users/example")
        #expect(paths.contains("/Users/example/Library/Application Support/com.apple.TCC/TCC.db"))
        #expect(paths.contains("/Library/Application Support/com.apple.TCC/TCC.db"))
        #expect(paths.contains("/Users/example/Library/Safari/Bookmarks.plist"))
        #expect(paths.contains("/Library/Preferences/com.apple.TimeMachine.plist"))
        // The user's database is asked first: where it exists, it's the most direct evidence
        #expect(paths.first == "/Users/example/Library/Application Support/com.apple.TCC/TCC.db")
    }

    @Test("A missing first path falls through to a later one that opens (macOS 27 has no user TCC.db)")
    func testFallbackOnMissingFirstPath() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        #expect(ForkFullDiskAccess.isGranted(probing: [fixture.missing, fixture.readable]) == true)
    }

    @Test("Access is not granted when every probe path is missing or unreadable")
    func testAllMissingReturnsFalse() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        #expect(ForkFullDiskAccess.isGranted(probing: [fixture.missing, fixture.unreadable]) == false)
        #expect(ForkFullDiskAccess.isGranted(probing: []) == false)
    }

    @Test("hs.permissions.checkFullDiskAccess() reports what the probe finds")
    func testCheckFullDiskAccessFromJavaScript() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        defer { ForkFullDiskAccess.probePathsOverride = nil }
        let harness = JSTestHarness()
        harness.loadModule(HSPermissionsModule.self, as: "permissions")
        #expect(harness.evalTypeOf("hs.permissions.checkFullDiskAccess") == "function")

        ForkFullDiskAccess.probePathsOverride = [fixture.missing, fixture.unreadable]
        #expect(harness.evalBool("hs.permissions.checkFullDiskAccess()") == false)
        ForkFullDiskAccess.probePathsOverride = [fixture.missing, fixture.readable]
        #expect(harness.evalBool("hs.permissions.checkFullDiskAccess()") == true)
        #expect(!harness.hasException)
    }
}

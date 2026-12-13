//
//  PermissionsManagerTests.swift
//  Hammerspoon 2Tests
//
//  Created by Claude on 20/03/2026.
//

import Testing
import Foundation
@testable import Hammerspoon_2

struct PermissionsTypeMetadataTests {

    // MARK: - CaseIterable

    @Test("PermissionsType has all expected cases")
    func testAllCasesContents() {
        let expected: [PermissionsType] = [
            .accessibility,
            .camera,
            .microphone,
            .notifications,
            .screencapture,
            .location,
            .inputMonitoring,
            .calendar,
            .reminders,
            .bluetooth,
            .fullDiskAccess,
            .automation,
        ]
        #expect(PermissionsType.allCases == expected)
    }

    // MARK: - displayName

    @Test("accessibility displayName is correct")
    func testAccessibilityDisplayName() {
        #expect(PermissionsType.accessibility.displayName == "Accessibility")
    }

    @Test("camera displayName is correct")
    func testCameraDisplayName() {
        #expect(PermissionsType.camera.displayName == "Camera")
    }

    @Test("microphone displayName is correct")
    func testMicrophoneDisplayName() {
        #expect(PermissionsType.microphone.displayName == "Microphone")
    }

    @Test("notifications displayName is correct")
    func testNotificationsDisplayName() {
        #expect(PermissionsType.notifications.displayName == "Notifications")
    }

    @Test("screencapture displayName is correct")
    func testScreencaptureDisplayName() {
        #expect(PermissionsType.screencapture.displayName == "Screen Recording")
    }

    @Test("location displayName is correct")
    func testLocationDisplayName() {
        #expect(PermissionsType.location.displayName == "Location")
    }

    @Test("calendar displayName is correct")
    func testCalendarDisplayName() {
        #expect(PermissionsType.calendar.displayName == "Calendars")
    }

    @Test("reminders displayName is correct")
    func testRemindersDisplayName() {
        #expect(PermissionsType.reminders.displayName == "Reminders")
    }

    @Test("All permission types have non-empty displayName")
    func testAllDisplayNamesNonEmpty() {
        for permType in PermissionsType.allCases {
            #expect(!permType.displayName.isEmpty, "displayName should not be empty for \(permType)")
        }
    }

    // MARK: - permissionDescription

    @Test("All permission types have non-empty description")
    func testAllDescriptionsNonEmpty() {
        for permType in PermissionsType.allCases {
            #expect(!permType.permissionDescription.isEmpty, "description should not be empty for \(permType)")
        }
    }

    @Test("accessibility description mentions Accessibility APIs")
    func testAccessibilityDescription() {
        #expect(PermissionsType.accessibility.permissionDescription.contains("other applications"))
    }

    @Test("camera description mentions camera")
    func testCameraDescription() {
        let desc = PermissionsType.camera.permissionDescription.lowercased()
        #expect(desc.contains("camera"))
    }

    @Test("microphone description mentions microphone")
    func testMicrophoneDescription() {
        let desc = PermissionsType.microphone.permissionDescription.lowercased()
        #expect(desc.contains("microphone"))
    }

    @Test("notifications description mentions notifications")
    func testNotificationsDescription() {
        let desc = PermissionsType.notifications.permissionDescription.lowercased()
        #expect(desc.contains("notification"))
    }

    @Test("screencapture description mentions screen")
    func testScreencaptureDescription() {
        let desc = PermissionsType.screencapture.permissionDescription.lowercased()
        #expect(desc.contains("screen"))
    }

    @Test("location description mentions location")
    func testLocationDescription() {
        let desc = PermissionsType.location.permissionDescription.lowercased()
        #expect(desc.contains("location"))
    }

    @Test("Each permission type has a unique displayName")
    func testUniqueDisplayNames() {
        let names = PermissionsType.allCases.map { $0.displayName }
        let uniqueNames = Set(names)
        #expect(names.count == uniqueNames.count, "All displayNames should be unique")
    }

    @Test("Each permission type has a unique description")
    func testUniqueDescriptions() {
        let descs = PermissionsType.allCases.map { $0.permissionDescription }
        let uniqueDescs = Set(descs)
        #expect(descs.count == uniqueDescs.count, "All descriptions should be unique")
    }
}

struct PermissionsFullDiskAccessTests {
    @Test("fullDiskAccessProbePaths includes user TCC.db, system TCC.db, Safari Bookmarks, and TimeMachine")
    func testProbePaths() {
        let paths = PermissionsManager.fullDiskAccessProbePaths(homeDirectory: "/Users/example")
        #expect(paths.contains("/Users/example/Library/Application Support/com.apple.TCC/TCC.db"))
        #expect(paths.contains("/Library/Application Support/com.apple.TCC/TCC.db"))
        #expect(paths.contains("/Users/example/Library/Safari/Bookmarks.plist"))
        #expect(paths.contains("/Library/Preferences/com.apple.TimeMachine.plist"))
    }

    @Test("hasFullDiskAccess falls through missing user TCC.db to later readable probe path (macOS 27)")
    func testFallbackOnMissingFirstPath() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("hs2-fda-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let missing = dir.appendingPathComponent("missing-TCC.db").path
        let readable = dir.appendingPathComponent("readable-probe.plist").path
        try Data("ok".utf8).write(to: URL(fileURLWithPath: readable))

        #expect(PermissionsManager.hasFullDiskAccess(probing: [missing, readable]) == true)
    }

    @Test("hasFullDiskAccess returns false when all probe paths are missing or unreadable")
    func testAllMissingReturnsFalse() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("hs2-fda-none-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let unreadable = dir.appendingPathComponent("unreadable.db").path
        try Data("secret".utf8).write(to: URL(fileURLWithPath: unreadable))
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: unreadable)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: unreadable) }

        let missing = dir.appendingPathComponent("does-not-exist.db").path
        #expect(PermissionsManager.hasFullDiskAccess(probing: [missing, unreadable]) == false)
    }
}

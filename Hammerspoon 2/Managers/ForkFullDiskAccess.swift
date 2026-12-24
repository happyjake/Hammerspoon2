//
//  ForkFullDiskAccess.swift
//  Hammerspoon 2
//
//  Fork-only. Whether the app has Full Disk Access, for hs.permissions.checkFullDiskAccess().
//  It is not one of PermissionsManager's permission types: macOS has no API to ask for it, so
//  it has no request, and no row in Settings.
//

import Foundation

/// Finds out whether the app has Full Disk Access.
///
/// macOS offers no API for this. What it does offer is files that only a process with Full Disk
/// Access can open, so the check is whether one of them opens for reading.
@_documentation(visibility: private)
enum ForkFullDiskAccess {
    /// Files that Full Disk Access gates, most telling first.
    ///
    /// macOS 27 moved the per-user TCC database away from
    /// `~/Library/Application Support/com.apple.TCC/TCC.db`, so that path is missing there even
    /// with Full Disk Access. The system TCC database and the Safari and Time Machine files are
    /// still readable exactly when it is granted, and between them they cover an account that
    /// has never opened Safari.
    nonisolated static func probePaths(homeDirectory: String = NSHomeDirectory()) -> [String] {
        [
            homeDirectory + "/Library/Application Support/com.apple.TCC/TCC.db",
            "/Library/Application Support/com.apple.TCC/TCC.db",
            homeDirectory + "/Library/Safari/Bookmarks.plist",
            homeDirectory + "/Library/Safari/CloudTabs.db",
            "/Library/Preferences/com.apple.TimeMachine.plist",
        ]
    }

    /// Paths to probe in place of the gated files. Only tests set this, so that they can call
    /// `hs.permissions.checkFullDiskAccess()` without touching a protected file.
    @MainActor static var probePathsOverride: [String]?

    /// Whether any of `paths` (the gated files, when nil) opens for reading.
    /// Nothing is read from the file, and macOS shows no prompt.
    nonisolated static func isGranted(probing paths: [String]? = nil) -> Bool {
        for path in paths ?? probePaths() {
            if let handle = FileHandle(forReadingAtPath: path) {
                try? handle.close()
                return true
            }
        }
        return false
    }
}

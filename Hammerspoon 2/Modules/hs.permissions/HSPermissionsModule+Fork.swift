//
//  HSPermissionsModule+Fork.swift
//  Hammerspoon 2
//
//  Fork-only additions to hs.permissions.
//

import Foundation
import JavaScriptCore

@objc protocol HSPermissionsModuleForkAPI: JSExport {
    /// Check whether the app has Full Disk Access.
    ///
    /// macOS offers no API for this, so the check tries to open files that only a process with
    /// Full Disk Access can read, such as the TCC database. It reads nothing from them and shows
    /// no prompt. There is no request either: grant it in System Settings → Privacy & Security →
    /// Full Disk Access, then relaunch Hammerspoon 2.
    /// - Returns: true if granted, false otherwise
    /// - Example:
    /// ```js
    /// if (!hs.permissions.checkFullDiskAccess()) {
    ///     console.log("Grant Full Disk Access in System Settings, then relaunch")
    /// }
    /// ```
    func checkFullDiskAccess() -> Bool
}

extension HSPermissionsModule: HSPermissionsModuleForkAPI {
    func checkFullDiskAccess() -> Bool {
        ForkFullDiskAccess.isGranted(probing: ForkFullDiskAccess.probePathsOverride)
    }
}

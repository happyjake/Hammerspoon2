//
//  HSPowerModule+Fork.swift
//  Hammerspoon 2
//
//  Fork-only additions to hs.power.
//

import Foundation
import JavaScriptCore

@objc protocol HSPowerModuleForkAPI: JSExport {
    /// Locks the screen at once, whatever the "require password after" setting says.
    ///
    /// `hs.power.lockScreen()` starts the screen saver, which locks only when the Mac requires
    /// a password immediately after the screen saver begins. This asks loginwindow to lock.
    ///
    /// - Returns: `true` when loginwindow accepted the request
    /// - Note: This function uses private API to lock the screen, it may break in a future macOS update
    /// - Example:
    ///   ```js
    ///   if (!hs.power.lockScreenImmediately()) console.log("The screen did not lock")
    ///   ```
    func lockScreenImmediately() -> Bool
}

extension HSPowerModule: HSPowerModuleForkAPI {
    func lockScreenImmediately() -> Bool {
        // SACLockScreenImmediate() from the private login.framework is what the Lock Screen menu
        // item uses, and what Hammerspoon 1's hs.caffeinate.lockScreen called.
        let loginFramework = "/System/Library/PrivateFrameworks/login.framework/Versions/Current/login"
        guard let handle = unsafe dlopen(loginFramework, RTLD_NOW) else {
            AKError("hs.power.lockScreenImmediately: could not load login.framework")
            return false
        }
        defer { unsafe dlclose(handle) }
        guard let symbol = unsafe dlsym(handle, "SACLockScreenImmediate") else {
            AKError("hs.power.lockScreenImmediately: SACLockScreenImmediate is unavailable")
            return false
        }
        typealias LockScreenFunction = @convention(c) () -> Int32
        let lockScreen = unsafe unsafeBitCast(symbol, to: LockScreenFunction.self)
        let status = unsafe lockScreen()
        if status != 0 {
            AKWarning("hs.power.lockScreenImmediately: SACLockScreenImmediate returned \(status)")
        }
        return status == 0
    }
}

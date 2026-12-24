//
//  HSMouseModule+Fork.swift
//  Hammerspoon 2
//
//  Fork-only additions to hs.mouse.
//

import CoreGraphics
import Foundation
import JavaScriptCore

@objc protocol HSMouseModuleForkAPI: JSExport {
    /// Connect or disconnect mouse movement and the pointer.
    ///
    /// While disconnected the pointer stays where it is, and mouse events keep that position
    /// but still report how far the mouse moved. That is how one Mac's mouse can drive another
    /// Mac: the local pointer is parked and the movement is sent on. `setAbsolutePosition()`
    /// still moves a disconnected pointer.
    /// - Parameter connected: `false` to stop the mouse moving the pointer, `true` to let it move the pointer again
    /// - Returns: `true` if macOS accepted the change
    /// - Example:
    /// ```js
    /// hs.mouse.setAssociated(false)   // park the pointer
    /// hs.mouse.setAssociated(true)    // the mouse moves it again
    /// ```
    func setAssociated(_ connected: Bool) -> Bool
}

extension HSMouseModule: HSMouseModuleForkAPI {
    func setAssociated(_ connected: Bool) -> Bool {
        HSMouseAssociation.systemCall(connected ? 1 : 0) == .success
    }
}

/// The system call behind `hs.mouse.setAssociated()`. Tests replace it, so that running them
/// never parks the pointer of whoever is using the Mac.
enum HSMouseAssociation {
    static var systemCall: (boolean_t) -> CGError = CGAssociateMouseAndMouseCursorPosition
}

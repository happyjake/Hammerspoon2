//
//  HSHostModule.swift
//  Hammerspoon 2
//
//  Fork-only module.
//

import CoreGraphics
import Foundation
import JavaScriptCore

/// Read system state for the current macOS session.
///
/// Upstream's `hs.hostinfo.idleTime()` answers a similar question from a different clock (the
/// HID system's idle time). This one asks the window server about the current login session,
/// which is the clock the fleet's lock and dim decisions were tuned against.
@objc protocol HSHostModuleAPI: JSExport {
    /// Read the time since the last input event in the current session.
    /// This synchronous query requires no permissions.
    /// - Returns: Seconds since the last keyboard, mouse, or other HID input event.
    /// - Example:
    /// ```js
    /// const idleSeconds = hs.host.idleTime()
    /// ```
    @objc func idleTime() -> Double
}

@_documentation(visibility: private)
@MainActor
@objc class HSHostModule: NSObject, HSModuleAPI, HSHostModuleAPI {
    var moduleName = "hs.host"
    let engineID: UUID

    // Swift does not import the kCGAnyInputEventType macro (~0).
    private static let anyInputEvent = CGEventType(rawValue: UInt32.max)

    required init(engineID: UUID) {
        self.engineID = engineID
        super.init()
        AKGarbage("Init of \(moduleName): \(engineID)")
    }

    isolated deinit {
        AKGarbage("Deinit of \(moduleName): \(engineID)")
    }

    func shutdown() {}

    @objc func toString() -> String { moduleName }

    @objc func idleTime() -> Double {
        guard let anyInputEvent = Self.anyInputEvent else { return 0 }
        return CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: anyInputEvent)
    }
}

// MARK: - Registration

/// SKIP_DOCS
@objc protocol ModuleRootHostAPI: JSExport {
    @objc var host: HSHostModule { get }
}

extension ModuleRoot: ModuleRootHostAPI {
    @objc var host: HSHostModule { getOrCreate(name: "host", type: HSHostModule.self) }
}

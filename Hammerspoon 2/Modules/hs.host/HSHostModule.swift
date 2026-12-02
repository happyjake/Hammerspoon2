import CoreGraphics
import Foundation
import JavaScriptCore

/// Read system state for the current macOS session.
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
    var name = "hs.host"
    let engineID: UUID

    // Swift does not import the kCGAnyInputEventType macro.
    private static let anyInputEvent = CGEventType(rawValue: UInt32.max)!

    required init(engineID: UUID) {
        self.engineID = engineID
        super.init()
        AKDebug("Init of \(name): \(engineID)")
    }

    isolated deinit {
        AKDebug("Deinit of \(name): \(engineID)")
    }

    func shutdown() {}

    @objc func idleTime() -> Double {
        CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: Self.anyInputEvent)
    }
}

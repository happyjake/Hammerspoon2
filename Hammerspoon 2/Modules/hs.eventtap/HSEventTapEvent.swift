import CoreGraphics
import Foundation
import JavaScriptCore

/// A keyboard event created by hs.eventtap.makeKeyEventWithCode().
/// @instanceOnly
@objc protocol HSEventTapEventAPI: HSTypeAPI, JSExport {
    /// The type name, "HSEventTapEvent".
    @objc var typeName: String { get }

    /// Numeric event type (10 for key down, 11 for key up).
    @objc var code: Int { get }

    /// The event's macOS virtual key code.
    @objc var keyCode: Int { get }

    /// The event's raw Core Graphics modifier flags.
    @objc var rawFlags: Int { get }

    /// Post this event to the global HID stream. Calls post in order and wait
    /// for queued chord strokes to finish. Session event taps can observe it.
    /// - Example:
    /// ```js
    /// const release = hs.eventtap.makeKeyEventWithCode(105, false, [])
    /// release?.post()
    /// ```
    @objc func post()
}

@_documentation(visibility: private)
@MainActor
@objc class HSEventTapEvent: NSObject, HSEventTapEventAPI {
    @objc let typeName = "HSEventTapEvent"

    private let cgEvent: CGEvent
    private let postEvent: (CGEvent) -> Void

    init(cgEvent: CGEvent, post: @escaping (CGEvent) -> Void) {
        self.cgEvent = cgEvent
        self.postEvent = post
    }

    isolated deinit {
        AKTrace("Deinit of \(typeName)")
    }

    @objc var code: Int { Int(cgEvent.type.rawValue) }
    @objc var keyCode: Int { Int(cgEvent.getIntegerValueField(.keyboardEventKeycode)) }
    @objc var rawFlags: Int { Int(truncatingIfNeeded: cgEvent.flags.rawValue) }

    @objc func post() {
        postEvent(cgEvent)
    }
}

//
//  HSInputTapEvent.swift
//  Hammerspoon 2
//
//  Fork-only. The keyboard event that hs.inputtap.makeKeyEventWithCode() returns.
//

import CoreGraphics
import Foundation
import JavaScriptCore

/// A keyboard event made by `hs.inputtap.makeKeyEventWithCode()`.
@objc protocol HSInputTapEventAPI: HSTypeAPI, JSExport {
    /// Post this event to the global HID event stream, where session event taps can observe it.
    ///
    /// Events are posted in call order: `post()` waits for queued `hs.inputtap.chordStroke`
    /// calls to finish first.
    /// - Example:
    /// ```js
    /// const release = hs.inputtap.makeKeyEventWithCode(105, false, [])
    /// release?.post()
    /// ```
    @objc func post()
}

@_documentation(visibility: private)
@MainActor
@objc class HSInputTapEvent: NSObject, HSInputTapEventAPI {
    @objc let typeName = "HSInputTapEvent"

    let cgEvent: CGEvent
    private let postEvent: (CGEvent) -> Void

    init(cgEvent: CGEvent, post: @escaping (CGEvent) -> Void) {
        self.cgEvent = cgEvent
        self.postEvent = post
    }

    isolated deinit {
        AKGarbage("deinit of \(typeName)")
    }

    @objc func toString() -> String {
        let keyCode = cgEvent.getIntegerValueField(.keyboardEventKeycode)
        return "<\(typeName): \(cgEvent.type == .keyUp ? "keyUp" : "keyDown") \(keyCode)>"
    }

    nonisolated override var description: String {
        MainActor.assumeIsolated { toString() }
    }

    @objc func post() {
        postEvent(cgEvent)
    }
}

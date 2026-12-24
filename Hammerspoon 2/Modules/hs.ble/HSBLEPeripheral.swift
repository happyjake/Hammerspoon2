//
//  HSBLEPeripheral.swift
//  Hammerspoon 2
//
//  Fork-only: JS-facing handle for the relay peripheral of hs.ble. All CoreBluetooth work lives
//  in HSBLECentral; this wrapper just holds the JS callbacks and forwards write/disconnect back
//  to the central. Both classes are @MainActor.
//

import Foundation
import JavaScriptCore

// MARK: - Declare our JavaScript API

/// A handle to the relay peripheral on the bonded ESP32.
///
/// Returned by `HSBLECentral.connect(...)`. Register `onConnect` / `onDisconnect` /
/// `onNotify`, and `write` lines to the controller. `onConnect` fires once the relay
/// notify characteristic is subscribed (the channel is live).
@objc protocol HSBLEPeripheralAPI: HSTypeAPI, JSExport {
    /// Register a callback fired when the relay channel becomes live (notify subscribed).
    /// - Parameter cb: {() => void} `function()`.
    /// - Returns: self, for chaining.
    /// - Example:
    /// ```js
    /// const p = hs.ble.central().connect({ name: 'VoiceKB' })
    /// p.onConnect(() => console.log('relay up'))
    /// ```
    @objc @discardableResult func onConnect(_ cb: JSFunction) -> HSBLEPeripheral

    /// Register a callback fired when the peripheral disconnects.
    /// - Parameter cb: {(reason: string) => void} `function(reason)` — `reason` is the disconnect error text, or `"clean"`.
    /// - Returns: self, for chaining.
    /// - Example:
    /// ```js
    /// const p = hs.ble.central().connect({ name: 'VoiceKB' })
    /// p.onDisconnect(reason => console.log('relay down: ' + reason))
    /// ```
    @objc @discardableResult func onDisconnect(_ cb: JSFunction) -> HSBLEPeripheral

    /// Register a callback fired for each notify payload from the controller.
    /// - Parameter cb: {(line: string) => void} `function(line)` — `line` is the UTF-8 payload (a JSON string the relay layer parses).
    /// - Returns: self, for chaining.
    /// - Example:
    /// ```js
    /// const p = hs.ble.central().connect({ name: 'VoiceKB' })
    /// p.onNotify(line => { const msg = JSON.parse(line); /* ... */ })
    /// ```
    @objc @discardableResult func onNotify(_ cb: JSFunction) -> HSBLEPeripheral

    /// Write a line to the relay write characteristic (target → controller), `.withoutResponse`.
    /// - Parameter s: the UTF-8 payload (caller-supplied JSON; keep it under the ATT MTU, ~240 B).
    /// - Returns: `true` if queued; `false` if not connected or the payload exceeds the MTU.
    /// - Example:
    /// ```js
    /// const p = hs.ble.central().connect({ name: 'VoiceKB' })
    /// p.onConnect(() => p.write(JSON.stringify({ clip: 'hello' })))
    /// ```
    @objc func write(_ s: String) -> Bool

    /// Disconnect the peripheral and stop auto-reconnect.
    /// - Example:
    /// ```js
    /// const p = hs.ble.central().connect({ name: 'VoiceKB' })
    /// p.disconnect()
    /// ```
    @objc func disconnect()
}

// MARK: - Implementation

@_documentation(visibility: private)
@MainActor
@objc class HSBLEPeripheral: NSObject, HSBLEPeripheralAPI, HSTrackedObject {
    @objc var typeName = "HSBLEPeripheral"

    private weak var central: HSBLECentral?
    private weak var tracker: HSObjectTracker<HSBLEPeripheral>?
    private var onConnectCallback: JSCallback?
    private var onDisconnectCallback: JSCallback?
    private var onNotifyCallback: JSCallback?

    // The handle its central reports to is active: it stays alive with its callbacks, whether or
    // not the script kept a reference to it. Set by the central.
    var isAttached = false {
        didSet { tracker?.setActive(self, isAttached) }
    }

    init(central: HSBLECentral, tracker: HSObjectTracker<HSBLEPeripheral>?) {
        self.central = central
        self.tracker = tracker
        super.init()
    }

    isolated deinit {
        destroy()
        AKGarbage("deinit of HSBLEPeripheral")
    }

    @objc func toString() -> String {
        "<\(typeName): \(isAttached ? "attached" : "detached")>"
    }

    /// Module shutdown: lets go of the callbacks
    func destroy() {
        isAttached = false
        onConnectCallback?.detach(from: self)
        onConnectCallback = nil
        onDisconnectCallback?.detach(from: self)
        onDisconnectCallback = nil
        onNotifyCallback?.detach(from: self)
        onNotifyCallback = nil
    }

    // MARK: - HSBLEPeripheralAPI

    @objc @discardableResult func onConnect(_ cb: JSFunction) -> HSBLEPeripheral {
        onConnectCallback?.detach(from: self)
        onConnectCallback = JSCallback(value: cb, owner: self, silentOnUndefined: true)
        return self
    }

    @objc @discardableResult func onDisconnect(_ cb: JSFunction) -> HSBLEPeripheral {
        onDisconnectCallback?.detach(from: self)
        onDisconnectCallback = JSCallback(value: cb, owner: self, silentOnUndefined: true)
        return self
    }

    @objc @discardableResult func onNotify(_ cb: JSFunction) -> HSBLEPeripheral {
        onNotifyCallback?.detach(from: self)
        onNotifyCallback = JSCallback(value: cb, owner: self, silentOnUndefined: true)
        return self
    }

    @objc func write(_ s: String) -> Bool {
        central?.writeToTx(s) ?? false
    }

    @objc func disconnect() {
        central?.disconnectPeripheral()
    }

    // MARK: - Fired by HSBLECentral (already on the main actor)

    func fireConnect() {
        onConnectCallback?.value?.callSafely(withArguments: [], context: "hs.ble")
    }

    func fireDisconnect(_ reason: String) {
        onDisconnectCallback?.value?.callSafely(withArguments: [reason], context: "hs.ble")
    }

    func fireNotify(_ line: String) {
        onNotifyCallback?.value?.callSafely(withArguments: [line], context: "hs.ble")
    }
}

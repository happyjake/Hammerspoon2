//
//  HSBLECentral.swift
//  Hammerspoon 2
//
//  Fork-only: the central of hs.ble.
//
//  Ported from the proven ~/.hammerspoon/lib/ble_bridge.swift `Bridge` class.
//  CoreBluetooth delivers all delegate callbacks on the main queue (we create
//  the manager with `queue: nil`), so — like HSBonjourSearch with NetService —
//  the delegate methods are left to infer @MainActor isolation and the params
//  arrive already on the main actor.
//

import Foundation
import JavaScriptCore
import CoreBluetooth

// MARK: - Declare our JavaScript API

/// A CoreBluetooth central that attaches to the already-bonded ESP32 relay service.
///
/// Obtain via `hs.ble.central()`, then `connect(...)` to attach to the bonded peripheral
/// and start the relay. The returned `HSBLEPeripheral` reports connection and notify events.
@objc protocol HSBLECentralAPI: HSTypeAPI, JSExport {
    /// Attach to the bonded ESP32 relay peripheral and bring up the relay channel.
    ///
    /// Connection strategy (mirrors the proven helper): fast-attach via
    /// `retrievePeripherals` when a `peerUUID` is known, else
    /// `retrieveConnectedPeripherals`, else scan. Discovers the relay service,
    /// subscribes the notify characteristic, and fires the peripheral's
    /// `onConnect` once subscribed. Reconnects by itself when the link drops, until the
    /// peripheral's `disconnect()` is called.
    /// - Parameter config: Which peripheral to attach to
    ///   - name?: {string} The peripheral's advertised name. Defaults to `"VoiceKB"`
    ///   - peerUUID?: {string} The peripheral's system UUID, for instant re-attach to the
    ///     non-advertising bonded peer
    /// - Returns: an `HSBLEPeripheral`.
    /// - Throws: true
    /// - Example:
    /// ```js
    /// const p = hs.ble.central().connect({ name: 'VoiceKB' })
    /// p.onNotify(line => console.log(line))
    /// ```
    @objc func connect(_ config: JSDictionary<Any>) -> HSBLEPeripheral?
}

// MARK: - Implementation

@_documentation(visibility: private)
@MainActor
@objc class HSBLECentral: NSObject, HSBLECentralAPI, HSTrackedObject, CBCentralManagerDelegate, CBPeripheralDelegate {
    @objc var typeName = "HSBLECentral"

    // Relay GATT UUIDs (firmware/main/ble_relay.c): the shipping firmware's.
    private static let relayServiceUUID = CBUUID(string: "7C4A8B30-5D2E-4F1A-9C87-1B3D0E6F5A01")
    // us → ESP32 (becomes relay_in on the controller)
    private static let relayWriteUUID = CBUUID(string: "7C4A8B30-5D2E-4F1A-9C87-1B3D0E6F5A02")
    // ESP32 → us (the controller's relay_out)
    private static let relayNotifyUUID = CBUUID(string: "7C4A8B30-5D2E-4F1A-9C87-1B3D0E6F5A03")
    private static let hidServiceUUID = CBUUID(string: "1812")

    // nil only for a central made without one, which never touches Bluetooth (tests)
    private var manager: CBCentralManager?
    private var cbPeripheral: CBPeripheral?
    private var txChr: CBCharacteristic?   // we write here (us → ESP32)
    private var rxChr: CBCharacteristic?   // we subscribe here (ESP32 → us)
    private var scanning = false

    private weak var tracker: HSObjectTracker<HSBLECentral>?
    private weak var peripherals: HSObjectTracker<HSBLEPeripheral>?

    // A central that has been told to connect is active: it stays alive, attaching, reconnecting
    // and reporting to this handle, until the module shuts down. The script usually keeps only
    // the handle, and a handle does not keep its central alive.
    private(set) var wrapper: HSBLEPeripheral? {
        didSet {
            if oldValue !== wrapper { oldValue?.isAttached = false }
            wrapper?.isAttached = true
            tracker?.setActive(self, wrapper != nil)
        }
    }

    // connect() config
    private var deviceName = "VoiceKB"
    private var peerUUID: UUID?
    // Until the handle's disconnect(), or module shutdown
    private var autoReconnect = true

    init(tracker: HSObjectTracker<HSBLECentral>, peripherals: HSObjectTracker<HSBLEPeripheral>, creatingManager: Bool = true) {
        self.tracker = tracker
        self.peripherals = peripherals
        super.init()
        if creatingManager {
            manager = CBCentralManager(delegate: self, queue: nil)
        }
    }

    isolated deinit {
        destroy()
        AKGarbage("deinit of HSBLECentral")
    }

    @objc func toString() -> String {
        "<\(typeName): \(deviceName)>"
    }

    // MARK: - HSBLECentralAPI

    @objc func connect(_ config: JSDictionary<Any>) -> HSBLEPeripheral? {
        guard let config = convertJSArguments("hs.ble.central().connect()", { try Self.configObject(config) }) else {
            return nil
        }
        deviceName = (config["name"] as? String) ?? "VoiceKB"
        autoReconnect = true
        if let s = config["peerUUID"] as? String { peerUUID = UUID(uuidString: s) }

        let w = HSBLEPeripheral(central: self, tracker: peripherals)
        peripherals?.add(w)
        wrapper = w
        if manager?.state == .poweredOn { attachExistingOrScan() }
        return w
    }

    /// `config` as a dictionary, when it is an object. Anything else (a string, an array, a
    /// missing argument) is a mistake in the calling script, reported to it as an error.
    private static func configObject(_ config: JSValue) throws -> [String: Any] {
        guard config.isObject, !config.isArray, !config.isFunction, let object = config.toDictionary() as? [String: Any] else {
            throw JSArgumentError(message: "config must be an object, not \(config.typeDescription)")
        }
        return object
    }

    // MARK: - Connection bring-up

    private func attachExistingOrScan() {
        guard let manager else { return }
        // 1) Fast path: resolve the bonded peer directly by its system UUID.
        //    Works even though the peripheral is HID-connected and therefore
        //    not advertising.
        if let uuid = peerUUID {
            let cached = manager.retrievePeripherals(withIdentifiers: [uuid])
            AKDebug("hs.ble: retrievePeripherals(\(uuid.uuidString)) → \(cached.count)")
            if let p = cached.first {
                attach(p)
                scheduleCachedAttachTimeout()
                return
            }
        }
        // 2) Same-system: peripheral is HID-connected to this Mac. macOS may
        //    surface it via the HID/relay service query.
        let connected = manager.retrieveConnectedPeripherals(withServices: [Self.hidServiceUUID, Self.relayServiceUUID])
        AKDebug("hs.ble: retrieveConnected([HID,SVC]) → \(connected.count)")
        if let match = connected.first(where: { $0.name == deviceName }) {
            attach(match)
            return
        }
        // 3) Fallback: scan (only works while the peripheral is advertising).
        AKDebug("hs.ble: scanning for HID-service peripherals")
        scanning = true
        manager.scanForPeripherals(withServices: [Self.hidServiceUUID], options: nil)
    }

    private func attach(_ p: CBPeripheral) {
        if scanning { manager?.stopScan(); scanning = false }
        cbPeripheral = p
        p.delegate = self
        manager?.connect(p, options: nil)
    }

    // If a cached UUID is stale (firmware reflashed, bond cleared), connect can
    // hang silently. Drop the cache and rescan after 5s so we self-heal.
    private func scheduleCachedAttachTimeout() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                if let p = self.cbPeripheral, p.state == .connected { return }
                AKDebug("hs.ble: cached-UUID attach timed out — clearing, rescanning")
                self.peerUUID = nil
                if let p = self.cbPeripheral { self.manager?.cancelPeripheralConnection(p) }
                self.cbPeripheral = nil
                self.txChr = nil
                self.rxChr = nil
                self.attachExistingOrScan()
            }
        }
    }

    // MARK: - Called by HSBLEPeripheral

    func writeToTx(_ s: String) -> Bool {
        guard let p = cbPeripheral, let chr = txChr else { return false }
        let data = Data(s.utf8)
        let maxLen = p.maximumWriteValueLength(for: .withoutResponse)
        if data.count > maxLen {
            AKWarning("hs.ble: write \(data.count)B exceeds MTU cap \(maxLen)B — dropped")
            return false
        }
        p.writeValue(data, for: chr, type: .withoutResponse)
        return true
    }

    func disconnectPeripheral() {
        autoReconnect = false
        if let p = cbPeripheral { manager?.cancelPeripheralConnection(p) }
    }

    /// Module shutdown: stops everything and lets go of the peripheral handle
    func destroy() {
        autoReconnect = false
        if scanning { manager?.stopScan(); scanning = false }
        if let p = cbPeripheral { manager?.cancelPeripheralConnection(p) }
        manager?.delegate = nil
        wrapper = nil
        cbPeripheral = nil
        txChr = nil
        rxChr = nil
    }

    // MARK: - CBCentralManagerDelegate
    // CoreBluetooth (queue: nil) delivers on the main thread, so these infer
    // @MainActor — same approach as HSBonjourSearch's NetService delegates.

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        if central.state == .poweredOn, wrapper != nil, cbPeripheral == nil {
            attachExistingOrScan()
        }
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any], rssi RSSI: NSNumber) {
        if peripheral.name == deviceName { attach(peripheral) }
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        // Full on-the-wire service walk (nil) — filtered discovery can return a
        // stale cached list when the GATT db changed since the bond was made.
        peripheral.discoverServices(nil)
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral,
                        error: Error?) {
        AKWarning("hs.ble: connect failed: \(error?.localizedDescription ?? "unknown") — retrying")
        manager?.connect(peripheral, options: nil)
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral,
                        error: Error?) {
        txChr = nil
        rxChr = nil
        wrapper?.fireDisconnect(error?.localizedDescription ?? "clean")
        if autoReconnect {
            // CoreBluetooth queues this until the peripheral is reachable again.
            manager?.connect(peripheral, options: nil)
        }
    }

    // MARK: - CBPeripheralDelegate

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        if let e = error { AKWarning("hs.ble: discoverServices: \(e.localizedDescription)"); return }
        guard let svc = peripheral.services?.first(where: { $0.uuid == Self.relayServiceUUID }) else {
            AKWarning("hs.ble: relay service not present (old firmware or stale GATT cache?)")
            return
        }
        peripheral.discoverCharacteristics([Self.relayWriteUUID, Self.relayNotifyUUID], for: svc)
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService,
                    error: Error?) {
        if let e = error { AKWarning("hs.ble: discoverChrs: \(e.localizedDescription)"); return }
        for chr in service.characteristics ?? [] {
            if chr.uuid == Self.relayWriteUUID { txChr = chr }
            if chr.uuid == Self.relayNotifyUUID {
                rxChr = chr
                peripheral.setNotifyValue(true, for: chr)
            }
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic,
                    error: Error?) {
        if let e = error { AKWarning("hs.ble: subscribe: \(e.localizedDescription)"); return }
        if characteristic.uuid == Self.relayNotifyUUID && characteristic.isNotifying {
            // Subscribed → the relay channel is live; report connected.
            wrapper?.fireConnect()
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didModifyServices invalidatedServices: [CBService]) {
        // Firmware sent a Service Changed indication — re-walk services.
        txChr = nil
        rxChr = nil
        peripheral.discoverServices(nil)
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic,
                    error: Error?) {
        if let e = error { AKWarning("hs.ble: notify: \(e.localizedDescription)"); return }
        guard characteristic.uuid == Self.relayNotifyUUID, let data = characteristic.value, !data.isEmpty else { return }
        // The relay channel always carries UTF-8 JSON text; hand the raw line
        // to JS (relay.js parses), mirroring hs.usbserial's onLine.
        wrapper?.fireNotify(String(decoding: data, as: UTF8.self))
    }
}

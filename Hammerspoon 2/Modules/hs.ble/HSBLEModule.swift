//
//  HSBLEModule.swift
//  Hammerspoon 2
//
//  Fork-only module.
//

import Foundation
import JavaScriptCore

// MARK: - Declare our JavaScript API

/// Module providing a single CoreBluetooth central for the CrossMac control relay.
///
/// On the **target** Mac, this module attaches to the ESP32 "VoiceKB" peripheral that
/// the OS is already BLE-bonded to for HID, discovers the custom relay GATT service,
/// subscribes its notify characteristic (controller → target) and writes its write
/// characteristic (target → controller). It never touches HID — the OS owns that.
///
/// This is deliberately *not* a general GATT stack: one service, one notify char, one
/// write char, on a device we are already bonded to. For anything else, use `hs.bluetooth`.
@objc protocol HSBLEModuleAPI: JSExport {
    /// Create the BLE central used to attach to the bonded ESP32 relay service.
    ///
    /// Each call returns a fresh `HSBLECentral`; in practice one central is enough.
    /// All centrals are torn down when the module shuts down (JS reload).
    /// - Returns: an `HSBLECentral`.
    /// - Example:
    /// ```js
    /// const c = hs.ble.central()
    /// const p = c.connect({ name: 'VoiceKB' })
    /// ```
    @objc func central() -> HSBLECentral
}

// MARK: - Implementation

@_documentation(visibility: private)
@MainActor
@objc class HSBLEModule: NSObject, HSModuleAPI, HSBLEModuleAPI {
    var moduleName = "hs.ble"
    let engineID: UUID

    // A central that has been told to connect stays alive until the module shuts down, and its
    // peripheral handle with it, whether or not the script kept either (see HSBLECentral.wrapper).
    private let centrals = HSObjectTracker<HSBLECentral>()
    private let peripherals = HSObjectTracker<HSBLEPeripheral>()

    required init(engineID: UUID) {
        self.engineID = engineID
        super.init()
        AKGarbage("Init of \(moduleName): \(engineID)")
    }

    func shutdown() {
        // Centrals first: once they are torn down, nothing can reach a peripheral handle
        centrals.shutdown()
        peripherals.shutdown()
    }

    isolated deinit {
        AKGarbage("Deinit of \(moduleName): \(engineID)")
    }

    @objc func toString() -> String { moduleName }

    @objc func central() -> HSBLECentral {
        makeCentral(creatingManager: true)
    }

    /// - Parameter creatingManager: false leaves the central without a `CBCentralManager`, so it
    ///   never touches Bluetooth (and never asks for permission to). For tests.
    func makeCentral(creatingManager: Bool) -> HSBLECentral {
        let central = HSBLECentral(tracker: centrals, peripherals: peripherals, creatingManager: creatingManager)
        centrals.add(central)
        return central
    }
}

// MARK: - Registration

/// SKIP_DOCS
@objc protocol ModuleRootBLEAPI: JSExport {
    @objc var ble: HSBLEModule { get }
}

extension ModuleRoot: ModuleRootBLEAPI {
    @objc var ble: HSBLEModule { getOrCreate(name: "ble", type: HSBLEModule.self) }
}

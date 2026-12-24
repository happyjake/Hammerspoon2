//
//  HSBLETests.swift
//  Hammerspoon 2Tests
//
//  Tests for the fork-only hs.ble module. The relay itself (attach to a bonded ESP32, subscribe,
//  notify, write) needs the board and Bluetooth permission, so these cover the JavaScript
//  surface, the config check, the callbacks and object lifetime.
//
//  A central made by `hs.ble.central()` creates a CBCentralManager, which can raise the system's
//  Bluetooth permission prompt. The tests here use a central made without one; the two that call
//  `hs.ble.central()` only run when HS2_BLE_LIVE_TESTS is set.
//

import Testing
import Foundation
import JavaScriptCore
@testable import Hammerspoon_2

private nonisolated func bleLiveTestsEnabled() -> Bool {
    ProcessInfo.processInfo.environment["HS2_BLE_LIVE_TESTS"] != nil
}

/// A harness with hs.ble loaded and, as the global `c`, a central that never touches Bluetooth
@MainActor
private func makeBLEHarness() -> (harness: JSTestHarness, module: HSBLEModule, central: HSBLECentral) {
    let harness = JSTestHarness()
    let module = HSBLEModule(engineID: UUID())
    harness.loadModule(module, as: "ble")
    let central = module.makeCentral(creatingManager: false)
    harness.context.setObject(central, forKeyedSubscript: "c" as NSString)
    return (harness, module, central)
}

@MainActor
@Suite("hs.ble tests")
struct HSBLETests {

    // MARK: - API structure

    @Suite("hs.ble module API structure")
    struct HSBLEModuleAPITests {

        @Test("hs.ble is an object with a central function")
        func testModuleShape() {
            let harness = JSTestHarness()
            harness.loadModule(HSBLEModule.self, as: "ble")
            #expect(harness.evalTypeOf("hs.ble") == "object")
            #expect(harness.evalTypeOf("hs.ble.central") == "function")
        }

        @Test("The module registers itself as hs.ble")
        func testRegisteredOnModuleRoot() {
            let harness = JSTestHarness()
            harness.loadModuleRoot()
            #expect(harness.evalTypeOf("hs.ble") == "object")
            #expect(harness.evalString("String(hs.ble)") == "hs.ble")
            // Not called: central() creates a CBCentralManager
            #expect(harness.evalTypeOf("hs.ble.central") == "function")
            harness.expectTrue("hs.ble === hs.ble")
            #expect(!harness.hasException)
        }

        @Test("A central is an HSBLECentral with a connect function")
        func testCentralShape() {
            let (harness, _, _) = makeBLEHarness()
            #expect(harness.evalTypeOf("c") == "object")
            #expect(harness.evalString("c.typeName") == "HSBLECentral")
            #expect(harness.evalTypeOf("c.connect") == "function")
            #expect(!harness.hasException)
        }

        @Test("connect() returns an HSBLEPeripheral with the documented methods")
        func testPeripheralShape() {
            let (harness, _, _) = makeBLEHarness()
            harness.eval("var p = c.connect({ name: 'VoiceKB' })")
            #expect(harness.evalTypeOf("p") == "object")
            #expect(harness.evalString("p.typeName") == "HSBLEPeripheral")
            for name in ["onConnect", "onDisconnect", "onNotify", "write", "disconnect"] {
                #expect(harness.evalTypeOf("p.\(name)") == "function", "p.\(name)")
            }
            #expect(!harness.hasException)
        }

        @Test("onConnect, onDisconnect and onNotify return the peripheral for chaining")
        func testCallbacksChain() {
            let (harness, _, _) = makeBLEHarness()
            harness.eval("var p = c.connect({})")
            harness.expectTrue("p.onConnect(function() {}) === p")
            harness.expectTrue("p.onDisconnect(function() {}) === p")
            harness.expectTrue("p.onNotify(function() {}) === p")
            #expect(!harness.hasException)
        }

        @Test("write() returns false when not connected, and disconnect() does not throw")
        func testWriteWhenDisconnected() {
            let (harness, _, _) = makeBLEHarness()
            harness.eval("var p = c.connect({})")
            harness.expectTrue("p.write('{\"clip\":\"hi\"}') === false")
            harness.eval("p.disconnect()")
            harness.expectTrue("p.write('{\"clip\":\"hi\"}') === false")
            #expect(!harness.hasException)
        }
    }

    // MARK: - Config check

    @Suite("hs.ble connect() config tests")
    struct HSBLEConfigTests {

        @Test("connect() throws a catchable error for a config that is not an object, and still works afterwards")
        func testConnectRejectsWrongType() {
            let (harness, _, central) = makeBLEHarness()
            for bad in ["'not-an-object'", "123", "[1, 2]", "null", "undefined", "function() {}", ""] {
                let caught = harness.eval("""
                    (function() {
                        try {
                            c.connect(\(bad));
                            return 'no-throw';
                        } catch (e) {
                            return e.name + ': ' + e.message;
                        }
                    })()
                    """) as? String
                #expect(caught?.hasPrefix("Error: hs.ble.central().connect(): config must be an object, not ") == true,
                        "Expected an error for connect(\(bad)), got \(String(describing: caught))")
            }
            #expect(central.wrapper == nil, "a rejected connect() must not start anything")

            harness.eval("var p = c.connect({ name: 'VoiceKB' })")
            #expect(harness.evalString("p.typeName") == "HSBLEPeripheral")
            #expect(!harness.hasException)
        }

        @Test("connect() accepts the config crossmac passes: a name, and a peerUUID that may be undefined")
        func testConnectAcceptsCrossmacConfig() {
            let (harness, _, central) = makeBLEHarness()
            harness.eval("var first = c.connect({ name: 'VoiceKB', peerUUID: undefined })")
            #expect(harness.evalString("first.typeName") == "HSBLEPeripheral")
            #expect(harness.evalString("c.toString()") == "<HSBLECentral: VoiceKB>")
            harness.eval("var second = c.connect({ name: 'Relay-2', peerUUID: '6B29FC40-CA47-1067-B31D-00DD010662DA' })")
            #expect(harness.evalString("c.toString()") == "<HSBLECentral: Relay-2>")
            // No name falls back to the shipping firmware's
            harness.eval("var third = c.connect({})")
            #expect(harness.evalString("c.toString()") == "<HSBLECentral: VoiceKB>")
            #expect(central.wrapper === harness.evalValue("third")?.toObjectOf(HSBLEPeripheral.self) as? HSBLEPeripheral)
            #expect(!harness.hasException)
        }
    }

    // MARK: - Callbacks

    @Suite("hs.ble peripheral callback tests")
    struct HSBLECallbackTests {

        @Test("The central's connect, notify and disconnect reports reach the peripheral's callbacks")
        func testCallbacksFire() {
            let (harness, _, central) = makeBLEHarness()
            harness.eval("""
                var events = [];
                var p = c.connect({})
                    .onConnect(function() { events.push(['connect', arguments.length]) })
                    .onNotify(line => events.push(['notify', line]))
                    .onDisconnect(reason => events.push(['disconnect', reason]));
            """)
            central.wrapper?.fireConnect()
            central.wrapper?.fireNotify("{\"k\":\"héllo ✓\"}")
            central.wrapper?.fireDisconnect("clean")
            #expect(harness.evalString("JSON.stringify(events)") == "[[\"connect\",0],[\"notify\",\"{\\\"k\\\":\\\"héllo ✓\\\"}\"],[\"disconnect\",\"clean\"]]")
            #expect(!harness.hasException)
        }

        @Test("Registering a callback again replaces the previous one")
        func testCallbackReplaced() {
            let (harness, _, central) = makeBLEHarness()
            harness.eval("""
                var first = 0, second = 0;
                var p = c.connect({});
                p.onNotify(() => { first++ });
                p.onNotify(() => { second++ });
            """)
            central.wrapper?.fireNotify("x")
            #expect(harness.evalInt("first") == 0)
            #expect(harness.evalInt("second") == 1)
        }

        @Test("A second connect() on the same central reports to the new peripheral only")
        func testSecondConnectReplacesPeripheral() {
            let (harness, _, central) = makeBLEHarness()
            harness.eval("""
                var a = 0, b = 0;
                var first = c.connect({}).onNotify(() => { a++ });
                var second = c.connect({}).onNotify(() => { b++ });
            """)
            central.wrapper?.fireNotify("x")
            #expect(harness.evalInt("a") == 0)
            #expect(harness.evalInt("b") == 1)
        }
    }

    // MARK: - Object lifetime

    @Suite("hs.ble object lifetime tests")
    struct HSBLELifetimeTests {

        // crossmac keeps only the peripheral; nothing in JavaScript holds its central.
        @Test("A connecting central the caller didn't keep stays alive and keeps reporting after garbage collection")
        func testConnectedCentralSurvivesGC() {
            let harness = JSTestHarness()
            let module = HSBLEModule(engineID: UUID())
            harness.loadModule(module, as: "ble")
            weak var central: HSBLECentral?
            weak var peripheral: HSBLEPeripheral?
            harness.eval("var lines = []")
            autoreleasepool {
                let made = module.makeCentral(creatingManager: false)
                central = made
                harness.context.setObject(made, forKeyedSubscript: "c" as NSString)
                // `void` so the script's completion value doesn't pin the wrappers
                _ = harness.eval("void c.connect({}).onNotify(line => lines.push(line)); c = null; void 0")
                peripheral = made.wrapper
            }
            #expect(!harness.hasException)
            harness.collectGarbage()

            #expect(central != nil, "a central that was told to connect must stay alive")
            #expect(peripheral != nil, "and so must the peripheral it reports to")
            central?.wrapper?.fireNotify("still here")
            #expect(harness.eval("lines") as? [String] == ["still here"], "An unreferenced peripheral must keep its callback")
        }

        @Test("A central that was never told to connect is garbage collected once the caller drops it")
        func testIdleCentralIsCollected() {
            let harness = JSTestHarness()
            let module = HSBLEModule(engineID: UUID())
            harness.loadModule(module, as: "ble")
            weak var central: HSBLECentral?
            autoreleasepool {
                let made = module.makeCentral(creatingManager: false)
                central = made
                harness.context.setObject(made, forKeyedSubscript: "c" as NSString)
                _ = harness.eval("c = null; void 0")
            }
            #expect(central != nil)
            harness.collectGarbage()
            #expect(central == nil, "A central with nothing to do must not be kept alive")
        }

        @Test("A connecting central and its peripheral are released after shutdown")
        func testCentralDoesNotLeakAfterReload() {
            let tracker = WeakLeakTracker()
            autoreleasepool {
                let harness = JSTestHarness()
                let module = HSBLEModule(engineID: UUID())
                harness.loadModule(module, as: "ble")
                let central = module.makeCentral(creatingManager: false)
                harness.context.setObject(central, forKeyedSubscript: "c" as NSString)
                // The callbacks refer to their own peripheral and central, as a script's usually do
                harness.eval("""
                    var p = (function(central) {
                        const peripheral = central.connect({ name: 'VoiceKB' })
                        peripheral.onConnect(function() { peripheral.write('x') })
                        peripheral.onNotify(function(line) { central.connect({}) })
                        peripheral.onDisconnect(function(reason) { peripheral.disconnect() })
                        return peripheral
                    })(c)
                """)
                tracker.track(central)
                #expect(central.wrapper != nil)
                if let peripheral = central.wrapper {
                    tracker.track(peripheral)
                }
                harness.eval("p = null; c = null")
                harness.shutdownForLeakTest()
            }
            tracker.assertNoLeaks()
        }

        @Test("Module shutdown lets go of the peripheral, so nothing reaches its callbacks afterwards")
        func testShutdownDetaches() {
            let (harness, module, central) = makeBLEHarness()
            harness.eval("var seen = 0; var p = c.connect({}).onNotify(() => { seen++ })")
            let peripheral = central.wrapper
            peripheral?.fireNotify("before")
            #expect(harness.evalInt("seen") == 1)

            module.shutdown()
            #expect(central.wrapper == nil)
            peripheral?.fireNotify("after")
            #expect(harness.evalInt("seen") == 1)
            harness.expectTrue("p.write('x') === false")
        }
    }

    // MARK: - With a real CBCentralManager

    // Not run by default: creating a CBCentralManager can raise the Bluetooth permission prompt,
    // and with Bluetooth on and permission granted connect() goes on to attach or scan.
    @Suite("hs.ble tests with a real CBCentralManager",
           .enabled(if: bleLiveTestsEnabled(), "creates a CBCentralManager: set HS2_BLE_LIVE_TESTS to run"))
    struct HSBLELiveTests {

        @Test("central() returns an HSBLECentral")
        func testCentralReturnsObject() {
            let harness = JSTestHarness()
            harness.loadModule(HSBLEModule.self, as: "ble")
            #expect(harness.evalTypeOf("hs.ble.central()") == "object")
            #expect(harness.evalString("hs.ble.central().typeName") == "HSBLECentral")
            #expect(!harness.hasException)
        }

        @Test("central().connect() returns an HSBLEPeripheral that is not yet writable")
        func testConnectReturnsPeripheral() {
            let harness = JSTestHarness()
            harness.loadModule(HSBLEModule.self, as: "ble")
            harness.eval("var p = hs.ble.central().connect({ name: 'hs2-test-no-such-peripheral' })")
            #expect(harness.evalString("p.typeName") == "HSBLEPeripheral")
            harness.expectTrue("p.write('x') === false")
            harness.eval("p.disconnect()")
            #expect(!harness.hasException)
        }
    }
}

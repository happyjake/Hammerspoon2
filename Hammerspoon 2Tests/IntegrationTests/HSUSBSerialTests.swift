//
//  HSUSBSerialTests.swift
//  Hammerspoon 2Tests
//
//  Tests for the fork-only hs.usbserial module. A pseudo-terminal plays the device: the port
//  opens its slave end exactly as it opens a /dev/cu.* device, and the test drives the master.
//

import Testing
import Foundation
import Darwin
import IOKit
import IOKit.serial
import JavaScriptCore
@testable import Hammerspoon_2

// MARK: - Helpers

/// A pseudo-terminal pair standing in for a serial device
private final class SerialPTY {
    private(set) var master: Int32 = -1
    let slave: Int32
    let slavePath: String

    init() throws {
        var masterFD: Int32 = -1
        var slaveFD: Int32 = -1
        guard openpty(&masterFD, &slaveFD, nil, nil, nil) == 0, let name = ttyname(slaveFD) else {
            throw NSError(domain: "SerialPTY", code: 1, userInfo: [NSLocalizedDescriptionKey: "openpty failed"])
        }
        master = masterFD
        slave = slaveFD
        slavePath = String(cString: name)
        // The test must never block on its own end
        _ = fcntl(masterFD, F_SETFL, fcntl(masterFD, F_GETFL) | O_NONBLOCK)
        _ = fcntl(slaveFD, F_SETFL, fcntl(slaveFD, F_GETFL) | O_NONBLOCK)
    }

    isolated deinit {
        closeMaster()
        Darwin.close(slave)
    }

    /// What unplugging the device looks like to the port
    func closeMaster() {
        guard master >= 0 else { return }
        Darwin.close(master)
        master = -1
    }

    /// The device sends bytes to the port
    func send(_ bytes: [UInt8]) {
        _ = bytes.withUnsafeBufferPointer { Darwin.write(master, $0.baseAddress, $0.count) }
    }

    func send(_ text: String) {
        send(Array(text.utf8))
    }

    /// What the port has written to the device so far, without waiting
    func received() -> [UInt8] {
        var all = [UInt8]()
        while true {
            var buffer = [UInt8](repeating: 0, count: 16 * 1024)
            let count = buffer.withUnsafeMutableBytes { Darwin.read(master, $0.baseAddress, $0.count) }
            guard count > 0 else { return all }
            all.append(contentsOf: buffer[0..<count])
        }
    }

    /// Fills the tty's output queue from the slave side, so the port's next write cannot be
    /// taken by the kernel until the master reads.
    /// - Returns: How many bytes it took
    func fillOutputQueue() -> Int {
        let filler = [UInt8](repeating: 0x70, count: 4096) // "p"
        var total = 0
        while true {
            let count = filler.withUnsafeBufferPointer { Darwin.write(slave, $0.baseAddress, $0.count) }
            if count > 0 {
                total += count
            } else if count < 0 && errno == EINTR {
                continue
            } else {
                return total
            }
        }
    }
}

/// An iterator over the serial devices this Mac has now, like the one IOKit hands a hotplug callback
private nonisolated func serialServiceIterator() -> io_iterator_t {
    var iterator: io_iterator_t = 0
    let matching = IOServiceMatching(kIOSerialBSDServiceValue) as NSMutableDictionary
    matching[kIOSerialBSDTypeKey] = kIOSerialBSDAllTypes
    guard IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iterator) == KERN_SUCCESS else { return 0 }
    return iterator
}

private nonisolated func serialServiceCount() -> Int {
    let iterator = serialServiceIterator()
    guard iterator != 0 else { return 0 }
    defer { IOObjectRelease(iterator) }
    var count = 0
    while true {
        let service = IOIteratorNext(iterator)
        if service == 0 { return count }
        IOObjectRelease(service)
        count += 1
    }
}

/// A real IOSerialFamily device nobody holds, for the exclusive-open test
private nonisolated func exclusiveTestPath() -> String? {
    ProcessInfo.processInfo.environment["HS2_SERIAL_EXCL_PATH"]
}

// MARK: - Test suite

@MainActor
@Suite("hs.usbserial tests")
struct HSUSBSerialTests {

    private static func makeHarness() -> JSTestHarness {
        let harness = JSTestHarness()
        harness.loadModule(HSUSBSerialModule.self, as: "usbserial")
        return harness
    }

    private static func port(_ name: String, in harness: JSTestHarness) -> HSUSBSerialPort? {
        harness.evalValue(name)?.toObjectOf(HSUSBSerialPort.self) as? HSUSBSerialPort
    }

    // MARK: - Module API structure

    @Suite("hs.usbserial module API structure tests")
    struct HSUSBSerialStructureTests {

        @Test("hs.usbserial has list, open, openFirst, addWatcher and removeWatcher")
        func testModuleFunctions() {
            let harness = makeHarness()
            #expect(harness.evalTypeOf("hs.usbserial") == "object")
            for name in ["list", "open", "openFirst", "addWatcher", "removeWatcher"] {
                #expect(harness.evalTypeOf("hs.usbserial.\(name)") == "function", "hs.usbserial.\(name)")
            }
        }

        @Test("The module registers itself as hs.usbserial")
        func testRegisteredOnModuleRoot() {
            let harness = JSTestHarness()
            harness.loadModuleRoot()
            #expect(harness.evalTypeOf("hs.usbserial") == "object")
            #expect(harness.evalString("String(hs.usbserial)") == "hs.usbserial")
            #expect(harness.evalTypeOf("hs.usbserial.openFirst") == "function")
            harness.expectTrue("hs.usbserial === hs.usbserial")
            #expect(!harness.hasException)
        }

        @Test("list() returns port objects whose fields are strings")
        func testListReturnsPortObjects() {
            let harness = makeHarness()
            harness.expectTrue("Array.isArray(hs.usbserial.list())")
            harness.expectTrue("hs.usbserial.list().every(p => typeof p.path === 'string' && typeof p.name === 'string')")
            harness.expectTrue("hs.usbserial.list().every(p => p.path === '/dev/' + p.name && p.name.startsWith('cu.'))")
            harness.expectTrue("hs.usbserial.list().every(p => ['serialNumber','location','locationId','usbVendor','usbProduct','vendorId','productId'].every(k => p[k] === undefined || typeof p[k] === 'string'))")
            // What /dev holds is what list() reports, in the same order
            let expected = ((try? FileManager.default.contentsOfDirectory(atPath: "/dev")) ?? [])
                .filter { $0.hasPrefix("cu.") }.sorted().map { "/dev/\($0)" }
            #expect(harness.eval("hs.usbserial.list().map(p => p.path)") as? [String] == expected)
            #expect(!harness.hasException)
        }

        @Test("open() of a path that does not exist returns null, as does openFirst() with no match")
        func testOpenFailureReturnsNull() {
            let harness = makeHarness()
            harness.expectTrue("hs.usbserial.open('/dev/cu.this-does-not-exist') === null")
            harness.expectTrue("hs.usbserial.openFirst('definitely-no-such-device') === null")
            #expect(!harness.hasException)
        }
    }

    // MARK: - Matching

    @Suite("hs.usbserial port matching tests")
    struct HSUSBSerialMatchingTests {
        private let board = [
            "name": "cu.usbmodem1101", "path": "/dev/cu.usbmodem1101", "serialNumber": "AA:BB:CC:DD:EE:FF",
            "usbVendor": "Espressif", "usbProduct": "USB JTAG/serial debug unit", "vendorId": "0x303A",
            "productId": "0x1001", "location": "1-1", "locationId": "0x01100000",
        ]

        @Test("A port matches on any of its name, path and USB details, ignoring case")
        func testMatchesAnyField() {
            for needle in ["usbmodem", "/dev/cu.usbmodem1101", "aa:bb:cc", "ESPRESSIF", "jtag", "0x303a", "0x1001", "1-1", "0x0110"] {
                #expect(HSUSBSerialModule.portInfo(board, matches: needle), "\(needle)")
            }
        }

        @Test("A port does not match text none of its fields contain")
        func testNoMatch() {
            #expect(!HSUSBSerialModule.portInfo(board, matches: "ZZ:ZZ"))
            #expect(!HSUSBSerialModule.portInfo(["name": "cu.other", "path": "/dev/cu.other"], matches: "Espressif"))
            // Only the nine documented fields are searched
            #expect(!HSUSBSerialModule.portInfo(["name": "cu.x", "path": "/dev/cu.x", "other": "needle"], matches: "needle"))
        }

        @Test("Surrounding whitespace is ignored, and an empty match matches every port")
        func testWhitespaceAndEmpty() {
            #expect(HSUSBSerialModule.portInfo(board, matches: "  AA:BB:CC:DD:EE:FF\n"))
            #expect(HSUSBSerialModule.portInfo(board, matches: ""))
            #expect(HSUSBSerialModule.portInfo(board, matches: "   "))
        }

        @Test("A USB location ID reads as bus-port.port")
        func testLocationString() {
            #expect(HSUSBSerialModule.usbLocationString(from: 0x0110_0000) == "1-1")
            #expect(HSUSBSerialModule.usbLocationString(from: 0x0990_0000) == "9-9")
            #expect(HSUSBSerialModule.usbLocationString(from: 0x1412_3000) == "20-1.2.3")
            #expect(HSUSBSerialModule.usbLocationString(from: 0x0100_0000) == nil)
        }
    }

    // MARK: - Port lifecycle and I/O

    @Suite("hs.usbserial port tests", .serialized)
    struct HSUSBSerialPortTests {

        @Test("open() returns an open port, close() closes it")
        func testOpenThenClose() throws {
            let pty = try SerialPTY()
            let harness = makeHarness()
            harness.eval("var p = hs.usbserial.open('\(pty.slavePath)')")
            harness.expectTrue("p !== null")
            #expect(harness.evalString("p.typeName") == "HSUSBSerialPort")
            #expect(harness.evalString("p.path") == pty.slavePath)
            #expect(harness.evalBool("p.isOpen") == true)
            #expect(harness.evalString("p.toString()") == "<HSUSBSerialPort: \(pty.slavePath), open>")

            harness.eval("p.close()")
            #expect(harness.evalBool("p.isOpen") == false)
            harness.eval("p.close()")
            #expect(harness.evalBool("p.isOpen") == false)
            #expect(!harness.hasException)
        }

        @Test("open() leaves the device in raw mode with HUPCL cleared")
        func testOpenConfiguresRawMode() throws {
            let pty = try SerialPTY()
            // A pty starts as a terminal: cooked, echoing, and hanging up on close
            var before = termios()
            #expect(tcgetattr(pty.slave, &before) == 0)
            #expect(before.c_lflag & tcflag_t(ICANON) != 0)

            let harness = makeHarness()
            harness.eval("var p = hs.usbserial.open('\(pty.slavePath)')")
            var after = termios()
            #expect(tcgetattr(pty.slave, &after) == 0)
            #expect(after.c_lflag & tcflag_t(ICANON | ECHO | ISIG) == 0, "raw: no line editing, echo or signals")
            #expect(after.c_oflag & tcflag_t(OPOST) == 0, "raw: no output processing")
            #expect(after.c_cflag & tcflag_t(HUPCL) == 0, "closing must not hang up")
            #expect(after.c_cflag & tcflag_t(CLOCAL | CREAD) == tcflag_t(CLOCAL | CREAD))
            #expect(cfgetospeed(&after) == speed_t(B115200))
            harness.eval("p.close()")
        }

        @Test("write() sends the string to the device as UTF-8")
        func testWriteReachesDevice() throws {
            let pty = try SerialPTY()
            let harness = makeHarness()
            harness.eval("var p = hs.usbserial.open('\(pty.slavePath)')")
            #expect(harness.evalBool("p.write('{\"text\":\"héllo ✓\"}\\n')") == true)
            #expect(harness.evalBool("p.write('')") == true)

            var got = [UInt8]()
            let deadline = Date().addingTimeInterval(2)
            while Date() < deadline && got.last != 0x0A {
                got.append(contentsOf: pty.received())
                usleep(5000)
            }
            #expect(got == Array("{\"text\":\"héllo ✓\"}\n".utf8))
            harness.eval("p.close()")
        }

        @Test("write() queues through backpressure without losing or reordering bytes")
        func testWriteSurvivesBackpressure() async throws {
            let pty = try SerialPTY()
            // The old implementation wrote a prefix, hit EAGAIN, and discarded the suffix.
            let prefilled = pty.fillOutputQueue()
            #expect(prefilled > 0)

            let first = 8 * 1024
            let second = 8 * 1024
            let expected = prefilled + first + second + 1 // trailing newline
            let harness = makeHarness()
            harness.eval("""
                var p = hs.usbserial.open('\(pty.slavePath)');
                var accepted = [p.write('x'.repeat(\(first))), p.write('y'.repeat(\(second)) + '\\n')];
            """)
            harness.expectTrue("accepted.every(ok => ok === true)")
            harness.expectTrue("p.isOpen")

            var got = [UInt8]()
            got.reserveCapacity(expected)
            let deadline = Date().addingTimeInterval(5)
            while Date() < deadline && got.count < expected {
                got.append(contentsOf: pty.received())
                // Yield the main actor so the port's main-queue write source can drain the
                // retained suffix once reading has made the pty writable.
                try await Task.sleep(for: .milliseconds(2))
            }

            #expect(got.count == expected)
            if got.count == expected {
                #expect(got.prefix(prefilled).allSatisfy { $0 == 0x70 })
                #expect(got[prefilled..<(prefilled + first)].allSatisfy { $0 == 0x78 })
                #expect(got[(prefilled + first)..<(prefilled + first + second)].allSatisfy { $0 == 0x79 })
                #expect(got.last == 0x0A)
            }
            harness.eval("p.close()")
        }

        @Test("write() returns false once 256 KiB are waiting, and the port stays open")
        func testWriteQueueIsBounded() throws {
            let pty = try SerialPTY()
            #expect(pty.fillOutputQueue() > 0)
            let harness = makeHarness()
            harness.eval("var p = hs.usbserial.open('\(pty.slavePath)')")
            // Nothing reads the master, so everything written now waits in the port's queue
            #expect(harness.evalBool("p.write('x'.repeat(200 * 1024))") == true)
            #expect(harness.evalBool("p.write('y'.repeat(100 * 1024))") == false, "200 + 100 KiB is over the bound")
            #expect(harness.evalBool("p.isOpen") == true, "a full queue is backpressure, not a dead port")
            #expect(harness.evalBool("p.write('z'.repeat(50 * 1024))") == true, "what still fits is accepted")
            harness.eval("p.close()")
            #expect(harness.evalBool("p.write('late')") == false)
            #expect(!harness.hasException)
        }

        @Test("A write the device rejects closes the port and tells onClose")
        func testFatalWriteErrorClosesPort() throws {
            let pty = try SerialPTY()
            let harness = makeHarness()
            harness.eval("""
                var closed = [];
                var p = hs.usbserial.open('\(pty.slavePath)');
                p.onClose(reason => closed.push([reason, p.isOpen]));
            """)
            #expect(harness.evalBool("p.write('before\\n')") == true)

            // The device goes away; nothing has run on the main queue to notice it yet
            pty.closeMaster()
            #expect(harness.evalBool("p.write('after\\n')") == false)
            #expect(harness.evalBool("p.isOpen") == false, "a dead port is closed, so the caller can tell it from backpressure")
            #expect(harness.evalInt("closed.length") == 1)
            #expect(harness.evalString("closed[0][0]") == "closed")
            #expect(harness.evalBool("closed[0][1]") == false, "closed before the callback runs")
            #expect(!harness.hasException)
        }

        @Test("onLine() delivers one call per line, split on LF and CR, decoded as UTF-8")
        func testOnLineDeliversLines() async throws {
            let pty = try SerialPTY()
            let harness = makeHarness()
            harness.eval("""
                var lines = [];
                var p = hs.usbserial.open('\(pty.slavePath)');
                var chained = p.onLine(line => lines.push(line)) === p;
            """)
            harness.expectTrue("chained")

            pty.send("alpha\nbeta\r\n\n{\"k\":\"héllo ✓\"}\rpart")
            let delivered = await harness.waitForAsync(timeout: 5.0) { harness.evalInt("lines.length") == 3 }
            #expect(delivered)
            #expect(harness.eval("lines") as? [String] == ["alpha", "beta", "{\"k\":\"héllo ✓\"}"], "empty lines are skipped; an unterminated line waits")

            pty.send("ial\n")
            let completed = await harness.waitForAsync(timeout: 5.0) { harness.evalInt("lines.length") == 4 }
            #expect(completed)
            #expect(harness.evalString("lines[3]") == "partial")
            harness.eval("p.close()")
            #expect(!harness.hasException)
        }

        @Test("Registering onLine() again replaces the previous callback")
        func testOnLineReplacesCallback() async throws {
            let pty = try SerialPTY()
            let harness = makeHarness()
            harness.eval("""
                var first = [], second = [];
                var p = hs.usbserial.open('\(pty.slavePath)');
                p.onLine(line => first.push(line));
                p.onLine(line => second.push(line));
            """)
            pty.send("one\n")
            let delivered = await harness.waitForAsync(timeout: 5.0) { harness.evalInt("second.length") == 1 }
            #expect(delivered)
            #expect(harness.evalInt("first.length") == 0)
            harness.eval("p.close()")
        }

        @Test("close() tells onClose once, with the port already closed")
        func testCloseCallsOnClose() throws {
            let pty = try SerialPTY()
            let harness = makeHarness()
            harness.eval("""
                var closed = [];
                var p = hs.usbserial.open('\(pty.slavePath)');
                var chained = p.onClose(reason => closed.push([reason, p.isOpen])) === p;
                p.close();
                p.close();
            """)
            harness.expectTrue("chained")
            #expect(harness.evalInt("closed.length") == 1)
            #expect(harness.evalString("closed[0][0]") == "closed")
            #expect(harness.evalBool("closed[0][1]") == false)
            #expect(!harness.hasException)
        }

        @Test("A device that goes away closes the port and tells onClose")
        func testHangUpClosesPort() async throws {
            let pty = try SerialPTY()
            let harness = makeHarness()
            harness.eval("""
                var closed = [];
                var p = hs.usbserial.open('\(pty.slavePath)');
                p.onClose(reason => closed.push([reason, p.isOpen]));
            """)
            #expect(harness.evalBool("p.isOpen") == true)

            pty.closeMaster()
            let noticed = await harness.waitForAsync(timeout: 5.0) { harness.evalInt("closed.length") == 1 }
            #expect(noticed, "losing the device must close the port")
            #expect(harness.evalBool("p.isOpen") == false)
            #expect(harness.evalBool("closed[0][1]") == false)
            #expect(harness.evalBool("p.write('x')") == false)
        }

        @Test("Module shutdown closes open ports and tells onClose")
        func testShutdownClosesPorts() throws {
            let pty = try SerialPTY()
            let harness = JSTestHarness()
            let module = HSUSBSerialModule(engineID: UUID())
            harness.loadModule(module, as: "usbserial")
            harness.eval("""
                var closed = 0;
                var p = hs.usbserial.open('\(pty.slavePath)');
                p.onClose(() => { closed++ });
            """)
            #expect(harness.evalBool("p.isOpen") == true)
            module.shutdown()
            #expect(harness.evalBool("p.isOpen") == false)
            #expect(harness.evalInt("closed") == 1)
        }

        // A pty slave ignores TIOCEXCL on macOS (the ioctl succeeds and a second open still works),
        // so this needs a real IOSerialFamily device nobody else holds: set HS2_SERIAL_EXCL_PATH
        // (TEST_RUNNER_HS2_SERIAL_EXCL_PATH under xcodebuild) to its /dev/cu.* path.
        @Test("open() takes the port exclusively: another open() fails with EBUSY until close()",
              .enabled(if: exclusiveTestPath() != nil, "needs a real serial device: set HS2_SERIAL_EXCL_PATH"))
        func testOpenIsExclusive() throws {
            let path = try #require(exclusiveTestPath())

            // Control arm: before hs.usbserial opens it, a second open succeeds.
            let before = Darwin.open(path, O_RDWR | O_NOCTTY | O_NONBLOCK)
            #expect(before >= 0)
            if before >= 0 { Darwin.close(before) }

            let harness = makeHarness()
            harness.eval("var p = hs.usbserial.open('\(path)')")
            harness.expectTrue("p !== null && p.isOpen === true")

            let during = Darwin.open(path, O_RDWR | O_NOCTTY | O_NONBLOCK)
            let duringErr = errno
            #expect(during < 0)
            #expect(duringErr == EBUSY)
            if during >= 0 { Darwin.close(during) }

            harness.eval("p.close()")
            let after = Darwin.open(path, O_RDWR | O_NOCTTY | O_NONBLOCK)
            #expect(after >= 0)
            if after >= 0 { Darwin.close(after) }
        }

        // MARK: Garbage collection

        @Test("An open port the caller didn't keep still delivers lines after garbage collection")
        func testUnreferencedOpenPortSurvivesGC() async throws {
            let pty = try SerialPTY()
            let harness = makeHarness()
            harness.eval("var lines = []")
            // `void` so the script's completion value doesn't pin the port's wrapper
            autoreleasepool {
                _ = harness.eval("void hs.usbserial.open('\(pty.slavePath)').onLine(line => lines.push(line))")
            }
            #expect(!harness.hasException)
            harness.collectGarbage()

            pty.send("still here\n")
            let delivered = await harness.waitForAsync(timeout: 5.0) { harness.evalInt("lines.length") == 1 }
            #expect(delivered, "An unreferenced open port must keep its callback")
        }

        @Test("A closed port the caller didn't keep is garbage collected")
        func testClosedPortIsCollected() throws {
            let pty = try SerialPTY()
            let harness = makeHarness()
            weak var port: HSUSBSerialPort?
            autoreleasepool {
                harness.eval("var p = hs.usbserial.open('\(pty.slavePath)').onLine(function() {}).onClose(function() {}); void 0")
                port = HSUSBSerialTests.port("p", in: harness)
                harness.eval("p.close(); p = null; void 0")
            }
            #expect(port != nil)
            harness.collectGarbage()
            #expect(port == nil, "A closed port must not be kept alive")
        }

        @Test("An open port is released after shutdown")
        func testPortDoesNotLeakAfterReload() throws {
            let pty = try SerialPTY()
            let tracker = WeakLeakTracker()
            autoreleasepool {
                let harness = makeHarness()
                // The callbacks refer to their own port, as a script's usually do
                harness.eval("""
                    var p = (function() {
                        const port = hs.usbserial.open('\(pty.slavePath)')
                        port.onLine(function(line) { port.write(line) })
                        port.onClose(function() { port.isOpen })
                        port.write('hello\\n')
                        return port
                    })()
                """)
                let port = HSUSBSerialTests.port("p", in: harness)
                #expect(port?.isOpen == true)
                if let port {
                    tracker.track(port)
                }
                harness.eval("p = null")
                harness.shutdownForLeakTest()
            }
            tracker.assertNoLeaks()
        }
    }

    // MARK: - Hotplug watcher

    // The listeners are driven with an iterator over the serial devices this Mac has now, the
    // same thing IOKit hands the module when a device appears. Nothing is plugged or unplugged.
    @Suite("hs.usbserial watcher tests", .serialized)
    struct HSUSBSerialWatcherTests {

        private static func makeModule() -> (JSTestHarness, HSUSBSerialModule) {
            let harness = JSTestHarness()
            let module = HSUSBSerialModule(engineID: UUID())
            harness.loadModule(module, as: "usbserial")
            return (harness, module)
        }

        private static func deliver(_ event: String, to module: HSUSBSerialModule) {
            let iterator = serialServiceIterator()
            guard iterator != 0 else { return }
            defer { IOObjectRelease(iterator) }
            module.drain(iterator: iterator, event: event)
        }

        @Test("addWatcher() starts watching, removing the last listener stops it")
        func testAddRemoveCycle() {
            let (harness, module) = Self.makeModule()
            #expect(!module.isWatching)
            harness.eval("""
                var a = function(event, port) {};
                var b = function(event, port) {};
                hs.usbserial.addWatcher(a);
                hs.usbserial.addWatcher(b);
            """)
            #expect(module.isWatching)
            harness.eval("hs.usbserial.removeWatcher(a)")
            #expect(module.isWatching, "one listener is left")
            harness.eval("hs.usbserial.removeWatcher(b)")
            #expect(!module.isWatching)
            harness.eval("hs.usbserial.removeWatcher(b); hs.usbserial.addWatcher('not a function')")
            #expect(!module.isWatching)
            #expect(!harness.hasException)
        }

        @Test("Module shutdown stops watching")
        func testShutdownStopsWatching() {
            let (harness, module) = Self.makeModule()
            harness.eval("hs.usbserial.addWatcher(function() {})")
            #expect(module.isWatching)
            module.shutdown()
            #expect(!module.isWatching)
        }

        @Test("Each listener is called once per device with the event and the port's details",
              .enabled(if: serialServiceCount() > 0, "this Mac has no serial device to report"))
        func testListenersReceiveEvents() {
            let (harness, module) = Self.makeModule()
            let devices = serialServiceCount()
            harness.eval("""
                var seen = [], other = 0;
                var fn = (event, port) => seen.push([event, typeof port.path, typeof port.name, Object.values(port).every(v => typeof v === 'string')]);
                var second = () => { other++ };
                hs.usbserial.addWatcher(fn);
                hs.usbserial.addWatcher(fn);
                hs.usbserial.addWatcher(second);
            """)
            // Devices that were already there when watching started are not events
            #expect(harness.evalInt("seen.length") == 0)

            Self.deliver("dev+", to: module)
            #expect(harness.evalInt("seen.length") == devices, "a listener added twice is called once")
            #expect(harness.evalInt("other") == devices)
            harness.expectTrue("seen.every(e => e[0] === 'dev+' && e[1] === 'string' && e[2] === 'string' && e[3] === true)")

            harness.eval("hs.usbserial.removeWatcher(fn)")
            Self.deliver("dev-", to: module)
            #expect(harness.evalInt("seen.length") == devices, "a removed listener is not called")
            #expect(harness.evalInt("other") == devices * 2)
            #expect(!harness.hasException)
        }

        @Test("A listener that removes itself while being called leaves IOKit's iterator usable",
              .enabled(if: serialServiceCount() > 0, "this Mac has no serial device to report"))
        func testListenerRemovesItselfDuringCallback() {
            let (harness, module) = Self.makeModule()
            var watchingDuringCallback: Bool?
            harness.registerCallback("duringCallback") { watchingDuringCallback = module.isWatching }
            harness.eval("""
                var calls = 0;
                var once = function(event, port) {
                    calls++;
                    hs.usbserial.removeWatcher(once);
                    __test_callback('duringCallback');
                };
                hs.usbserial.addWatcher(once);
            """)
            #expect(module.isWatching)

            Self.deliver("dev+", to: module)
            #expect(harness.evalInt("calls") == 1)
            #expect(watchingDuringCallback == true, "the notifications must outlive the callback that removed the last listener")
            #expect(!module.isWatching, "and be torn down once the iterator is drained")
            #expect(!harness.hasException)
        }

        @Test("A listener that swaps itself for another while being called keeps the watch running",
              .enabled(if: serialServiceCount() > 0, "this Mac has no serial device to report"))
        func testListenerReplacesItselfDuringCallback() {
            let (harness, module) = Self.makeModule()
            let devices = serialServiceCount()
            // What crossmac does when its board appears: the role listener removes itself and
            // the controller it starts adds the re-acquire listener, all inside the callback.
            harness.eval("""
                var roleCalls = 0, reacquire = [];
                var reacquireWatcher = (event) => reacquire.push(event);
                var roleWatcher = function() {
                    roleCalls++;
                    hs.usbserial.removeWatcher(roleWatcher);
                    hs.usbserial.addWatcher(reacquireWatcher);
                };
                hs.usbserial.addWatcher(roleWatcher);
            """)
            Self.deliver("dev+", to: module)
            #expect(harness.evalInt("roleCalls") == 1)
            #expect(module.isWatching)

            harness.eval("reacquire.length = 0")
            Self.deliver("dev-", to: module)
            #expect(harness.eval("reacquire") as? [String] == Array(repeating: "dev-", count: devices))
            #expect(!harness.hasException)
        }
    }
}

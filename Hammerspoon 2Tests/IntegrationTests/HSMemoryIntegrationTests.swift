//
//  HSMemoryIntegrationTests.swift
//  Hammerspoon 2Tests
//
//  Fork-only: tests of hs.memory. They read the test host's own memory counters and collect its
//  own JavaScript garbage; nothing outside the process is touched.
//

import Darwin
import Foundation
import JavaScriptCore
import Testing
@testable import Hammerspoon_2

/// A VM that says it cannot shrink its footprint, as a JavaScriptCore without that SPI would
private nonisolated final class HSMemoryUnavailableShrinkVM: JSVirtualMachine {
    nonisolated(unsafe) static var shrinkCalls = 0

    override func responds(to selector: Selector!) -> Bool {
        if selector == NSSelectorFromString("shrinkFootprintWhenIdle") { return false }
        return super.responds(to: selector)
    }

    @objc func shrinkFootprintWhenIdle() {
        unsafe Self.shrinkCalls += 1
    }
}

private nonisolated func hasSymbol(_ name: String) -> Bool {
    guard let handle = unsafe dlopen(nil, RTLD_LAZY) else { return false }
    defer { _ = unsafe dlclose(handle) }
    return unsafe dlsym(handle, name) != nil
}

@Suite("hs.memory tests", .serialized)
@MainActor
struct HSMemoryIntegrationTests {
    private func makeHarness() -> JSTestHarness {
        let harness = JSTestHarness()
        harness.loadModule(HSMemoryModule.self, as: "memory")
        return harness
    }

    /// Evaluates `script`, which must not throw and must be true
    private func check(_ harness: JSTestHarness, _ script: String, sourceLocation: SourceLocation = #_sourceLocation) {
        let result = harness.evalValue(script)
        #expect(!harness.hasException, "\(harness.exceptionMessage ?? "")", sourceLocation: sourceLocation)
        #expect(result?.toBool() == true, "Expected to be true: \(script)", sourceLocation: sourceLocation)
    }

    @Test("hs.memory is registered on the module root, and stats() is a consistent snapshot")
    func testRegistrationAndSnapshot() {
        let harness = JSTestHarness()
        harness.loadModuleRoot()
        #expect(harness.evalString("hs.memory.toString()")?.hasPrefix("<hs.memory: ") == true)
        check(harness, """
            (() => {
                const s = hs.memory.stats();
                const counters = ['sizeInUse', 'sizeAllocated', 'blocksInUse'];
                const sane = n => Number.isFinite(n) && n >= 0;
                return Object.getPrototypeOf(s) === Object.prototype &&
                    s.footprint > 0 &&
                    (s.footprintPeak === undefined || s.footprintPeak >= s.footprint) &&
                    s.malloc.zones.length > 0 &&
                    s.malloc.zones.every(z => typeof z.name === 'string' && z.name.length > 0 &&
                        counters.every(k => sane(z[k]))) &&
                    counters.every(k => sane(s.malloc[k]) &&
                        s.malloc[k] === s.malloc.zones.reduce((total, z) => total + z[k], 0)) &&
                    JSON.parse(JSON.stringify(s)).footprint === s.footprint;
            })()
            """)
    }

    // What the kernel reports for this process through an API of its own, read here rather than
    // through the module: the two must agree to within what a test run allocates in between
    @Test("stats().footprint is the process's physical footprint")
    func testFootprintMatchesKernel() throws {
        var usage = rusage_info_v4()
        let status = withUnsafeMutablePointer(to: &usage) { pointer in
            unsafe pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { rebound in
                unsafe proc_pid_rusage(getpid(), RUSAGE_INFO_V4, rebound)
            }
        }
        try #require(status == 0, "proc_pid_rusage failed")
        let footprint = try #require(makeHarness().evalDouble("hs.memory.stats().footprint"))
        let kernel = Double(usage.ri_phys_footprint)
        #expect(kernel > 1_000_000)
        #expect(abs(footprint - kernel) < 32 * 1024 * 1024, "hs.memory says \(footprint), the kernel says \(kernel)")
    }

    @Test("stats().js holds JavaScriptCore's figures when it reports them")
    func testJavaScriptHeapFields() {
        let harness = makeHarness()
        let available = hasSymbol("JSGetMemoryUsageStatistics")
        #expect(harness.evalValue("hs.memory.stats().js !== null")?.toBool() == available)
        #expect(!harness.hasException)
        guard available else { return }
        check(harness, """
            (() => {
                hs.memory.relieve({malloc: false});
                const s = hs.memory.stats().js;
                const counters = ['heapSize', 'heapCapacity', 'extraMemorySize', 'objectCount',
                    'protectedObjectCount', 'globalObjectCount', 'protectedGlobalObjectCount'];
                return counters.every(k => Number.isFinite(s[k]) && s[k] >= 0) &&
                    s.objectCount > 0 && s.globalObjectCount > 0 &&
                    ['objectTypeCounts', 'protectedObjectTypeCounts'].every(k =>
                        s[k] !== null && typeof s[k] === 'object' && !Array.isArray(s[k]) &&
                        Object.values(s[k]).every(n => Number.isInteger(n) && n >= 0));
            })()
            """)
    }

    @Test("stats().malloc lists a malloc zone registered while the app runs")
    func testIncludesRegisteredMallocZone() throws {
        let zone = try #require(unsafe malloc_create_zone(0, 0))
        defer { unsafe malloc_destroy_zone(zone) }
        unsafe malloc_set_zone_name(zone, "MemoryStatisticsTestZone")
        let allocation = try #require(unsafe malloc_zone_malloc(zone, 4096))
        defer { unsafe malloc_zone_free(zone, allocation) }
        check(makeHarness(), """
            hs.memory.stats().malloc.zones.some(z =>
                z.name === 'MemoryStatisticsTestZone' && z.blocksInUse >= 1 && z.sizeInUse >= 4096)
            """)
    }

    @Test("relieve() applies the treatments its options name, call after call")
    func testTreatmentOptionsAndRepeatedCalls() {
        // A stand-in for malloc's relief, which says it released 4096 bytes: the real one
        // releases nothing and is too quick to time, so it cannot show whether it was asked.
        let module = HSMemoryModule(engineID: UUID())
        var reliefCalls = 0
        module.mallocRelief = {
            reliefCalls += 1
            return 4096
        }
        let harness = JSTestHarness()
        harness.loadModule(module, as: "memory")
        check(harness, """
            (() => {
                const options = [undefined, null, {}, {gc: false}, {malloc: false},
                    {gc: false, malloc: false}, {gc: true, malloc: true}, {shrink: false},
                    {gc: 'not a boolean'}];
                const keys = ['footprintBefore', 'footprintAfterGC', 'footprintAfter',
                    'mallocReleased', 'gcMs', 'reliefMs'].sort().join(',');
                for (let repeat = 0; repeat < 3; repeat++) {
                    for (const opts of options) {
                        const r = hs.memory.relieve(opts);
                        if (Object.keys(r).sort().join(',') !== keys) return false;
                        if (!['footprintBefore', 'footprintAfterGC', 'footprintAfter'].every(k =>
                            Number.isFinite(r[k]) && r[k] > 0)) return false;
                        if (!['mallocReleased', 'gcMs', 'reliefMs'].every(k =>
                            Number.isFinite(r[k]) && r[k] >= 0)) return false;
                        if (opts?.gc === false && r.gcMs !== 0) return false;
                        if (opts?.gc !== false && r.gcMs <= 0) return false;
                        if (opts?.malloc === false && (r.mallocReleased !== 0 || r.reliefMs !== 0)) return false;
                        if (opts?.malloc !== false && r.mallocReleased !== 4096) return false;
                    }
                }
                const r = hs.memory.relieve();
                return r.footprintAfter > 0 && Object.keys(r).sort().join(',') === keys;
            })()
            """)
        // 9 option sets, 2 of which turn malloc off, 3 times over, and the final call
        #expect(reliefCalls == 7 * 3 + 1)
    }

    @Test("relieve({shrink: true}) says whether the VM can shrink, and JavaScript goes on working")
    func testShrinkReportsAvailabilityAndPreservesJavaScript() {
        let harness = makeHarness()
        let available = harness.vm.responds(to: NSSelectorFromString("shrinkFootprintWhenIdle"))
        harness.eval("var shrinkReport = hs.memory.relieve({shrink: true});")
        #expect(!harness.hasException, "\(harness.exceptionMessage ?? "")")
        #expect(harness.evalValue("shrinkReport.shrinkAvailable")?.toBool() == available)
        check(harness, """
            Number.isFinite(shrinkReport.shrinkMs) && shrinkReport.shrinkMs >= 0 &&
                (shrinkReport.shrinkAvailable || shrinkReport.shrinkMs === 0) &&
                shrinkReport.mallocReleased >= 0 && shrinkReport.reliefMs >= 0 &&
                shrinkReport.footprintBefore > 0 && shrinkReport.footprintAfterGC > 0 &&
                shrinkReport.footprintAfter > 0
            """)
        // A separate evaluation runs after the shrink request's JS stack unwinds.
        check(harness, """
            (() => {
                let sum = 0;
                for (let i = 0; i < 100000; i++) sum += i;
                return sum === 4999950000;
            })()
            """)
    }

    @Test("relieve({shrink: true}) can leave out the separate collection and the malloc relief")
    func testShrinkWithoutSeparateGCOrMallocRelief() {
        check(makeHarness(), """
            (() => {
                const r = hs.memory.relieve({gc: false, malloc: false, shrink: true});
                return typeof r.shrinkAvailable === 'boolean' &&
                    Number.isFinite(r.shrinkMs) && r.shrinkMs >= 0 &&
                    r.gcMs === 0 && r.reliefMs === 0 && r.mallocReleased === 0;
            })()
            """)
    }

    // Upstream's harness always makes its own VM, so this one is a bare context on a VM that
    // denies having the SPI, with the module set as hs.memory by hand
    @Test("relieve({shrink: true}) does nothing on a VM that cannot shrink")
    func testUnavailableShrinkIsANoOp() throws {
        let context = try #require(JSContext(virtualMachine: HSMemoryUnavailableShrinkVM()))
        let module = HSMemoryModule(engineID: UUID())
        defer { module.shutdown() }
        let hs = try #require(JSValue(newObjectIn: context))
        hs.setObject(module, forKeyedSubscript: "memory" as NSString)
        context.setObject(hs, forKeyedSubscript: "hs" as NSString)
        unsafe HSMemoryUnavailableShrinkVM.shrinkCalls = 0

        let report = context.evaluateScript("""
            (() => {
                const r = hs.memory.relieve({gc: false, malloc: false, shrink: true});
                return r.shrinkAvailable === false && r.shrinkMs === 0 &&
                    r.gcMs === 0 && r.reliefMs === 0 && r.mallocReleased === 0 &&
                    r.footprintBefore > 0 && r.footprintAfterGC > 0 && r.footprintAfter > 0;
            })()
            """)
        #expect(context.exception == nil, "\(context.exception?.toString() ?? "")")
        #expect(report?.toBool() == true)
        #expect(unsafe HSMemoryUnavailableShrinkVM.shrinkCalls == 0, "An unavailable shrink selector must not be called")
        #expect(context.evaluateScript("[1, 2, 3].map(n => n * n).join(',') === '1,4,9'")?.toBool() == true)
    }

    @Test("relieve() collects garbage before it returns", .enabled(if: hasSymbol("JSGetMemoryUsageStatistics"), "Private JSC statistics are unavailable"))
    func testAllocationAndSynchronousCollection() {
        let harness = makeHarness()
        // Separate evaluations let allocation frames unwind before full GC.
        harness.eval("hs.memory.relieve(); var baseline = hs.memory.stats().js.objectCount;")
        #expect(!harness.hasException)
        harness.eval("""
            var retained = Array.from({length: 20000}, (_, i) => ({index: i}));
            // JSC counts marked cells; collect while the objects remain rooted.
            hs.memory.relieve({malloc: false});
            var allocated = hs.memory.stats().js.objectCount;
            """)
        #expect(!harness.hasException)
        check(harness, "allocated >= baseline + 19000")
        harness.eval("retained = null;")
        #expect(!harness.hasException)
        harness.eval("var report = hs.memory.relieve({malloc: false});")
        #expect(!harness.hasException)
        check(harness, "report.gcMs > 0")
        check(harness, "hs.memory.stats().js.objectCount < allocated - 10000")
        check(harness, "report.mallocReleased === 0 && report.reliefMs === 0")
    }

    // Upstream's argument helpers report a bad argument as an Error naming the caller and the
    // argument, where the old fork threw a TypeError
    @Test("relieve() rejects options that are not an object, and the context stays usable")
    func testRelieveRejectsNonObjectOptionsAndKeepsContextUsable() {
        check(makeHarness(), """
            (() => {
                const expected = {
                    'a string': 'bad', 'a number': 42, 'a boolean': true, 'an array': [1, 2],
                    'a function': () => {}, 'a date': new Date(0),
                };
                for (const [kind, bad] of Object.entries(expected)) {
                    let message = null;
                    try {
                        hs.memory.relieve(bad);
                    } catch (e) {
                        message = (e instanceof Error) ? e.message : null;
                    }
                    if (message !== `hs.memory.relieve(): opts must be an object, not ${kind}`) return false;
                }
                const valid = hs.memory.relieve({gc: false, malloc: false});
                return valid.footprintAfter > 0 && valid.gcMs === 0 && valid.reliefMs === 0;
            })()
            """)
    }
}

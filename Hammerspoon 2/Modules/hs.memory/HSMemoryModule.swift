//
//  HSMemoryModule.swift
//  Hammerspoon 2
//
//  Fork-only module. It measures what the process holds and lets a script ask for it to be given
//  back at a moment of its own choosing. Upstream collects by itself when the system reports
//  memory pressure (MemoryPressureCollector); this is for a config that wants to do so when it
//  knows it is idle.
//

import Foundation
import JavaScriptCore

/// Inspect the current process's memory and explicitly request garbage collection
/// and allocator relief. Loading this module does not collect or release memory.
///
/// - Typedef HSMemoryMallocZone: One malloc zone's counters
///   - name: {string} The zone's name, or `unnamed`. Several zones can share a name
///   - sizeInUse: {number} Bytes in blocks that are allocated
///   - sizeAllocated: {number} Bytes the zone has reserved for blocks
///   - blocksInUse: {number} How many blocks are allocated
/// - Typedef HSMemoryMallocStats: The counters of every malloc zone in the process, added up
///   - sizeInUse: {number} Bytes in blocks that are allocated
///   - sizeAllocated: {number} Bytes the zones have reserved for blocks
///   - blocksInUse: {number} How many blocks are allocated
///   - zones: {HSMemoryMallocZone[]} Each zone's own counters
/// - Typedef HSMemoryJSStats: JavaScriptCore's figures for the calling context's VM
///   - heapSize: {number} Bytes of live JavaScript objects
///   - heapCapacity: {number} Bytes the heap has reserved
///   - extraMemorySize: {number} Bytes of native memory that JavaScript objects have reported holding
///   - objectCount: {number} How many JavaScript objects are alive
///   - protectedObjectCount: {number} How many of them native code protects from collection
///   - globalObjectCount: {number} How many global objects are alive
///   - protectedGlobalObjectCount: {number} How many of them native code protects from collection
///   - objectTypeCounts: {Record<string, number>} How many objects of each type are alive, by type name
///   - protectedObjectTypeCounts: {Record<string, number>} The same for protected objects. Empty when JavaScriptCore does not report it
/// - Typedef HSMemoryStats: What the process holds, from `hs.memory.stats()`. All sizes are bytes
///   - footprint: {number} The process's physical footprint, which is what Activity Monitor shows as Memory
///   - footprintPeak?: {number} The largest the footprint has been, when the kernel reports it
///   - malloc: {HSMemoryMallocStats} The malloc zones' counters
///   - js: {HSMemoryJSStats | null} JavaScriptCore's figures, or `null` when it does not report them
/// - Typedef HSMemoryReliefOptions: Which treatments `hs.memory.relieve()` applies
///   - gc?: {boolean} Run a full, synchronous JavaScript garbage collection. Defaults to `true`
///   - malloc?: {boolean} Ask malloc to give freed pages back to the system. Defaults to `true`
///   - shrink?: {boolean} Ask JavaScriptCore to shrink its footprint, dropping compiled code. Defaults to `false`
/// - Typedef HSMemoryRelief: What `hs.memory.relieve()` did. Footprints and released memory are bytes, timings are milliseconds
///   - footprintBefore: {number} The footprint before anything was done
///   - footprintAfterGC: {number} The footprint after the garbage collection
///   - footprintAfter: {number} The footprint after every treatment was requested
///   - mallocReleased: {number} How much malloc says it released, or `0` if it was not asked
///   - gcMs: {number} How long the garbage collection took, or `0` if it was skipped
///   - reliefMs: {number} How long malloc took, or `0` if it was not asked
///   - shrinkAvailable?: {boolean} Whether JavaScriptCore can shrink its footprint. Only present with `shrink: true`
///   - shrinkMs?: {number} How long the request to shrink took. Only present with `shrink: true`
@objc protocol HSMemoryModuleAPI: JSExport {
    /// Returns a snapshot of process, malloc, and JavaScript heap memory.
    ///
    /// All sizes are bytes. `footprint` is task_vm_info's phys_footprint;
    /// `footprintPeak` is included when the kernel supplies its peak ledger.
    /// `malloc` contains `sizeInUse`, `sizeAllocated`, `blocksInUse`, and `zones`.
    /// The zones array has objects with `name` and those same three counters. Totals sum
    /// every registered malloc zone, including zones with duplicate names.
    /// `js` contains `heapSize`, `heapCapacity`, `extraMemorySize`, `objectCount`,
    /// `protectedObjectCount`, `globalObjectCount`, `protectedGlobalObjectCount`,
    /// and the name-to-count maps `objectTypeCounts` and `protectedObjectTypeCounts`.
    /// The protected type map is empty when JSC does not provide it. `js` is null
    /// if its private statistics symbol is unavailable. JSC figures cover the
    /// calling context's VM; process and malloc figures cover the entire process.
    /// Sampling itself allocates memory; the counters are not an atomic snapshot.
    /// - Returns: {HSMemoryStats} A plain object containing `footprint`, optional `footprintPeak`, `malloc`, and `js`. Throws if task or malloc statistics cannot be read.
    /// - Example:
    /// ```js
    /// console.log(JSON.stringify(hs.memory.stats()))
    /// ```
    @objc func stats() -> [String: Any]

    /// Runs synchronous full JavaScript GC, then requests maximal malloc relief.
    ///
    /// GC and malloc relief default to true. GC runs on the calling JS thread.
    /// Skipping it leaves `gcMs` zero, and skipping malloc relief leaves
    /// `mallocReleased` and `reliefMs` zero. Timings are in
    /// milliseconds; footprints and released memory are bytes. Footprints are
    /// measured immediately before, after GC, and after all requests, even when
    /// a treatment is skipped. JSC releases pages asynchronously, so footprints
    /// need not decrease. This call does not wait for those pages to be returned.
    ///
    /// Set `shrink: true` to also request JavaScriptCore's private
    /// `shrinkFootprintWhenIdle` SPI on the calling context's VM and JS thread.
    /// Shrink defaults to false. Only request it at idle: it drops cached JIT code
    /// and bytecode, performs a full GC, and asks the WebKit allocator to release
    /// free pages. The next hot path must re-tier its JIT code. Shrink performs its
    /// own GC even when `gc: false`; that flag controls only the separate initial GC.
    /// JSC defers shrinking until the current JS stack unwinds, so `shrinkMs`
    /// measures only the request call, not deferred work. Sample `stats()` later
    /// to observe reclamation. If the SPI is missing, shrink is a no-op with
    /// `shrinkAvailable: false` and `shrinkMs: 0`.
    /// - Parameter opts?: {HSMemoryReliefOptions | null} Optional treatment flags; omitted, undefined, or null uses GC and malloc relief, without shrinking. Anything else that is not an object throws.
    /// - Returns: {HSMemoryRelief} A plain object with `footprintBefore`, `footprintAfterGC`, `footprintAfter`, `mallocReleased`, `gcMs`, and `reliefMs`. Only `shrink: true` adds `shrinkAvailable` (whether the VM supports the SPI) and `shrinkMs`. Throws if a footprint cannot be read.
    /// - Example:
    /// ```js
    /// console.log(JSON.stringify(hs.memory.relieve({gc: false})))
    /// // During an idle period; inspect stats again after this JS stack returns.
    /// console.log(JSON.stringify(hs.memory.relieve({gc: true, malloc: false, shrink: true})))
    /// ```
    @objc func relieve(_ opts: JSValue?) -> [String: Any]
}

@_documentation(visibility: private)
@MainActor
@objc class HSMemoryModule: NSObject, HSModuleAPI, HSMemoryModuleAPI {
    var moduleName = "hs.memory"
    let engineID: UUID

    required init(engineID: UUID) {
        self.engineID = engineID
        super.init()
        AKGarbage("Init of \(moduleName): \(engineID)")
    }

    func shutdown() {}

    isolated deinit {
        AKGarbage("Deinit of \(moduleName): \(engineID)")
    }

    @objc func toString() -> String {
        "<\(moduleName): process, malloc and JavaScript heap memory>"
    }

    nonisolated override var description: String {
        MainActor.assumeIsolated { toString() }
    }

    // MARK: - stats

    func stats() -> [String: Any] {
        guard let context = JSContext.current() else { return [:] }
        guard let footprint = HSMemoryNative.footprint() else {
            return Self.fail("Unable to read task memory footprint", in: context)
        }
        guard let malloc = HSMemoryNative.mallocStatistics() else {
            return Self.fail("Unable to enumerate malloc zones", in: context)
        }

        var result: [String: Any] = [
            "footprint": footprint.current,
            "malloc": malloc,
            "js": HSMemoryNative.javaScriptStatistics(of: context) ?? NSNull(),
        ]
        if let peak = footprint.peak {
            result["footprintPeak"] = peak
        }
        return result
    }

    // MARK: - relieve

    /// Asks malloc to give memory back, and says how much it released. Tests put a stand-in
    /// here: on current macOS the real call releases nothing and can return within one tick of
    /// the clock, so neither its result nor its duration shows that it ran.
    var mallocRelief: () -> Int = { malloc_zone_pressure_relief(nil, 0) }

    func relieve(_ opts: JSValue?) -> [String: Any] {
        guard let treatments = convertJSArguments("hs.memory.relieve()", { try Treatments(opts) }) else {
            return [:]
        }
        guard let context = JSContext.current() else { return [:] }
        let unreadable = "Unable to read task memory footprint"

        guard let before = HSMemoryNative.footprint() else { return Self.fail(unreadable, in: context) }

        var gcMs = 0.0
        if treatments.gc {
            gcMs = HSMemoryNative.milliseconds {
                // Runs finalizers before it returns, so the native objects behind collected
                // wrappers are freed here
                unsafe JSSynchronousGarbageCollectForDebugging(context.jsGlobalContextRef)
            }
        }
        guard let afterGC = HSMemoryNative.footprint() else { return Self.fail(unreadable, in: context) }

        var released = 0
        var reliefMs = 0.0
        if treatments.malloc {
            reliefMs = HSMemoryNative.milliseconds {
                released = mallocRelief()
            }
        }

        var shrinkAvailable = false
        var shrinkMs = 0.0
        if treatments.shrink, let machine = context.virtualMachine {
            // Private JavaScriptCore SPI, so ask the VM whether it has it rather than link to it
            let selector = NSSelectorFromString("shrinkFootprintWhenIdle")
            shrinkAvailable = machine.responds(to: selector)
            if shrinkAvailable {
                // Like the collection, requested on the calling JS thread. JSC defers the work
                // until the JS stack unwinds, so this times the request alone.
                shrinkMs = HSMemoryNative.milliseconds {
                    // The method returns nothing, so there is nothing to take out of the Unmanaged
                    _ = unsafe machine.perform(selector)
                }
            }
        }

        // JSC returns allocator pages asynchronously. Do not wait or infer a decrease.
        guard let after = HSMemoryNative.footprint() else { return Self.fail(unreadable, in: context) }

        var result: [String: Any] = [
            "footprintBefore": before.current,
            "footprintAfterGC": afterGC.current,
            "footprintAfter": after.current,
            "mallocReleased": released,
            "gcMs": gcMs,
            "reliefMs": reliefMs,
        ]
        if treatments.shrink {
            result["shrinkAvailable"] = shrinkAvailable
            result["shrinkMs"] = shrinkMs
        }
        return result
    }

    /// Which treatments one `relieve()` call asked for
    private struct Treatments {
        var gc = true
        var malloc = true
        var shrink = false

        /// - Throws: ``JSArgumentError`` if `opts` is given and isn't an object
        init(_ opts: JSValue?) throws {
            guard let opts, !opts.isNull, !opts.isUndefined else { return }
            guard opts.isObject, !opts.isArray, !opts.isFunction, !opts.isDate,
                  let flags = opts.toDictionary() as? [String: Any] else {
                throw JSArgumentError(message: "opts must be an object, not \(opts.typeDescription)")
            }
            // A flag that isn't a boolean keeps its default
            gc = flags["gc"] as? Bool ?? gc
            malloc = flags["malloc"] as? Bool ?? malloc
            shrink = flags["shrink"] as? Bool ?? shrink
        }
    }

    /// Throws `message` into the calling script. The empty result is what the bridge needs a
    /// return value for; the script sees the exception instead.
    private static func fail(_ message: String, in context: JSContext) -> [String: Any] {
        context.exception = JSValue(newErrorFromMessage: message, in: context)
        return [:]
    }
}

// MARK: - System calls

/// The kernel, malloc and JavaScriptCore calls behind `hs.memory`
@MainActor
private enum HSMemoryNative {
    struct Footprint {
        let current: UInt64
        /// The kernel's peak ledger, which older kernels don't report
        let peak: Int64?
    }

    /// How many `natural_t`s of `task_vm_info` a kernel must return for it to hold the footprint.
    /// This is the header's `TASK_VM_INFO_REV1_COUNT`, a macro that Swift can't import.
    private static let countWithFootprint: Int = {
        guard let start = MemoryLayout<task_vm_info_data_t>.offset(of: \.phys_footprint) else { return Int.max }
        return (start + MemoryLayout<mach_vm_size_t>.size) / MemoryLayout<natural_t>.size
    }()

    /// The same for the peak ledger: the header's `TASK_VM_INFO_REV3_COUNT`, which ends where
    /// `limit_bytes_remaining` begins
    private static let countWithPeak: Int = {
        guard let end = MemoryLayout<task_vm_info_data_t>.offset(of: \.limit_bytes_remaining) else { return Int.max }
        return end / MemoryLayout<natural_t>.size
    }()

    /// The process's physical footprint, or nil if the kernel wouldn't say
    static func footprint() -> Footprint? {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let capacity = Int(count)
        let status = withUnsafeMutablePointer(to: &info) { pointer in
            unsafe pointer.withMemoryRebound(to: integer_t.self, capacity: capacity) { words in
                unsafe task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), words, &count)
            }
        }
        guard status == KERN_SUCCESS, Int(count) >= countWithFootprint else { return nil }
        return Footprint(
            current: info.phys_footprint,
            peak: Int(count) >= countWithPeak ? info.ledger_phys_footprint_peak : nil
        )
    }

    /// Every malloc zone's counters and their totals, or nil if the zones can't be listed
    static func mallocStatistics() -> [String: Any]? {
        // Reading our own task, the addresses are malloc's own storage, borrowed
        var addresses: UnsafeMutablePointer<vm_address_t>?
        var count: UInt32 = 0
        guard unsafe malloc_get_all_zones(mach_task_self_, nil, &addresses, &count) == KERN_SUCCESS else {
            return nil
        }

        // An array, because several zones can share a name
        var zones: [[String: Any]] = []
        var sizeInUse: UInt64 = 0
        var sizeAllocated: UInt64 = 0
        var blocksInUse: UInt64 = 0
        if let addresses = unsafe addresses {
            for index in 0..<Int(count) {
                guard let zone = unsafe UnsafeMutablePointer<malloc_zone_t>(bitPattern: addresses[index]) else { continue }
                var statistics = malloc_statistics_t()
                unsafe malloc_zone_statistics(zone, &statistics)
                let name = unsafe malloc_get_zone_name(zone).map { unsafe String(cString: $0) } ?? "unnamed"
                zones.append([
                    "name": name,
                    "sizeInUse": UInt64(statistics.size_in_use),
                    "sizeAllocated": UInt64(statistics.size_allocated),
                    "blocksInUse": UInt64(statistics.blocks_in_use),
                ])
                sizeInUse += UInt64(statistics.size_in_use)
                sizeAllocated += UInt64(statistics.size_allocated)
                blocksInUse += UInt64(statistics.blocks_in_use)
            }
        }
        return [
            "sizeInUse": sizeInUse,
            "sizeAllocated": sizeAllocated,
            "blocksInUse": blocksInUse,
            "zones": zones,
        ]
    }

    private typealias StatisticsFunction = @convention(c) (JSContextRef?) -> JSObjectRef?

    /// JavaScriptCore's `JSGetMemoryUsageStatistics`, which is private: looked up by name rather
    /// than linked, so a system without it costs `stats()` its `js` figures and nothing else
    private static let statisticsFunction: StatisticsFunction? = {
        // RTLD_DEFAULT, a macro that Swift can't import
        let everyLoadedImage = unsafe UnsafeMutableRawPointer(bitPattern: -2)
        guard let symbol = unsafe dlsym(everyLoadedImage, "JSGetMemoryUsageStatistics") else { return nil }
        return unsafe unsafeBitCast(symbol, to: StatisticsFunction.self)
    }()

    /// JavaScriptCore's figures for `context`'s VM, or nil if it doesn't report them
    static func javaScriptStatistics(of context: JSContext) -> [String: Any]? {
        guard let statisticsFunction = unsafe statisticsFunction,
              let object = unsafe statisticsFunction(context.jsGlobalContextRef),
              // The JSValue protects the object while it's converted
              let value = unsafe JSValue(jsValueRef: object, in: context),
              var statistics = value.toDictionary() as? [String: Any] else {
            return nil
        }
        // Some JavaScriptCore versions report the type counts of all objects only
        if statistics["protectedObjectTypeCounts"] == nil {
            statistics["protectedObjectTypeCounts"] = [String: Any]()
        }
        return statistics
    }

    /// How long `work` took, in milliseconds
    static func milliseconds(_ work: () -> Void) -> Double {
        let start = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        work()
        return Double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - start) / 1e6
    }
}

// MARK: - Registration

/// SKIP_DOCS
@objc protocol ModuleRootMemoryAPI: JSExport {
    @objc var memory: HSMemoryModule { get }
}

extension ModuleRoot: ModuleRootMemoryAPI {
    @objc var memory: HSMemoryModule { getOrCreate(name: "memory", type: HSMemoryModule.self) }
}

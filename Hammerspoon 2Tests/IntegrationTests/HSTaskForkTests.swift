//
//  HSTaskForkTests.swift
//  Hammerspoon 2Tests
//
//  Fork-only. hs.task.runSync, and the proof that a finished task gives back its pipe
//  descriptors when it exits rather than when its wrapper is garbage collected.
//

import Testing
import JavaScriptCore
import Darwin
@testable import Hammerspoon_2

@Suite("hs.task fork tests", .serialized)
@MainActor
struct HSTaskForkTests {

    init() async {
        await JSTestHarness.drainMainActorQueue()
    }

    private func makeHarness() -> JSTestHarness {
        let harness = JSTestHarness()
        harness.loadModule(HSTaskModule.self, as: "task")
        return harness
    }

    /// How many file descriptors this process has open
    private func openDescriptorCount() -> Int {
        (0..<getdtablesize()).count { fcntl($0, F_GETFD) != -1 }
    }

    /// Runs `count` short tasks, a batch at a time, waiting for each batch to finish. Nothing
    /// keeps a reference to a task, and no collection is forced.
    private func runTasks(_ count: Int, in harness: JSTestHarness, script: String) async {
        let batch = 20
        for _ in 0..<(count / batch) {
            // `void`, so the script's completion value doesn't hand the test a task to hold
            autoreleasepool { _ = harness.eval("for (let i = 0; i < \(batch); i++) { \(script) } void 0") }
            #expect(!harness.hasException)
            #expect(await harness.waitForTasksToComplete(timeout: 20), "a batch of tasks did not finish")
        }
    }

    // MARK: - runSync

    @Test("runSync returns what the command wrote to its standard output")
    func testRunSyncReturnsOutput() {
        let harness = makeHarness()
        #expect(harness.evalString("hs.task.runSync('/bin/echo', ['hello', 'world'])") == "hello world\n")
        #expect(harness.evalString("hs.task.runSync('/usr/bin/true', [])") == "")
        // Standard error is not part of the result
        #expect(harness.evalString("hs.task.runSync('/bin/sh', ['-c', 'echo out; echo err >&2'])") == "out\n")
        // A failing command still returns what it printed
        #expect(harness.evalString("hs.task.runSync('/bin/sh', ['-c', 'echo partial; exit 3'])") == "partial\n")
        #expect(!harness.hasException)
    }

    @Test("runSync has returned only once the command has exited")
    func testRunSyncWaitsForExit() throws {
        let harness = makeHarness()
        let marker = FileManager.default.temporaryDirectory.appendingPathComponent("hs-runsync-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: marker) }
        // The command closes its standard output first, so the end of the output is not what
        // is waited for, and writes the file a moment later.
        let script = "exec >&-; sleep 0.3; echo done > '\(marker.path)'"
        #expect(harness.evalString("hs.task.runSync('/bin/sh', ['-c', \"\(script)\"])") == "")
        #expect(!harness.hasException)
        #expect(try String(contentsOf: marker, encoding: .utf8) == "done\n")
    }

    @Test("runSync reads output larger than a pipe's buffer")
    func testRunSyncLargeOutput() {
        let harness = makeHarness()
        // 300,000 bytes, where a pipe holds 65,536: a run that waited for the exit before
        // reading would never return
        #expect(harness.evalInt("hs.task.runSync('/bin/sh', ['-c', 'head -c 300000 /dev/zero | tr \"\\\\0\" x']).length") == 300_000)
        #expect(!harness.hasException)
    }

    @Test("runSync returns null for a program that cannot be started, or output that is not UTF-8")
    func testRunSyncFailures() {
        let harness = makeHarness()
        harness.expectTrue("hs.task.runSync('/nonexistent/program', []) === null")
        harness.expectTrue("hs.task.runSync('/usr/bin/printf', ['\\\\377\\\\376']) === null")
        #expect(!harness.hasException)
        // And the module still works
        #expect(harness.evalString("hs.task.runSync('/bin/echo', ['ok'])") == "ok\n")
    }

    @Test("runSync throws for arguments that are not an array of strings, and stays usable")
    func testRunSyncRejectsBadArguments() {
        let harness = makeHarness()
        harness.eval("""
            var rejected = [undefined, null, 'x', 7, {}, () => {}, [1], ['a', {}]].map(bad => {
                try { hs.task.runSync('/bin/echo', bad); return false }
                catch (e) { return e instanceof Error && e.message.includes('hs.task.runSync()') }
            });
            """)
        #expect(harness.evalString("JSON.stringify(rejected)") == "[true,true,true,true,true,true,true,true]")
        #expect(harness.evalString("hs.task.runSync('/bin/echo', ['recovered'])") == "recovered\n")
    }

    @Test("runSync does not run other JavaScript while it waits")
    func testRunSyncDoesNotRunTheRunLoop() async {
        let harness = makeHarness()
        harness.loadModule(HSTimerModule.self, as: "timer")
        // The timer is due while the command runs. Process.waitUntilExit() would run it then,
        // in the middle of the call.
        harness.eval("""
            var fired = false;
            hs.timer.doAfter(0.05, () => { fired = true });
            var firedDuringRun = (hs.task.runSync('/bin/sh', ['-c', 'exec >&-; sleep 0.4']), fired);
            """)
        #expect(!harness.hasException)
        #expect(harness.evalBool("firedDuringRun") == false)
        #expect(await harness.waitForAsync(timeout: 2) { harness.evalBool("fired") == true }, "the timer never fired")
    }

    @Test("runSync leaves no descriptors open")
    func testRunSyncReleasesItsPipe() {
        let harness = makeHarness()
        harness.eval("for (let i = 0; i < 20; i++) hs.task.runSync('/bin/echo', ['hi'])")
        let before = openDescriptorCount()
        harness.eval("for (let i = 0; i < 200; i++) hs.task.runSync('/bin/echo', ['hi'])")
        let after = openDescriptorCount()
        print("HSTaskForkTests descriptors [runSync]: \(before) before, \(after) after 200 runs")
        #expect(!harness.hasException)
        #expect(after - before < 20, "200 runSync calls left \(after - before) descriptors open: \(before) before, \(after) after")
    }

    // MARK: - Pipe descriptors of a finished task

    // The three shapes vibecast starts tasks in. A task has three pipes; a leak shows as two or
    // three descriptors per task that stay open until JavaScriptCore next collects. Nothing as
    // small as these wrappers hurries that along, though the Promises of runAsync sometimes do.
    @Test("A finished task's pipe descriptors are closed when it exits, not when it is collected", arguments: [
        ("fire and forget", "hs.task.create('/usr/bin/true', []).start();"),
        ("with callbacks", "hs.task.create('/bin/echo', ['hi'], function() {}, null, function() {}).start();"),
        ("runAsync", "hs.task.runAsync('/bin/echo', ['hi'], {});"),
    ])
    func testFinishedTasksReleaseTheirPipes(shape: String, script: String) async {
        let harness = makeHarness()
        // Whatever the first tasks open once for the process (and never close) is not a leak
        await runTasks(20, in: harness, script: script)
        await JSTestHarness.drainMainActorQueue()

        let count = 200
        let before = openDescriptorCount()
        await runTasks(count, in: harness, script: script)
        await JSTestHarness.drainMainActorQueue()
        let after = openDescriptorCount()

        print("HSTaskForkTests descriptors [\(shape)]: \(before) before, \(after) after \(count) tasks")
        #expect(after - before < 20, "\(count) finished tasks (\(shape)) left \(after - before) descriptors open: \(before) before, \(after) after")
        await harness.cleanup()
    }
}

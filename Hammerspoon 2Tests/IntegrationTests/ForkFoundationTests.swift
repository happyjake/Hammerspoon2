//
//  ForkFoundationTests.swift
//  Hammerspoon 2Tests
//
//  Fork-only. Proves the two ways this fork adds to upstream without editing upstream's files:
//  a module that registers itself on `hs` from its own directory, and a member added to an
//  upstream module by an extension. Every other fork addition is built the same way.
//

import Testing
import JavaScriptCore
import CoreGraphics
import Dispatch
@testable import Hammerspoon_2

@Suite("Fork foundation tests")
@MainActor
struct ForkFoundationTests {
    private func makeHarness() -> JSTestHarness {
        let harness = JSTestHarness()
        harness.loadModuleRoot()
        return harness
    }

    @Test("A fork-only module registered by an extension of ModuleRoot is reachable as hs.<name>")
    func testSelfRegisteredModule() {
        let harness = makeHarness()
        #expect(harness.evalTypeOf("hs.host") == "object")
        #expect(harness.evalTypeOf("hs.host.idleTime") == "function")
        #expect(harness.evalString("String(hs.host)") == "hs.host")
        // The same instance every time, like upstream's modules
        harness.expectTrue("hs.host === hs.host")
        #expect(!harness.hasException)
    }

    @Test("A member added to an upstream module by an extension is exported beside upstream's own")
    func testMemberAddedByExtension() {
        let harness = makeHarness()
        #expect(harness.evalTypeOf("hs.power.lockScreenImmediately") == "function")
        #expect(harness.evalTypeOf("hs.power.lockScreen") == "function")
        #expect(!harness.hasException)
    }

    @Test("hs.host.idleTime reads the session idle clock in seconds")
    func testIdleTime() throws {
        let harness = makeHarness()
        let anyInput = try #require(CGEventType(rawValue: UInt32.max))
        let start = DispatchTime.now().uptimeNanoseconds
        let before = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: anyInput)
        let result = try #require(harness.evalValue("hs.host.idleTime()"))
        let after = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: anyInput)
        let elapsed = Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000_000
        #expect(!harness.hasException)
        #expect(result.isNumber)
        let seconds = result.toDouble()
        #expect(seconds.isFinite && seconds >= 0)
        // An input event between the two native readings resets the clock; only when none
        // arrived is the JS reading bracketed by them.
        if after > elapsed {
            #expect(before <= seconds && seconds <= after)
        }
    }

    @Test("The open-file limit is raised at launch")
    func testOpenFileLimitRaised() throws {
        let limit = try #require(ForkLaunch.openFileLimit, "ForkLaunch.prepare() did not run at launch")
        var current = rlimit()
        #expect(unsafe getrlimit(RLIMIT_NOFILE, &current) == 0)
        // launchd starts a GUI app at 256. Something later in launch may raise the limit further
        // (under XCTest it ends a little above what was asked for), so the floor is what is checked.
        #expect(limit.after > 256, "the limit was \(limit.before) at launch and \(limit.after) after the raise")
        #expect(current.rlim_cur >= limit.after, "now \(current.rlim_cur), raised to \(limit.after) at launch")
    }
}

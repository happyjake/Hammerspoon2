import Testing
import JavaScriptCore
import CoreGraphics
@testable import Hammerspoon_2

@MainActor
@Suite("hs.host tests")
struct HSHostTests {
    @MainActor
    @Suite("hs.host API structure")
    struct Structure {
        @Test("idleTime is available on the module root")
        func testIdleTimeIsFunction() {
            makeHarness().expectTrue("typeof hs.host?.idleTime === 'function'")
        }
    }

    @MainActor
    @Suite("hs.host idle time")
    struct IdleTime {
        @Test("idleTime reads the session idle clock in seconds")
        func testIdleTime() throws {
            let h = makeHarness()
            try #require(h.eval("typeof hs.host?.idleTime === 'function'") as? Bool == true)
            let anyInput = try #require(CGEventType(rawValue: UInt32.max))
            let before = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: anyInput)
            let result = try #require(h.evalValue("hs.host.idleTime()"))
            let after = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: anyInput)
            #expect(!h.hasException)
            #expect(result.isNumber)
            let seconds = result.toDouble()
            #expect(seconds.isFinite && seconds >= 0)
            // Physical input can reset the clock during the sample.
            if after >= before {
                #expect((before...after).contains(seconds))
            }
        }
    }

    private static func makeHarness() -> JSTestHarness {
        let harness = JSTestHarness()
        harness.loadModuleRoot()
        return harness
    }
}

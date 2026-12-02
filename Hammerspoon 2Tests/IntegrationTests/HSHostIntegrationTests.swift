import Testing
import JavaScriptCore
import CoreGraphics
import Dispatch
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
            let start = DispatchTime.now().uptimeNanoseconds
            let before = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: anyInput)
            let result = try #require(h.evalValue("hs.host.idleTime()"))
            let after = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: anyInput)
            let elapsed = Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000_000
            #expect(!h.hasException)
            #expect(result.isNumber)
            let seconds = result.toDouble()
            #expect(seconds.isFinite && seconds >= 0)
            // An idle value within the bracket's duration can follow an input reset.
            if after > elapsed {
                #expect(before <= seconds && seconds <= after)
            }
        }
    }

    private static func makeHarness() -> JSTestHarness {
        let harness = JSTestHarness()
        harness.loadModuleRoot()
        return harness
    }
}

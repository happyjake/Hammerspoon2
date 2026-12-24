//
//  HSMouseForkTests.swift
//  Hammerspoon 2Tests
//
//  Fork-only. Tests for the fork's additions to hs.mouse.
//
//  The system call behind setAssociated is replaced in every test that calls it, so running
//  them never disconnects the mouse of whoever is using the Mac from the pointer.
//

import CoreGraphics
import JavaScriptCore
import Testing
@testable import Hammerspoon_2

@Suite("hs.mouse fork tests", .serialized)
struct HSMouseForkTests {
    /// Runs `body` with the system call replaced by one that records its argument and answers
    /// `result`, and returns the arguments it was called with
    private func withRecordedAssociation(answering result: CGError, _ body: (JSTestHarness) -> Void) -> [boolean_t] {
        let original = HSMouseAssociation.systemCall
        defer { HSMouseAssociation.systemCall = original }
        var calls: [boolean_t] = []
        HSMouseAssociation.systemCall = { connected in
            calls.append(connected)
            return result
        }

        let harness = JSTestHarness()
        harness.loadModule(HSMouseModule.self, as: "mouse")
        body(harness)
        #expect(!harness.hasException)
        return calls
    }

    @Test("setAssociated is a function beside upstream's hs.mouse members")
    func testSetAssociatedIsFunction() {
        let harness = JSTestHarness()
        harness.loadModule(HSMouseModule.self, as: "mouse")
        #expect(harness.evalTypeOf("hs.mouse.setAssociated") == "function")
        #expect(harness.evalTypeOf("hs.mouse.absolutePosition") == "function")
        #expect(harness.evalTypeOf("hs.mouse.setAbsolutePosition") == "function")
    }

    @Test("setAssociated(false) disconnects, setAssociated(true) connects, and both return true when macOS accepts")
    func testSetAssociatedPassesArgument() {
        let calls = withRecordedAssociation(answering: .success) { harness in
            harness.expectTrue("hs.mouse.setAssociated(false) === true")
            harness.expectTrue("hs.mouse.setAssociated(true) === true")
        }
        #expect(calls == [0, 1])
    }

    @Test("setAssociated returns false when macOS refuses")
    func testSetAssociatedFailure() {
        let calls = withRecordedAssociation(answering: .failure) { harness in
            harness.expectTrue("hs.mouse.setAssociated(false) === false")
        }
        #expect(calls == [0])
    }
}

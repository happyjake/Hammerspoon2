//
//  ForkUpdateGateTests.swift
//  Hammerspoon 2Tests
//
//  Fork-only: not part of upstream Hammerspoon 2.
//

import Testing
import Sparkle
@testable import Hammerspoon_2

@Suite("Fork update gate tests")
@MainActor
struct ForkUpdateGateTests {
    /// An updater that is never started, so asking the gate about it touches no feed
    private func idleUpdater() -> SPUUpdater {
        SPUStandardUpdaterController(startingUpdater: false, updaterDelegate: nil, userDriverDelegate: nil).updater
    }

    @Test("Refuses a check of every kind, with a message that says why",
          arguments: [SPUUpdateCheck.updates, .updatesInBackground, .updateInformation])
    func testRefusesEveryCheck(kind: SPUUpdateCheck) {
        let gate = ForkUpdateGate.shared
        let updater = idleUpdater()

        let error = #expect(throws: NSError.self) {
            try gate.updater(updater, mayPerform: kind)
        }
        #expect(error?.domain == ForkUpdateGate.errorDomain)
        #expect(error?.localizedDescription == ForkUpdateGate.refusal)
    }

    @Test("Never asks for permission to check automatically")
    func testNoPermissionPrompt() {
        #expect(ForkUpdateGate.shared.updaterShouldPromptForPermissionToCheck(forUpdates: idleUpdater()) == false)
    }

    /// Sparkle exposes no way to read an updater's delegate, so this asks the app's real
    /// updater to check and watches the gate refuse it. Sparkle consults the delegate on a
    /// later main-queue turn, hence the wait.
    @Test("The app's own updater asks the gate before it can reach the feed")
    func testAppUpdaterIsGated() async throws {
        let gate = ForkUpdateGate.shared
        let before = gate.refusedCheckCount

        AppUpdater.updater.checkForUpdateInformation()

        let deadline = ContinuousClock.now + .seconds(10)
        while gate.refusedCheckCount == before, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(gate.refusedCheckCount > before)
    }
}

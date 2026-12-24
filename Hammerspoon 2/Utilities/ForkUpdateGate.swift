//
//  ForkUpdateGate.swift
//  Hammerspoon 2
//
//  Fork-only: not part of upstream Hammerspoon 2.
//

import Foundation
import Sparkle

/// Refuses every Sparkle update check in this fork.
///
/// The feed the app bundles (`SUFeedURL`) is upstream's. An update taken from it is an
/// official Hammerspoon 2 release: signed by another team, so macOS would stop matching
/// every privacy grant the installed app holds, and built without the modules this fork
/// adds. Fork builds reach each Mac by being redeployed instead.
///
/// Sparkle asks its delegate before any check, scheduled or started by the user, so this
/// is the only thing that has to differ from upstream's updater wiring.
@_documentation(visibility: private)
final class ForkUpdateGate: NSObject, SPUUpdaterDelegate {
    static let shared = ForkUpdateGate()

    static let errorDomain = "net.tenshu.Hammerspoon-2.fork"
    static let refusal = "This is a fork build of Hammerspoon 2. It is updated by redeploying the fork, never from the upstream update feed."

    /// How many checks this gate has refused. A test reads it to prove that the app's own
    /// updater asks here before it can reach the feed.
    private(set) var refusedCheckCount = 0

    func updater(_ updater: SPUUpdater, mayPerform updateCheck: SPUUpdateCheck) throws {
        refusedCheckCount += 1
        throw Self.refusalError
    }

    /// Without this, Sparkle asks on second launch whether to check automatically, and
    /// neither answer would change anything.
    func updaterShouldPromptForPermissionToCheck(forUpdates updater: SPUUpdater) -> Bool {
        false
    }

    static var refusalError: NSError {
        NSError(domain: errorDomain, code: 1, userInfo: [NSLocalizedDescriptionKey: refusal])
    }
}

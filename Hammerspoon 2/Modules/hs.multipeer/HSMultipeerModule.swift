//
//  HSMultipeerModule.swift
//  Hammerspoon 2
//
//  Fork-only module.
//

import Foundation
import JavaScriptCore
import MultipeerConnectivity

// MARK: - Declare our JavaScript API

/// Module providing a best-effort MultipeerConnectivity data link.
///
/// This is the CrossMac **data plane** (bulk clipboard / images) — the reliable
/// **control plane** rides the ESP32 relay (`hs.usbserial` / `hs.ble`), never this.
/// `MCSession` runs over AWDL / peer-to-peer Wi-Fi / infrastructure, so no shared
/// router is required. Discovery uses Bonjour, so `NSBonjourServices` and
/// `NSLocalNetworkUsageDescription` must be present in Info.plist.
///
/// Recovery *policy* (when to `reset()`) lives in JavaScript; this module only
/// exposes honest peer events plus `start` / `stop` / `reset`.
@objc protocol HSMultipeerModuleAPI: JSExport {
    /// Create a Multipeer session. The link is always encrypted.
    /// - Parameter config: How the session finds its peers, and which ones it pairs with
    ///   - serviceType?: {string} The Bonjour service to advertise and browse (≤15 chars,
    ///     `[a-z0-9-]`). Defaults to `"voicekb-cs"`
    ///   - displayName?: {string} This peer's name, at most 63 bytes of UTF-8. Defaults to this
    ///     host's name
    ///   - context?: {string} The shared invite secret both peers must match. Defaults to
    ///     `"voicekb-mpc-v1"`
    ///   - allowPeers?: {string[]} Restricts pairing to peers whose displayName begins with one
    ///     of these prefixes — others sharing the service+context are ignored
    /// - Returns: an `HSMPCSession` (call `start()` to begin advertising + browsing).
    /// - Throws: true
    /// - Example:
    /// ```js
    /// const s = hs.multipeer.session({ displayName: 'controller-MacA', allowPeers: ['target'] })
    /// s.onPeer((peer, state) => console.log(peer + ' ' + state)).start()
    /// ```
    @objc func session(_ config: JSDictionary<Any>) -> HSMPCSession?
}

// MARK: - Implementation

@_documentation(visibility: private)
@MainActor
@objc class HSMultipeerModule: NSObject, HSModuleAPI, HSMultipeerModuleAPI {
    var moduleName = "hs.multipeer"
    let engineID: UUID

    // A started session stays alive, with its callbacks, until it is stopped (see HSMPCSession.started)
    private let sessions = HSObjectTracker<HSMPCSession>()

    required init(engineID: UUID) {
        self.engineID = engineID
        super.init()
        AKGarbage("Init of \(moduleName): \(engineID)")
    }

    func shutdown() {
        // Stops every session
        sessions.shutdown()
    }

    isolated deinit {
        AKGarbage("Deinit of \(moduleName): \(engineID)")
    }

    @objc func toString() -> String { moduleName }

    @objc func session(_ config: JSDictionary<Any>) -> HSMPCSession? {
        guard let config = convertJSArguments("hs.multipeer.session()", { try Self.configObject(config) }) else {
            return nil
        }
        return makeSession(config, usesNetwork: true)
    }

    /// - Parameter usesNetwork: false makes a session that never advertises or browses, whatever
    ///   it is told (so it never asks for permission to use the local network). For tests.
    func makeSession(_ config: [String: Any], usesNetwork: Bool) -> HSMPCSession {
        let s = HSMPCSession(
            serviceType: (config["serviceType"] as? String) ?? "voicekb-cs",
            displayName: (config["displayName"] as? String) ?? (Host.current().localizedName ?? "Mac"),
            context: (config["context"] as? String) ?? "voicekb-mpc-v1",
            allowPeers: (config["allowPeers"] as? [String]) ?? [],
            tracker: sessions,
            usesNetwork: usesNetwork)
        sessions.add(s)
        return s
    }

    /// `config` as a dictionary, when it is an object. Anything else (a string, an array, a
    /// missing argument) is a mistake in the calling script, reported to it as an error.
    private static func configObject(_ config: JSValue) throws -> [String: Any] {
        guard config.isObject, !config.isArray, !config.isFunction, let object = config.toDictionary() as? [String: Any] else {
            throw JSArgumentError(message: "config must be an object, not \(config.typeDescription)")
        }
        return object
    }
}

// MARK: - Registration

/// SKIP_DOCS
@objc protocol ModuleRootMultipeerAPI: JSExport {
    @objc var multipeer: HSMultipeerModule { get }
}

extension ModuleRoot: ModuleRootMultipeerAPI {
    @objc var multipeer: HSMultipeerModule { getOrCreate(name: "multipeer", type: HSMultipeerModule.self) }
}

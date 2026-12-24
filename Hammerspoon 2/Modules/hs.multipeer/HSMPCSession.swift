//
//  HSMPCSession.swift
//  Hammerspoon 2
//
//  Fork-only: the session type of hs.multipeer.
//
//  Ported from the proven ~/.hammerspoon/lib/ble_bridge.swift `MPCBridge`.
//  MCSession / advertiser / browser delegate callbacks arrive on a private
//  serial queue (NOT the main thread), so those methods are `nonisolated` and
//  hop to the main actor (via `Task { @MainActor }`) before touching JS.
//
//  The invitation + foundPeer handlers must read the session synchronously on
//  that private queue. MCSession is not Sendable, so `session` is
//  `nonisolated(unsafe)`; every access is marked `unsafe` per the project's
//  strict-memory-safety house style. The session ref is only reassigned on the
//  main actor (during reset(), which is rare), so a slightly-stale read in an
//  invitation handler at worst accepts into a session that's being replaced —
//  harmless (the peer reconnects). The self-check and invite context use
//  Sendable mirrors (`myDisplayName`: String, `inviteContext`: Data).
//

import Foundation
import JavaScriptCore
import MultipeerConnectivity

// MARK: - Declare our JavaScript API

/// A MultipeerConnectivity session — the CrossMac data plane.
///
/// Obtain via `hs.multipeer.session(...)`. Call `start()` to advertise + browse;
/// both peers advertise and browse, and one of the two invites the other,
/// authenticated by the shared `context` string. Payloads cross the JS bridge as
/// base64 strings (pairs with `HSImage.encode`).
@objc protocol HSMPCSessionAPI: HSTypeAPI, JSExport {
    /// Start advertising and browsing for peers.
    /// - Example:
    /// ```js
    /// const s = hs.multipeer.session({ displayName: 'controller-MacA' })
    /// s.start()
    /// ```
    @objc func start()

    /// Stop advertising/browsing and disconnect the session. A stopped session never calls
    /// its callbacks again: register them again before another `start()`.
    /// - Example:
    /// ```js
    /// const s = hs.multipeer.session({ displayName: 'controller-MacA' })
    /// s.start()
    /// s.stop()
    /// ```
    @objc func stop()

    /// Tear down and recreate the underlying session/advertiser/browser, then
    /// resume if it was started. The JS watchdog calls this to clear a wedged
    /// AWDL/MPC state.
    /// - Example:
    /// ```js
    /// const s = hs.multipeer.session({ displayName: 'controller-MacA' })
    /// s.start()
    /// if (s.peers.length === 0) s.reset()
    /// ```
    @objc func reset()

    /// Register a callback for peer connection-state changes.
    /// - Parameter cb: {(peerName: string, state: "connected" | "connecting" | "disconnected" | "unknown") => void} `function(peerName, state)` — state is `"connected"`, `"connecting"`, or `"disconnected"`.
    /// - Returns: self, for chaining.
    /// - Example:
    /// ```js
    /// const s = hs.multipeer.session({ displayName: 'controller-MacA' })
    /// s.onPeer((peer, state) => console.log(peer + ' ' + state))
    /// ```
    @objc @discardableResult func onPeer(_ cb: JSFunction) -> HSMPCSession

    /// Register a callback for received payloads.
    /// - Parameter cb: {(base64: string, peerName: string) => void} `function(base64, peerName)` — `base64` is the received bytes, base64-encoded.
    /// - Returns: self, for chaining.
    /// - Example:
    /// ```js
    /// const s = hs.multipeer.session({ displayName: 'controller-MacA' })
    /// s.onReceive((b64, peer) => { /* decode + use */ })
    /// ```
    @objc @discardableResult func onReceive(_ cb: JSFunction) -> HSMPCSession

    /// Send a payload to all connected peers.
    /// - Parameter base64: the payload bytes, base64-encoded.
    /// - Parameter opts?: How to send it
    ///   - reliable?: {boolean} Whether delivery is guaranteed and ordered. Defaults to `true`
    /// - Returns: `true` if sent to at least one peer; `false` if there are no peers, the base64 is invalid, or send failed.
    /// - Example:
    /// ```js
    /// const s = hs.multipeer.session({ displayName: 'controller-MacA' })
    /// s.send('aGVsbG8=', { reliable: true })
    /// ```
    @objc func send(_ base64: String, _ opts: JSDictionary<Any>?) -> Bool

    /// The display names of all currently connected peers.
    /// - Example:
    /// ```js
    /// const s = hs.multipeer.session({ displayName: 'controller-MacA' })
    /// console.log('peers: ' + s.peers.join(', '))
    /// ```
    @objc var peers: [String] { get }
}

// MARK: - Implementation

@_documentation(visibility: private)
@MainActor
@objc class HSMPCSession: NSObject, HSMPCSessionAPI, HSTrackedObject,
                          MCSessionDelegate, MCNearbyServiceAdvertiserDelegate, MCNearbyServiceBrowserDelegate {
    @objc var typeName = "HSMPCSession"

    // Read synchronously from the MPC private queue → nonisolated(unsafe).
    nonisolated(unsafe) private var session: MCSession
    // Sendable mirrors the bg delegate queue may read freely.
    nonisolated private let inviteContext: Data
    nonisolated private let myDisplayName: String
    // Unique per-launch identity used to break the invite "glare" tie. displayName
    // alone is ambiguous (two Macs can share one), so tiebreak on this instead.
    nonisolated private let myInstanceToken: String
    // displayName prefixes we'll pair with; empty = any peer
    nonisolated private let allowPeers: [String]

    private let myPeerID: MCPeerID
    private let serviceType: String
    private var advertiser: MCNearbyServiceAdvertiser
    private var browser: MCNearbyServiceBrowser
    private weak var tracker: HSObjectTracker<HSMPCSession>?
    // false only for a session that must never advertise or browse (tests)
    private let usesNetwork: Bool

    // A started session is active: it stays alive with its callbacks until stop(), whether or
    // not the script kept a reference to it. reset() leaves it started.
    private var started = false {
        didSet { tracker?.setActive(self, started) }
    }

    private var peerCallback: JSCallback?
    private var receiveCallback: JSCallback?

    init(serviceType: String, displayName: String, context: String, allowPeers: [String] = [],
         tracker: HSObjectTracker<HSMPCSession>?, usesNetwork: Bool = true) {
        // Validate before constructing MPC objects: an over-long displayName crashes
        // MCPeerID, and an out-of-spec serviceType crashes the advertiser/browser — both
        // with uncaught exceptions. These values come straight from public config, so
        // clamp the name and fall back to the known-good default serviceType on bad input.
        let dn = Self.clampPeerName(displayName)
        let svc = Self.isValidServiceType(serviceType) ? serviceType : "voicekb-cs"
        let token = UUID().uuidString
        self.serviceType = svc
        self.allowPeers = allowPeers
        self.myDisplayName = dn
        self.myInstanceToken = token
        self.inviteContext = context.data(using: .utf8) ?? Data()
        self.tracker = tracker
        self.usesNetwork = usesNetwork
        let pid = MCPeerID(displayName: dn)
        self.myPeerID = pid
        unsafe self.session = MCSession(peer: pid, securityIdentity: nil, encryptionPreference: .required)
        self.advertiser = MCNearbyServiceAdvertiser(peer: pid, discoveryInfo: ["id": token], serviceType: svc)
        self.browser = MCNearbyServiceBrowser(peer: pid, serviceType: svc)
        super.init()
        unsafe session.delegate = self
        advertiser.delegate = self
        browser.delegate = self
        if svc != serviceType {
            AKWarning("hs.multipeer: invalid serviceType '\(serviceType)', using default '\(svc)'")
        }
        if !displayName.isEmpty && dn != displayName {
            AKWarning("hs.multipeer: displayName exceeds 63 UTF-8 bytes, clamped to '\(dn)'")
        }
    }

    isolated deinit {
        destroy()
        AKGarbage("deinit of HSMPCSession")
    }

    @objc func toString() -> String {
        "<\(typeName): \(myDisplayName), \(started ? "started" : "stopped")>"
    }

    /// Module shutdown: stops the session
    func destroy() {
        stop()
    }

    // MARK: - HSMPCSessionAPI

    @objc func start() {
        guard !started else { return }
        started = true
        beginTransport()
    }

    @objc func stop() {
        started = false
        haltTransport()
        // A stopped session must never call back into JS again. disconnect() is asynchronous at
        // the GCK level; if the object is then kept alive (a script's reference, a leaked GCK
        // thread) the remote peer's session can still hold it — 2026-09-07: after a config reload
        // the previous session stayed in the other Mac's mesh for hours, answering heartbeats and
        // applying every image the live session sent onto this Mac's pasteboard (an infinite
        // loop). reset() keeps the callbacks: it halts the transport and comes straight back.
        peerCallback?.detach(from: self)
        peerCallback = nil
        receiveCallback?.detach(from: self)
        receiveCallback = nil
    }

    private func beginTransport() {
        guard usesNetwork else { return }
        advertiser.startAdvertisingPeer()
        browser.startBrowsingForPeers()
        AKDebug("hs.multipeer: started as \(myDisplayName)")
    }

    private func haltTransport() {
        advertiser.stopAdvertisingPeer()
        browser.stopBrowsingForPeers()
        unsafe session.disconnect()
    }

    @objc func reset() {
        haltTransport()
        let fresh = MCSession(peer: myPeerID, securityIdentity: nil, encryptionPreference: .required)
        unsafe session = fresh
        unsafe session.delegate = self
        advertiser = MCNearbyServiceAdvertiser(peer: myPeerID, discoveryInfo: ["id": myInstanceToken], serviceType: serviceType)
        advertiser.delegate = self
        browser = MCNearbyServiceBrowser(peer: myPeerID, serviceType: serviceType)
        browser.delegate = self
        AKDebug("hs.multipeer: reset (recreated session/advertiser/browser)")
        if started { beginTransport() }
    }

    @objc @discardableResult func onPeer(_ cb: JSFunction) -> HSMPCSession {
        peerCallback?.detach(from: self)
        peerCallback = JSCallback(value: cb, owner: self, silentOnUndefined: true)
        return self
    }

    @objc @discardableResult func onReceive(_ cb: JSFunction) -> HSMPCSession {
        receiveCallback?.detach(from: self)
        receiveCallback = JSCallback(value: cb, owner: self, silentOnUndefined: true)
        return self
    }

    @objc func send(_ base64: String, _ opts: JSDictionary<Any>?) -> Bool {
        guard let data = Data(base64Encoded: base64) else { return false }
        let peerList = allowedConnectedPeers()
        guard !peerList.isEmpty else { return false }
        var reliable = true
        if let opts, opts.isObject, let r = opts.objectForKeyedSubscript("reliable"), r.isBoolean { reliable = r.toBool() }
        do {
            try unsafe session.send(data, toPeers: peerList, with: reliable ? .reliable : .unreliable)
            return true
        } catch {
            AKWarning("hs.multipeer: send threw: \(error.localizedDescription)")
            return false
        }
    }

    @objc var peers: [String] { allowedConnectedPeers().map { $0.displayName } }

    // MCSession is a mesh: everyone in the counterpart's session becomes OUR connected peer too,
    // whether or not we would have accepted them — allowPeers only guards invitations. A stale
    // session of this same Mac (same role prefix) shows up here after a reload. It is not a
    // counterpart: never send to it, never count it as "up".
    private func allowedConnectedPeers() -> [MCPeerID] {
        unsafe session.connectedPeers.filter { isAllowedPeer($0) }
    }

    // MARK: - Fire JS (on the main actor)

    private func firePeer(_ name: String, _ state: String) {
        peerCallback?.value?.callSafely(withArguments: [name, state], context: "hs.multipeer")
    }

    private func fireReceive(_ base64: String, _ name: String) {
        receiveCallback?.value?.callSafely(withArguments: [base64, name], context: "hs.multipeer")
    }

    // MARK: - Who we pair with

    // A peer is acceptable iff its displayName has one of the allowPeers prefixes — or the list
    // is empty (= pair with anyone on this service+context). Lets a caller (e.g. CrossMac) pair
    // only with its intended counterpart and ignore other advertisers (an unrelated Mac/VM) that
    // happen to share the serviceType + context on the LAN.
    private nonisolated func isAllowedPeer(_ peerID: MCPeerID) -> Bool {
        Self.isAllowed(peerName: peerID.displayName, allowPeers: allowPeers)
    }

    nonisolated static func isAllowed(peerName name: String, allowPeers: [String]) -> Bool {
        if allowPeers.isEmpty { return true }
        return allowPeers.contains { !$0.isEmpty && name.hasPrefix($0) }
    }

    /// Whether this side is the one that invites a peer it has found.
    ///
    /// Never our own rediscovered advertisement: prefer the unique token; only if a peer
    /// advertised none do we fall back to the (ambiguous) displayName match.
    ///
    /// Otherwise the tiebreaker, which avoids a symmetric-invite race. If both peers invite each
    /// other into their own sessions, MCSession resolves the "glare" unreliably and often never
    /// reaches .connected. Make invitation one-directional — only one side initiates.
    /// Tiebreak on the unique per-launch token, NOT displayName: two Macs can share a
    /// display name, which would make both sides skip (each seeing the other as itself
    /// or losing the string compare) so they'd never pair. Fall back to displayName
    /// only for a peer that advertised no token.
    nonisolated static func invites(peerToken: String?, peerName: String, myToken: String, myName: String) -> Bool {
        if peerToken == myToken || (peerToken == nil && peerName == myName) { return false }
        let theirs = peerToken ?? peerName
        return myToken > theirs
    }

    // MARK: - Public-config validation (a bad value here would crash MPC, not just fail)

    /// A MultipeerConnectivity service type must be a valid Bonjour service name:
    /// 1–15 chars of ASCII lowercase letters / digits / hyphens, at least one letter,
    /// no leading/trailing or adjacent hyphens. Anything else makes the advertiser /
    /// browser raise an uncaught exception, so reject it and fall back to the default.
    nonisolated static func isValidServiceType(_ s: String) -> Bool {
        guard (1...15).contains(s.count) else { return false }
        guard !s.hasPrefix("-"), !s.hasSuffix("-"), !s.contains("--") else { return false }
        var hasLetter = false
        for u in s.unicodeScalars {
            switch u {
            case "a"..."z":      hasLetter = true
            case "0"..."9", "-": break
            default:             return false
            }
        }
        return hasLetter
    }

    /// MCPeerID requires a 1–63 byte UTF-8 display name; an empty or over-long name
    /// crashes it. Default empties to "Mac" and truncate longer names on a character
    /// boundary (a clean prefix — never a torn multi-byte scalar).
    nonisolated static func clampPeerName(_ s: String) -> String {
        let name = s.isEmpty ? "Mac" : s
        guard name.utf8.count > 63 else { return name }
        var out = ""
        for ch in name {
            if out.utf8.count + String(ch).utf8.count > 63 { break }
            out.append(ch)
        }
        return out.isEmpty ? "Mac" : out
    }

    // MARK: - MCSessionDelegate (private queue → hop to main)

    nonisolated func session(_ session: MCSession, peer peerID: MCPeerID, didChange state: MCSessionState) {
        let name = peerID.displayName
        let s: String
        switch state {
        case .notConnected: s = "disconnected"
        case .connecting:   s = "connecting"
        case .connected:    s = "connected"
        @unknown default:   s = "unknown"
        }
        Task { @MainActor in self.firePeer(name, s) }
    }

    nonisolated func session(_ session: MCSession, didReceive data: Data, fromPeer peerID: MCPeerID) {
        guard isAllowedPeer(peerID) else { return }   // mesh-merged, not our counterpart (see allowedConnectedPeers)
        let b64 = data.base64EncodedString()
        let name = peerID.displayName
        Task { @MainActor in self.fireReceive(b64, name) }
    }

    // Required protocol stubs (we use only didReceive:data:).
    nonisolated func session(_ session: MCSession, didReceive stream: InputStream, withName streamName: String, fromPeer peerID: MCPeerID) {}
    nonisolated func session(_ session: MCSession, didStartReceivingResourceWithName resourceName: String, fromPeer peerID: MCPeerID, with progress: Progress) {}
    nonisolated func session(_ session: MCSession, didFinishReceivingResourceWithName resourceName: String, fromPeer peerID: MCPeerID, at localURL: URL?, withError error: Error?) {}

    // MARK: - MCNearbyServiceAdvertiserDelegate (private queue)

    nonisolated func advertiser(_ advertiser: MCNearbyServiceAdvertiser, didReceiveInvitationFromPeer peerID: MCPeerID,
                                withContext context: Data?, invitationHandler: @escaping (Bool, MCSession?) -> Void) {
        let ok = (context == inviteContext) && isAllowedPeer(peerID)
        // Accept synchronously on the MPC queue (allowed by MPC) into the current session.
        unsafe invitationHandler(ok, ok ? session : nil)
    }

    nonisolated func advertiser(_ advertiser: MCNearbyServiceAdvertiser, didNotStartAdvertisingPeer error: Error) {
        AKWarning("hs.multipeer: advertiser didNotStart: \(error.localizedDescription)")
    }

    // MARK: - MCNearbyServiceBrowserDelegate (private queue)

    nonisolated func browser(_ browser: MCNearbyServiceBrowser, foundPeer peerID: MCPeerID, withDiscoveryInfo info: [String: String]?) {
        if unsafe session.connectedPeers.contains(peerID) { return }
        guard isAllowedPeer(peerID) else { return }   // ignore advertisers that aren't our counterpart
        // Not our own advertisement, and ours to invite (see invites)
        guard Self.invites(peerToken: info?["id"], peerName: peerID.displayName,
                           myToken: myInstanceToken, myName: myDisplayName) else { return }
        unsafe browser.invitePeer(peerID, to: session, withContext: inviteContext, timeout: 30)
    }

    nonisolated func browser(_ browser: MCNearbyServiceBrowser, lostPeer peerID: MCPeerID) {
        AKDebug("hs.multipeer: lost peer \(peerID.displayName)")
    }

    nonisolated func browser(_ browser: MCNearbyServiceBrowser, didNotStartBrowsingForPeers error: Error) {
        AKWarning("hs.multipeer: browser didNotStart: \(error.localizedDescription)")
    }
}

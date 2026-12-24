//
//  HSMultipeerTests.swift
//  Hammerspoon 2Tests
//
//  Tests for the fork-only hs.multipeer module. Real discovery and transfer need two Macs, so
//  these cover the JavaScript surface, the config checks, who a session pairs with, what a
//  stopped session does, and object lifetime.
//
//  Advertising or browsing can raise the system's Local Network permission prompt. No test here
//  does either by default: where a test needs a started session it uses one that was made never
//  to touch the network, and MultipeerConnectivity's reports are played into the session's
//  delegate methods directly. The one test that really starts a session only runs when
//  HS2_MULTIPEER_LIVE_TESTS is set.
//

import Testing
import Foundation
import JavaScriptCore
import MultipeerConnectivity
@testable import Hammerspoon_2

private nonisolated func multipeerLiveTestsEnabled() -> Bool {
    ProcessInfo.processInfo.environment["HS2_MULTIPEER_LIVE_TESTS"] != nil
}

/// A harness with hs.multipeer loaded and, as the global `s`, a session that never advertises or browses
@MainActor
private func makeOfflineSession(_ config: [String: Any] = ["displayName": "target-test"])
    -> (harness: JSTestHarness, module: HSMultipeerModule, session: HSMPCSession) {
    let harness = JSTestHarness()
    let module = HSMultipeerModule(engineID: UUID())
    harness.loadModule(module, as: "multipeer")
    let session = module.makeSession(config, usesNetwork: false)
    harness.context.setObject(session, forKeyedSubscript: "s" as NSString)
    return (harness, module, session)
}

/// What MultipeerConnectivity would hand a session's delegate methods. Never connected to anything.
@MainActor
private struct FakeTransport {
    let peer = MCPeerID(displayName: "hs2-test-transport")
    let session: MCSession
    let advertiser: MCNearbyServiceAdvertiser

    init() {
        session = MCSession(peer: peer, securityIdentity: nil, encryptionPreference: .required)
        advertiser = MCNearbyServiceAdvertiser(peer: peer, discoveryInfo: nil, serviceType: "hs2-test")
    }
}

/// Lets everything already queued for the main actor run, e.g. a delegate report on its way to JS
@MainActor
private func settle() async {
    for _ in 0..<5 {
        await Task.yield()
        try? await Task.sleep(for: .milliseconds(20))
    }
}

@MainActor
@Suite("hs.multipeer tests")
struct HSMultipeerTests {

    // MARK: - API structure

    @Suite("hs.multipeer module API structure")
    struct HSMultipeerModuleAPITests {

        private func makeHarness() -> JSTestHarness {
            let harness = JSTestHarness()
            harness.loadModule(HSMultipeerModule.self, as: "multipeer")
            return harness
        }

        @Test("hs.multipeer is an object with a session function")
        func testModuleShape() {
            let harness = makeHarness()
            #expect(harness.evalTypeOf("hs.multipeer") == "object")
            #expect(harness.evalTypeOf("hs.multipeer.session") == "function")
        }

        @Test("The module registers itself as hs.multipeer")
        func testRegisteredOnModuleRoot() {
            let harness = JSTestHarness()
            harness.loadModuleRoot()
            #expect(harness.evalTypeOf("hs.multipeer") == "object")
            #expect(harness.evalString("String(hs.multipeer)") == "hs.multipeer")
            #expect(harness.evalTypeOf("hs.multipeer.session") == "function")
            harness.expectTrue("hs.multipeer === hs.multipeer")
            #expect(!harness.hasException)
        }

        @Test("session() returns an HSMPCSession with the documented members")
        func testSessionShape() {
            let harness = makeHarness()
            harness.eval("var s = hs.multipeer.session({ displayName: 'TestMac' })")
            #expect(harness.evalTypeOf("s") == "object")
            #expect(harness.evalString("s.typeName") == "HSMPCSession")
            for name in ["start", "stop", "reset", "send", "onPeer", "onReceive"] {
                #expect(harness.evalTypeOf("s.\(name)") == "function", "s.\(name)")
            }
            harness.expectTrue("Array.isArray(s.peers)")
            harness.expectTrue("s.peers.length === 0")
            #expect(harness.evalString("s.toString()") == "<HSMPCSession: TestMac, stopped>")
            #expect(!harness.hasException)
        }

        @Test("session() takes the config crossmac passes")
        func testCrossmacConfig() {
            let harness = makeHarness()
            harness.eval("var s = hs.multipeer.session({ serviceType: 'voicekb-cs', displayName: 'controller-MacA', context: 'voicekb-mpc-v1', allowPeers: ['target'] })")
            #expect(harness.evalString("s.typeName") == "HSMPCSession")
            #expect(harness.evalString("s.toString()") == "<HSMPCSession: controller-MacA, stopped>")
            #expect(!harness.hasException)
        }

        @Test("onPeer and onReceive return the session for chaining")
        func testCallbacksChain() {
            let harness = makeHarness()
            harness.eval("var s = hs.multipeer.session({ displayName: 'T' })")
            harness.expectTrue("s.onPeer(function() {}) === s")
            harness.expectTrue("s.onReceive(function() {}) === s")
            #expect(!harness.hasException)
        }

        @Test("send returns false when there are no peers, or the payload is not base64")
        func testSendWithoutPeers() {
            let harness = makeHarness()
            harness.eval("var s = hs.multipeer.session({ displayName: 'TestMac' })")
            harness.expectTrue("s.send('aGVsbG8=', { reliable: true }) === false")
            harness.expectTrue("s.send('aGVsbG8=') === false")
            harness.expectTrue("s.send('not valid base64!!', {}) === false")
            #expect(!harness.hasException)
        }

        @Test("stop() and reset() on a session that was never started do not throw")
        func testStopAndResetWithoutStart() {
            let harness = makeHarness()
            harness.eval("var s = hs.multipeer.session({ displayName: 'TestMac' }); s.reset(); s.stop(); s.reset(); s.stop();")
            harness.expectTrue("s.peers.length === 0")
            #expect(harness.evalString("s.toString()") == "<HSMPCSession: TestMac, stopped>")
            #expect(!harness.hasException)
        }
    }

    // MARK: - Config checks

    @Suite("hs.multipeer config tests")
    struct HSMultipeerConfigTests {

        @Test("session() throws a catchable error for a config that is not an object, and still works afterwards")
        func testSessionRejectsWrongType() {
            let harness = JSTestHarness()
            harness.loadModule(HSMultipeerModule.self, as: "multipeer")
            for bad in ["'not-an-object'", "123", "[1, 2]", "null", "undefined", "function() {}", ""] {
                let caught = harness.eval("""
                    (function() {
                        try {
                            hs.multipeer.session(\(bad));
                            return 'no-throw';
                        } catch (e) {
                            return e.name + ': ' + e.message;
                        }
                    })()
                    """) as? String
                #expect(caught?.hasPrefix("Error: hs.multipeer.session(): config must be an object, not ") == true,
                        "Expected an error for session(\(bad)), got \(String(describing: caught))")
            }
            harness.eval("var s = hs.multipeer.session({ displayName: 'TestMac' })")
            #expect(harness.evalString("s.typeName") == "HSMPCSession")
            #expect(!harness.hasException)
        }

        // MultipeerConnectivity raises an uncatchable exception for either of these
        @Test("A serviceType or displayName MultipeerConnectivity would reject does not crash session()")
        func testBadNamesDoNotCrash() {
            let harness = JSTestHarness()
            harness.loadModule(HSMultipeerModule.self, as: "multipeer")
            harness.eval("var a = hs.multipeer.session({ serviceType: 'INVALID SERVICE TYPE!!', displayName: 'x'.repeat(200) })")
            #expect(harness.evalString("a.toString()") == "<HSMPCSession: \(String(repeating: "x", count: 63)), stopped>")
            harness.eval("var b = hs.multipeer.session({ serviceType: '', displayName: '' })")
            #expect(harness.evalString("b.toString()") == "<HSMPCSession: Mac, stopped>")
            #expect(!harness.hasException)
        }

        @Test("A service type is valid only as a Bonjour service name")
        func testServiceTypeValidation() {
            for good in ["voicekb-cs", "a", "abc123", "a-b-c", "x23456789012345", "9a"] {
                #expect(HSMPCSession.isValidServiceType(good), "\(good)")
            }
            for bad in ["", "x234567890123456", "Voicekb", "voice_kb", "voice kb", "-abc", "abc-", "a--b", "12345", "1-2", "caf\u{00E9}", "a.b"] {
                #expect(!HSMPCSession.isValidServiceType(bad), "\(bad)")
            }
        }

        @Test("A display name is clamped to 63 bytes of UTF-8 on a character boundary")
        func testPeerNameClamp() {
            #expect(HSMPCSession.clampPeerName("") == "Mac")
            #expect(HSMPCSession.clampPeerName("controller-MacA") == "controller-MacA")
            let exact = String(repeating: "a", count: 63)
            #expect(HSMPCSession.clampPeerName(exact) == exact)
            #expect(HSMPCSession.clampPeerName(exact + "b") == exact)
            // 3 bytes each: 21 fit, a 22nd would make 66
            #expect(HSMPCSession.clampPeerName(String(repeating: "\u{4E2D}", count: 30)) == String(repeating: "\u{4E2D}", count: 21))
            // 62 bytes, then a 4-byte character that does not fit
            #expect(HSMPCSession.clampPeerName(String(repeating: "a", count: 62) + "\u{1F600}") == String(repeating: "a", count: 62))
        }
    }

    // MARK: - Who a session pairs with

    @Suite("hs.multipeer pairing tests")
    struct HSMultipeerPairingTests {

        @Test("With no allowPeers any peer is acceptable; otherwise its name must begin with one of the prefixes")
        func testAllowPeers() {
            #expect(HSMPCSession.isAllowed(peerName: "anything", allowPeers: []))
            #expect(HSMPCSession.isAllowed(peerName: "target-MacB", allowPeers: ["target"]))
            #expect(HSMPCSession.isAllowed(peerName: "target-MacB", allowPeers: ["controller", "target"]))
            #expect(!HSMPCSession.isAllowed(peerName: "controller-MacA", allowPeers: ["target"]))
            #expect(!HSMPCSession.isAllowed(peerName: "my-target", allowPeers: ["target"]), "a prefix, not a substring")
            #expect(!HSMPCSession.isAllowed(peerName: "Target-MacB", allowPeers: ["target"]), "case matters")
            #expect(!HSMPCSession.isAllowed(peerName: "anything", allowPeers: [""]), "an empty prefix allows nobody")
        }

        @Test("Of two peers that find each other, exactly one invites: the one with the greater token")
        func testInviteTiebreak() {
            let low = "11111111-0000-0000-0000-000000000000"
            let high = "EEEEEEEE-0000-0000-0000-000000000000"
            #expect(HSMPCSession.invites(peerToken: low, peerName: "target", myToken: high, myName: "controller"))
            #expect(!HSMPCSession.invites(peerToken: high, peerName: "controller", myToken: low, myName: "target"))
            // Two Macs with the same display name still pair: the name plays no part
            #expect(HSMPCSession.invites(peerToken: low, peerName: "Mac", myToken: high, myName: "Mac"))
            #expect(!HSMPCSession.invites(peerToken: high, peerName: "Mac", myToken: low, myName: "Mac"))
        }

        @Test("A session never invites its own advertisement")
        func testNeverInvitesItself() {
            let token = "EEEEEEEE-0000-0000-0000-000000000000"
            #expect(!HSMPCSession.invites(peerToken: token, peerName: "controller", myToken: token, myName: "controller"))
            #expect(!HSMPCSession.invites(peerToken: token, peerName: "renamed", myToken: token, myName: "controller"))
            // An advertisement with no token is recognised as our own by its name, whatever the
            // comparison would say
            #expect(!HSMPCSession.invites(peerToken: nil, peerName: "Mac", myToken: "zzzz", myName: "Mac"))
            #expect(HSMPCSession.invites(peerToken: nil, peerName: "Mac", myToken: "zzzz", myName: "Other"))
        }

        @Test("A peer that advertised no token is compared by its name")
        func testTiebreakWithoutPeerToken() {
            #expect(HSMPCSession.invites(peerToken: nil, peerName: "AAAA-peer", myToken: "EEEE", myName: "me"))
            #expect(!HSMPCSession.invites(peerToken: nil, peerName: "zzz-peer", myToken: "EEEE", myName: "me"))
        }

        @Test("An invitation is accepted only with the shared context, from an allowed peer")
        func testInvitationAcceptance() {
            let (_, _, session) = makeOfflineSession(["displayName": "controller-test", "context": "secret-v1", "allowPeers": ["target"]])
            let transport = FakeTransport()
            let context = Data("secret-v1".utf8)

            func answer(from name: String, context: Data?) -> (accepted: Bool, joined: Bool)? {
                var result: (Bool, Bool)?
                session.advertiser(transport.advertiser, didReceiveInvitationFromPeer: MCPeerID(displayName: name), withContext: context) { accepted, into in
                    result = (accepted, into != nil)
                }
                return result.map { (accepted: $0.0, joined: $0.1) }
            }

            let good = answer(from: "target-MacB", context: context)
            #expect(good?.accepted == true)
            #expect(good?.joined == true, "an accepted peer joins the session")

            let wrongContext = answer(from: "target-MacB", context: Data("secret-v2".utf8))
            #expect(wrongContext?.accepted == false)
            #expect(wrongContext?.joined == false)
            #expect(answer(from: "target-MacB", context: nil)?.accepted == false)
            #expect(answer(from: "controller-other", context: context)?.accepted == false, "right context, but not a peer we pair with")
        }
    }

    // MARK: - Reports to JavaScript

    @Suite("hs.multipeer callback tests", .serialized)
    struct HSMultipeerCallbackTests {

        @Test("Peer state changes and received payloads reach onPeer and onReceive")
        func testReportsReachCallbacks() async {
            let (harness, _, session) = makeOfflineSession()
            let transport = FakeTransport()
            harness.eval("""
                var peerEvents = [], received = [];
                s.onPeer((peer, state) => peerEvents.push(peer + ' ' + state));
                s.onReceive((b64, peer) => received.push(peer + ' ' + b64));
            """)
            let peer = MCPeerID(displayName: "controller-MacA")
            session.session(transport.session, peer: peer, didChange: .connecting)
            session.session(transport.session, peer: peer, didChange: .connected)
            session.session(transport.session, didReceive: Data("hello".utf8), fromPeer: peer)
            session.session(transport.session, peer: peer, didChange: .notConnected)

            let delivered = await harness.waitForAsync(timeout: 5.0) {
                harness.evalInt("peerEvents.length") == 3 && harness.evalInt("received.length") == 1
            }
            #expect(delivered)
            #expect(harness.eval("peerEvents") as? [String] == ["controller-MacA connecting", "controller-MacA connected", "controller-MacA disconnected"])
            #expect(harness.eval("received") as? [String] == ["controller-MacA aGVsbG8="])
            #expect(!harness.hasException)
        }

        // The session is a mesh: a peer of our counterpart's becomes our peer too, allowed or not.
        @Test("A payload from a peer outside allowPeers is not delivered")
        func testMeshPeerPayloadIsDropped() async {
            let (harness, _, session) = makeOfflineSession(["displayName": "target-test", "allowPeers": ["controller"]])
            let transport = FakeTransport()
            harness.eval("var received = []; s.onReceive((b64, peer) => received.push(peer))")

            session.session(transport.session, didReceive: Data("stale".utf8), fromPeer: MCPeerID(displayName: "target-old-session"))
            session.session(transport.session, didReceive: Data("live".utf8), fromPeer: MCPeerID(displayName: "controller-MacA"))
            let delivered = await harness.waitForAsync(timeout: 5.0) { harness.evalInt("received.length") ?? 0 > 0 }
            #expect(delivered, "the allowed peer's payload must arrive")
            await settle()
            #expect(harness.eval("received") as? [String] == ["controller-MacA"])
        }

        @Test("A stopped session never calls back, whatever MultipeerConnectivity still reports to it")
        func testStoppedSessionIsSilent() async {
            let (harness, module, session) = makeOfflineSession()
            let control = module.makeSession(["displayName": "target-control"], usesNetwork: false)
            harness.context.setObject(control, forKeyedSubscript: "control" as NSString)
            let transport = FakeTransport()
            harness.eval("""
                var calls = [], controlCalls = 0;
                s.onPeer((peer, state) => calls.push('peer ' + state));
                s.onReceive((b64, peer) => calls.push('receive'));
                control.onReceive(() => { controlCalls++ });
                s.start();
            """)
            let peer = MCPeerID(displayName: "controller-MacA")
            session.session(transport.session, peer: peer, didChange: .connected)
            let live = await harness.waitForAsync(timeout: 5.0) { harness.evalInt("calls.length") == 1 }
            #expect(live, "a started session reports")

            harness.eval("s.stop()")
            session.session(transport.session, didReceive: Data("late".utf8), fromPeer: peer)
            session.session(transport.session, peer: peer, didChange: .notConnected)
            // The same reports reach a session that was not stopped, so they would have arrived by now
            control.session(transport.session, didReceive: Data("late".utf8), fromPeer: peer)
            let controlHeard = await harness.waitForAsync(timeout: 5.0) { harness.evalInt("controlCalls") == 1 }
            #expect(controlHeard)
            await settle()
            #expect(harness.eval("calls") as? [String] == ["peer connected"], "a stopped session must stay silent")
            #expect(!harness.hasException)
        }

        @Test("reset() keeps a started session started, with its callbacks")
        func testResetKeepsCallbacks() async {
            let (harness, _, session) = makeOfflineSession()
            let transport = FakeTransport()
            harness.eval("var calls = 0; s.onReceive(() => { calls++ }); s.start(); s.reset();")
            #expect(harness.evalString("s.toString()") == "<HSMPCSession: target-test, started>")
            session.session(transport.session, didReceive: Data("x".utf8), fromPeer: MCPeerID(displayName: "controller-MacA"))
            let delivered = await harness.waitForAsync(timeout: 5.0) { harness.evalInt("calls") == 1 }
            #expect(delivered)
            harness.eval("s.stop()")
            #expect(harness.evalString("s.toString()") == "<HSMPCSession: target-test, stopped>")
        }
    }

    // MARK: - Object lifetime

    @Suite("hs.multipeer object lifetime tests", .serialized)
    struct HSMultipeerLifetimeTests {

        @Test("A started session the caller didn't keep still reports after garbage collection")
        func testStartedSessionSurvivesGC() async {
            let harness = JSTestHarness()
            let module = HSMultipeerModule(engineID: UUID())
            harness.loadModule(module, as: "multipeer")
            let transport = FakeTransport()
            weak var session: HSMPCSession?
            harness.eval("var received = []")
            autoreleasepool {
                let made = module.makeSession(["displayName": "target-test"], usesNetwork: false)
                session = made
                harness.context.setObject(made, forKeyedSubscript: "s" as NSString)
                // `void` so the script's completion value doesn't pin the session's wrapper
                _ = harness.eval("void s.onReceive((b64, peer) => received.push(peer)).start(); s = null; void 0")
            }
            #expect(!harness.hasException)
            harness.collectGarbage()

            #expect(session != nil, "a started session must stay alive")
            session?.session(transport.session, didReceive: Data("x".utf8), fromPeer: MCPeerID(displayName: "controller-MacA"))
            let delivered = await harness.waitForAsync(timeout: 5.0) { harness.evalInt("received.length") == 1 }
            #expect(delivered, "An unreferenced started session must keep its callback")
        }

        @Test("A stopped session the caller didn't keep is garbage collected")
        func testStoppedSessionIsCollected() {
            let harness = JSTestHarness()
            let module = HSMultipeerModule(engineID: UUID())
            harness.loadModule(module, as: "multipeer")
            weak var session: HSMPCSession?
            autoreleasepool {
                let made = module.makeSession(["displayName": "target-test"], usesNetwork: false)
                session = made
                harness.context.setObject(made, forKeyedSubscript: "s" as NSString)
                _ = harness.eval("s.onPeer(function() {}).onReceive(function() {}); s.start(); s.reset(); s.stop(); s = null; void 0")
            }
            #expect(session != nil)
            harness.collectGarbage()
            #expect(session == nil, "A stopped session must not be kept alive")
        }

        @Test("A started session is released after shutdown")
        func testSessionDoesNotLeakAfterReload() {
            let tracker = WeakLeakTracker()
            autoreleasepool {
                let harness = JSTestHarness()
                let module = HSMultipeerModule(engineID: UUID())
                harness.loadModule(module, as: "multipeer")
                let session = module.makeSession(["displayName": "target-test", "allowPeers": ["controller"]], usesNetwork: false)
                harness.context.setObject(session, forKeyedSubscript: "s" as NSString)
                // The callbacks refer to their own session, as a script's usually do
                harness.eval("""
                    (function(session) {
                        session.onPeer(function(peer, state) { session.peers })
                        session.onReceive(function(b64, peer) { session.send(b64) })
                        session.start()
                        session.send('aGVsbG8=', { reliable: false })
                    })(s)
                """)
                #expect(session.toString() == "<HSMPCSession: target-test, started>")
                tracker.track(session)
                harness.eval("s = null")
                harness.shutdownForLeakTest()
            }
            tracker.assertNoLeaks()
        }

        @Test("Module shutdown stops a started session")
        func testShutdownStopsSessions() {
            let (harness, module, _) = makeOfflineSession()
            harness.eval("s.start()")
            #expect(harness.evalString("s.toString()") == "<HSMPCSession: target-test, started>")
            module.shutdown()
            #expect(harness.evalString("s.toString()") == "<HSMPCSession: target-test, stopped>")
        }
    }

    // MARK: - With real advertising and browsing

    // Not run by default: start() advertises and browses on the local network, which can raise
    // the Local Network permission prompt.
    @Suite("hs.multipeer tests that advertise and browse",
           .enabled(if: multipeerLiveTestsEnabled(), "advertises on the local network: set HS2_MULTIPEER_LIVE_TESTS to run"))
    struct HSMultipeerLiveTests {

        @Test("start() then stop() does not throw")
        func testStartStop() {
            let harness = JSTestHarness()
            harness.loadModule(HSMultipeerModule.self, as: "multipeer")
            harness.eval("var s = hs.multipeer.session({ displayName: 'TestMac', serviceType: 'hs2-test' }); s.start(); s.reset(); s.stop();")
            harness.expectTrue("s.peers.length === 0")
            #expect(!harness.hasException)
        }
    }
}

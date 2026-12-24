//
//  HSLoginKeychainTests.swift
//  Hammerspoon 2Tests
//
//  Fork-only. Tests for hs.loginkeychain.
//
//  All but the last test run against a fake in place of the Security framework: the keychain of
//  whoever runs the tests is never touched. The last one does use the real login keychain, on an
//  account name it invents, and only runs when asked to (see `liveKeychainTestsEnabled`).
//

import Testing
import JavaScriptCore
import Foundation
import Security
@testable import Hammerspoon_2

/// The service the fleet's existing items are stored under. If this stops being the app's bundle
/// identifier, the module no longer finds them, and they need a migration.
private let expectedService = "net.tenshu.Hammerspoon-2"

/// Stands in for the Security framework's SecItem calls on the login keychain.
///
/// Like the real thing, it finds an item only by the query of the keychain it is in: a query that
/// carries anything but class, service and account (and what to return) is one for some other
/// keychain, and matches nothing here.
private final class FakeLoginKeychainItems: HSLoginKeychainItems {
    enum Call: String { case add, update, find, copy, delete }

    struct Record {
        let call: Call
        let query: [String: Any]
        let changes: [String: Any]?
    }

    private(set) var records: [Record] = []
    /// Item data by service and account
    private(set) var stored: [[String]: Data] = [:]
    /// A status to answer a kind of call with, in place of doing it
    var failures: [Call: OSStatus] = [:]

    var calls: [Call] { records.map(\.call) }

    func seed(service: String, account: String, data: Data) {
        stored[[service, account]] = data
    }

    private static let identifyingKeys: Set<String> = [kSecClass as String, kSecAttrService as String, kSecAttrAccount as String]
    private static let returnKeys: Set<String> = [kSecReturnData as String, kSecMatchLimit as String, kSecValueData as String]

    /// The item a query is for, or nil if it is not a query for an item in the login keychain
    private func key(_ query: [String: Any]) -> [String]? {
        guard Set(query.keys).subtracting(Self.returnKeys) == Self.identifyingKeys,
              query[kSecClass as String] as? String == kSecClassGenericPassword as String,
              let service = query[kSecAttrService as String] as? String,
              let account = query[kSecAttrAccount as String] as? String else { return nil }
        return [service, account]
    }

    private func record(_ call: Call, _ query: [String: Any], _ changes: [String: Any]? = nil) -> OSStatus? {
        records.append(Record(call: call, query: query, changes: changes))
        return failures[call]
    }

    func add(_ attributes: [String: Any]) -> OSStatus {
        if let failure = record(.add, attributes) { return failure }
        guard let key = key(attributes), let data = attributes[kSecValueData as String] as? Data else { return errSecParam }
        guard stored[key] == nil else { return errSecDuplicateItem }
        stored[key] = data
        return errSecSuccess
    }

    func update(_ query: [String: Any], _ changes: [String: Any]) -> OSStatus {
        if let failure = record(.update, query, changes) { return failure }
        guard let key = key(query), stored[key] != nil else { return errSecItemNotFound }
        guard let data = changes[kSecValueData as String] as? Data else { return errSecParam }
        stored[key] = data
        return errSecSuccess
    }

    func find(_ query: [String: Any]) -> OSStatus {
        if let failure = record(.find, query) { return failure }
        guard let key = key(query), stored[key] != nil else { return errSecItemNotFound }
        return errSecSuccess
    }

    func copy(_ query: [String: Any]) -> (status: OSStatus, result: Any?) {
        if let failure = record(.copy, query) { return (failure, nil) }
        guard let key = key(query), let data = stored[key] else { return (errSecItemNotFound, nil) }
        return (errSecSuccess, query[kSecReturnData as String] as? Bool == true ? data : nil)
    }

    func delete(_ query: [String: Any]) -> OSStatus {
        if let failure = record(.delete, query) { return failure }
        guard let key = key(query), stored.removeValue(forKey: key) != nil else { return errSecItemNotFound }
        return errSecSuccess
    }
}

/// xcodebuild passes only `TEST_RUNNER_`-prefixed variables to the test host, so this is never
/// set by accident: run with `TEST_RUNNER_HS_LOGIN_KEYCHAIN_LIVE=1` to use the real keychain.
private nonisolated func liveKeychainTestsEnabled() -> Bool {
    ProcessInfo.processInfo.environment["HS_LOGIN_KEYCHAIN_LIVE"] == "1"
}

@Suite("hs.loginkeychain")
@MainActor
struct HSLoginKeychainTests {
    private func makeHarness() -> (harness: JSTestHarness, module: HSLoginKeychainModule, items: FakeLoginKeychainItems) {
        let items = FakeLoginKeychainItems()
        let module = HSLoginKeychainModule(engineID: UUID(), items: items)
        let harness = JSTestHarness()
        harness.loadModule(module, as: "loginkeychain")
        return (harness, module, items)
    }

    /// What identifies an account's item: what the module this one replaces put in every query
    private func identity(_ account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: expectedService,
            kSecAttrAccount as String: account,
        ]
    }

    private func expectQuery(_ actual: [String: Any]?, _ expected: [String: Any],
                             sourceLocation: SourceLocation = #_sourceLocation) {
        #expect(actual.map { $0 as NSDictionary } == expected as NSDictionary, sourceLocation: sourceLocation)
    }

    @Test("hs.loginkeychain is registered on the module root, without the list() nothing used")
    func testRegistered() {
        let harness = JSTestHarness()
        harness.loadModuleRoot()
        for member in ["get", "set", "has", "delete"] {
            #expect(harness.evalTypeOf("hs.loginkeychain.\(member)") == "function", "hs.loginkeychain.\(member)")
        }
        #expect(harness.evalTypeOf("hs.loginkeychain.list") == "undefined")
        #expect(harness.evalString("String(hs.loginkeychain)") == "hs.loginkeychain")
        #expect(!harness.hasException)
    }

    @Test("The service is the app's bundle identifier, which every existing item is stored under")
    func testService() {
        #expect(HSLoginKeychainModule.service == expectedService)
    }

    @Test("set() updates the item, and adds it only when there is none")
    func testSetQueries() {
        let (_, module, items) = makeHarness()

        #expect(module.set("wifi", "first"))
        #expect(items.calls == [.update, .add])
        expectQuery(items.records.first?.query, identity("wifi"))
        expectQuery(items.records.first?.changes, [kSecValueData as String: Data("first".utf8)])
        var added = identity("wifi")
        added[kSecValueData as String] = Data("first".utf8)
        expectQuery(items.records.last?.query, added)

        #expect(module.set("wifi", "second"))
        #expect(items.calls == [.update, .add, .update])
        expectQuery(items.records.last?.query, identity("wifi"))
        expectQuery(items.records.last?.changes, [kSecValueData as String: Data("second".utf8)])
        #expect(items.stored == [[expectedService, "wifi"]: Data("second".utf8)])
    }

    @Test("get() asks for one item's data, has() asks for no data, delete() names the one item")
    func testReadAndDeleteQueries() {
        let (_, module, items) = makeHarness()
        items.seed(service: expectedService, account: "wifi", data: Data("s3cret".utf8))

        #expect(module.get("wifi") == "s3cret")
        var read = identity("wifi")
        read[kSecReturnData as String] = true
        read[kSecMatchLimit as String] = kSecMatchLimitOne
        expectQuery(items.records.last?.query, read)

        #expect(module.has("wifi"))
        var exists = identity("wifi")
        exists[kSecMatchLimit as String] = kSecMatchLimitOne
        expectQuery(items.records.last?.query, exists)

        #expect(module.delete("wifi"))
        expectQuery(items.records.last?.query, identity("wifi"))
        #expect(items.calls == [.copy, .find, .delete])
        #expect(items.stored.isEmpty)
    }

    @Test("An item that is already in the login keychain is found as it is")
    func testFindsExistingItem() {
        let (harness, _, items) = makeHarness()
        items.seed(service: expectedService, account: "unlock_password", data: Data("pä55 wörd".utf8))
        items.seed(service: "com.example.other", account: "theirs", data: Data("not ours".utf8))

        harness.expectTrue("hs.loginkeychain.has('unlock_password') === true")
        #expect(harness.evalString("hs.loginkeychain.get('unlock_password')") == "pä55 wörd")
        // Another program's item under the same account name is not ours to see
        harness.expectTrue("hs.loginkeychain.has('theirs') === false")
        harness.expectTrue("hs.loginkeychain.get('theirs') === null")
        #expect(!harness.hasException)
    }

    @Test("set, get, has and delete round-trip from JavaScript")
    func testRoundTrip() {
        let (harness, _, items) = makeHarness()
        harness.expectTrue("hs.loginkeychain.has('psk') === false")
        harness.expectTrue("hs.loginkeychain.get('psk') === null")
        harness.expectTrue("hs.loginkeychain.delete('psk') === false")

        harness.expectTrue("hs.loginkeychain.set('psk', 'one') === true")
        harness.expectTrue("hs.loginkeychain.has('psk') === true")
        harness.expectTrue("hs.loginkeychain.get('psk') === 'one'")
        harness.expectTrue("hs.loginkeychain.set('psk', 'two — 二') === true")
        harness.expectTrue("hs.loginkeychain.get('psk') === 'two — 二'")
        harness.expectTrue("hs.loginkeychain.set('other', '') === true")
        harness.expectTrue("hs.loginkeychain.get('other') === ''")
        #expect(items.stored.count == 2)

        harness.expectTrue("hs.loginkeychain.delete('psk') === true")
        harness.expectTrue("hs.loginkeychain.delete('psk') === false")
        harness.expectTrue("hs.loginkeychain.has('psk') === false")
        harness.expectTrue("hs.loginkeychain.get('psk') === null")
        harness.expectTrue("hs.loginkeychain.get('other') === ''")
        #expect(!harness.hasException)
    }

    @Test("A keychain error is reported as false or null, never thrown")
    func testFailures() {
        let (harness, _, items) = makeHarness()
        items.seed(service: expectedService, account: "psk", data: Data("one".utf8))
        items.seed(service: expectedService, account: "binary", data: Data([0xff, 0xfe, 0x00]))

        // The keychain is locked, or the user refused access
        items.failures = [.update: errSecInteractionNotAllowed, .copy: errSecAuthFailed,
                          .find: errSecAuthFailed, .delete: errSecAuthFailed]
        harness.expectTrue("hs.loginkeychain.set('psk', 'two') === false")
        // An update that failed for any reason but "no such item" must not go on to add one
        #expect(items.calls == [.update])
        harness.expectTrue("hs.loginkeychain.get('psk') === null")
        harness.expectTrue("hs.loginkeychain.has('psk') === false")
        harness.expectTrue("hs.loginkeychain.delete('psk') === false")
        #expect(items.stored[[expectedService, "psk"]] == Data("one".utf8))

        items.failures = [.add: errSecNotAvailable]
        harness.expectTrue("hs.loginkeychain.set('new', 'x') === false")

        // Data that is not UTF-8 is not a string this module stored
        items.failures = [:]
        harness.expectTrue("hs.loginkeychain.has('binary') === true")
        harness.expectTrue("hs.loginkeychain.get('binary') === null")
        #expect(!harness.hasException)
    }

    @Test("The real login keychain stores, replaces, finds and deletes an item",
          .enabled(if: liveKeychainTestsEnabled(), "Uses the real login keychain: set TEST_RUNNER_HS_LOGIN_KEYCHAIN_LIVE=1 to run it"))
    func testRealKeychain() {
        // Only ever an account this run invents. It is deleted whatever happens below.
        let account = "hs2-test-\(UUID().uuidString)"
        let module = HSLoginKeychainModule(engineID: UUID())
        defer { _ = module.delete(account) }

        #expect(!module.has(account))
        #expect(module.get(account) == nil)
        #expect(module.set(account, "first"))
        #expect(module.has(account))
        #expect(module.get(account) == "first")
        #expect(module.set(account, "second — 二"))
        #expect(module.get(account) == "second — 二")
        #expect(module.delete(account))
        #expect(!module.has(account))
        #expect(!module.delete(account))
    }
}

//
//  HSLoginKeychainModule.swift
//  Hammerspoon 2
//
//  Fork-only module.
//
//  Secrets by account name in the login keychain: generic-password items whose service is this
//  app's bundle identifier. It is the store this fork has always used, so the items its Macs
//  already hold are found as they are.
//
//  Upstream's `hs.keychain` is a different store. It keeps its items in the data protection
//  keychain, under an access group that needs a `keychain-access-groups` entitlement, and its
//  reads are asynchronous. Neither module sees the other's items.
//

import Foundation
import JavaScriptCore
import Security

/// Store short secrets in the login keychain, by account name.
///
/// Every item is a generic password whose service is Hammerspoon's bundle identifier, so an
/// account name only has to be unique among Hammerspoon's own items. Calls are synchronous and
/// report failure through their return value; nothing here throws.
///
/// ```js
/// hs.loginkeychain.set("webhook_psk", "my-secret")
/// const psk = hs.loginkeychain.get("webhook_psk")   // "my-secret", or null if there is none
/// ```
///
/// The same items can be written from Terminal:
/// `security add-generic-password -U -s <bundle identifier> -a <account> -w <secret>`. macOS asks
/// before it lets Hammerspoon read an item that another program created.
///
/// This is not `hs.keychain`, which keeps its items in the data protection keychain and reads
/// them asynchronously. An item stored through one module is not visible through the other.
@objc protocol HSLoginKeychainModuleAPI: JSExport {
    /// Store a secret under an account name, replacing the one already there.
    /// - Parameters:
    ///   - account: The account name to store the secret under
    ///   - value: The secret
    /// - Returns: `true` if the secret was stored
    /// - Example:
    /// ```js
    /// hs.loginkeychain.set("webhook_psk", "my-secret")
    /// ```
    @objc func set(_ account: String, _ value: String) -> Bool

    /// Read the secret stored under an account name.
    /// - Parameter account: The account name
    /// - Returns: The secret, or `null` if there is none or it could not be read
    /// - Example:
    /// ```js
    /// const psk = hs.loginkeychain.get("webhook_psk")
    /// ```
    @objc func get(_ account: String) -> String?

    /// Check whether a secret is stored under an account name, without reading it.
    /// - Parameter account: The account name
    /// - Returns: `true` if there is one
    /// - Example:
    /// ```js
    /// if (!hs.loginkeychain.has("webhook_psk")) console.log("No key yet")
    /// ```
    @objc func has(_ account: String) -> Bool

    /// Delete the secret stored under an account name.
    /// - Parameter account: The account name
    /// - Returns: `true` if a secret was deleted, `false` if there was none or it could not be deleted
    /// - Example:
    /// ```js
    /// hs.loginkeychain.delete("webhook_psk")
    /// ```
    @objc func delete(_ account: String) -> Bool
}

/// The Security calls the module makes. Tests put a fake behind this, so that they never touch
/// the keychain of whoever runs them.
protocol HSLoginKeychainItems {
    /// `SecItemAdd`
    func add(_ attributes: [String: Any]) -> OSStatus
    /// `SecItemUpdate`
    func update(_ query: [String: Any], _ changes: [String: Any]) -> OSStatus
    /// `SecItemCopyMatching`, asking for nothing back: whether an item matches
    func find(_ query: [String: Any]) -> OSStatus
    /// `SecItemCopyMatching`, returning what the query asks for
    func copy(_ query: [String: Any]) -> (status: OSStatus, result: Any?)
    /// `SecItemDelete`
    func delete(_ query: [String: Any]) -> OSStatus
}

/// The real keychain
struct HSSecurityLoginKeychainItems: HSLoginKeychainItems {
    func add(_ attributes: [String: Any]) -> OSStatus {
        SecItemAdd(attributes as CFDictionary, nil)
    }

    func update(_ query: [String: Any], _ changes: [String: Any]) -> OSStatus {
        SecItemUpdate(query as CFDictionary, changes as CFDictionary)
    }

    func find(_ query: [String: Any]) -> OSStatus {
        SecItemCopyMatching(query as CFDictionary, nil)
    }

    func copy(_ query: [String: Any]) -> (status: OSStatus, result: Any?) {
        var result: CFTypeRef?
        let status = unsafe SecItemCopyMatching(query as CFDictionary, &result)
        return (status, result)
    }

    func delete(_ query: [String: Any]) -> OSStatus {
        SecItemDelete(query as CFDictionary)
    }
}

@_documentation(visibility: private)
@MainActor
@objc class HSLoginKeychainModule: NSObject, HSModuleAPI, HSLoginKeychainModuleAPI {
    var moduleName = "hs.loginkeychain"
    let engineID: UUID
    private let items: any HSLoginKeychainItems

    /// The service every item is stored under
    static var service: String {
        Bundle.main.bundleIdentifier ?? "net.tenshu.Hammerspoon-2"
    }

    required convenience init(engineID: UUID) {
        self.init(engineID: engineID, items: HSSecurityLoginKeychainItems())
    }

    init(engineID: UUID, items: any HSLoginKeychainItems) {
        self.engineID = engineID
        self.items = items
        super.init()
        AKGarbage("Init of \(moduleName): \(engineID)")
    }

    isolated deinit {
        AKGarbage("Deinit of \(moduleName): \(engineID)")
    }

    func shutdown() {}

    @objc func toString() -> String { moduleName }

    /// What identifies an account's item. Nothing may be added to this: an item is found only by
    /// a query for the keychain it is in, and `kSecUseDataProtectionKeychain` or an access group
    /// here would look in a different one, where none of the existing items are.
    private func query(for account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.service,
            kSecAttrAccount as String: account,
        ]
    }

    // MARK: - API

    @objc func set(_ account: String, _ value: String) -> Bool {
        let data = Data(value.utf8)
        let query = query(for: account)
        let updateStatus = items.update(query, [kSecValueData as String: data])
        if updateStatus == errSecSuccess { return true }
        guard updateStatus == errSecItemNotFound else {
            AKError("hs.loginkeychain.set: SecItemUpdate failed for '\(account)': OSStatus \(updateStatus)")
            return false
        }
        var attributes = query
        attributes[kSecValueData as String] = data
        let addStatus = items.add(attributes)
        if addStatus == errSecSuccess { return true }
        AKError("hs.loginkeychain.set: SecItemAdd failed for '\(account)': OSStatus \(addStatus)")
        return false
    }

    @objc func get(_ account: String) -> String? {
        var query = query(for: account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        let (status, result) = items.copy(query)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else {
            AKError("hs.loginkeychain.get: SecItemCopyMatching failed for '\(account)': OSStatus \(status)")
            return nil
        }
        guard let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    @objc func has(_ account: String) -> Bool {
        var query = query(for: account)
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        return items.find(query) == errSecSuccess
    }

    @objc func delete(_ account: String) -> Bool {
        let status = items.delete(query(for: account))
        if status == errSecSuccess { return true }
        if status != errSecItemNotFound {
            AKError("hs.loginkeychain.delete: SecItemDelete failed for '\(account)': OSStatus \(status)")
        }
        return false
    }
}

// MARK: - Registration

/// SKIP_DOCS
@objc protocol ModuleRootLoginKeychainAPI: JSExport {
    @objc var loginkeychain: HSLoginKeychainModule { get }
}

extension ModuleRoot: ModuleRootLoginKeychainAPI {
    @objc var loginkeychain: HSLoginKeychainModule {
        getOrCreate(name: "loginkeychain", type: HSLoginKeychainModule.self)
    }
}

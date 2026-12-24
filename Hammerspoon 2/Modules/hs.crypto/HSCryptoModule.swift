//
//  HSCryptoModule.swift
//  Hammerspoon 2
//
//  Fork-only module.
//
//  AES-256-GCM through CryptoKit, for sealed payloads exchanged with an Android peer that uses
//  `Cipher.getInstance("AES/GCM/NoPadding")`: the key is the SHA-256 of a passphrase, and the
//  ciphertext carries its 16-byte tag at the end.
//
//  Every byte string crosses the bridge as base64, which is what those payloads already use.
//

import CryptoKit
import Foundation
import JavaScriptCore

/// Encrypt and decrypt with AES-256-GCM, and derive a key from a passphrase.
///
/// Keys, nonces and ciphertexts are base64 strings. A ciphertext is the encrypted bytes followed
/// by the 16-byte authentication tag, the layout Android's `AES/GCM/NoPadding` cipher produces.
///
/// ```js
/// const keyB64 = hs.crypto.sha256B64("my-passphrase")
/// const sealed = hs.crypto.aesGcmEncryptB64({ keyB64, nonceB64, plaintext: "hi" })
/// const plain = hs.crypto.aesGcmDecryptB64({ keyB64, nonceB64, ciphertextB64: sealed.ciphertextB64 })
/// ```
///
/// Upstream's `hs.hashing` covers digests and HMACs; this module adds the cipher.
@objc protocol HSCryptoModuleAPI: JSExport {
    /// Encrypt a string with AES-256-GCM.
    /// - Parameter opts: {{keyB64: string, nonceB64: string, plaintext: string}} The key (32 bytes, as base64), the nonce (12 bytes, as base64; never use one twice with the same key) and the UTF-8 string to encrypt
    /// - Returns: {{nonceB64: string, ciphertextB64: string} | null} The nonce and the ciphertext with its 16-byte tag appended, both as base64, or `null` if the key or the nonce is not valid
    /// - Example:
    /// ```js
    /// const { ciphertextB64 } = hs.crypto.aesGcmEncryptB64({ keyB64, nonceB64, plaintext: "hi" })
    /// ```
    @objc func aesGcmEncryptB64(_ opts: JSValue) -> [String: String]?

    /// Authenticate and decrypt an AES-256-GCM ciphertext.
    ///
    /// Reads what `aesGcmEncryptB64` and Android's `AES/GCM/NoPadding` cipher write: the
    /// encrypted bytes followed by the 16-byte tag.
    /// - Parameter opts: {{keyB64: string, nonceB64: string, ciphertextB64: string}} The key (32 bytes, as base64), the nonce (12 bytes, as base64) and the ciphertext with its tag, as base64
    /// - Returns: The decrypted UTF-8 string, or `null` if authentication failed (a wrong key, a changed ciphertext) or an input is not valid
    /// - Example:
    /// ```js
    /// const plain = hs.crypto.aesGcmDecryptB64({ keyB64, nonceB64, ciphertextB64 })
    /// if (plain === null) console.log("Not authentic")
    /// ```
    @objc func aesGcmDecryptB64(_ opts: JSValue) -> String?

    /// Hash a string with SHA-256 and return the digest as base64.
    ///
    /// This derives a 32-byte key from a passphrase the way Android's
    /// `MessageDigest.getInstance("SHA-256").digest(passphrase.toByteArray())` does.
    /// - Parameter input: The string to hash, as UTF-8
    /// - Returns: The 32-byte digest, as base64
    /// - Example:
    /// ```js
    /// const keyB64 = hs.crypto.sha256B64("my-passphrase")
    /// ```
    @objc func sha256B64(_ input: String) -> String
}

@_documentation(visibility: private)
@MainActor
@objc class HSCryptoModule: NSObject, HSModuleAPI, HSCryptoModuleAPI {
    var moduleName = "hs.crypto"
    let engineID: UUID

    private static let keyLength = 32
    private static let nonceLength = 12
    private static let tagLength = 16

    required init(engineID: UUID) {
        self.engineID = engineID
        super.init()
        AKGarbage("Init of \(moduleName): \(engineID)")
    }

    isolated deinit {
        AKGarbage("Deinit of \(moduleName): \(engineID)")
    }

    func shutdown() {}

    @objc func toString() -> String { moduleName }

    @objc func aesGcmEncryptB64(_ opts: JSValue) -> [String: String]? {
        guard opts.isObject,
              let keyB64 = opts.objectForKeyedSubscript("keyB64")?.toString(),
              let nonceB64 = opts.objectForKeyedSubscript("nonceB64")?.toString(),
              let plaintext = opts.objectForKeyedSubscript("plaintext")?.toString() else {
            AKError("hs.crypto.aesGcmEncryptB64: missing opts.keyB64 / opts.nonceB64 / opts.plaintext")
            return nil
        }
        guard let keyData = Data(base64Encoded: keyB64), keyData.count == Self.keyLength else {
            AKError("hs.crypto.aesGcmEncryptB64: bad keyB64 (must be 32 bytes after decode)")
            return nil
        }
        guard let nonceData = Data(base64Encoded: nonceB64), nonceData.count == Self.nonceLength else {
            AKError("hs.crypto.aesGcmEncryptB64: bad nonceB64 (must be 12 bytes after decode)")
            return nil
        }
        do {
            let nonce = try AES.GCM.Nonce(data: nonceData)
            let box = try AES.GCM.seal(Data(plaintext.utf8), using: SymmetricKey(data: keyData), nonce: nonce)
            // ciphertext || tag, as Android's Cipher.doFinal returns it
            var combined = box.ciphertext
            combined.append(box.tag)
            return [
                "nonceB64": nonceData.base64EncodedString(),
                "ciphertextB64": combined.base64EncodedString(),
            ]
        } catch {
            AKError("hs.crypto.aesGcmEncryptB64: seal failed: \(error)")
            return nil
        }
    }

    @objc func aesGcmDecryptB64(_ opts: JSValue) -> String? {
        guard opts.isObject,
              let keyB64 = opts.objectForKeyedSubscript("keyB64")?.toString(),
              let nonceB64 = opts.objectForKeyedSubscript("nonceB64")?.toString(),
              let ciphertextB64 = opts.objectForKeyedSubscript("ciphertextB64")?.toString() else {
            return nil
        }
        guard let keyData = Data(base64Encoded: keyB64), keyData.count == Self.keyLength else { return nil }
        guard let nonceData = Data(base64Encoded: nonceB64), nonceData.count == Self.nonceLength else { return nil }
        guard let combined = Data(base64Encoded: ciphertextB64), combined.count >= Self.tagLength else { return nil }
        let tag = combined.suffix(Self.tagLength)
        let cipher = combined.prefix(combined.count - Self.tagLength)
        do {
            let nonce = try AES.GCM.Nonce(data: nonceData)
            let box = try AES.GCM.SealedBox(nonce: nonce, ciphertext: cipher, tag: tag)
            let plaintext = try AES.GCM.open(box, using: SymmetricKey(data: keyData))
            return String(data: plaintext, encoding: .utf8)
        } catch {
            // A wrong key, a changed ciphertext or tag: all of them are "not authentic", in silence
            return nil
        }
    }

    @objc func sha256B64(_ input: String) -> String {
        Data(SHA256.hash(data: Data(input.utf8))).base64EncodedString()
    }
}

// MARK: - Registration

/// SKIP_DOCS
@objc protocol ModuleRootCryptoAPI: JSExport {
    @objc var crypto: HSCryptoModule { get }
}

extension ModuleRoot: ModuleRootCryptoAPI {
    @objc var crypto: HSCryptoModule { getOrCreate(name: "crypto", type: HSCryptoModule.self) }
}

//
//  HSCryptoTests.swift
//  Hammerspoon 2Tests
//
//  Fork-only. Tests for hs.crypto.
//
//  The expected ciphertexts and digests were not made by the code under test: the first two are
//  test cases 13 and 14 of the GCM specification (McGrew and Viega), and the rest come from
//  OpenSSL (`aes-256-gcm` and `sha256` through Node's crypto module).
//

import Testing
import JavaScriptCore
import Foundation
@testable import Hammerspoon_2

@Suite("hs.crypto")
@MainActor
struct HSCryptoTests {
    private static let zeroKey = "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA="
    private static let zeroNonce = "AAAAAAAAAAAAAAAA"
    /// Bytes 0 to 31
    private static let key = "AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8="
    /// Bytes 100 to 111
    private static let nonce = "ZGVmZ2hpamtsbW5v"
    private static let plaintext = "crossmac: héllo, 世界 😀"
    /// `plaintext` under `key` and `nonce`: the encrypted bytes, then the 16-byte tag
    private static let ciphertext = "K2mxFQqEN/0EQjcrcwkGkm7i4rIdi2b+hyEz0HvqevT/Tyfm6mmfUGtAH5tL"

    private func makeHarness() -> JSTestHarness {
        let harness = JSTestHarness()
        harness.loadModule(HSCryptoModule.self, as: "crypto")
        harness.context.setObject(Self.key, forKeyedSubscript: "keyB64" as NSString)
        harness.context.setObject(Self.nonce, forKeyedSubscript: "nonceB64" as NSString)
        harness.context.setObject(Self.plaintext, forKeyedSubscript: "plaintext" as NSString)
        harness.context.setObject(Self.ciphertext, forKeyedSubscript: "ciphertextB64" as NSString)
        return harness
    }

    @Test("hs.crypto is registered on the module root")
    func testRegistered() {
        let harness = JSTestHarness()
        harness.loadModuleRoot()
        for member in ["sha256B64", "aesGcmEncryptB64", "aesGcmDecryptB64"] {
            #expect(harness.evalTypeOf("hs.crypto.\(member)") == "function", "hs.crypto.\(member)")
        }
        #expect(harness.evalString("String(hs.crypto)") == "hs.crypto")
        #expect(!harness.hasException)
    }

    @Test("sha256B64 gives the base64 of the SHA-256 of the string's UTF-8 bytes",
          arguments: [
            ("", "47DEQpj8HBSa+/TImW+5JCeuQeRkm5NMpJWZG3hSuFU="),
            ("abc", "ungWv48Bz+pBQUDeXa4iI7ADYaOWF3qctBD/YfIAFa0="),
            ("héllo 世界", "Qf3UliZQUH5TX95VqH34H52KfhLlZjrDASyqogQy9iE="),
          ])
    func testSha256B64(input: String, expected: String) {
        let harness = makeHarness()
        harness.context.setObject(input, forKeyedSubscript: "input" as NSString)
        #expect(harness.evalString("hs.crypto.sha256B64(input)") == expected)
        #expect(!harness.hasException)
    }

    @Test("Encrypting gives the specification's ciphertext and tag",
          arguments: [
            // GCM test case 13: nothing to encrypt, so the result is the tag alone
            ("", "Uw+K+8dFNrmpY7TxxMtziw=="),
            // GCM test case 14: one block of zero bytes
            (String(repeating: "\0", count: 16), "zqdAPU1ga24HTsXTuvOdGNDRyKeZmWvwJluYtdSKuRk="),
          ])
    func testEncryptSpecificationVectors(plaintext: String, expected: String) {
        let harness = makeHarness()
        harness.context.setObject(plaintext, forKeyedSubscript: "zeros" as NSString)
        harness.context.setObject(Self.zeroKey, forKeyedSubscript: "zeroKey" as NSString)
        harness.context.setObject(Self.zeroNonce, forKeyedSubscript: "zeroNonce" as NSString)
        harness.eval("var sealed = hs.crypto.aesGcmEncryptB64({ keyB64: zeroKey, nonceB64: zeroNonce, plaintext: zeros })")
        #expect(harness.evalString("sealed.ciphertextB64") == expected)
        #expect(harness.evalString("sealed.nonceB64") == Self.zeroNonce)
        harness.context.setObject(expected, forKeyedSubscript: "expected" as NSString)
        harness.expectTrue("hs.crypto.aesGcmDecryptB64({ keyB64: zeroKey, nonceB64: zeroNonce, ciphertextB64: expected }) === zeros")
        #expect(!harness.hasException)
    }

    @Test("Encrypting a Unicode string gives what OpenSSL gives: the encrypted UTF-8 bytes, then the tag")
    func testEncryptMatchesOpenSSL() {
        let harness = makeHarness()
        harness.eval("var sealed = hs.crypto.aesGcmEncryptB64({ keyB64, nonceB64, plaintext })")
        #expect(harness.evalString("sealed.ciphertextB64") == Self.ciphertext)
        #expect(harness.evalString("sealed.nonceB64") == Self.nonce)
        #expect(harness.evalString("JSON.stringify(Object.keys(sealed).sort())") == #"["ciphertextB64","nonceB64"]"#)
        #expect(!harness.hasException)
    }

    @Test("Decrypting reads what OpenSSL wrote")
    func testDecryptReadsOpenSSL() {
        let harness = makeHarness()
        #expect(harness.evalString("hs.crypto.aesGcmDecryptB64({ keyB64, nonceB64, ciphertextB64 })") == Self.plaintext)
        #expect(!harness.hasException)
    }

    @Test("A round trip returns the string that went in",
          arguments: ["", "x", "{\"type\":\"clip\",\"text\":\"line one\\nline two\"}", String(repeating: "长文本 🙂 ", count: 20_000)])
    func testRoundTrip(text: String) {
        let harness = makeHarness()
        harness.context.setObject(text, forKeyedSubscript: "text" as NSString)
        harness.eval("""
            var key = hs.crypto.sha256B64('a passphrase')
            var sealed = hs.crypto.aesGcmEncryptB64({ keyB64: key, nonceB64, plaintext: text })
            var opened = hs.crypto.aesGcmDecryptB64({ keyB64: key, nonceB64: sealed.nonceB64, ciphertextB64: sealed.ciphertextB64 })
            """)
        harness.expectTrue("opened === text")
        // The ciphertext is as long as the UTF-8 text, plus the 16-byte tag
        #expect(harness.evalString("sealed.ciphertextB64").flatMap { Data(base64Encoded: $0) }?.count == text.utf8.count + 16)
        #expect(!harness.hasException)
    }

    @Test("Decrypting returns null, without throwing, for anything that is not authentic",
          arguments: [
            ("a wrong key", "{ keyB64: hs.crypto.sha256B64('another key'), nonceB64, ciphertextB64 }"),
            ("a wrong nonce", "{ keyB64, nonceB64: 'ZGVmZ2hpamtsbW5w', ciphertextB64 }"),
            ("a changed first byte", "{ keyB64, nonceB64, ciphertextB64: changedFirstByte }"),
            ("a changed tag", "{ keyB64, nonceB64, ciphertextB64: changedTag }"),
            ("a ciphertext cut short", "{ keyB64, nonceB64, ciphertextB64: cutShort }"),
            ("less than a tag", "{ keyB64, nonceB64, ciphertextB64: 'AAAAAAAAAAAAAAAAAAAA' }"),
            ("a 16-byte key", "{ keyB64: 'AAECAwQFBgcICQoLDA0ODw==', nonceB64, ciphertextB64 }"),
            ("an 8-byte nonce", "{ keyB64, nonceB64: 'ZGVmZ2hpams=', ciphertextB64 }"),
            ("a key that is not base64", "{ keyB64: '***', nonceB64, ciphertextB64 }"),
            ("a ciphertext that is not base64", "{ keyB64, nonceB64, ciphertextB64: '***' }"),
            ("no ciphertext", "{ keyB64, nonceB64 }"),
            ("a string in place of the options", "'nope'"),
            ("null in place of the options", "null"),
          ])
    func testDecryptRejects(what: String, options: String) throws {
        let harness = makeHarness()
        let sealed = try #require(Data(base64Encoded: Self.ciphertext))
        var changedFirstByte = sealed, changedTag = sealed
        changedFirstByte[0] ^= 1
        changedTag[changedTag.count - 1] ^= 1
        harness.context.setObject(changedFirstByte.base64EncodedString(), forKeyedSubscript: "changedFirstByte" as NSString)
        harness.context.setObject(changedTag.base64EncodedString(), forKeyedSubscript: "changedTag" as NSString)
        harness.context.setObject(sealed.dropLast().base64EncodedString(), forKeyedSubscript: "cutShort" as NSString)
        // The untouched ciphertext opens, so each null below is the fault of the one thing changed
        #expect(harness.evalString("hs.crypto.aesGcmDecryptB64({ keyB64, nonceB64, ciphertextB64 })") == Self.plaintext)
        #expect(harness.evalBool("hs.crypto.aesGcmDecryptB64(\(options)) === null") == true, "\(what)")
        #expect(!harness.hasException, "\(what)")
    }

    @Test("Encrypting returns null, without throwing, when the key or the nonce is not valid",
          arguments: [
            "{ keyB64: 'AAECAwQFBgcICQoLDA0ODw==', nonceB64, plaintext }",
            "{ keyB64, nonceB64: 'ZGVmZ2hpams=', plaintext }",
            "{ keyB64: '***', nonceB64, plaintext }",
            "{ nonceB64, plaintext }",
            "'nope'",
            "null",
          ])
    func testEncryptRejects(options: String) {
        let harness = makeHarness()
        harness.expectTrue("hs.crypto.aesGcmEncryptB64({ keyB64, nonceB64, plaintext }) !== null")
        harness.expectTrue("hs.crypto.aesGcmEncryptB64(\(options)) === null")
        #expect(!harness.hasException)
    }
}

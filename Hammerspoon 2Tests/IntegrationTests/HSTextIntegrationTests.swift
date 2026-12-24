//
//  HSTextIntegrationTests.swift
//  Hammerspoon 2Tests
//
//  Fork-only. hs.text.toPinyin, and the native pinyin cache the switcher's filter uses.
//  `switchToASCIIInputSource()` is deliberately not called here: it would change the input
//  source of whoever is using this Mac.
//

import Testing
import JavaScriptCore
@testable import Hammerspoon_2

@Suite("hs.text tests")
@MainActor
struct HSTextTests {
    private func makeHarness() -> JSTestHarness {
        let harness = JSTestHarness()
        harness.loadModule(HSTextModule.self, as: "text")
        return harness
    }

    @Test("hs.text registers itself on the module root")
    func testRegistered() {
        let harness = JSTestHarness()
        harness.loadModuleRoot()
        #expect(harness.evalTypeOf("hs.text.toPinyin") == "function")
        #expect(harness.evalString("String(hs.text)") == "hs.text")
        harness.expectTrue("hs.text === hs.text")
        #expect(!harness.hasException)
    }

    @Test("toPinyin converts Mandarin to lowercase pinyin without tone marks or spaces")
    func testToPinyin() {
        let harness = makeHarness()
        #expect(harness.evalString("hs.text.toPinyin('微信')") == "weixin")
        #expect(harness.evalString("hs.text.toPinyin('支付宝')") == "zhifubao")
        #expect(harness.evalString("hs.text.toPinyin('重庆')") == "chongqing")
        #expect(!harness.hasException)
    }

    @Test("toPinyin lowercases other text and removes the spaces between words")
    func testToPinyinMixedText() {
        let harness = makeHarness()
        #expect(harness.evalString("hs.text.toPinyin('Hello 世界')") == "helloshijie")
        #expect(harness.evalString("hs.text.toPinyin('GitHub PRs')") == "githubprs")
        #expect(harness.evalString("hs.text.toPinyin('café')") == "cafe")
        #expect(harness.evalString("hs.text.toPinyin('')")?.isEmpty == true)
        #expect(!harness.hasException)
    }

    @Test("useASCIIInput is not part of the JavaScript API")
    func testUseASCIIInputDropped() {
        let harness = makeHarness()
        #expect(harness.evalTypeOf("hs.text.useASCIIInput") == "undefined")
    }

    @Test("PinyinCache answers as mandarinToPinyin does, for a first and a repeated lookup")
    func testPinyinCache() {
        let cache = PinyinCache()
        for text in ["微信", "Hello 世界", "Safari", ""] {
            #expect(cache.get(text) == mandarinToPinyin(text))
            #expect(cache.get(text) == mandarinToPinyin(text))
        }
    }

    @Test("PinyinCache empties itself at its limit, and keeps answering")
    func testPinyinCacheLimit() {
        let cache = PinyinCache()
        for index in 0..<PinyinCache.limit {
            #expect(cache.get("微信\(index)") == "weixin\(index)")
        }
        #expect(cache.count == PinyinCache.limit)
        // A repeated lookup adds nothing; one more new string empties the cache first
        #expect(cache.get("微信0") == "weixin0")
        #expect(cache.count == PinyinCache.limit)
        #expect(cache.get("支付宝") == "zhifubao")
        #expect(cache.count == 1)
        #expect(cache.get("微信0") == "weixin0")
        #expect(cache.count == 2)
    }
}

//
//  TextUtils.swift
//  Hammerspoon 2
//
//  Fork-only. Pinyin conversion for matching Chinese text against Latin keystrokes, and the
//  switch to an ASCII input source that goes with it. Used by `hs.text` (from JavaScript) and
//  by `hs.switcher` (natively, for its filter).
//

import Carbon
import Foundation

/// Convert the Mandarin characters in a string to lowercase pinyin, with no tone marks and no
/// spaces or tabs. Other characters pass through, lowercased.
///
/// Examples:
///   "微信"        → "weixin"
///   "支付宝"       → "zhifubao"
///   "Hello 世界"  → "helloshijie"
nonisolated func mandarinToPinyin(_ string: String) -> String {
    guard !string.isEmpty else { return "" }
    let mutable = NSMutableString(string: string)
    CFStringTransform(mutable, nil, kCFStringTransformMandarinLatin, false)
    CFStringTransform(mutable, nil, kCFStringTransformStripDiacritics, false)
    return (mutable as String)
        .lowercased()
        .components(separatedBy: .whitespaces)
        .joined()
}

/// Switch the keyboard to the ASCII-capable input source the user last used (e.g. "ABC").
/// Does nothing when the current source is already one.
/// - Returns: Whether an ASCII-capable source is now selected
@discardableResult
func switchToASCIIInputSource() -> Bool {
    guard let source = unsafe TISCopyCurrentASCIICapableKeyboardInputSource()?.takeRetainedValue() else {
        return false
    }
    return TISSelectInputSource(source) == noErr
}

/// Remembers `mandarinToPinyin` results for code that matches against pinyin on every
/// keystroke (the switcher's filter). Emptied when it reaches its limit.
final class PinyinCache {
    static let shared = PinyinCache()

    /// The number of strings remembered before the cache is emptied
    static let limit = 4096

    private var store: [String: String] = [:]

    /// The number of strings remembered now
    var count: Int { store.count }

    func get(_ string: String) -> String {
        if let cached = store[string] { return cached }
        let pinyin = mandarinToPinyin(string)
        if store.count >= Self.limit { store.removeAll() }
        store[string] = pinyin
        return pinyin
    }
}

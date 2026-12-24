//
//  HSTextModule.swift
//  Hammerspoon 2
//
//  Fork-only module.
//

import Foundation
import JavaScriptCore

/// Text conversion for search: matching Chinese text against what was typed on a Latin keyboard.
@objc protocol HSTextModuleAPI: JSExport {
    /// Convert the Mandarin characters in a string to lowercase pinyin, with no tone marks and
    /// no spaces or tabs. Other characters pass through, lowercased. A fuzzy matcher can then
    /// match "weixin" against "微信".
    ///
    /// Each call crosses the bridge and runs two string transforms, so cache the result for text
    /// you match against repeatedly.
    /// - Parameter string: The text to convert
    /// - Returns: The text as lowercase pinyin
    /// - Example:
    /// ```js
    /// hs.text.toPinyin('微信')        // → 'weixin'
    /// hs.text.toPinyin('支付宝')      // → 'zhifubao'
    /// hs.text.toPinyin('Hello 世界')  // → 'helloshijie'
    /// ```
    @objc func toPinyin(_ string: String) -> String
}

@_documentation(visibility: private)
@MainActor
@objc class HSTextModule: NSObject, HSModuleAPI, HSTextModuleAPI {
    var moduleName = "hs.text"
    let engineID: UUID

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

    @objc func toPinyin(_ string: String) -> String { mandarinToPinyin(string) }
}

// MARK: - Registration

/// SKIP_DOCS
@objc protocol ModuleRootTextAPI: JSExport {
    @objc var text: HSTextModule { get }
}

extension ModuleRoot: ModuleRootTextAPI {
    @objc var text: HSTextModule { getOrCreate(name: "text", type: HSTextModule.self) }
}

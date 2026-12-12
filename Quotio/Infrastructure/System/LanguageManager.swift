//
//  LanguageManager.swift
//  Quotio
//
//  Modern SwiftUI localization using String Catalogs (.xcstrings)
//

import SwiftUI

// MARK: - Supported Languages

enum AppLanguage: String, CaseIterable, Identifiable, Codable {
    case english = "en"
    case vietnamese = "vi"
    case chinese = "zh-Hans"
    case french = "fr"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .english: return "English"
        case .vietnamese: return "Tiếng Việt"
        case .chinese: return "简体中文"
        case .french: return "Français"
        }
    }

    var flag: String {
        switch self {
        case .english: return "🇺🇸"
        case .vietnamese: return "🇻🇳"
        case .chinese: return "🇨🇳"
        case .french: return "🇫🇷"
        }
    }

    var locale: Locale {
        Locale(identifier: rawValue)
    }

    var bundle: Bundle {
        let host = LanguageManager.resourceBundle
        if let path = host.path(forResource: rawValue, ofType: "lproj"),
           let bundle = Bundle(path: path) {
            return bundle
        }
        #if DEBUG
        Log.debug("LanguageManager: Bundle not found for \(rawValue), falling back to main bundle")
        #endif
        return host
    }
}

// MARK: - Language Manager

@MainActor
@Observable
final class LanguageManager {

    static let shared = LanguageManager()

    nonisolated static var resourceBundle: Bundle {
        if let bundle = Bundle(identifier: AppIdentity.bundleIdentifier) {
            return bundle
        }
        if let bundle = Bundle.allBundles.first(where: { $0.bundlePath.hasSuffix(".app") }) {
            return bundle
        }
        return .main
    }

    nonisolated static var staticLocale: Locale {
        let saved = UserDefaults.standard.string(forKey: "appLanguage") ?? "en"
        let migrated = (saved == "zh") ? "zh-Hans" : saved
        return Locale(identifier: migrated)
    }

    private(set) var currentLanguage: AppLanguage {
        didSet {
            guard oldValue != currentLanguage else { return }
            UserDefaults.standard.set(currentLanguage.rawValue, forKey: "appLanguage")
        }
    }

    var locale: Locale { currentLanguage.locale }
    var bundle: Bundle { currentLanguage.bundle }

    private init() {
        let saved = UserDefaults.standard.string(forKey: "appLanguage") ?? "en"
        
        // Migration: "zh" was used before String Catalogs migration, now use "zh-Hans"
        let migrated = (saved == "zh") ? "zh-Hans" : saved
        
        self.currentLanguage = AppLanguage(rawValue: migrated) ?? .english
        
        // Persist migrated value if it changed
        if saved == "zh" {
            UserDefaults.standard.set("zh-Hans", forKey: "appLanguage")
        }
    }

    func setLanguage(_ language: AppLanguage) {
        currentLanguage = language
    }

    func localized(_ key: String) -> String {
        Self.localized(key, languageCode: currentLanguage.rawValue)
    }

    /// 直接从指定语言的 lproj 读取时，Foundation 不会继续查找其他语言目录。
    /// 用独立的缺失标记区分「没有翻译」和「译文恰好等于键」，仅在缺失时查英文资源。
    /// 两种调用路径共用查找规则，后台任务无需访问主线程的语言状态。
    nonisolated static func localized(_ key: String, languageCode: String) -> String {
        let host = resourceBundle
        let missing = "\u{1}"
        if let path = host.path(forResource: languageCode, ofType: "lproj"),
           let bundle = Bundle(path: path) {
            let value = bundle.localizedString(forKey: key, value: missing, table: nil)
            if value != missing { return value }
            if languageCode == "en" { return key }
        }
        if let path = host.path(forResource: "en", ofType: "lproj"), let english = Bundle(path: path) {
            return english.localizedString(forKey: key, value: nil, table: nil)
        }
        return host.localizedString(forKey: key, value: nil, table: nil)
    }
}

// MARK: - String Extension

extension String {
    @MainActor
    func localized() -> String {
        LanguageManager.shared.localized(self)
    }
    
    /// Nonisolated localization for use in computed properties on enums/structs.
    /// Reads stored preference directly without MainActor isolation.
    nonisolated func localizedStatic() -> String {
        let saved = UserDefaults.standard.string(forKey: "appLanguage") ?? "en"
        let migrated = (saved == "zh") ? "zh-Hans" : saved
        return LanguageManager.localized(self, languageCode: migrated)
    }
}

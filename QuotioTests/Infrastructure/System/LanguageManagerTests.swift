import XCTest
@testable import QuotioPlus

/// 从已构建的应用读取资源，不切换用户偏好，也不依赖当前 macOS 界面语言。
final class LanguageManagerTests: XCTestCase {
    func testAgentAndOnboardingTranslationsExistInEverySupportedLanguage() throws {
        let keys = [
            "action.add", "agents.checkUpdate.checking", "agents.checkUpdate.failed", "agents.install.title",
            "agents.installationInfo", "agents.installationInfo.copyPath", "agents.installationInfo.path",
            "agents.installationInfo.source", "agents.installationInfo.version", "cpaAliases.allProviders",
            "cpaAliases.customModel", "onboarding.step.completion", "onboarding.step.providers", "onboarding.step.welcome"
        ]
        for code in ["en", "zh-Hans", "fr", "vi"] {
            let url = try XCTUnwrap(LanguageManager.resourceBundle.url(forResource: code, withExtension: "lproj"))
            let bundle = try XCTUnwrap(Bundle(url: url))
            for key in keys {
                let value = bundle.localizedString(forKey: key, value: nil, table: nil)
                XCTAssertNotEqual(value, key, "\(code) 缺少 \(key)")
                XCTAssertEqual(LanguageManager.localized(key, languageCode: code), value)
                if key == "agents.install.title" {
                    XCTAssertEqual(value.components(separatedBy: "%@").count, 2)
                }
            }
        }
    }

    func testManagementAndRecoveryMessagesAreTranslatedInThePackagedResources() throws {
        // 直接读取各语言包，防止英文兜底掩盖保存、清除和恢复等关键操作的缺失译文。
        let keys = [
            "accounts.providerSync.conflict", "action.apply", "agents.claudePicker.preview",
            "apiKeys.manager.deleteHelp", "cpaAliases.invalidAlias", "logs.browser.noMatchesHelp",
            "routing.provider.unconfirmed", "settings.navigation.saveFailed", "storage.data.clearedRefreshFailed",
            "storage.data.confirm.message", "usage.pricing.saveFailed", "usage.records.pageInfo", "workspace.tab.sessions"
        ]
        for code in ["en", "zh-Hans", "fr", "vi"] {
            let url = try XCTUnwrap(LanguageManager.resourceBundle.url(forResource: code, withExtension: "lproj"))
            let bundle = try XCTUnwrap(Bundle(url: url))
            for key in keys {
                let value = bundle.localizedString(forKey: key, value: "__missing__", table: nil)
                XCTAssertNotEqual(value, "__missing__", "\(code) 缺少 \(key)")
                XCTAssertFalse(value.isEmpty)
                XCTAssertEqual(LanguageManager.localized(key, languageCode: code), value)
            }
            let confirmation = LanguageManager.localized("storage.data.confirm.message", languageCode: code)
            XCTAssertEqual(confirmation.components(separatedBy: "%@").count, 2)
            let pagination = LanguageManager.localized("usage.records.pageInfo", languageCode: code)
            XCTAssertEqual(pagination.components(separatedBy: "%lld").count, 4)
        }
    }

    func testMissingTranslationUsesEnglishAndUnknownKeyIsPreserved() {
        XCTAssertEqual(LanguageManager.localized("action.add", languageCode: "zh-Hans"), "添加")
        XCTAssertEqual(LanguageManager.localized("action.add", languageCode: "missing"), "Add")
        XCTAssertEqual(LanguageManager.localized("action.apply", languageCode: "fr"), "Appliquer")
        XCTAssertEqual(LanguageManager.localized("action.apply", languageCode: "vi"), "Áp dụng")
        XCTAssertEqual(LanguageManager.localized("missing.test.key", languageCode: "vi"), "missing.test.key")
    }

    func testWorkspaceAndAccountLabelsKeepTheirLocalizedArguments() throws {
        // SwiftUI 提取的中文原文也会作为资源键。仅检查键名是否正确，无法发现其他语言直接显示中文的问题。
        let keys = ["刷新会话", "清空全部智能体缓存", "已选择 %lld 个会话", "已挂载至 %@，点击解除软链接", "编辑 %@ 账号"]
        for language in AppLanguage.allCases {
            let url = try XCTUnwrap(LanguageManager.resourceBundle.url(forResource: language.rawValue, withExtension: "lproj"))
            let bundle = try XCTUnwrap(Bundle(url: url))
            for key in keys {
                let value = bundle.localizedString(forKey: key, value: "__missing__", table: nil)
                XCTAssertNotEqual(value, "__missing__", "\(language.rawValue) 缺少 \(key)")
                if language == .chinese {
                    XCTAssertEqual(value, key)
                } else {
                    XCTAssertNotEqual(value, key)
                }
                for placeholder in ["%lld", "%@"] {
                    XCTAssertEqual(value.components(separatedBy: placeholder).count, key.components(separatedBy: placeholder).count)
                }
            }
        }
    }
}

//
//  AvailableModel.swift
//  Quotio
//

import Foundation

// 模型目录条目由客户端配置、仪表盘和模型目录转换共同使用，归入共享模型管理目录。
// 条目字段、可选展示平台与角色默认值保持兼容；候选只来自当前服务，目录刷新不替换或删除用户已经保存的模型。
// 目录值不代表账号路由，原先的 Codable、Hashable 与 nonisolated 契约保持一致。

// MARK: - Available Models for Routing

nonisolated struct AvailableModel: Identifiable, Codable, Hashable, Sendable {
    let id: String
    let name: String
    let provider: String
    let isDefault: Bool
    /// 只记录目录明确返回的展示归属；provider 的历史 OpenAI 协议兜底不能充当真实平台。
    /// 可选字段允许旧缓存正常解码，它不表示服务账号，也不改变请求路由。
    var displayPlatform: String? = nil
    /// 仅存放当前后端确认的显示来源，不参与请求 ID 或账号路由；旧缓存缺省为 nil。
    var displaySource: ModelSource? = nil
    /// 后端明确声明的输入窗口；nil 表示未提供，不能用型号拼写猜测容量。
    var contextWindow: Int? = nil
    var sourceIssue: SourceIssue? = nil

    enum SourceIssue: String, Codable, Hashable, Sendable {
        case unconfirmed, partial, timedOut
    }

    /// 只在已查询 CPA 来源时使用。归属字段（owned_by）仍可以展示为目录元数据。
    @MainActor
    static func registrationDescription(source: ModelSource?, issue: SourceIssue?, hidingSensitiveInfo: Bool) -> String {
        var parts = source.map { source in
            source.platforms.map { platform in
                let title = sourceTitle(platform)
                let names = source.accounts?.filter { $0.platform == platform && $0.name != title }
                    .map { $0.displayName(hidingSensitiveInfo: hidingSensitiveInfo) } ?? []
                return ([title] + names).joined(separator: " · ")
            }.joined(separator: " / ")
        }
            .map { [$0] } ?? ["agents.claudeMenu.sourceUnknown".localizedStatic()]
        switch issue {
        case .partial: parts.append("agents.models.sourcePartial".localizedStatic())
        case .timedOut: parts.append("agents.models.sourceTimedOut".localizedStatic())
        case .unconfirmed, nil: break
        }
        return parts.joined(separator: " · ")
    }

    private static func sourceTitle(_ platform: String) -> String {
        switch platform {
        case "OpenAI Official API Key": return "agents.models.officialOpenAIKey".localizedStatic()
        case "Codex OAuth": return "Codex OAuth"
        default: return ProviderDisplayName.normalize(platform)
        }
    }

    /// 来源与模型目录成组，是一次读取的值投影，不持有账号凭据、客户端、状态或 Task。
    struct ModelSource: Codable, Hashable, Sendable {
        let platforms: [String]
        /// 只有完整凭据目录和全部模型查询证明单一来源时才填写，避免把轮询池任选一账号展示。
        let account: String?
        let isAccountPool: Bool
        /// 只列已确认参与注册的账号。一个模型可出现在多个账号组，旧缓存没有此字段。
        var accounts: [AccountRegistration]? = nil
    }

    struct AccountRegistration: Identifiable, Codable, Hashable, Sendable {
        let id: String
        let name: String
        let platform: String

        /// 与账号管理行共用隐私格式化；标签展示变化不影响账号身份或模型 ID。
        @MainActor
        func displayName(hidingSensitiveInfo: Bool) -> String {
            name.masked(if: hidingSensitiveInfo)
        }

        static func ordered(_ accounts: [Self]) -> [Self] {
            var seen = Set<String>()
            return accounts.sorted { left, right in
                let order = left.name.localizedStandardCompare(right.name)
                return order == .orderedSame ? left.id < right.id : order == .orderedAscending
            }.filter { seen.insert($0.id).inserted }
        }
    }

    var displayName: String {
        name.split(separator: "-")
            .map { $0.capitalized }
            .joined(separator: " ")
    }

    static let defaultModels: [ModelSlot: AvailableModel] = [
        // 角色槽在没有手动映射时仅保留原生角色引用，实际模型由 CLI 的版本、提供商与组织环境解析。
        // 不把某一版本的具体模型 ID 写死为已配置目标，避免 Default、子代理和选择弹层误报。
        .fable: AvailableModel(id: "fable", name: "fable", provider: "anthropic", isDefault: true),
        .opus: AvailableModel(id: "opus", name: "opus", provider: "anthropic", isDefault: true),
        .sonnet: AvailableModel(id: "sonnet", name: "sonnet", provider: "anthropic", isDefault: true),
        .haiku: AvailableModel(id: "haiku", name: "haiku", provider: "anthropic", isDefault: true)
    ]

}

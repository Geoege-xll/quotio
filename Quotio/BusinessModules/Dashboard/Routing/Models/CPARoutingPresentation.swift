import Foundation
import SwiftUI

// 本文件维护路由页面的活动与展示规则；共享查询快照归 CPA 统计领域，原查询和消费任务不变。
// 光流身份、时钟、账号映射和状态回退保持原实现，不在本次归位中调整。

/// 光流是“新采集上游执行”的短时回放，并非请求实时在途状态。只保存脱敏身份和
/// 执行终态，不复制账号、访问密钥、邮箱等展示字段，也不写入账本或用户配置。
nonisolated struct CPARoutingActivity: Identifiable, Sendable {
    static let duration: TimeInterval = 1.8
    static let emphasisDuration: TimeInterval = 12
    static let maximumConcurrent = 3
    static let maximumRetained = 6

    let id: String
    let sourceID: String
    let targetID: String
    let outcome: CPAUsageOutcome
    let receivedAt: Date
    /// 调用方智能体客户端名称（如 "Claude Code"、"Codex"、"Cursor"、"OpenCode"），用于动态色彩呈现
    let client: String?

    init(event: CPAUsageEvent, receivedAt: Date) {
        id = event.id
        sourceID = CPARoutingPresentation.sourceID(for: event)
        targetID = CPARoutingPresentation.targetID(for: event)
        outcome = event.outcome
        self.receivedAt = receivedAt
        client = event.context.client
    }

    init(id: String, sourceID: String, targetID: String, outcome: CPAUsageOutcome, receivedAt: Date, client: String? = nil) {
        self.id = id
        self.sourceID = sourceID
        self.targetID = targetID
        self.outcome = outcome
        self.receivedAt = receivedAt
        self.client = client
    }

    /// 对应的智能体品牌特征色彩（出站请求粒子与光晕渲染）
    var agentColor: Color {
        CPARoutingPresentation.agentColor(for: client)
    }

    func isRecent(at date: Date, duration: TimeInterval = emphasisDuration) -> Bool {
        // 直接比较 Date 边界，避免减法浮点舍入把恰好 1.8 秒的结束帧当作仍在播放。
        date >= receivedAt && date < receivedAt.addingTimeInterval(duration)
    }
}

/// 三块卡片共用身份与状态规则；显示名称永远不参与身份匹配。
/// 保留历史记录的 nil 语义：证据不足时明确未知，不按账号列表顺序补全。
nonisolated enum CPARoutingPresentation {
    /// 路由页的今日边界和两处时间使用同一份本机时区，避免应用默认日历的时区与系统不同。
    static var localCalendar: Calendar {
        var calendar = Calendar.current
        calendar.timeZone = .current
        return calendar
    }

    static func executionTime(_ date: Date, timeZone: TimeZone) -> String {
        formatExecutionTime(date, timeZone: timeZone,
            format: "\(hour: .twoDigits(clock: .twentyFourHour, hourCycle: .zeroBased)):\(minute: .twoDigits):\(second: .twoDigits)")
    }

    static func executionTimeDetail(_ date: Date, timeZone: TimeZone) -> String {
        let localDate = formatExecutionTime(date, timeZone: timeZone,
            format: "\(year: .defaultDigits)-\(month: .twoDigits)-\(day: .twoDigits)")
        // 用执行当时的 UTC 偏移显示夏令时，不能用当前偏移解释历史时刻。
        let offset = timeZone.secondsFromGMT(for: date)
        let hours = abs(offset) / 3_600
        let minutes = abs(offset) / 60 % 60
        let zone = String(format: "UTC%@%02d:%02d", offset < 0 ? "-" : "+", hours, minutes)
        return "\(localDate) \(executionTime(date, timeZone: timeZone)) (\(zone))"
    }

    /// 固定数字、日期顺序与 24 小时口径，时区依然由本轮查询显式传入。
    private static func formatExecutionTime(_ date: Date, timeZone: TimeZone, format: Date.FormatString) -> String {
        date.formatted(Date.VerbatimFormatStyle(format: format, locale: Locale(identifier: "en_US_POSIX"),
                                               timeZone: timeZone, calendar: Calendar(identifier: .gregorian)))
    }

    /// 事件可能来自旧会话；当前账号目录即使匹配索引也不能证明历史上游。
    static let upstreamNameKey = "routing.value.unknown"

    /// CPA 的 OpenAI 兼容执行记录含 Quotio 写入组名的 UUID。只按该完整标记关联账号管理条目，
    /// 同模型或同名服务商仍独立。历史记录只有在对应条目仍存在时才可使用其当前名称。
    static func upstreamProvider(for event: CPAUsageEvent, providers: [CustomProvider]) -> CustomProvider? {
        guard event.provider.lowercased().hasPrefix("openai-compatible-"), event.context.credentialKind != .oauth,
              let id = CustomProviderService.v8ReportedOwnerID(in: event.provider),
              let provider = providers.first(where: { $0.id == id }),
              !provider.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return provider
    }

    static func upstreamProviderName(for event: CPAUsageEvent, providers: [CustomProvider]) -> String {
        upstreamProviderName(upstreamProvider(for: event, providers: providers))
    }

    static func upstreamProviderName(_ provider: CustomProvider?) -> String {
        provider?.name.trimmingCharacters(in: .whitespacesAndNewlines) ?? "routing.provider.unconfirmed".localizedStatic()
    }

    /// auth_index 对应本次上游执行的凭据。apiKeyID 则属于调用方，不能用它来标记上游 Key。
    static func upstreamAccountName(for event: CPAUsageEvent, accounts: [AuthFile], hidden: Bool) -> String {
        let unconfirmed = "routing.credential.accountUnconfirmed".localizedStatic()
        guard let index = event.context.authIndexID, !index.isEmpty else { return unconfirmed }
        let identifier = CPAUsageContext.keyDisplayIdentifier(index)
        switch event.context.credentialKind {
        case .apiKey:
            return String(format: "routing.credential.keyIdentifier".localizedStatic(), identifier)
        case .oauth:
            let matches = accounts.filter { account in
                guard account.accountType?.lowercased() == "oauth", let rawIndex = account.authIndex else { return false }
                return CPAUsageContext.authIdentity(rawIndex) == index
            }
            guard matches.count == 1, let account = matches.first else { return unconfirmed }
            // 同一索引的文件可能被替换。有事件来源证据时一并比对，避免套用当前账号名称到旧执行。
            if let source = event.context.sourceID {
                let identities = [account.email, account.account, account.quotaProjectID]
                    .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
                guard identities.contains(where: { CPAUsageContext.sourceIdentity($0) == source }) else { return unconfirmed }
            }
            if hidden {
                return String(format: "routing.credential.accountIdentifier".localizedStatic(), identifier)
            }
            let name = account.quotaDisplayName.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else { return unconfirmed }
            // 同名 OAuth 账号仍能区分，编号不会随目录排序或删除变化。
            let sharesName = accounts.contains {
                $0.accountType?.lowercased() == "oauth" && $0.authIndex != account.authIndex && $0.quotaDisplayName == name
            }
            return sharesName ? "\(name) \(identifier)" : name
        case nil:
            return unconfirmed
        }
    }

    /// 同名执行器可由 API Key 或 OAuth 使用。只解释事件自己的 auth_type，不根据当前账号推断历史。
    static func upstreamCredentialKey(for event: CPAUsageEvent) -> String {
        switch event.context.credentialKind {
        case .apiKey: "routing.credential.apiKey"
        case .oauth: "routing.credential.oauth"
        case nil: upstreamNameKey
        }
    }

    static func recordedModel(for event: CPAUsageEvent) -> String {
        event.model.isEmpty ? "routing.value.unknown".localizedStatic() : event.model
    }

    /// 路由族是技术遥测，不表示 OAuth、厂商或特定账号。
    static func executionFamily(for event: CPAUsageEvent) -> String {
        let provider = event.provider.lowercased()
        if provider == "openai-compatibility" || provider.hasPrefix("openai-compatible-") {
            // 详情只展示协议家族，运行时附加的组名和 UUID 仍留在原事件用于归属和拓扑身份。
            return "provider.family.openaiCompatibility".localizedStatic()
        }
        return event.provider.isEmpty ? "routing.value.unknown".localizedStatic() : event.provider
    }

    static func sourceID(for event: CPAUsageEvent) -> String {
        // 节点用完整稳定摘要，不用展示用短标识。相同凭据的不同客户端仍分别显示。
        (event.context.client ?? "unknown") + ":" + (event.context.apiKeyID ?? "unknown-key")
    }

    /// 节点和光流必须使用同一上游身份；身份缺失时保留未知，不猜测当前账号。
    static func targetID(for event: CPAUsageEvent) -> String {
        event.provider + ":" + (event.context.authIndexID ?? event.context.sourceID ?? "unknown")
    }

    static func sourceName(for event: CPAUsageEvent, hidden: Bool) -> String {
        let client = event.context.client
        let key = hidden ? nil : event.context.apiKeyID.map(CPAUsageContext.keyDisplayIdentifier)
        if let client { return key.map { client + " · " + $0 } ?? client }
        let title = "routing.source.accessKey".localizedStatic()
        return key.map { title + " " + $0 } ?? "routing.source.unknown".localizedStatic()
    }

    static func outcomeKey(_ outcome: CPAUsageOutcome) -> String {
        switch outcome {
        case .success: "usage.records.outcome.success"
        case .canceled: "usage.records.outcome.canceled"
        case .failed: "usage.records.outcome.failed"
        case .all: "routing.value.unknown"
        }
    }

    /// 保留按执行时间判断的只读辅助接口；舞台动效使用 CPARoutingActivity 的
    /// 到达时钟，不能用这里的历史时间门槛排除刚完成的慢请求。
    static func isRecent(_ event: CPAUsageEvent, now: Date) -> Bool {
        let age = now.timeIntervalSince(event.timestamp)
        return age >= 0 && age < 12
    }

    /// 根据调用端智能体识别身份返回专属品牌色彩。
    /// 未知或未识别智能体使用系统主色 (accentColor) 兜底。
    static func agentColor(for client: String?) -> Color {
        guard let client else { return Color.accentColor }
        let lower = client.lowercased()
        if lower.contains("claude") {
            // Claude Code 官方专属暖橙色
            return Color(hex: "D97706") ?? .orange
        } else if lower.contains("codex") {
            // OpenAI Codex 官方翠绿色
            return Color(hex: "10A37F") ?? .green
        } else if lower.contains("cursor") {
            // Cursor 经典科技蓝
            return Color(hex: "007AFF") ?? .blue
        } else if lower.contains("opencode") {
            // OpenCode 典雅紫
            return Color(hex: "8B5CF6") ?? .purple
        } else if lower.contains("pi") {
            // Pi 活力珊瑚橙
            return Color(hex: "F97316") ?? .orange
        } else if lower.contains("amp") {
            // Amp 烈焰红
            return Color(hex: "FF5543") ?? .red
        } else if lower.contains("droid") || lower.contains("factory") {
            // Factory Droid 翠绿
            return Color(hex: "238636") ?? .green
        }
        return Color.accentColor
    }
}

// Copyright 2026 AIUsage contributors. Licensed under Apache-2.0.
import Foundation

/// 页面只对账本的日汇总做纯计算；不读取队列、不修改账本，保证筛选不会消费或丢失记录。
nonisolated enum UsageStatisticsPeriod: String, CaseIterable, Identifiable {
    case today, week, month, all, custom
    var id: Self { self }
    var titleKey: String { "usage.period." + rawValue }

    /// 自定义范围包括首尾两天。使用 Calendar 跨日，而不是固定加 86400 秒，兼容夏令时。
    func interval(now: Date, start: Date, end: Date, calendar: Calendar) -> DateInterval? {
        switch self {
        case .today: return calendar.dateInterval(of: .day, for: now)
        case .week:
            // 与 AIUsage 一致固定周一开周，不受系统地区的「周日为首日」设置影响。
            let today = calendar.startOfDay(for: now)
            let offset = (calendar.component(.weekday, from: now) + 5) % 7
            guard let lower = calendar.date(byAdding: .day, value: -offset, to: today),
                  let upper = calendar.date(byAdding: .day, value: 7, to: lower) else { return nil }
            return DateInterval(start: lower, end: upper)
        case .month: return calendar.dateInterval(of: .month, for: now)
        case .all: return nil
        case .custom:
            let lower = calendar.startOfDay(for: min(start, end))
            let lastDay = calendar.startOfDay(for: max(start, end))
            guard let upper = calendar.date(byAdding: .day, value: 1, to: lastDay) else { return nil }
            return DateInterval(start: lower, end: upper)
        }
    }
}

nonisolated struct UsageStatisticsDay: Identifiable, Equatable, Sendable {
    let day: Date
    let totals: UsageTotals
    var id: Date { day }
}

/// 同名模型在不同提供商下分别排名，避免把不同路由的用量和成功率误合并。
nonisolated struct UsageStatisticsModel: Identifiable {
    let provider: String
    let model: String
    let totals: UsageTotals
    var id: String { "\(provider.utf8.count):\(provider)\(model)" }
}

/// 保留原有的模型分布计算契约，独立于已下线的本地用量视图。
/// 仅合并排名第五之后的正值模型，保持同名模型的来源区分和总量守恒。
nonisolated struct UsageDistributionData: Identifiable, Equatable {
    let id: String
    let model: String
    let provider: String
    let tokens: Int
    let isOther: Bool

    static func slices(models: [UsageStatisticsModel]) -> [Self] {
        let positive = models.filter { $0.totals.totalTokens > 0 }
        var result = positive.prefix(5).map {
            Self(id: $0.id, model: $0.model, provider: $0.provider, tokens: $0.totals.totalTokens, isOther: false)
        }
        let remaining = positive.dropFirst(5)
        if !remaining.isEmpty {
            result.append(Self(id: "usage-other", model: "", provider: "",
                               tokens: remaining.reduce(0) { $0 + $1.totals.totalTokens }, isOther: true))
        }
        return result
    }
}

nonisolated struct UsageStatisticsPresentation {
    let buckets: [UsageBucket]
    // 展示对象构建后不可变，汇总只计算一次，避免多个图表重复 reduce/group/sort。
    let totals: UsageTotals
    let days: [UsageStatisticsDay]
    let models: [UsageStatisticsModel]

    init(buckets: [UsageBucket], interval: DateInterval?, provider: String?, model: String?) {
        self.buckets = buckets.filter { bucket in
            // 区间右端不包含下一天凌晨，避免相邻日期统计双计。
            let inRange = interval.map { bucket.day >= $0.start && bucket.day < $0.end } ?? true
            return inRange && (provider == nil || bucket.provider == provider) && (model == nil || bucket.model == model)
        }
        totals = UsageTotals(buckets: self.buckets)
        days = Dictionary(grouping: self.buckets, by: \.day).map {
            UsageStatisticsDay(day: $0.key, totals: UsageTotals(buckets: $0.value))
        }.sorted { $0.day < $1.day }
        // 结构化的两段键避免提供商或模型名称中的分隔符造成错误合并。
        models = Dictionary(grouping: self.buckets) { [$0.provider, $0.model] }.map {
            UsageStatisticsModel(provider: $0.key[0], model: $0.key[1], totals: UsageTotals(buckets: $0.value))
        }.sorted {
            if $0.totals.totalTokens != $1.totals.totalTokens { return $0.totals.totalTokens > $1.totals.totalTokens }
            if $0.totals.requests != $1.totals.requests { return $0.totals.requests > $1.totals.requests }
            return $0.id < $1.id
        }
    }
}

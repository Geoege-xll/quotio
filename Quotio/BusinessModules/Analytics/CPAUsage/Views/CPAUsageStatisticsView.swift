import SwiftUI
import Charts

/// CPA 总览与完整分析共用同一查询组件，不读取采集心跳；统计与底部时间各自更新。
struct CPAUsageStatisticsView: View {
    let store: UsageStatisticsStore
    let totalAccounts: Int
    let readyAccounts: Int
    @Binding var selection: CPAUsageSelection
    let dashboardModel: CPAUsageDashboardViewModel
    /// 仪表盘只展示关键摘要；完整趋势、排行和次级指标归统计分析页。
    var isCompact = false
    /// 保留隐藏 Tab 的视图身份时，必须显式停止 SQL 轮询，不能仅依赖 onDisappear。
    var isActive = true
    var availableWidth: CGFloat = 720
    var onHeatmapHover: (UsageHeatmapHover?) -> Void = { _ in }

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            if let legacy = store.legacyTotals {
                // 旧版服务只有进程累计值，不假装支持日期筛选，也不拿空明细覆盖已有总量。
                CPALegacyUsageOverview(totals: legacy)
            } else {
                CPAUsageDashboardContent(store: store, selection: $selection,
                                         totalAccounts: totalAccounts, readyAccounts: readyAccounts,
                                         model: dashboardModel, isCompact: isCompact, isActive: isActive,
                                         availableWidth: availableWidth, onHeatmapHover: onHeatmapHover)
            }
            CPAUsageCollectionStatus(store: store)
        }
    }
}

/// CPA 分析唯一的公共筛选入口。统计区不再嵌入时间、提供商、模型筛选控件，
/// 此处读取共享结果中的选项，不创建额外的 ViewModel、队列消费者或网络请求。
struct CPADashboardCommonFilters: View {
    let store: UsageStatisticsStore
    let model: CPAUsageDashboardViewModel
    @Binding var selection: CPAUsageSelection
    /// 切换筛选时查询模型会暂时清空 result；保留最近一次选项，防止提供商胶囊闪失。
    /// 这里只缓存显示项，不新增统计查询或磁盘存储，也不恢复过期结果中的数值。
    @State private var recentOptions: (revision: Int, page: CPAUsageEventPage)?

    var body: some View {
        @Bindable var controls = model
        let revision = store.statisticsResetRevision
        let currentOptions = model.result(forResetRevision: revision)?.summary
        CPAUsageFilterCard(selection: $selection, options: currentOptions ?? (recentOptions?.revision == revision ? recentOptions?.page : nil),
                           dimension: $controls.dimension, metric: $controls.metric,
                           isAvailable: store.legacyTotals == nil,
                           loadOptions: { try await store.queryFilterOptions() }) { draft in
            // 三份现有状态在同一个同步 SwiftUI 事务内提交；没有 await 或额外刷新调用，
            // 下游 task(id:) 只接收本次应用完成后的完整查询，草稿输入不会逐项触发请求。
            withTransaction(Transaction()) {
                selection = draft.selection
                controls.dimension = draft.dimension
                controls.metric = draft.metric
            }
        }
        .onChange(of: revision) { recentOptions = nil }
        .onChange(of: optionsIdentity(currentOptions), initial: true) {
            if let currentOptions { recentOptions = (revision, currentOptions) }
        }
    }

    private func optionsIdentity(_ options: CPAUsageEventPage?) -> [[CPAUsageFilterChoice]]? {
        guard let options else { return nil }
        return [options.providers, options.models, options.sources, options.apiKeys].map { values in
            values.map { CPAUsageFilterChoice(id: $0.id, title: $0.title) }
        }
    }
}

/// 高频事件更新合并到五秒查询周期；窗口不活跃及 push 离开时由 SwiftUI 取消任务。
/// 每分钟仍重算滚动时间窗，使没有新请求时 RPM/TPM 与时间筛选也能正确推进。
private struct CPAUsageDashboardContent: View {
    let store: UsageStatisticsStore
    @Binding var selection: CPAUsageSelection
    let totalAccounts: Int
    let readyAccounts: Int
    @Environment(\.scenePhase) private var scenePhase
    let model: CPAUsageDashboardViewModel
    let isCompact: Bool
    let isActive: Bool
    let availableWidth: CGFloat
    let onHeatmapHover: (UsageHeatmapHover?) -> Void
    @State private var limit = 8

    private var query: CPAUsageDashboardViewModel.Query {
        .init(selection: selection, dimension: model.dimension, metric: model.metric,
              limit: isCompact ? 1 : limit, active: isActive && scenePhase == .active,
              refreshRevision: model.refreshRevision, resetRevision: store.statisticsResetRevision)
    }

    var body: some View {
        let current = query
        return VStack(alignment: .leading, spacing: 20) {
            if let result = model.result(matching: current) {
                CPAUsageOverviewSection(metrics: result.summary.metrics,
                                        totalAccounts: totalAccounts, readyAccounts: readyAccounts,
                                        isIncomplete: result.omittedHistoricalRequests > 0,
                                        historicalRequests: result.historicalRequests, showsDetails: !isCompact,
                                        cost: !isCompact && current.metric == .cost ? result.estimatedCost : nil,
                                        detailDestination: isCompact ? nil : current.metric.detailDestination(for: current.selection))
                if !isCompact {
                    // 日期标记使用生成报表时的精确上下界；日桶自身不随摘要范围裁剪。
                    UsageStatisticsHeatmap(
                        title: "usage.dashboard.trend".localized(),
                        presentation: UsageHeatmapPresentation(
                            buckets: result.heatmapBuckets,
                            now: result.heatmapToday,
                            firstCollectedAt: result.summary.collectionStartedAt,
                            metric: current.metric, costs: result.heatmapCosts, partialDays: result.heatmapPartialDays,
                            selectedStart: result.selectedStart, selectedEnd: result.selectedEnd
                        ),
                        accent: QuotioTheme.Colors.info,
                        availableWidth: availableWidth,
                        onHover: onHeatmapHover
                    )
                    CPAUsageDistributionChart(report: result, selection: current.selection, dimension: current.dimension,
                                              metric: current.metric, limit: $limit)
                }
                if !isCompact, let date = result.summary.collectionStartedAt {
                    Text("usage.records.startedAt".localized() + " " + date.formatted(date: .abbreviated, time: .shortened))
                        .font(.caption).foregroundStyle(.secondary).monospacedDigit()
                }
            } else if model.errorKey == nil {
                // 仅首次加载或更换查询口径时显示占位，同条件后台更新不清空现有图表。
                ProgressView("usage.status.loading".localized()).frame(maxWidth: .infinity, minHeight: 260)
            }
            if let key = model.errorKey {
                Label(key.localized(), systemImage: "exclamationmark.triangle")
                    .font(.caption).foregroundStyle(QuotioTheme.Colors.warning)
            }
        }
        .task(id: current) {
            let request = current
            guard request.active else { return }
            var lastRevision: Int?
            var lastMinute: Int?
            var lastPriceRevision: Int?
            while !Task.isCancelled {
                let revision = store.statisticsRevision
                let priceRevision = request.metric == .cost ? store.priceRevision : 0
                let minute = Int(Date().timeIntervalSince1970 / 60)
                if revision != lastRevision || minute != lastMinute || priceRevision != lastPriceRevision {
                    if await model.load(request, store: store) {
                        lastRevision = revision; lastMinute = minute; lastPriceRevision = priceRevision
                    }
                }
                do { try await Task.sleep(for: .seconds(5)) } catch { return }
            }
        }
        .onChange(of: selection) { _, _ in limit = 8 }
        .onChange(of: model.dimension) { _, _ in limit = 8 }
        .onChange(of: model.metric) { _, _ in limit = 8 }
    }
}

/// 名称、数值与百分比为固定列，条形图使用剩余最大宽度；显示更多采用有界增量查询。
private struct CPAUsageDistributionChart: View {
    let report: CPAUsageDashboardReport
    let selection: CPAUsageSelection
    let dimension: CPAUsageDimension
    let metric: CPAUsageChartMetric
    @Binding var limit: Int
    @Environment(\.colorScheme) private var colorScheme

    private var maximum: Double { report.categories.first?.value(metric) ?? 0 }

    private var total: Double? {
        guard report.omittedHistoricalRequests == 0 else { return nil }
        switch metric {
        case .tokens: return Double(report.summary.metrics.tokens)
        case .requests: return Double(report.summary.metrics.requests)
        case .cost: return report.estimatedCost.isPartial ? nil : report.estimatedCost.amount
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 8) {
                Text("usage.dashboard.distribution".localized())
                    .font(.subheadline.weight(.semibold))

                if dimension != .model {
                    Text(dimension.titleKey.localized())
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(QuotioTheme.Colors.cardInset(for: colorScheme), in: Capsule())
                        .overlay(
                            Capsule().strokeBorder(QuotioTheme.Colors.sidebarBorder(for: colorScheme), lineWidth: 0.5)
                        )
                }

                Spacer(minLength: 8)

                Text("usage.dashboard.clickForRecords".localized())
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            if report.categories.isEmpty {
                ContentUnavailableView("usage.empty.title".localized(), systemImage: "chart.bar.xaxis")
                    .frame(minHeight: 160)
            } else {
                LazyVStack(spacing: 10) {
                    ForEach(report.categories) { item in
                        NavigationLink(value: CPAUsageDestination.records(item.selection(from: selection, dimension: dimension))) {
                            CPAUsageDistributionRow(item: item, metric: metric, maximum: maximum,
                                                    total: total, tint: tint(item))
                        }.buttonStyle(.plain)
                    }
                }
            }
            HStack {
                if report.hasMoreCategories && limit < 1_000 {
                    Button("usage.dashboard.showMore".localized()) { limit = min(1_000, limit + 40) }
                        .buttonStyle(.quotioMicroCapsule)
                }
                if limit > 8 {
                    Button("usage.dashboard.topEight".localized()) { limit = 8 }.buttonStyle(.quotioMicroCapsule)
                }
                Spacer()
            }
        }.quotioCard()
    }
    private func tint(_ row: CPAUsageCategory) -> Color {
        let provider = (dimension == .provider ? row.key : row.provider).lowercased()
        if provider == "claude" || provider == "anthropic" { return QuotioTheme.Colors.claudeUsage(for: colorScheme) }
        if provider == "codex" || provider == "openai" { return QuotioTheme.Colors.codexGreen }
        if provider == "opencode" { return QuotioTheme.Colors.opencodeBlue }
        // 稳定散列不使用随机 Hasher，不随数组位置或应用重启改变颜色。
        let colors = [QuotioTheme.Colors.info, QuotioTheme.Colors.success, QuotioTheme.Colors.warning, QuotioTheme.Colors.opencodeBlue]
        let index = row.id.utf8.reduce(UInt64(14695981039346656037)) { ($0 ^ UInt64($1)) &* 1099511628211 }
        return colors[Int(index % UInt64(colors.count))]
    }
}

private struct CPAUsageDistributionRow: View {
    let item: CPAUsageCategory
    let metric: CPAUsageChartMetric
    let maximum: Double
    let total: Double?
    let tint: Color
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let value = item.value(metric)
        let count = metric == .requests ? item.requests : item.tokens
        let share = total.flatMap { amount in amount > 0 ? value.map { $0 / amount } : nil }
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                Text(item.title.isEmpty ? "usage.records.unknown".localized() : item.title)
                    .font(.system(size: 12, weight: .medium)).lineLimit(1).truncationMode(.middle)
                if !item.provider.isEmpty { Text(item.provider).font(.caption2).foregroundStyle(.secondary).lineLimit(1) }
            }.frame(width: 156, alignment: .leading).help(item.title)
            GeometryReader { geometry in
                Capsule().fill(QuotioTheme.Colors.cardInset(for: colorScheme))
                    .overlay(alignment: .leading) {
                        Capsule().fill(tint)
                            .frame(width: maximum > 0 ? geometry.size.width * min(1, (value ?? 0) / maximum) : 0)
                    }
            }.frame(minWidth: 50, maxWidth: .infinity).frame(height: 8).accessibilityHidden(true)
            Text(metric == .cost ? item.cost.formatted : count.formattedCompact)
                .font(.callout.monospacedDigit()).frame(width: metric == .cost ? 140 : 76, alignment: .trailing)
                .lineLimit(1).minimumScaleFactor(0.8)
                .help(metric == .cost ? item.cost.formatted : count.formatted())
                .accessibilityLabel(metric == .cost && value == nil ? "usage.records.unknown".localized()
                                    : metric == .cost ? item.cost.formatted : count.formatted())
            // 缺失价格/历史时，已知费用不是精确分母，故不显示百分比。
            Text(share?.formatted(.percent.precision(.fractionLength(1))) ?? "—")
                .font(.caption.monospacedDigit()).foregroundStyle(.secondary).frame(width: 52, alignment: .trailing)
        }
        .padding(.vertical, 3).contentShape(Rectangle()).accessibilityElement(children: .combine)
    }
}

private struct CPALegacyUsageOverview: View {
    let totals: UsageTotals
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("usage.cpa.legacyScope".localized(), systemImage: "info.circle").font(.caption)
            UsageStatisticsSummary(totals: totals, available: true, modelCount: nil,
                unavailableMetrics: ["usage.inputTokens", "usage.outputTokens", "usage.cachedTokens", "usage.reasoningTokens"])
            Text("usage.cpa.requests".localized() + ": " + totals.requests.formatted()).monospacedDigit()
        }
    }
}

/// 后台轮询不插入和移除进度圈；启用操作与真实采集状态仍然即时可见。
private struct CPAUsageCollectionStatus: View {
    let store: UsageStatisticsStore
    @State private var isEnabling = false
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Label(store.statusKey.localized(), systemImage: store.state == .live ? "checkmark.circle" : "info.circle")
                Spacer()
                if store.state == .disabled {
                    Button("usage.enable".localized()) {
                        guard !isEnabling else { return }
                        isEnabling = true
                        Task { await store.enableCollection(); isEnabling = false }
                    }.buttonStyle(.quotioMicroCapsule).disabled(isEnabling)
                }
            }
            CPAUsageCollectionTimestamp(store: store)
            Text("usage.dashboard.coverage".localized())
        }.font(.caption).foregroundStyle(.secondary)
    }
}

/// 秒级心跳只重绘这一行，不使统计图表或导航按钮重新求值。
private struct CPAUsageCollectionTimestamp: View {
    let store: UsageStatisticsStore
    var body: some View {
        if let date = store.snapshot.lastCollectedAt {
            // 界面只呈现到分钟；两秒采集心跳仍保留真实时间，但不让底栏秒数持续跳动。
            Text("usage.cpa.collectedAt".localized() + " " + date.formatted(date: .abbreviated, time: .shortened))
                .monospacedDigit().contentTransition(.identity).transaction { $0.animation = nil }
        }
    }
}

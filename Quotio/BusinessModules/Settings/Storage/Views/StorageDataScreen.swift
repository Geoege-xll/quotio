import SwiftUI

/// 低频维护操作沿用设置页的原生 Form、Section 与系统确认；不在统计筛选区混入删除入口。
/// 服务由应用层持有，离开或重建页面不会另建数据库消费者，也不会丢失正在进行的维护任务。
struct StorageDataScreen: View {
    let service: StorageMaintenanceService
    @Environment(\.locale) private var locale
    @State private var showsClearConfirmation = false
    @State private var pendingModules = Set<AnalyticsStorageModule>()
    /// 客户端历史用量入口已下线。清除全部仍兼容清理升级前遗留的账本与扫描进度。
    private static let displayedModules = AnalyticsStorageModule.allCases.filter { $0 != .clientUsage }

    var body: some View {
        Form {
            overviewSection
            dataManagementSection
            maintenanceSection
        }
        .formStyle(.grouped)
        .modifier(SettingsPageBackground())
        .navigationTitle("storage.title".localized())
        .monospacedDigit()
        .disabled(service.isBusy)
        // 维护写入期间临时禁止本页返回；任务完成后恢复系统导航，不自行绘制返回栏。
        .navigationBarBackButtonHidden(service.isBusy)
        .task { await service.inspect() }
        .confirmationDialog("storage.data.confirm.title".localized(), isPresented: $showsClearConfirmation, titleVisibility: .visible) {
            Button("storage.data.confirm.action".localized(), role: .destructive) {
                let modules = pendingModules
                Task { await service.clearStatistics(modules) }
            }
            Button("action.cancel".localized(), role: .cancel) { pendingModules = [] }
        } message: {
            Text(String(format: "storage.data.confirm.message".localized(), selectedModuleNames))
        }
    }

    private var overviewSection: some View {
        Section {
            LabeledContent("storage.database.total".localized(), value: size(service.snapshot?.totalBytes))
            LabeledContent("storage.database.file".localized(), value: size(service.snapshot?.databaseBytes))
            LabeledContent("storage.database.wal".localized(), value: size(service.snapshot?.walBytes))
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) { overviewButtons }
                VStack(alignment: .leading, spacing: 8) { overviewButtons }
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            // 清除、回收与刷新共用同一快照，结果紧挨实际文件大小，便于确认动作是否生效。
            operationFeedback
        } header: { Text("storage.overview.title".localized()) }
          footer: { Text("storage.overview.help".localized()) }
    }

    @ViewBuilder
    private var overviewButtons: some View {
        Button("storage.inspect.refresh".localized()) { Task { await service.inspect() } }
        Button("storage.compact.action".localized()) { Task { await service.compact() } }
            .disabled((service.snapshot?.totalBytes ?? 0) == 0)
            .accessibilityIdentifier("compactAnalyticsDatabaseButton")
        Button("storage.data.clearAll".localized(), role: .destructive) {
            requestClear(Set(AnalyticsStorageModule.allCases))
        }
        .disabled(service.snapshot == nil)
        .accessibilityIdentifier("clearAnalyticsDataButton")
    }

    @ViewBuilder
    private var operationFeedback: some View {
        if service.isBusy {
            ProgressView("storage.operation.running".localized()).controlSize(.small)
        } else if let key = service.errorKey {
            Label(key.localized(), systemImage: "exclamationmark.triangle")
                .foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
        } else if let key = service.messageKey {
            // 两条反馈路径都产生非可选文案，避免旧版 SwiftUI ViewBuilder 将 Label 的标题推断为可选值。
            let message: String = if let result = service.lastClearResult {
                String(format: "storage.data.clearedModules".localized(),
                       moduleNames(Set(result.deletedCounts.keys), includesLegacyUsage: (result.deletedCounts[.clientUsage] ?? 0) > 0))
            } else {
                key.localized()
            }
            Label(message, systemImage: "checkmark.circle")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }

    private var dataManagementSection: some View {
        Section {
            ForEach(Self.displayedModules) { module in
                HStack {
                    Label {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(module.titleKey.localized())
                                .font(.body)
                            Text(recordSummary(module))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Text(("storage.module.scope." + module.rawValue).localized())
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    } icon: {
                        Image(systemName: module.iconName)
                            .foregroundStyle(.secondary)
                    }

                    Spacer()

                    Button("storage.data.clearAction".localized(), role: .destructive) {
                        requestClear([module])
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(service.snapshot?.canClear(module) != true)
                    .accessibilityIdentifier("clearAnalyticsModule.\(module.rawValue)")
                }
            }
        } header: { Text("storage.data.title".localized()) }
          footer: { Text("storage.data.help".localized()) }
    }

    private var maintenanceSection: some View {
        Section {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("storage.cache.clearTitle".localized())
                        .font(.body)
                    Text("storage.cache.clearSubtitle".localized())
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Spacer()

                Button("storage.cache.clearAction".localized()) {
                    Task { await service.clearCaches() }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .accessibilityIdentifier("clearAnalyticsCachesButton")
            }

        } header: { Text("storage.maintenance.title".localized()) }
    }

    /// 全部和单项共用确认与事务入口，按钮所在区块不影响实际清理范围。
    private func requestClear(_ modules: Set<AnalyticsStorageModule>) {
        pendingModules = modules
        showsClearConfirmation = true
    }

    private var selectedModuleNames: String {
        moduleNames(pendingModules, includesLegacyUsage: service.snapshot?.canClear(.clientUsage) == true)
    }

    private func moduleNames(_ modules: Set<AnalyticsStorageModule>, includesLegacyUsage: Bool) -> String {
        let names = AnalyticsStorageModule.allCases.filter {
            modules.contains($0) && ($0 != .clientUsage || includesLegacyUsage)
        }
            .map { $0.titleKey.localized() }
        let formatter = ListFormatter()
        formatter.locale = locale
        return formatter.string(from: names) ?? names.joined(separator: ", ")
    }

    private func size(_ bytes: Int64?) -> String {
        guard let bytes else { return "—" }
        return ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    private func recordSummary(_ module: AnalyticsStorageModule) -> String {
        guard let snapshot = service.snapshot else { return String(format: "storage.records.format".localized(), "—") }
        let count = snapshot.recordCounts[module] ?? 0
        // 可清除的扫描和索引数据不加入统计行数；在零行时说明清除按钮仍可用的原因。
        let key = count == 0 && snapshot.modulesWithClearableData.contains(module)
            ? "storage.records.withAuxiliaryData" : "storage.records.format"
        return String(format: key.localized(), count.formatted())
    }
}

private extension AnalyticsStorageModule {
    var iconName: String {
        switch self {
        case .dashboard: return "gauge.with.needle"
        case .clientUsage: return "chart.bar.xaxis"
        case .callAnalytics: return "desktopcomputer"
        case .quotaHistory: return "clock.arrow.circlepath"
        }
    }
}

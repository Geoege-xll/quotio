import SwiftUI

/// 本地代理的固定运行入口。进程生命周期和下载在服务层执行，卡片只呈现真实状态。
struct ProxyRuntimeCard: View {
    @Environment(QuotaViewModel.self) private var viewModel
    @State private var copyFeedback: String?

    private var manager: CLIProxyManager { viewModel.proxyManager }
    private var isBusy: Bool {
        viewModel.isRestartingProxy || manager.isStarting || manager.isStopping || manager.isDownloading
    }
    private var statusKey: String {
        if manager.isDownloading { return "runtime.installing" }
        if viewModel.isRestartingProxy { return "runtime.restarting" }
        if manager.isStopping { return "runtime.stopping" }
        if manager.isStarting { return "runtime.starting" }
        if !manager.isBinaryInstalled { return "dashboard.cliNotInstalled" }
        return manager.proxyStatus.running ? "runtime.running" : "runtime.stopped"
    }

    // 运行卡保留地址与诊断，已安装时统一走同一个重启入口。
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            // 顶部：服务器标识 + 状态胶囊与带图标的操作按钮
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .center) {
                    title
                    Spacer(minLength: 12)
                    runtimeControls
                }
                VStack(alignment: .leading, spacing: 12) {
                    title
                    runtimeControls
                }
            }



            if manager.isDownloading {
                ProgressView(value: manager.downloadProgress)
                    .accessibilityLabel("runtime.installing".localized())
            }

            // 启动或配置同步错误属于服务状态，放在遥测区之前，避免用户误认为
            // “性能与吞吐”指标本身返回了 HTTP 400。
            if let error = manager.lastError ?? viewModel.errorMessage {
                Label(error, systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(.red)
                    .textSelection(.enabled)
                Button("logs.browser.open".localized()) {
                    // 复用设置内的日志目的地，主侧栏不再常驻诊断项。
                    viewModel.currentPage = .logs
                }
                .buttonStyle(.link)
            }

            // 实时性能与吞吐遥测 (形态 B：直接内置于运行服务卡底部，反映网关实时健康与吞吐)
            Divider().opacity(0.5)
            ProxyPerformanceTelemetryView(store: viewModel.usageMonitor, isRunning: manager.proxyStatus.running)

            if let copyFeedback {
                Text(copyFeedback)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .quotioCard()
    }


    private var title: some View {
        HStack(spacing: 12) {
            // 服务器专属微质感 Squircle 底座
            ZStack {
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(
                        LinearGradient(
                            colors: [
                                Color(red: 0.15, green: 0.40, blue: 0.95),
                                Color(red: 0.10, green: 0.65, blue: 0.85)
                            ],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
                    .frame(width: 36, height: 36)
                    .shadow(color: Color.blue.opacity(0.25), radius: 4, x: 0, y: 2)

                Image(systemName: "server.rack")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(.white)
            }

            VStack(alignment: .leading, spacing: 3) {
                Text("runtime.title".localized())
                    .font(.headline)

                HStack(spacing: 5) {
                    Text((manager.allowNetworkAccess ? "runtime.network" : "runtime.localOnly").localized())
                    if manager.proxyStatus.running {
                        Text("· :\(manager.proxyStatus.port)")
                            .monospacedDigit()
                    }
                    if let pid = manager.processIdentifier {
                        Text("· PID \(pid)")
                    } else if manager.proxyStatus.running {
                        Text("runtime.unknownPID".localized())
                    }
                    if manager.proxyStatus.running {
                        Text("· " + "runtime.running".localized())
                        Button {
                            copy(manager.baseURL)
                        } label: {
                            Image(systemName: "doc.on.doc")
                                .font(.system(size: 10))
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(.secondary)
                        .help(manager.baseURL)
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
        }
    }

    private var runtimeControls: some View {
        HStack(spacing: 10) {
            if isBusy {
                ProgressView().controlSize(.small)
            }

            // 状态指示胶囊
            HStack(spacing: 6) {
                Circle()
                    .fill(manager.proxyStatus.running ? Color.green : Color.secondary.opacity(0.7))
                    .frame(width: 7, height: 7)

                Text(statusKey.localized())
                    .font(.caption.weight(.medium))
            }
            .foregroundStyle(manager.proxyStatus.running ? .green : .secondary)
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .background(
                manager.proxyStatus.running ? Color.green.opacity(0.12) : Color.secondary.opacity(0.12),
                in: Capsule()
            )

            // 已安装时由同一个 ViewModel 调度重启，服务停止时同样用它重试启动。
            Button {
                Task {
                    if manager.isBinaryInstalled {
                        await viewModel.restartProxy()
                    } else {
                        await viewModel.installDashboardProxy()
                    }
                }
            } label: {
                HStack(spacing: 5) {
                    if !manager.isBinaryInstalled {
                        Image(systemName: "arrow.down.circle.fill")
                        Text("dashboard.installCLI".localized())
                    } else {
                        Image(systemName: "arrow.clockwise")
                        Text("runtime.restart".localized())
                    }
                }
                .font(.callout.weight(.medium))
            }
            .buttonStyle(.borderedProminent)
            .tint(.blue)
            .disabled(isBusy)
            .accessibilityIdentifier(manager.isBinaryInstalled ? "dashboard.proxy.restart" : "dashboard.proxy.install")
        }
    }

    /// 剪贴板写入也检查结果，避免系统拒绝时仍显示“已复制”。
    private func copy(_ value: String) {
        NSPasteboard.general.clearContents()
        let succeeded = NSPasteboard.general.setString(value, forType: .string)
        copyFeedback = (succeeded ? "availableModels.copied" : "runtime.copyFailed").localized()
    }
}

// MARK: - Proxy Performance Telemetry (形态 B：实时网关吞吐与性能遥测)

private struct ProxyPerformanceTelemetryView: View {
    let store: UsageStatisticsStore
    var isRunning: Bool = true
    @State private var sample: (resetRevision: Int, metrics: CPAUsageEventMetrics?)?
    @Environment(\.colorScheme) private var colorScheme
    private var metrics: CPAUsageEventMetrics? {
        sample?.resetRevision == store.statisticsResetRevision ? sample?.metrics : nil
    }

    var body: some View {
        let revision = store.statisticsRevision
        let resetRevision = store.statisticsResetRevision
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "gauge.with.dots.needle.bottom.50percent")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(isRunning ? Color.accentColor : Color.secondary)
                Text("usage.dashboard.performance".localized())
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)

                if !isRunning {
                    Text("runtime.stopped".localized())
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1)
                        .background(QuotioTheme.Colors.cardInset(for: colorScheme), in: Capsule())
                }

                Spacer()
            }

            CPAUsageAdaptiveGrid(maximumColumns: 5, minimumColumnWidth: 84, spacing: 8) {
                telemetryItem(title: "RPM", value: rpmText, help: "每分钟请求数", icon: "arrow.up.arrow.down", tint: .blue)
                telemetryItem(title: "TPM", value: tpmText, help: "每分钟 Token 吞吐", icon: "number", tint: .purple)
                telemetryItem(title: "TPS", value: tpsText, help: "Token 生成速度 (t/s)", icon: "bolt.fill", tint: .orange)
                telemetryItem(title: "TTFT", value: ttftText, help: "首字响应延迟 (ms)", icon: "timer", tint: .indigo)
                telemetryItem(title: "时延", value: latencyText, help: "平均响应时延 (ms)", icon: "clock", tint: .teal)
            }
            .opacity(isRunning ? 1.0 : 0.6)
        }
        .task(id: revision) {
            let metrics = await store.queryRuntimeMetrics()
            // 清除后立即隐藏上一代指标；被取消的查询也不能用旧结果覆盖新一轮读数。
            guard !Task.isCancelled, revision == store.statisticsRevision,
                  resetRevision == store.statisticsResetRevision else { return }
            sample = (resetRevision, metrics)
        }
    }

    private var rpmText: String {
        guard let rpm = metrics?.rpm, metrics?.requests ?? 0 > 0 else { return "—" }
        return String(format: "%.1f", rpm)
    }

    private var tpmText: String {
        guard let tpm = metrics?.tpm, metrics?.requests ?? 0 > 0 else { return "—" }
        return Int(tpm).formattedCompact
    }

    private var tpsText: String {
        guard let tps = metrics?.tps else { return "—" }
        return String(format: "%.1f", tps)
    }

    private var ttftText: String {
        guard let ttft = metrics?.ttft else { return "—" }
        return String(format: "%.0f ms", ttft)
    }

    private var latencyText: String {
        guard let latency = metrics?.latency else { return "—" }
        return String(format: "%.0f ms", latency)
    }

    private func telemetryItem(title: String, value: String, help: String, icon: String, tint: Color) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 4) {
                Image(systemName: icon)
                    .font(.system(size: 9))
                    .foregroundStyle(tint)
                Text(title)
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.secondary)
            }
            Text(value)
                .font(.callout.weight(.semibold))
                .monospacedDigit()
                .foregroundStyle(value == "—" ? .secondary : .primary)
                .lineLimit(1)
                .minimumScaleFactor(0.75)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(QuotioTheme.Colors.cardInset(for: colorScheme), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .help(help)
    }
}

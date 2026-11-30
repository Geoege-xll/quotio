import SwiftUI

/// 最近执行和执行列表复用同一行，组内标题固定显示，较长的名称或账号仅压缩自己的值。
struct RoutingUpstreamIdentityView: View {
    @Environment(\.colorScheme) private var colorScheme

    let provider: CustomProvider?
    let accountName: String

    private var providerTitle: String { "routing.provider.title".localized() }
    private var accountTitle: String { "routing.detail.executedAccount".localized() }
    var providerName: String { CPARoutingPresentation.upstreamProviderName(provider) }
    var summary: String { "\(providerTitle) \(providerName), \(accountTitle) \(accountName)" }

    var body: some View {
        HStack(spacing: 12) {
            HStack(spacing: 4) {
                providerIcon
                    .frame(width: 12, height: 12)
                    .accessibilityHidden(true)
                title(providerTitle)
                value(providerName)
            }
            HStack(spacing: 4) {
                title(accountTitle)
                value(accountName)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(QuotioTheme.Colors.cardElevated(for: colorScheme), in: Capsule())
            }
        }
        .help(summary)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: summary))
    }

    private func title(_ text: String) -> some View {
        Text(verbatim: text)
            .font(.system(size: 10))
            .foregroundStyle(.secondary)
            .fixedSize()
    }

    private func value(_ text: String) -> some View {
        Text(verbatim: text)
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(.primary)
            .lineLimit(1)
            .truncationMode(.middle)
    }

    @ViewBuilder
    private var providerIcon: some View {
        // 复用账号管理的品牌图标，未知服务商和通用兼容连接用服务器图形。
        if let accountProvider = provider?.type.quotaProvider {
            ProviderIcon(provider: accountProvider, size: 12)
        } else if let provider, (provider.type != .openaiCompatibility || provider.isOfficialOpenAIEndpoint),
                  let icon = ImageCacheService.shared.image(named: provider.type.providerIconName, size: 12) {
            Image(nsImage: icon).resizable().scaledToFit()
        } else {
            Image(systemName: "server.rack")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
        }
    }
}

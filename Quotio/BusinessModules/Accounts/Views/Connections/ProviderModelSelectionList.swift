import SwiftUI

/// 三类表单复用原模型行的勾选、搜索和批量操作。批量操作只影响目录中的 ID，
/// 不撤销服务商未报告的旧别名或手工添加的模型。
struct ProviderModelSelectionList: View {
    @Binding var selection: ProviderModelSelection
    @State private var search = ""

    var body: some View {
        let models = CustomProviderSheet.matchingModels(from: selection.catalog, search: search)
        VStack(alignment: .leading, spacing: 8) {
            QuotioCapsuleTextField("customProviders.searchModels".localized(), text: $search, systemImage: "magnifyingglass")
            if models.isEmpty {
                Text("customProviders.noMatchingModels".localized())
                    .font(.caption).foregroundStyle(.secondary)
            } else {
                ScrollView {
                    let selectedIDs = selection.selectedIDs
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(models) { model in
                            ModelSelectionRowView(model: model, isSelected: selectedIDs.contains(model.id)) {
                                selection.setEnabled(!selection.selectedIDs.contains(model.id), id: model.id)
                            }
                        }
                    }
                }
                .frame(maxHeight: 200)
            }
            Text(String(format: "customProviders.selectedModels".localized(), selection.selectedIDs.count))
                .font(.caption).foregroundStyle(.secondary).monospacedDigit()
            HStack(spacing: 8) {
                Button("customProviders.selectAll".localized()) {
                    for model in selection.catalog { selection.setEnabled(true, id: model.id) }
                }
                Button("customProviders.deselectAll".localized()) {
                    for model in selection.catalog { selection.setEnabled(false, id: model.id) }
                }
            }
            .buttonStyle(.quotioMicroCapsule)
        }
    }
}

/// 主流与 GLM 使用同一个目录请求和编辑入口。任务随表单、请求令牌和凭据生命周期取消。
struct ProviderModelMappingSection: View {
    @Binding var selection: ProviderModelSelection
    let type: CustomProviderType
    @Binding var baseURL: String
    @Binding var apiKey: String

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("customProviders.modelMapping".localized()).font(.headline)
                Spacer()
                Button {
                    selection.begin(baseURL: baseURL, apiKey: apiKey)
                } label: {
                    if selection.request != nil {
                        SmallProgressView().accessibilityLabel("agents.models.catalogLoading".localized())
                    } else {
                        Label("customProviders.fetchModels".localized(), systemImage: "arrow.clockwise")
                    }
                }
                .buttonStyle(.quotioMicroCapsule)
                .disabled(selection.request != nil || apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            Text("customProviders.selectModelsHint".localized()).font(.caption).foregroundStyle(.secondary)
            if let feedback = selection.feedbackKey {
                Text(feedback.localized()).font(.caption).foregroundStyle(.secondary)
            }
            if !selection.catalog.isEmpty {
                ProviderModelSelectionList(selection: $selection)
            }
            let enabledMappingIDs = Set(selection.enabledMappings.map(\.id))
            ForEach($selection.mappings) { $model in
                if enabledMappingIDs.contains(model.id) {
                    HStack(spacing: 6) {
                        QuotioCapsuleTextField("customProviders.upstreamModel".localized(), text: $model.name)
                        QuotioCapsuleTextField("customProviders.localAlias".localized(), text: $model.alias)
                        Button(role: .destructive) {
                            let id = model.id
                            selection.mappings.removeAll { $0.id == id }
                        } label: {
                            Image(systemName: "minus.circle")
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("action.delete".localized())
                    }
                }
            }
            Button {
                selection.mappings.append(ModelMapping(name: "", alias: ""))
            } label: {
                Label("customProviders.addMapping".localized(), systemImage: "plus")
            }
            .buttonStyle(.quotioMicroCapsule)
        }
        .quotioInsetCard()
        .task(id: selection.request?.id) { [request = selection.request] in
            guard let request else { return }
            do {
                let catalog = try await CustomProviderService.fetchProviderModels(
                    providerType: type, baseURL: request.baseURL, apiKey: request.apiKey)
                selection.complete(request, baseURL: baseURL, apiKey: apiKey, models: catalog)
            } catch {
                let failure = (error as? URLError)?.code == .timedOut
                    ? "agents.models.requestTimedOut" : "agents.models.failed"
                selection.complete(request, baseURL: baseURL, apiKey: apiKey, models: nil, failureKey: failure)
            }
        }
        .onChange(of: baseURL) { selection.invalidateCatalog() }
        .onChange(of: apiKey) { selection.invalidateCatalog() }
        .onDisappear { selection.invalidateCatalog() }
    }
}

private struct ModelSelectionRowView: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @FocusState private var isFocused: Bool
    let model: AvailableModel
    let isSelected: Bool
    let onToggle: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: onToggle) {
            HStack(spacing: 10) {
                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(isSelected ? Color.accentColor : .secondary.opacity(0.6))

                VStack(alignment: .leading, spacing: 1) {
                    Text(model.name)
                        .font(.subheadline)
                        .foregroundStyle(.primary)
                    if model.id != model.name {
                        Text(model.id)
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                    }
                }

                Spacer()
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(
                RoundedRectangle(cornerRadius: QuotioTheme.Radius.sm, style: .continuous)
                    .fill(isHovered ? QuotioTheme.Colors.cardElevated(for: colorScheme).opacity(0.6) : Color.clear)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focused($isFocused)
        .overlay {
            if isFocused {
                RoundedRectangle(cornerRadius: QuotioTheme.Radius.sm, style: .continuous)
                    .strokeBorder(Color.accentColor, lineWidth: 2)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
        // 选中状态同时交给系统辅助功能，读屏不依赖圆形图标或强调色。
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .onHover { hovering in
            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.12)) {
                isHovered = hovering
            }
        }
    }
}

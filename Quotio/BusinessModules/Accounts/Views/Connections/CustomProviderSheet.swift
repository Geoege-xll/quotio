//
//  CustomProviderSheet.swift
//  Quotio - Custom AI provider add/edit modal
//

import SwiftUI

struct CustomProviderSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme

    let provider: CustomProvider?
    let initialProviderType: CustomProviderType
    private let isAddingOfficialOpenAI: Bool
    let onSave: (CustomProvider) -> Void

    init(
        provider: CustomProvider?,
        initialProviderType: CustomProviderType = .openaiCompatibility,
        isAddingOfficialOpenAI: Bool = false,
        onSave: @escaping (CustomProvider) -> Void
    ) {
        self.provider = provider
        self.initialProviderType = initialProviderType
        // 预设只约束新建流程。稍后通过现有入口编辑已保存的供应商时，仍加载它自己的配置。
        self.isAddingOfficialOpenAI = provider == nil && isAddingOfficialOpenAI
        self.onSave = onSave
        if self.isAddingOfficialOpenAI {
            _name = State(initialValue: "OpenAI")
        }
    }
    
    // MARK: - Form State
    
    @State private var name: String = ""
    @State private var providerType: CustomProviderType = .openaiCompatibility
    @State private var baseURL: String = ""
    /// 协议选择属于原表单草稿，保存仍走原服务和 CPA 同步事务；不另建连接状态或请求任务。
    @State private var apiProtocol: CustomProviderAPIProtocol = .automatic
    @State private var prefix: String = ""
    @State private var apiKeys: [CustomAPIKeyEntry] = [CustomAPIKeyEntry(apiKey: "")]
    @State private var weightDrafts: [UUID: String] = [:]
    @State private var observedWeights: [UUID: Int] = [:]
    @State private var modelSelection = ProviderModelSelection()
    @State private var headers: [CustomHeader] = []
    @State private var isEnabled: Bool = true
    
    @State private var validationErrors: [String] = []
    @State private var showValidationAlert = false
    @State private var isTestingConnection = false
    @State private var testError: String?
    // 取消后可能仍收到此前请求的结果，关闭标记让旧表单失去保存资格。
    @State private var didClose = false
    // 目录读取和保存验证同用一个任务，由现有表单在关闭时取消并释放。
    @State private var officialOpenAICatalogTask: Task<Void, Never>?
    
    // Model fetching state
    @State private var isLoadingOfficialModels = false
    @State private var customProviderTask: Task<Void, Never>?
    private var isLoadingModels: Bool { isLoadingOfficialModels || modelSelection.request != nil }
    @State private var modelFetchError: String?

    private static let selectableProviderTypes = CustomProviderType.allCases.filter {
        $0 != .clinePass
            && $0 != .deepseekCompatibility
            && $0 != .moonshotCompatibility
            && $0 != .minimaxCompatibility
    }

    private static let clinePassModels = [
        AvailableModel(id: "cline-pass/glm-5.2", name: "GLM-5.2", provider: "clinepass", isDefault: false),
        AvailableModel(id: "cline-pass/kimi-k3", name: "Kimi K3", provider: "clinepass", isDefault: false),
        AvailableModel(id: "cline-pass/kimi-k2.7-code", name: "Kimi K2.7 Code", provider: "clinepass", isDefault: false),
        AvailableModel(id: "cline-pass/kimi-k2.6", name: "Kimi K2.6", provider: "clinepass", isDefault: false),
        AvailableModel(id: "cline-pass/deepseek-v4-pro", name: "DeepSeek V4 Pro", provider: "clinepass", isDefault: false),
        AvailableModel(id: "cline-pass/deepseek-v4-flash", name: "DeepSeek V4 Flash", provider: "clinepass", isDefault: false),
        AvailableModel(id: "cline-pass/mimo-v2.5", name: "MiMo-V2.5", provider: "clinepass", isDefault: false),
        AvailableModel(id: "cline-pass/mimo-v2.5-pro", name: "MiMo-V2.5-Pro", provider: "clinepass", isDefault: false),
        AvailableModel(id: "cline-pass/minimax-m3", name: "MiniMax M3", provider: "clinepass", isDefault: false),
        AvailableModel(id: "cline-pass/qwen3.7-max", name: "Qwen3.7 Max", provider: "clinepass", isDefault: false),
        AvailableModel(id: "cline-pass/qwen3.7-plus", name: "Qwen3.7 Plus", provider: "clinepass", isDefault: false),
    ]
    
    private var isEditing: Bool {
        provider != nil
    }
    
    var body: some View {
        VStack(spacing: 0) {
            headerView

            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    // Step 1: Provider name and type
                    if providerType != .clinePass {
                        basicInfoSection
                    }

                    if providerType == .openaiCompatibility {
                        // 默认收起，普通用户无需理解通道；保留显式 Chat 选择以兼容尚不支持 Responses 的旧型号。
                        DisclosureGroup("customProviders.protocol.advanced".localized()) {
                            VStack(alignment: .leading, spacing: 8) {
                                QuotioCapsuleSegmentedControl(options: CustomProviderAPIProtocol.allCases,
                                    selection: $apiProtocol, size: .small) { item, _ in
                                    Text(item.title)
                                }
                                Text("customProviders.protocol.info".localized())
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            .padding(.top, 8)
                        }
                    }

                    // Step 2: API Keys (needed before fetching models)
                    apiKeysSection

                    // Step 3: Model selection (requires API key to fetch)
                    if providerType.supportsModelMapping {
                        modelMappingSection
                    }

                    // Step 4: Custom headers (optional)
                    if providerType.supportsCustomHeaders && !isAddingOfficialOpenAI {
                        customHeadersSection
                    }

                    // Step 5: Enable toggle
                    if providerType != .clinePass {
                        enabledSection
                    }
                }
                .padding(20)
            }
            .disabled(isTestingConnection)

            footerView
        }
        .background(QuotioTheme.Colors.cardBackground(for: colorScheme))
        .frame(width: 600, height: 700)
        .onAppear {
            loadProviderData()
        }
        .onDisappear { cancelRequests() }
        .onChange(of: baseURL) { invalidateCatalog() }
        .onChange(of: providerType) { invalidateCatalog() }
        .onChange(of: apiKeys.first?.apiKey) { invalidateCatalog() }
        .onChange(of: headers) { invalidateCatalog() }
        .alert("customProviders.validationError".localized(), isPresented: $showValidationAlert) {
            Button("action.ok".localized(), role: .cancel) {
                testError = nil
            }
        } message: {
            if let error = testError {
                Text(error)
            } else {
                Text(validationErrors.joined(separator: "\n"))
            }
        }
    }
    
    // MARK: - Header
    
    private var headerView: some View {
        HStack(spacing: 16) {
            if providerType == .clinePass {
                ProviderIcon(provider: .clinePass, size: 24)
            } else {
                Image(providerType.menuBarIconName)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .frame(width: 24, height: 24)
            }
            
            VStack(alignment: .leading, spacing: 2) {
                Text(isAddingOfficialOpenAI ? "customProviders.openAIOfficial".localized()
                    : isEditing ? "customProviders.edit".localized() : "customProviders.add".localized())
                    .font(.headline)
                
                Text(providerType.localizedDescription)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
            
            Spacer()

            // Close (26pt circular target per design spec)
            QuotioCircularIconButton(systemImage: "xmark") {
                closeSheet()
            }
            .accessibilityLabel("action.cancel".localized())
        }
        .padding(20)
    }

    // MARK: - Step Pill

    /// Compact capsule step badge (des-pill-002: 18pt height, 11pt semibold).
    private func stepPill(_ number: Int) -> some View {
        Text("Step \(number)")
            .font(.system(size: 11, weight: .semibold))
            .monospacedDigit()
            .foregroundStyle(.secondary)
            .padding(.horizontal, 9)
            .frame(height: 18)
            .background(
                Capsule().fill(QuotioTheme.Colors.cardTag(for: colorScheme))
            )
    }
    
    // MARK: - Basic Info Section
    
    private var basicInfoSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("customProviders.basicInfo".localized())
                    .font(.headline)
                stepPill(1)
            }

            VStack(alignment: .leading, spacing: 8) {
                Text("customProviders.providerName".localized())
                    .font(.subheadline)
                    .foregroundStyle(.secondary)

                QuotioCapsuleTextField("e.g., OpenRouter, Ollama Local", text: $name)
            }
            
            VStack(alignment: .leading, spacing: 8) {
                Text("customProviders.providerType".localized())
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                
                Menu {
                    ForEach(Self.selectableProviderTypes) { type in
                        Button {
                            providerType = type
                            if baseURL.isEmpty, let defaultURL = type.defaultBaseURL {
                                baseURL = defaultURL
                            }
                        } label: {
                            HStack {
                                Image(type.menuBarIconName)
                                Text(type.localizedDisplayName)
                            }
                        }
                    }
                } label: {
                    HStack(spacing: 8) {
                        Image(providerType.menuBarIconName)
                            .resizable()
                            .aspectRatio(contentMode: .fit)
                            .frame(width: 16, height: 16)

                        Text(providerType.localizedDisplayName)
                            .font(.body)
                            .foregroundStyle(.primary)

                        Spacer()

                        Image(systemName: "chevron.up.chevron.down")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.tertiary)
                    }
                    .padding(.horizontal, 14)
                    .frame(height: 32)
                    .background(
                        Capsule().fill(QuotioTheme.Colors.cardInset(for: colorScheme))
                    )
                    .overlay(
                        Capsule().strokeBorder(QuotioTheme.Colors.sidebarBorder(for: colorScheme), lineWidth: 0.5)
                    )
                }
                .menuStyle(.borderlessButton)
                .disabled(isAddingOfficialOpenAI)
            }
            
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("customProviders.baseURL".localized())
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    
                    if !providerType.requiresBaseURL, let defaultURL = providerType.defaultBaseURL {
                        Text("(default: \(defaultURL))")
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                    }
                }
                
                if isAddingOfficialOpenAI {
                    // 官方地址以可读文本呈现。请求与保存从同一常量取值，表单草稿不参与寻址。
                    Text(CustomProvider.officialOpenAIBaseURL)
                        .font(.body.monospaced())
                        .textSelection(.enabled)
                } else {
                    QuotioCapsuleTextField(
                        providerType.defaultBaseURL ?? "https://api.example.com",
                        text: $baseURL,
                        systemImage: "network",
                        monospaced: true
                    )
                    .disabled(providerType == .clinePass)
                }
            }

            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("customProviders.prefix".localized())
                        .font(.subheadline)
                        .foregroundStyle(.secondary)

                    Text("(\("customProviders.optional".localized()))")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                }

                QuotioCapsuleTextField("customProviders.prefixHint".localized(), text: $prefix, systemImage: "tag")
            }
        }
        .quotioInsetCard()
    }

    // MARK: - API Keys Section

    private var apiKeysSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("customProviders.apiKeys".localized())
                    .font(.headline)
                stepPill(providerType == .clinePass ? 1 : 2)

                Spacer()

                if providerType != .clinePass && !isAddingOfficialOpenAI {
                    Button {
                        apiKeys.append(CustomAPIKeyEntry(apiKey: ""))
                    } label: {
                        Label("customProviders.addKey".localized(), systemImage: "plus")
                    }
                    .buttonStyle(.quotioMicroCapsule)
                }
            }

            ForEach(Array(apiKeys.enumerated()), id: \.offset) { index, _ in
                apiKeyRow(index: index)
            }
            Divider().opacity(0.3)
            CPAProviderWeightsSection(keys: apiKeys, observed: observedWeights, drafts: $weightDrafts, isCard: false)
        }
        .quotioInsetCard()
    }

    private func apiKeyRow(index: Int) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("API Key #\(index + 1)")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)

                Spacer()

                if apiKeys.count > 1 {
                    QuotioCircularIconButton(systemImage: "trash", tint: .red, backgroundTint: .red) {
                        apiKeys.remove(at: index)
                    }
                }
            }

            QuotioCapsuleSecureField("customProviders.apiKeys".localized(), text: Binding(
                get: { apiKeys[safe: index]?.apiKey ?? "" },
                set: { key in
                    guard index < apiKeys.count else { return }
                    apiKeys[index].apiKey = key
                }
            ), systemImage: "key")

            if !isAddingOfficialOpenAI {
                QuotioCapsuleTextField("customProviders.proxyURL".localized(), text: Binding(
                    get: { apiKeys[safe: index]?.proxyURL ?? "" },
                    set: { if index < apiKeys.count { apiKeys[index].proxyURL = $0.isEmpty ? nil : $0 } }
                ), systemImage: "globe", monospaced: true)
            }
        }
        .padding(12)
        .background(QuotioTheme.Colors.cardBackground(for: colorScheme))
        .clipShape(RoundedRectangle(cornerRadius: QuotioTheme.Radius.md, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: QuotioTheme.Radius.md, style: .continuous)
                .strokeBorder(QuotioTheme.Colors.sidebarBorder(for: colorScheme), lineWidth: 0.5)
        )
    }
    
    // MARK: - Model Mapping Section
    
    /// 只搜索当前接口实际返回的目录，不再维护“热门型号”白名单或注入静态候选。
    /// 保留服务返回的自定义／历史别名及所有条目；搜索覆盖完整目录，不会因热门区而隐藏剩余模型。
    nonisolated static func matchingModels(from models: [AvailableModel], search: String) -> [AvailableModel] {
        models.filter {
            search.isEmpty || $0.name.localizedCaseInsensitiveContains(search) || $0.id.localizedCaseInsensitiveContains(search)
        }
    }

    private var modelMappingSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    HStack {
                        Text("customProviders.modelMapping".localized())
                            .font(.headline)
                        stepPill(providerType == .clinePass ? 2 : 3)
                    }
                    
                    Text((isAddingOfficialOpenAI
                        ? "customProviders.selectModelsHint"
                        : "customProviders.modelMappingDesc").localized())
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                
                Spacer()
                
                if providerType != .clinePass {
                    if isLoadingModels {
                        ProgressView()
                            .scaleEffect(0.6)
                    } else {
                        Button {
                            fetchModelsFromAPI()
                        } label: {
                            Label("customProviders.fetchModels".localized(), systemImage: "arrow.clockwise")
                        }
                        .buttonStyle(.quotioMicroCapsule)
                        .disabled(apiKeys.first?.apiKey.trimmingCharacters(in: .whitespaces).isEmpty ?? true)
                    }
                }
            }
            
            // Show fetch error if any
            if let error = modelFetchError ?? modelSelection.feedbackKey?.localized() {
                HStack {
                    Image(systemName: "exclamationmark.triangle")
                        .foregroundStyle(.orange)
                    Text(error)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            
            if !modelSelection.catalog.isEmpty {
                ProviderModelSelectionList(selection: $modelSelection)
            }
            if providerType != .clinePass && !isAddingOfficialOpenAI {
                manualModelEntry
            }
        }
        .quotioInsetCard()
    }

    private var manualModelEntry: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("customProviders.enterManually".localized())
                .font(.caption)
                .foregroundStyle(.tertiary)

            Button {
                modelSelection.mappings.append(ModelMapping(name: "", alias: ""))
            } label: {
                Label("customProviders.addMapping".localized(), systemImage: "plus")
            }
            .buttonStyle(.quotioMicroCapsule)

            let enabledIDs = Set(modelSelection.enabledMappings.map(\.id))
            if enabledIDs.isEmpty {
                Text("customProviders.noMappings".localized())
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                    .padding(.vertical, 8)
            } else {
                ForEach(Array(modelSelection.mappings.enumerated()), id: \.element.id) { index, model in
                    if enabledIDs.contains(model.id) { modelMappingRow(index: index) }
                }
            }
        }
    }

    private func modelMappingRow(index: Int) -> some View {
        VStack(spacing: 8) {
            HStack(spacing: 12) {
                QuotioCapsuleTextField("customProviders.upstreamModel".localized(), text: Binding(
                    get: { modelSelection.mappings[safe: index]?.name ?? "" },
                    set: { if index < modelSelection.mappings.count { modelSelection.mappings[index].name = $0 } }
                ))

                Image(systemName: "arrow.right")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.tertiary)

                QuotioCapsuleTextField("customProviders.localAlias".localized(), text: Binding(
                    get: { modelSelection.mappings[safe: index]?.alias ?? "" },
                    set: { if index < modelSelection.mappings.count { modelSelection.mappings[index].alias = $0 } }
                ))

                QuotioCircularIconButton(systemImage: "trash", tint: .red, backgroundTint: .red) {
                    modelSelection.mappings.remove(at: index)
                }
            }

            HStack(spacing: 8) {
                Text("customProviders.thinkingBudget".localized())
                    .font(.caption)
                    .foregroundStyle(.secondary)

                QuotioCapsuleTextField("customProviders.thinkingBudgetHint".localized(), text: Binding(
                    get: { modelSelection.mappings[safe: index]?.thinkingBudget ?? "" },
                    set: { if index < modelSelection.mappings.count { modelSelection.mappings[index].thinkingBudget = $0.isEmpty ? nil : $0 } }
                ), showsClearButton: false)
                .frame(maxWidth: 200)

                Spacer()
            }
            .padding(.leading, 4)
        }
        .padding(12)
        .background(QuotioTheme.Colors.cardBackground(for: colorScheme))
        .clipShape(RoundedRectangle(cornerRadius: QuotioTheme.Radius.md, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: QuotioTheme.Radius.md, style: .continuous)
                .strokeBorder(QuotioTheme.Colors.sidebarBorder(for: colorScheme), lineWidth: 0.5)
        )
    }

    // MARK: - Custom Headers Section

    private var customHeadersSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("customProviders.customHeaders".localized())
                        .font(.headline)

                    Text("customProviders.customHeadersDesc".localized())
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Spacer()

                Button {
                    headers.append(CustomHeader(key: "", value: ""))
                } label: {
                    Label("customProviders.addHeader".localized(), systemImage: "plus")
                }
                .buttonStyle(.quotioMicroCapsule)
            }

            if headers.isEmpty {
                Text("customProviders.noHeaders".localized())
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                    .padding(.vertical, 8)
            } else {
                ForEach(Array(headers.enumerated()), id: \.offset) { index, _ in
                    customHeaderRow(index: index)
                }
            }
        }
        .quotioInsetCard()
    }

    private func customHeaderRow(index: Int) -> some View {
        HStack(spacing: 12) {
            QuotioCapsuleTextField("customProviders.headerName".localized(), text: Binding(
                get: { headers[safe: index]?.key ?? "" },
                set: { if index < headers.count { headers[index].key = $0 } }
            ), showsClearButton: false)

            Text(":")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.tertiary)

            QuotioCapsuleTextField("customProviders.headerValue".localized(), text: Binding(
                get: { headers[safe: index]?.value ?? "" },
                set: { if index < headers.count { headers[index].value = $0 } }
            ), showsClearButton: false)

            QuotioCircularIconButton(systemImage: "trash", tint: .red, backgroundTint: .red) {
                headers.remove(at: index)
            }
        }
        .padding(10)
        .background(QuotioTheme.Colors.cardBackground(for: colorScheme))
        .clipShape(RoundedRectangle(cornerRadius: QuotioTheme.Radius.md, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: QuotioTheme.Radius.md, style: .continuous)
                .strokeBorder(QuotioTheme.Colors.sidebarBorder(for: colorScheme), lineWidth: 0.5)
        )
    }

    // MARK: - Enabled Section

    private var enabledSection: some View {
        HStack {
            Toggle("customProviders.enableProvider".localized(), isOn: $isEnabled)
                .toggleStyle(.switch)
                .disabled(providerType == .clinePass)

            Spacer()

            if !isEnabled {
                Text("customProviders.disabledNote".localized())
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .quotioInsetCard()
    }
    
    // MARK: - Footer
    
    private var footerView: some View {
        HStack {
            Button("action.cancel".localized()) {
                closeSheet()
            }
            .buttonStyle(.quotioSecondaryCapsule)
            .keyboardShortcut(.escape)
            
            Spacer()
            
            if isTestingConnection {
                HStack(spacing: 8) {
                    ProgressView()
                        .scaleEffect(0.7)
                    Text("customProviders.testing".localized())
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }
            
            Button(isEditing ? "customProviders.saveChanges".localized() : "customProviders.addProvider".localized()) {
                saveProvider()
            }
            .keyboardShortcut(.return, modifiers: .command)
            .buttonStyle(.quotioPrimaryCapsule)
            .disabled(isTestingConnection || isLoadingModels)
        }
        .padding(20)
    }
    
    // MARK: - Actions

    private func closeSheet() {
        cancelRequests()
        dismiss()
    }

    private func cancelRequests() {
        didClose = true
        officialOpenAICatalogTask?.cancel()
        officialOpenAICatalogTask = nil
        customProviderTask?.cancel()
        customProviderTask = nil
        modelSelection.invalidateCatalog()
    }

    private func invalidateCatalog() {
        // 改动输入立即废弃候选，已配置映射继续作为草稿保留。ClinePass 仍使用自身固定目录。
        guard providerType != .clinePass else {
            modelSelection.replaceCatalog(Self.clinePassModels)
            return
        }
        modelSelection.invalidateCatalog()
        modelFetchError = nil
        officialOpenAICatalogTask?.cancel()
        customProviderTask?.cancel()
    }

    private func loadProviderData() {
        guard let provider = provider else {
            if isAddingOfficialOpenAI { return }
            providerType = initialProviderType
            if initialProviderType == .clinePass {
                name = nextAvailableClinePassName()
                baseURL = initialProviderType.defaultBaseURL ?? ""
                apiKeys = [CustomAPIKeyEntry(apiKey: "")]
                modelSelection.replaceCatalog(Self.clinePassModels)
                isEnabled = true
            }
            return
        }
        
        name = provider.type == .clinePass && provider.name.isEmpty
            ? nextAvailableClinePassName()
            : provider.name
        providerType = provider.type
        apiProtocol = provider.apiProtocol
        baseURL = provider.type == .clinePass
            ? (provider.type.defaultBaseURL ?? provider.baseURL)
            : normalizedBaseURL(provider.baseURL, for: provider.type)
        prefix = provider.prefix ?? ""
        apiKeys = provider.type == .clinePass
            ? [provider.apiKeys.first ?? CustomAPIKeyEntry(apiKey: "")]
            : provider.apiKeys
        // 旧本地 JSON 不含权重时，回填唯一匹配的 CPA 配置值；本轮未编辑的权重不会变成 1。
        observedWeights = CustomProviderService.shared.routingWeights(for: provider,
            configPath: CLIProxyManager.shared.configPath)
        modelSelection.mappings = provider.models
        headers = provider.headers
        isEnabled = provider.type == .clinePass ? true : provider.isEnabled

        if provider.type == .clinePass {
            modelSelection.replaceCatalog(Self.clinePassModels)
        }
        
    }

    private func normalizedBaseURL(_ rawValue: String, for type: CustomProviderType) -> String {
        let trimmed = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (type == .openaiCompatibility || type == .codexCompatibility), !trimmed.isEmpty,
              var components = URLComponents(string: trimmed) else {
            return trimmed
        }

        if baseURLIncludesVersion(components.path) {
            return components.string ?? trimmed
        }

        if components.path.isEmpty || components.path == "/" {
            components.path = "/v1"
        } else if components.path.hasSuffix("/") {
            components.path += "v1"
        } else {
            components.path += "/v1"
        }

        return components.string ?? trimmed
    }

    private func baseURLIncludesVersion(_ path: String) -> Bool {
        guard let lastSegment = path.split(separator: "/").last else { return false }
        return isVersionPathSegment(lastSegment)
    }

    private func isVersionPathSegment(_ segment: Substring) -> Bool {
        guard segment.first == "v" else { return false }

        let remainder = segment.dropFirst()
        guard let firstCharacter = remainder.first, firstCharacter.isNumber else {
            return false
        }

        return remainder.allSatisfy { $0.isNumber || $0.isLetter }
    }
    
    private func fetchModelsFromAPI() {
        if isAddingOfficialOpenAI {
            loadOfficialOpenAICatalog()
            return
        }

        if providerType == .clinePass {
            modelSelection.replaceCatalog(Self.clinePassModels)
            modelFetchError = nil
            return
        }

        guard let key = apiKeys.first?.apiKey, !key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        let type = providerType
        let base = effectiveCatalogBaseURL
        let requestHeaders = catalogHeaders
        if let error = CustomHeader.validationErrors(in: requestHeaders).first {
            modelFetchError = error
            return
        }
        modelFetchError = nil
        modelSelection.begin(baseURL: base, apiKey: key)
        guard let request = modelSelection.request else { return }
        customProviderTask = Task {
            let catalog: [AvailableModel]?
            var feedback = "agents.models.failed"
            do {
                catalog = try await CustomProviderService.fetchCompatibleProviderModels(
                    providerType: type, baseURL: request.baseURL, apiKey: request.apiKey, headers: requestHeaders)
            } catch {
                catalog = nil
                if (error as? URLError)?.code == .timedOut { feedback = "agents.models.requestTimedOut" }
            }
            // 同时核对实际字段，即使 SwiftUI 的 onChange 尚未运行也不会采用上一来源。
            guard type == providerType, requestHeaders == catalogHeaders else { return }
            modelSelection.complete(request, baseURL: effectiveCatalogBaseURL, apiKey: apiKeys.first?.apiKey ?? "",
                                    models: catalog, failureKey: feedback)
        }
    }

    private var effectiveCatalogBaseURL: String {
        baseURL.isEmpty ? providerType.defaultBaseURL ?? "" : normalizedBaseURL(baseURL, for: providerType)
    }

    private var catalogHeaders: [CustomHeader] {
        providerType.supportsCustomHeaders ? CustomHeader.canonicalized(headers) : []
    }

    private func saveProvider() {
        // 保存和刷新共用原表单任务的忙碌状态，连续快捷键不能提交两次或竞争更新目录。
        guard !didClose, !isTestingConnection, !isLoadingModels else { return }
        // Clear previous errors
        testError = nil
        let weightedKeys: [CustomAPIKeyEntry]
        do { weightedKeys = try CustomAPIKeyEntry.applyingRoutingWeights(apiKeys, drafts: weightDrafts, observed: observedWeights) }
        catch {
            testError = error.localizedDescription
            showValidationAlert = true
            return
        }
        
        // Build provider
        let keysToSave: [CustomAPIKeyEntry]
        if isAddingOfficialOpenAI {
            // 只保存本轮探测的那把 Key，去掉粘贴时附带的空白，同时排除草稿中的代理配置。
            keysToSave = weightedKeys.prefix(1).compactMap { entry in
                var key = entry
                key.apiKey = key.apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
                key.proxyURL = nil
                return key.apiKey.isEmpty ? nil : key
            }
        } else {
            keysToSave = weightedKeys.filter { !$0.apiKey.trimmingCharacters(in: .whitespaces).isEmpty }
        }

        var newProvider = CustomProvider(
            id: provider?.id ?? UUID(),
            name: name.trimmingCharacters(in: .whitespaces),
            type: isAddingOfficialOpenAI ? .openaiCompatibility : providerType,
            baseURL: isAddingOfficialOpenAI ? CustomProvider.officialOpenAIBaseURL
                : providerType == .clinePass ? (providerType.defaultBaseURL ?? baseURL)
                : normalizedBaseURL(baseURL, for: providerType),
            prefix: prefix.trimmingCharacters(in: .whitespaces).isEmpty ? nil : prefix.trimmingCharacters(in: .whitespaces),
            apiKeys: keysToSave,
            // 自定义头在一般表单可以覆盖 Authorization、Host，官方添加时不让它们进入请求或持久化数据。
            headers: providerType.supportsCustomHeaders && !isAddingOfficialOpenAI
                ? CustomHeader.canonicalized(headers)
                : [],
            isEnabled: isEnabled,
            createdAt: provider?.createdAt ?? Date(),
            updatedAt: Date(),
            apiProtocol: apiProtocol
        )
        
        let updated = modelSelection.applying(to: newProvider, existing: provider)
        guard isAddingOfficialOpenAI || updated != nil else {
            testError = "customProviders.models.required".localized()
            showValidationAlert = true
            return
        }
        if let updated { newProvider = updated }
        validationErrors = CustomProviderService.shared.validateProvider(newProvider)
        
        if !validationErrors.isEmpty {
            showValidationAlert = true
            return
        }

        if isAddingOfficialOpenAI {
            loadOfficialOpenAICatalog(saving: newProvider)
            return
        }
        
        isTestingConnection = true
        customProviderTask = Task {
            defer { isTestingConnection = false }
            do {
                let success = try await testConnection(provider: newProvider)
                guard success, !Task.isCancelled, !didClose else { return }
                onSave(newProvider)
                closeSheet()
            } catch {
                guard !Task.isCancelled, !didClose else { return }
                testError = (error as? CustomProviderTestError)?.localizedDescription ?? "remote.test.failed".localized()
                showValidationAlert = true
            }
        }
    }

    /// 官方添加只注册这把 Key 的最新目录中明确选中的模型。目录变化时拒绝保存，
    /// 由界面保留仍然可用的选择并提示复核，避免写入空目录或悄悄丢掉已选模型。
    static func verifiedOfficialOpenAIProvider(
        _ draft: CustomProvider,
        selectedIDs: Set<String>,
        catalog: [AvailableModel]
    ) -> CustomProvider? {
        let availableIDs = Set(catalog.map(\.id))
        guard !selectedIDs.isEmpty, selectedIDs.isSubset(of: availableIDs) else { return nil }
        var selection = ProviderModelSelection()
        selection.mappings = draft.models
        for id in selection.selectedIDs.subtracting(selectedIDs) { selection.setEnabled(false, id: id) }
        for id in selectedIDs.sorted() { selection.setEnabled(true, id: id) }
        return selection.applying(to: draft, existing: nil)
    }

    private func loadOfficialOpenAICatalog(saving draft: CustomProvider? = nil) {
        guard !didClose, !isLoadingModels, !isTestingConnection,
              let key = apiKeys.first?.apiKey else { return }
        let requestedSelection = modelSelection.selectedIDs
        let saving = draft != nil
        isTestingConnection = saving
        isLoadingOfficialModels = !saving
        modelFetchError = nil

        // 手动查询和点击添加使用同一条鉴权路径。首次直接点添加也会显示真实目录，
        // 但这轮只回填候选，用户选择至少一个模型后才能提交原保存回调。
        officialOpenAICatalogTask = Task {
            defer {
                if !didClose {
                    officialOpenAICatalogTask = nil
                    isTestingConnection = false
                    isLoadingOfficialModels = false
                }
            }
            guard !Task.isCancelled else { return }
            do {
                let fetched = try await CustomProviderService.fetchOfficialOpenAIModels(apiKey: key)
                guard !Task.isCancelled, !didClose, apiKeys.first?.apiKey == key else { return }
                let catalog = fetched.filter { !$0.id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
                modelSelection.replaceCatalog(catalog)
                let emptyMessage = "customProviders.openAIOfficial.emptyModels".localized()
                if let draft {
                    guard let provider = Self.verifiedOfficialOpenAIProvider(
                        draft, selectedIDs: requestedSelection, catalog: catalog
                    ) else {
                        for id in requestedSelection.subtracting(catalog.map(\.id)) {
                            modelSelection.setEnabled(false, id: id)
                        }
                        testError = catalog.isEmpty ? emptyMessage : "customProviders.openAIOfficial.selectModel".localized()
                        showValidationAlert = true
                        return
                    }
                    onSave(provider)
                    closeSheet()
                } else if catalog.isEmpty {
                    modelFetchError = emptyMessage
                }
            } catch {
                guard !Task.isCancelled, !didClose, apiKeys.first?.apiKey == key else { return }
                let message = Self.officialOpenAIErrorMessage(error)
                if saving {
                    testError = message
                    showValidationAlert = true
                } else {
                    modelFetchError = message
                }
            }
        }
    }

    /// 目录读取与保存校验共用提示，保持 HTTP 错误的类型和原自定义表单文案各自独立。
    static func officialOpenAIErrorMessage(_ error: Error) -> String {
        if (error as? URLError)?.code == .timedOut { return "agents.models.requestTimedOut".localized() }
        if let connectionError = error as? CustomProviderTestError, case .unauthorized = connectionError {
            return "customProviders.openAIOfficial.unauthorized".localized()
        }
        return error.localizedDescription
    }
    
    private func testConnection(provider: CustomProvider) async throws -> Bool {
        guard let firstKey = provider.apiKeys.first else {
            throw CustomProviderTestError.noAPIKey
        }

        if provider.type == .clinePass {
            let quota = try await ClinePassQuotaFetcher().fetchQuota(apiKey: firstKey.apiKey)
            guard !quota.isForbidden else {
                throw CustomProviderTestError.unauthorized
            }
            return true
        }
        
        try await CustomProviderService.probeCompatibleProvider(
            providerType: provider.type,
            baseURL: provider.baseURL.isEmpty ? provider.type.defaultBaseURL ?? "" : provider.baseURL,
            apiKey: firstKey.apiKey, headers: provider.effectiveHeaders)
        return true
    }

    private func nextAvailableClinePassName() -> String {
        let baseName = "ClinePass"
        let existingNames = Set(CustomProviderService.shared.providers.map { $0.name.lowercased() })

        guard existingNames.contains(baseName.lowercased()) else {
            return baseName
        }

        var suffix = 2
        while existingNames.contains("\(baseName) \(suffix)".lowercased()) {
            suffix += 1
        }
        return "\(baseName) \(suffix)"
    }
}

// MARK: - Array Safe Subscript Extension

private extension Array {
    subscript(safe index: Index) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}

// MARK: - Preview

#Preview {
    CustomProviderSheet(provider: nil) { provider in
        print("Saved: \(provider.name)")
    }
}

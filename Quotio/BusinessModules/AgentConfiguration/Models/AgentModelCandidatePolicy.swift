import Foundation

/// 目录状态来自所选端点的读取，不根据可展示候选数推断请求成功。
nonisolated enum AgentModelCatalogStatus: Equatable {
    case unconfirmed, loading, failed, timedOut, empty
    case ready(Set<String>)

    var messageKey: String? {
        switch self {
        case .unconfirmed: "agents.models.catalogUnconfirmed"
        case .loading: "agents.models.catalogLoading"
        case .failed: "agents.models.failed"
        case .timedOut: "agents.models.requestTimedOut"
        case .empty: "agents.models.empty"
        case .ready: nil
        }
    }

    var confirmedIDs: Set<String>? {
        switch self {
        case .empty: []
        case .ready(let ids): ids
        default: nil
        }
    }
}

/// 客户端配置页的候选投影，只接受当前服务实际返回的请求 ID。
/// 目录、别名元数据与当前已选值各有来源；旧值继续留在原草稿，不能混进实时目录冒充新候选。
/// 本类型不读取账号、不发请求、不持有状态或 Task，也不根据提供商名称猜测模型路由。
nonisolated struct AgentModelCandidatePolicy {
    let agent: CLIAgent
    let models: [AvailableModel]
    let aliases: [CPAModelAlias]
    let selectedModel: String
    var allowsRoleSelection = true
    var slotModels: [ModelSlot: String] = [:]
    /// 新表单将目录的裸 wire ID 与用户手动输入的 Claude 上下文选择器分开。
    var usesExplicitClaudeContextEntry = false

    private var catalogIDs: Set<String> { Set(models.map(\.id)) }

    private func isSelectableCatalogID(_ id: String) -> Bool {
        guard agent == .claudeCode else { return true }
        let reference = ClaudeModelReference(id)
        return reference.isConfirmed(in: catalogIDs) && !(usesExplicitClaudeContextEntry && reference.uses1M)
    }

    var selectedRole: ModelSlot? {
        guard agent == .claudeCode, allowsRoleSelection else { return nil }
        return nativeRole
    }

    private var nativeRole: ModelSlot? {
        guard agent == .claudeCode else { return nil }
        return ClaudeModelReference(selectedModel).role
    }

    /// 别名必须以 alias 本身出现在当前目录中；只有目标型号出现不能证明别名已被该后端注册。
    /// 使用大小写敏感的完整 ID，保留合法前缀；不把本机配置中的映射当成远端可用性的证据。
    var confirmedAliases: [CPAModelAlias] {
        let ids = catalogIDs
        var seen = Set<String>()
        return aliases.filter { ids.contains($0.alias) && isSelectableCatalogID($0.alias) && seen.insert($0.alias).inserted }
    }

    var modelIDs: [String] {
        let aliasIDs = Set(confirmedAliases.map(\.alias))
        return catalogIDs.filter { !$0.isEmpty && !aliasIDs.contains($0) && isSelectableCatalogID($0) }
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    var hasCPARegistrationContext: Bool {
        models.contains { $0.displaySource != nil || $0.sourceIssue != nil }
    }

    /// 账号筛选只使用已证实的注册成员。别名按目录实际返回的别名 ID 与普通模型一同归组。
    var accountRegistrations: [AvailableModel.AccountRegistration] {
        let selectableIDs = Set(modelIDs).union(confirmedAliases.map(\.alias))
        return AvailableModel.AccountRegistration.ordered(models.filter { selectableIDs.contains($0.id) }
            .flatMap { $0.displaySource?.accounts ?? [] })
    }

    func modelIDs(for accountID: String) -> Set<String> {
        Set(models.lazy.filter { model in
            model.displaySource?.accounts?.contains { $0.id == accountID } == true
        }.map(\.id))
    }

    var unassignedModelIDs: Set<String> {
        let registered = Set(models.lazy.filter { $0.displaySource?.accounts?.isEmpty == false }.map(\.id))
        return Set(modelIDs).union(confirmedAliases.map(\.alias)).subtracting(registered)
    }

    @MainActor
    func registrationDescription(for id: String, hidingSensitiveInfo: Bool) -> String? {
        guard let model = models.first(where: { $0.id == id }),
              model.displaySource != nil || model.sourceIssue != nil else { return nil }
        return AvailableModel.registrationDescription(source: model.displaySource, issue: model.sourceIssue,
                                                      hidingSensitiveInfo: hidingSensitiveInfo)
    }

    func isConfirmed(_ selector: String) -> Bool {
        // 其他客户端的完整 ID 仍按字面匹配；Claude 必须确认移除上下文声明后真正发送的 wire ID。
        guard agent == .claudeCode else { return catalogIDs.contains(selector) }
        return ClaudeModelReference(selector).isConfirmed(in: catalogIDs)
    }

    var hasUnconfirmedSelection: Bool {
        if let nativeRole {
            // 历史角色映射保留回显，但实际模型槽禁止再选择角色或 role[1m]，不能把循环输入伪装成有效模型。
            return !allowsRoleSelection || isUnconfirmedTarget(for: nativeRole)
        }
        return !selectedModel.isEmpty && !isConfirmed(selectedModel)
    }

    /// 角色循环或槽位限制不是端点缺少模型的证据；仅对确知缺失的字面值标不可用。
    func selectionWarning(in status: AgentModelCatalogStatus) -> String? {
        guard hasUnconfirmedSelection, status != .loading else { return nil }
        if let role = nativeRole {
            return allowsRoleSelection ? targetWarning(for: role, in: status) : "agents.models.unconfirmed"
        }
        if agent == .claudeCode, ClaudeModelReference(selectedModel).kind != .literal {
            return "agents.models.unconfirmed"
        }
        guard let ids = status.confirmedIDs else { return "agents.models.unconfirmed" }
        let listed = agent == .claudeCode ? ClaudeModelReference(selectedModel).isConfirmed(in: ids) : ids.contains(selectedModel)
        return listed ? nil : "agents.models.savedUnavailable"
    }

    func targetWarning(for role: ModelSlot, in status: AgentModelCatalogStatus) -> String? {
        guard isUnconfirmedTarget(for: role), status != .loading else { return nil }
        guard let target = resolvedTarget(for: role), target.kind == .literal, let ids = status.confirmedIDs else {
            return "agents.models.unconfirmed"
        }
        return target.isConfirmed(in: ids) ? nil : "agents.models.savedUnavailable"
    }

    /// 手动输入与目录候选共用同一分类结果；禁止特殊指令，也禁止在实际模型槽中手填角色变体。
    /// 未确认的字面 ID 仍可保留为草稿，由严格保存计划明确拦截；此处不按相似名称猜替代型号。
    func canAddCustomModel(_ value: String) -> Bool {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !confirmedAliases.contains(where: { $0.alias == trimmed }) else { return false }
        let reference = ClaudeModelReference(trimmed)
        // 目录确认了裸 ID，并不表示用户不能手工声明该 ID 的 [1m] 选择器。
        let explicitContext = agent == .claudeCode && usesExplicitClaudeContextEntry && reference.uses1M
        guard explicitContext || !isConfirmed(trimmed) else { return false }
        guard agent == .claudeCode else { return true }
        switch reference.kind {
        case .empty, .special: return false
        case .role: return allowsRoleSelection && reference.uses1M
        case .literal: return true
        }
    }

    /// 角色目标说明与保存计划使用同一个链解析器；不能只检查第一层而漏掉循环及缺失的下层目标。
    func resolvedTarget(for role: ModelSlot) -> ClaudeModelReference? {
        ClaudeModelReference(role.rawValue).resolvingRoles(in: slotModels)
    }

    /// 原生角色始终保留；用户已经给它映射旧型号时，仅标记目标缺少目录证据，不删除角色引用。
    func isUnconfirmedTarget(for role: ModelSlot) -> Bool {
        guard agent == .claudeCode,
              let target = slotModels[role]?.trimmingCharacters(in: .whitespacesAndNewlines), !target.isEmpty else { return false }
        guard let resolved = resolvedTarget(for: role) else { return true }
        return !resolved.isConfirmed(in: catalogIDs)
    }
}

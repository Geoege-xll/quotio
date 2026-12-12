import Foundation

/// 表单草稿以目录原始 ID（上游模型 name）匹配，别名与预算只由映射编辑器修改。
/// 取消勾选只改变本轮提交集合，重新勾选仍复用已有的 UUID、别名及预算。
struct ProviderModelSelection {
    var mappings: [ModelMapping] = []
    private(set) var catalog: [AvailableModel] = []
    private(set) var request: ProviderConnectionTestState.Request?
    private(set) var feedbackKey: String?
    private var excludedIDs: Set<String> = []
    private var changedSelection = false

    init(mappings: [ModelMapping] = []) {
        self.mappings = mappings
    }

    var enabledMappings: [ModelMapping] {
        mappings.filter { !excludedIDs.contains(Self.upstreamID($0)) }
    }

    var selectedIDs: Set<String> {
        Set(enabledMappings.map(Self.upstreamID)).subtracting([""])
    }

    mutating func setEnabled(_ enabled: Bool, id: String) {
        guard !id.isEmpty, enabled != selectedIDs.contains(id) else { return }
        changedSelection = true
        if enabled {
            excludedIDs.remove(id)
            if !mappings.contains(where: { Self.upstreamID($0) == id }) {
                mappings.append(ModelMapping(name: id, alias: id))
            }
        } else {
            excludedIDs.insert(id)
        }
    }

    mutating func replaceCatalog(_ models: [AvailableModel]) {
        var seen = Set<String>()
        catalog = models.filter {
            !$0.id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && seen.insert($0.id).inserted
        }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    mutating func begin(baseURL: String, apiKey: String) {
        request = .init(baseURL: baseURL, apiKey: apiKey)
        feedbackKey = nil
    }

    /// 同一指纹也可能发起多个请求，以令牌区分其先后；失败保留草稿及同连接的目录。
    mutating func complete(_ pending: ProviderConnectionTestState.Request, baseURL: String, apiKey: String,
                           models: [AvailableModel]?, failureKey: String = "agents.models.failed") {
        guard request == pending else { return }
        request = nil
        guard !Task.isCancelled, pending.matches(baseURL: baseURL, apiKey: apiKey) else { return }
        if let models {
            replaceCatalog(models)
            feedbackKey = catalog.isEmpty ? "agents.models.empty" : nil
        } else {
            feedbackKey = failureKey
        }
    }

    mutating func invalidateCatalog() {
        request = nil
        catalog = []
        feedbackKey = nil
    }

    /// 旧账号未配置列表时，单独编辑密钥或节点继续保留原语义。
    /// 明确改过映射或勾选后，空选集不能作为全量注册派给 CPA。
    func applying(to draft: CustomProvider, existing: CustomProvider?) -> CustomProvider? {
        var updated = draft
        if let existing, !changedSelection, mappings == existing.models {
            updated.models = existing.models
            updated.limitToSelectedModels = existing.limitToSelectedModels
            return updated
        }
        updated.models = enabledMappings.compactMap { mapping in
            var value = mapping
            value.name = Self.upstreamID(mapping)
            value.alias = value.alias.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !value.name.isEmpty || !value.alias.isEmpty else { return nil }
            if value.alias.isEmpty { value.alias = value.name }
            return value
        }
        guard !updated.models.isEmpty, updated.models.allSatisfy({ !$0.name.isEmpty }) else { return nil }
        updated.limitToSelectedModels = true
        return updated
    }

    private static func upstreamID(_ mapping: ModelMapping) -> String {
        mapping.name.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

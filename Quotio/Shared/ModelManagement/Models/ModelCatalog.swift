//
//  ModelCatalog.swift
//  Quotio
//
//  Pure helpers for parsing the proxy's OpenAI-compatible /v1/models
//  response, plus the display state that keeps a live catalog readout
//  distinguishable from a stale one.
//

import Foundation

/// One entry of the proxy's OpenAI-compatible `/v1/models` response.
///
/// This is deliberately a thin mirror of the wire format. It carries only what
/// `/v1/models` actually states: the model ID and optional owner, display name,
/// and explicit input window metadata. It says nothing about which provider account will serve a request
/// for the ID — the endpoint does not expose that.
nonisolated struct ModelCatalogEntry: Identifiable, Equatable, Sendable {
    /// The model ID exactly as listed by `/v1/models`.
    let id: String

    /// Raw `owned_by` value, or `nil` when the response omitted the field.
    ///
    /// This is static model-owner metadata. CLIProxyAPI deduplicates `/v1/models`
    /// by ID and tracks serving providers separately, so the value here may be
    /// replaced when another provider registers the same ID. Do not treat it as
    /// routing provenance.
    let owner: String?
    /// 可选展示名称和明确容量只作为元数据，不能替代实际可请求 ID；旧构造调用保持兼容。
    var name: String? = nil
    var contextWindow: Int? = nil
    var displaySource: AvailableModel.ModelSource? = nil
    var sourceIssue: AvailableModel.SourceIssue? = nil

    /// Owner metadata fit for display, or `nil` when the endpoint reported
    /// nothing usable (field absent, empty, or whitespace only).
    var displayOwner: String? {
        if let refined = Self.refinedOwner(for: id, reportedOwner: owner) {
            return refined
        }
        guard let trimmed = owner?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty
        else { return nil }
        return trimmed
    }

    /// 当 CPA 代理将跨协议上游（例如通过 Anthropic 协议接入的智谱 GLM）标记为协议家族名时，
    /// 结合模型 ID 特征识别真实的品牌与服务商。特征规则统一维护在
    /// `ProviderDisplayName.brandHint`，与路由页和账号目录保持同一口径。
    static func refinedOwner(for modelID: String, reportedOwner: String?) -> String? {
        ProviderDisplayName.brandHint(in: modelID)
    }
}

/// How the catalog currently on screen relates to the proxy's live state.
nonisolated enum ModelCatalogFreshness: Equatable, Sendable {
    /// Nothing has been fetched successfully yet.
    case never

    /// The entries are exactly what `/v1/models` returned at `fetchedAt`.
    case live(fetchedAt: Date)

    /// A previous successful response is still on screen because a later
    /// fetch failed; it may no longer match the proxy.
    case stale(fetchedAt: Date)
}

/// Display state for the read-only model catalog.
///
/// This never substitutes a built-in list for a missing or failed response: a successful
/// empty response stays empty, and a failed refresh is reported as such instead of being
/// papered over. That distinction is what lets the UI claim "live" only when it really is.
nonisolated struct ModelCatalogState: Equatable, Sendable {
    /// Entries currently on screen, deduplicated by ID and sorted.
    private(set) var entries: [ModelCatalogEntry] = []
    private var priorProviderModelIDs: Set<String> = []

    private(set) var freshness: ModelCatalogFreshness = .never

    /// A fetch is in flight.
    private(set) var isLoading = false

    /// The most recent fetch attempt failed.
    private(set) var lastFetchFailed = false

    /// At least one fetch attempt has completed (successfully or not).
    ///
    /// Distinguishes "not fetched yet" from "fetched, and the proxy listed
    /// nothing" so the empty state is reachable.
    private(set) var hasCompletedFetch = false

    /// The proxy answered successfully and listed no models at all.
    var isEmptyLiveResult: Bool {
        hasCompletedFetch && !lastFetchFailed && entries.isEmpty
    }

    /// 每次读取独立令牌；停止清空或新请求发出后，旧响应不能重新填充目录。
    private(set) var requestID: UUID?

    @discardableResult
    mutating func beginLoading() -> UUID {
        let token = UUID()
        requestID = token
        isLoading = true
        return token
    }

    mutating func complete(entries: [ModelCatalogEntry], fetchedAt: Date, requestID: UUID,
                           priorProviderModelIDs: Set<String> = []) {
        guard self.requestID == requestID else { return }
        apply(entries: entries, fetchedAt: fetchedAt)
        self.priorProviderModelIDs = priorProviderModelIDs
    }

    mutating func fail(requestID: UUID) {
        guard self.requestID == requestID else { return }
        applyFailure()
    }

    /// Records a successful `/v1/models` response verbatim.
    mutating func apply(entries: [ModelCatalogEntry], fetchedAt: Date) {
        requestID = nil
        self.entries = ModelCatalog.displayEntries(entries)
        priorProviderModelIDs = []
        freshness = .live(fetchedAt: fetchedAt)
        isLoading = false
        lastFetchFailed = false
        hasCompletedFetch = true
    }

    /// 仅撤回本快照中曾借用写前证明的条目。调用方决定是否同时结束在途读取。
    @discardableResult
    mutating func withdrawProviderModels(_ ids: Set<String>) -> Bool {
        let affected = priorProviderModelIDs.intersection(ids)
        guard !affected.isEmpty else { return false }
        entries.removeAll { affected.contains($0.id) }
        priorProviderModelIDs.subtract(affected)
        return true
    }

    /// Records a failed fetch, keeping any earlier response but demoting it to stale.
    mutating func applyFailure() {
        requestID = nil
        isLoading = false
        lastFetchFailed = true
        hasCompletedFetch = true

        switch freshness {
        case .never:
            break
        case .live(let fetchedAt), .stale(let fetchedAt):
            freshness = .stale(fetchedAt: fetchedAt)
        }
    }

    /// Drops everything, e.g. when the proxy stops and nothing on screen can be trusted.
    mutating func reset() {
        self = ModelCatalogState()
    }
}

nonisolated enum ModelCatalogError: LocalizedError, Equatable {
    /// No running proxy to ask, so no catalog can be fetched.
    case proxyUnavailable

    var errorDescription: String? {
        switch self {
        case .proxyUnavailable:
            return "The proxy is not available."
        }
    }
}

nonisolated enum ModelCatalog {
    /// 同一 CPA 账号写入后的目录证据，只用于检查读到的快照，不增删候选。
    struct ExpectedRegistrationChanges: Sendable {
        let present: Set<String>
        let absent: Set<String>
        let hasVisibleDelta: Bool
        var editedAccountID: String? = nil
        var priorAccounts: [String: Set<String>] = [:]

        func matches(_ catalog: Set<String>) -> Bool {
            present.isSubset(of: catalog) && absent.isDisjoint(with: catalog)
        }

        struct Observation {
            let changes: ExpectedRegistrationChanges
            let matches: Bool
            var priorModelIDs: Set<String> = []
            var withdrawnPriorModelIDs: Set<String> = []
            var usedPriorAccounts: Bool { !priorModelIDs.isEmpty }
        }

        /// 对每个仍可见的移除项查证当前来源；明确失效的写前证明从本次保存中撤销，后续 503 不得复活。
        func observing(_ catalog: Set<String>, sources: AgentModelSourceCatalog.SourceSnapshot?) -> Observation {
            guard let sources, let editedAccountID, !absent.isEmpty else {
                return Observation(changes: self, matches: matches(catalog))
            }
            let current = sources.accountsByModel()
            var changes = self
            for (model, accounts) in priorAccounts {
                let retained = accounts.filter { !sources.checked($0) || current[model]?.contains($0) == true }
                changes.priorAccounts[model] = retained.isEmpty ? nil : retained
            }
            func currentlyRegistered(_ model: String) -> Bool {
                current[model]?.contains(where: { $0 != editedAccountID }) == true
            }
            // 若已由另一启用账号接替，则当前正向证据足以保留同一 ID。
            let withdrawn = Set(priorAccounts.keys.filter {
                changes.priorAccounts[$0] == nil && !currentlyRegistered($0)
            })
            var priorModelIDs = Set<String>()
            let matches = present.isSubset(of: catalog) && absent.intersection(catalog).allSatisfy { model in
                if currentlyRegistered(model) { return true }
                guard changes.priorAccounts[model]?.isEmpty == false else { return false }
                priorModelIDs.insert(model)
                return true
            }
            return Observation(changes: changes, matches: matches,
                               priorModelIDs: matches ? priorModelIDs : [], withdrawnPriorModelIDs: withdrawn)
        }

        /// 超时或回执记录失败只改变观察状态，保留每一条约束，供后续读取逐项查证。
        func afterIncompleteObservation() -> Self {
            Self(present: present, absent: absent, hasVisibleDelta: false,
                 editedAccountID: editedAccountID, priorAccounts: priorAccounts)
        }
    }

    /// Decodes an OpenAI-compatible `/v1/models` response body.
    ///
    /// The result mirrors the response exactly: no defaults are substituted and
    /// no entries are added or dropped.
    static func parse(_ data: Data) throws -> [ModelCatalogEntry] {
        struct ModelsResponse: Decodable {
            struct ModelItem: Decodable {
                let id: String
                let owned_by: String?
                let display_name: String?
                let name: String?
                let max_input_tokens: Int?
                let context_length: Int?

                enum CodingKeys: String, CodingKey { case id, owned_by, display_name, name, max_input_tokens, context_length }
                init(from decoder: any Decoder) throws {
                    let values = try decoder.container(keyedBy: CodingKeys.self)
                    id = try values.decode(String.self, forKey: .id)
                    owned_by = try values.decodeIfPresent(String.self, forKey: .owned_by)
                    // 展示扩展不是目录有效性的前提；旧代理的非标准类型不能让合法 ID 整批消失。
                    display_name = try? values.decode(String.self, forKey: .display_name)
                    name = try? values.decode(String.self, forKey: .name)
                    max_input_tokens = try? values.decode(Int.self, forKey: .max_input_tokens)
                    context_length = try? values.decode(Int.self, forKey: .context_length)
                }
            }
            let data: [ModelItem]
        }

        let decoded = try JSONDecoder().decode(ModelsResponse.self, from: data)
        return decoded.data.map { item in
            let window = [item.max_input_tokens, item.context_length].compactMap { $0 }.filter { $0 > 0 }.min()
            return ModelCatalogEntry(id: item.id, owner: item.owned_by,
                                     name: item.display_name ?? item.name, contextWindow: window)
        }
    }

    /// 配置页应用和账号联动都可能从菜单撤下型号。仅在整页成功、每项都有可靠 ID 时，
    /// 才能将目录中的缺席解释为下架。浏览仍可展示代理返回的第一页。
    static func isCompleteForMenu(_ data: Data, entries: [ModelCatalogEntry]) -> Bool {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              json["error"] == nil,
              entries.allSatisfy({ !$0.id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty })
        else { return false }
        guard let hasMore = json["has_more"] else { return true }
        guard let flag = hasMore as? NSNumber, CFGetTypeID(flag) == CFBooleanGetTypeID() else { return false }
        return !flag.boolValue
    }

    /// Prepares entries for display: deduplicated by ID (first occurrence wins,
    /// matching the proxy registry's own by-ID deduplication) and sorted by ID.
    static func displayEntries(_ entries: [ModelCatalogEntry]) -> [ModelCatalogEntry] {
        var seen = Set<String>()
        return entries
            .filter { seen.insert($0.id).inserted }
            .sorted { $0.id.localizedCaseInsensitiveCompare($1.id) == .orderedAscending }
    }

    /// 全目录先按实际 ID 去重；同一 ID 可出现在不同账号组。CPA 未证实的来源单列，
    /// 其他端点继续使用原有目录归属，不把 owner 当作 CPA 账号。
    static func groups(_ entries: [ModelCatalogEntry]) -> [ModelCatalogGroup] {
        var accountEntries: [String: [ModelCatalogEntry]] = [:]
        var accounts: [AvailableModel.AccountRegistration] = []
        var ownerEntries: [String?: [ModelCatalogEntry]] = [:]
        for entry in displayEntries(entries) {
            if let registrations = entry.displaySource?.accounts, !registrations.isEmpty {
                for account in AvailableModel.AccountRegistration.ordered(registrations) {
                    accountEntries[account.id, default: []].append(entry)
                    accounts.append(account)
                }
            } else {
                let usesCPASources = entry.displaySource != nil || entry.sourceIssue != nil
                ownerEntries[usesCPASources ? nil : entry.displayOwner, default: []].append(entry)
            }
        }
        let accountGroups = AvailableModel.AccountRegistration.ordered(accounts).map {
            ModelCatalogGroup(owner: $0.platform, entries: accountEntries[$0.id, default: []], account: $0)
        }
        let owners = ownerEntries.keys.compactMap { $0 }.sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
        return accountGroups + (owners.map(Optional.some) + [nil]).compactMap { owner in
            ownerEntries[owner].map { ModelCatalogGroup(owner: owner, entries: $0) }
        }
    }

    /// Maps catalog entries onto the agent-setup model list.
    ///
    /// Preserves the historical `owned_by ?? "openai"` provider default that
    /// `AgentConfigurationService.fetchAvailableModels(config:)` — and through it
    /// the agent-config sheet and warmup sheet rely on
    /// (the GitHub Copilot filter matches on `provider == "github-copilot"`).
    static func agentSetupModels(from entries: [ModelCatalogEntry]) -> [AvailableModel] {
        entries.map { entry in
            AvailableModel(
                id: entry.id,
                name: entry.name?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false ? entry.name! : entry.id,
                provider: entry.owner ?? "openai",
                isDefault: false,
                displayPlatform: entry.displayOwner,
                displaySource: entry.displaySource,
                contextWindow: entry.contextWindow,
                sourceIssue: entry.sourceIssue
            )
        }
    }
}

/// 账号与目录归属使用独立身份；名称相同的两个账号仍各自拥有分组及键盘焦点。
nonisolated struct ModelCatalogGroup: Identifiable, Equatable, Sendable {
    enum Identity: Hashable {
        case account(String)
        case owner(String?)
    }

    let owner: String?
    let entries: [ModelCatalogEntry]
    var account: AvailableModel.AccountRegistration? = nil
    var id: Identity { account.map { .account($0.id) } ?? .owner(owner) }

    /// 默认每组最多三项；展开时返回该组完整条目，不受模型名称或归属值影响。
    func visibleEntries(expanded: Bool) -> [ModelCatalogEntry] {
        expanded ? entries : Array(entries.prefix(3))
    }
}

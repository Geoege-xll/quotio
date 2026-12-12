//
//  CustomProviderService.swift
//  Quotio - CLIProxyAPI GUI Wrapper
//
//  管理自定义提供商的增删改、本地持久化与 CPA 8 局部配置同步。
//  保留旧配置的归属识别，用于安全接管已有字段，不再生成或整段重写旧版 YAML。
//

import Foundation
import CryptoKit
import Yams

@MainActor
@Observable
final class CustomProviderService {
    static let shared = CustomProviderService()
    
    // MARK: - Properties
    
    private(set) var providers: [CustomProvider] = []
    private(set) var isLoading = false
    private(set) var lastError: String?
    private var providersLoadFailed = false
    private var providersStorageMissing = false
    
    private let storageKey = "customProviders"
    private let v8SyncedFieldsKey = "customProvidersV8SyncedFields"
    private let defaults: UserDefaults

    /// 只记录 Quotio 已同步的字段身份；密钥仅保存 SHA-256 摘要，不在偏好中复制明文。
    /// 旧快照缺少 keyDigests 时宁可保留未知密钥，也不能把解码失败误当成用户删除。
    struct V8SyncedFields: Codable {
        let id: UUID
        let models: [V8ModelIdentity]
        let headerNames: [String]
        var keyDigests: [String]? = nil
        /// 只记录上次确认保存的权重，键仍为摘要；旧同步快照缺少此字段时照常解码。
        var keyWeights: [String: Int]? = nil
        var keyWeightRevisions: [String: UUID]? = nil
    }

    /// 用稳定的界面 ID 追踪本应用写入的单条模型，避免删除同名的手工别名。
    struct V8ModelIdentity: Codable {
        let id: UUID
        let name: String
        let alias: String
    }

    /// 摘要仅用于辨认上一次由 Quotio 写入的密钥；真正的密钥始终留在原配置与本地服务商记录中。
    private func keyDigest(_ apiKey: String) -> String {
        SHA256.hash(data: Data(apiKey.utf8)).map { String(format: "%02x", $0) }.joined()
    }
    
    // MARK: - Initialization
    
    // 应用继续使用原偏好域；宿主测试可用独立偏好域重新加载同一份暂存归属，不接触真实账号。
    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        loadProviders()
    }
    
    // MARK: - CRUD Operations
    
    /// Add a new custom provider
    @discardableResult
    func addProvider(_ provider: CustomProvider) -> Bool {
        var newProvider = provider
        newProvider = CustomProvider(
            id: provider.id,
            name: provider.name,
            type: provider.type,
            baseURL: provider.baseURL,
            prefix: provider.prefix,
            apiKeys: provider.apiKeys,
            models: provider.models,
            headers: provider.headers,
            limitToSelectedModels: provider.limitToSelectedModels,
            isEnabled: provider.isEnabled,
            createdAt: Date(),
            updatedAt: Date(),
            apiProtocol: provider.apiProtocol
        )
        return saveProviders(providers + [newProvider])
    }
    
    /// Update an existing custom provider
    @discardableResult
    func updateProvider(_ provider: CustomProvider) -> Bool {
        guard let index = providers.firstIndex(where: { $0.id == provider.id }) else {
            lastError = "Provider not found"
            return false
        }
        
        var updatedProvider = provider
        updatedProvider = CustomProvider(
            id: provider.id,
            name: provider.name,
            type: provider.type,
            baseURL: provider.baseURL,
            prefix: provider.prefix,
            apiKeys: provider.apiKeys,
            models: provider.models,
            headers: provider.headers,
            limitToSelectedModels: provider.limitToSelectedModels,
            isEnabled: provider.isEnabled,
            createdAt: providers[index].createdAt,
            updatedAt: Date(),
            apiProtocol: provider.apiProtocol
        )
        var updated = providers
        updated[index] = updatedProvider
        return saveProviders(updated)
    }
    
    /// Delete a custom provider by ID
    @discardableResult
    func deleteProvider(id: UUID) -> Bool {
        guard providers.contains(where: { $0.id == id }) else { return false }
        return saveProviders(providers.filter { $0.id != id })
    }
    
    /// Toggle provider enabled state
    @discardableResult
    func toggleProvider(id: UUID) -> Bool {
        guard let index = providers.firstIndex(where: { $0.id == id }) else { return false }
        
        let provider = providers[index]
        let updatedProvider = CustomProvider(
            id: provider.id,
            name: provider.name,
            type: provider.type,
            baseURL: provider.baseURL,
            prefix: provider.prefix,
            apiKeys: provider.apiKeys,
            models: provider.models,
            headers: provider.headers,
            limitToSelectedModels: provider.limitToSelectedModels,
            isEnabled: !provider.isEnabled,
            createdAt: provider.createdAt,
            updatedAt: Date(),
            apiProtocol: provider.apiProtocol
        )
        var updated = providers
        updated[index] = updatedProvider
        return saveProviders(updated)
    }

    // MARK: - Persistence
    
    private func loadProviders() {
        isLoading = true
        defer { isLoading = false }
        
        guard let data = defaults.data(forKey: storageKey) else {
            providers = []
            providersLoadFailed = false
            providersStorageMissing = true
            return
        }
        
        do {
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            providers = try decoder.decode([CustomProvider].self, from: data)
            providersLoadFailed = false
            providersStorageMissing = false
        } catch {
            lastError = "Failed to load providers: \(error.localizedDescription)"
            providers = []
            providersLoadFailed = true
        }
    }
    
    private func saveProviders(_ candidate: [CustomProvider]) -> Bool {
        do {
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            encoder.outputFormatting = .prettyPrinted
            let data = try encoder.encode(candidate)
            defaults.set(data, forKey: storageKey)
            // 本地偏好先接受完整记录，再发布列表供同步读取；不把编码或偏好拒绝当成保存成功。
            guard defaults.data(forKey: storageKey) == data else {
                lastError = "accounts.providerSync.localFailed".localizedStatic()
                return false
            }
            providers = candidate
            // 用户在界面完成一次明确保存后，新记录已能正常解码，可解除之前的保护状态。
            providersLoadFailed = false
            providersStorageMissing = false
            lastError = nil
            return true
        } catch {
            lastError = "accounts.providerSync.localFailed".localizedStatic()
            return false
        }
    }

    // MARK: - Config Generation

    /// 为 CPA 8 生成局部 PATCH，仅替换实际变化的凭据族数组，保留文件其它部分的注释。
    /// 首次接管同名同密钥的旧版分组时以原分组为基础，保留优先级、单密钥覆盖等高级字段。
    func makeV8ProviderPatch(
        configPath: String,
        legacyOwnedProviderIDs: Set<UUID> = [],
        legacyOwnedKeys: [String: Set<String>] = [:],
        managedProviders: [CustomProvider]? = nil
    ) throws -> Data? {
        try makeV8ProviderPatch(source: Data(contentsOf: URL(fileURLWithPath: configPath)),
                                legacyOwnedProviderIDs: legacyOwnedProviderIDs, legacyOwnedKeys: legacyOwnedKeys,
                                managedProviders: managedProviders)
    }

    /// 构造与条件令牌共享同一不可变字节快照，避免夹在两次读盘之间的短暂外部写入污染补丁。
    func makeV8ProviderPatch(
        source: Data,
        legacyOwnedProviderIDs: Set<UUID> = [],
        legacyOwnedKeys: [String: Set<String>] = [:],
        managedProviders: [CustomProvider]? = nil
    ) throws -> Data? {
        // 本地列表解码失败不等于用户删除了服务商；禁止因此删除 CPA 中仍可用的凭据。
        guard !providersLoadFailed else {
            throw CustomProviderError.invalidProvider("本地服务商数据读取失败，已暂停 CPA 8 同步以保护现有凭据")
        }
        // 没有存储记录不能推断用户主动删除了所有服务商；保留可能仍在 CPA 中工作的旧组。
        if providersStorageMissing && providers.isEmpty { return nil }
        let previous = Self.indexedFields(readV8SyncState().records)
        return try makeV8ProviderPatch(
            source: source, managedProviders: managedProviders ?? providers,
            previouslySynced: previous,
            legacyOwnedProviderIDs: legacyOwnedProviderIDs,
            legacyOwnedKeys: legacyOwnedKeys
        )
    }

    /// 账号页已先删除本地记录，仍用该操作捕获的 UUID 定位分组。只撤销上次确认同步的密钥，
    /// 不以同名、前缀或模型推断归属，也不在同一次显式删除中同步其它本地草稿。
    func makeV8ProviderRemoval(source: Data, id: UUID) throws -> Data? {
        guard !providersLoadFailed, !providers.contains(where: { $0.id == id }) else {
            throw ManagementAPIClient.ProviderConfigError.conflict
        }
        let families = try Self.v8Families(source)
        let candidates = try Self.v8MarkedGroupFingerprints(in: families)[id] ?? []
        guard candidates.count <= 1 else { throw ManagementAPIClient.ProviderConfigError.conflict }
        guard candidates.count == 1,
              let record = readV8SyncState().records.first(where: { $0.id == id }),
              let digests = record.keyDigests, !digests.isEmpty else { return nil }
        let owned = Set(digests)
        for family in Self.v8ManagedFamilies {
            var groups = families[family] as? [[String: Any]] ?? []
            guard let index = groups.firstIndex(where: { Self.v8OwnerID($0) == id }) else { continue }
            var group = groups[index]
            guard let keys = group["keys"] as? [[String: Any]],
                  keys.allSatisfy({ $0["api-key"] is String }) else {
                throw ManagementAPIClient.ProviderConfigError.conflict
            }
            let retained = keys.filter { entry in
                guard let key = entry["api-key"] as? String else { return true }
                return !owned.contains(keyDigest(key))
            }
            guard retained.count < keys.count else { return nil }
            if retained.isEmpty {
                groups.remove(at: index)
            } else {
                // 组内手工密钥仍共享模型及高级配置；只解除 Quotio 标记，不重建存活注册。
                group["keys"] = retained
                if let name = group["name"] as? String,
                   let marker = name.range(of: Self.v8OwnerMarker, options: .regularExpression) {
                    let plain = name[..<marker.lowerBound].trimmingCharacters(in: .whitespaces)
                    group["name"] = plain.isEmpty ? nil : plain
                }
                groups[index] = group
            }
            return try JSONSerialization.data(withJSONObject: ["api-keys": [family: groups]],
                options: [.sortedKeys, .withoutEscapingSlashes])
        }
        return nil
    }

    /// 发请求前保存待确认的归属变化。只记录分组指纹与本地字段身份，不复制配置或密钥。
    struct V8PendingSync: Codable {
        struct Change: Codable {
            let id: UUID
            let before: String?
            let after: String?
            let fields: V8SyncedFields?
        }
        let changes: [Change]

        enum Match: Equatable { case before, after, ambiguous }

        func match(source: Data) throws -> Match {
            let groups = try CustomProviderService.v8MarkedGroupFingerprints(in: CustomProviderService.v8Families(source))
            if changes.allSatisfy({ groups[$0.id] ?? [] == ($0.after.map { [$0] } ?? []) }) { return .after }
            if changes.allSatisfy({ groups[$0.id] ?? [] == ($0.before.map { [$0] } ?? []) }) { return .before }
            return .ambiguous
        }

        func applying(to records: [UUID: V8SyncedFields]) -> [UUID: V8SyncedFields] {
            var result = records
            for change in changes { result[change.id] = change.fields }
            return result
        }
    }

    private struct V8SyncState: Codable {
        var records: [V8SyncedFields]
        var pending: V8PendingSync?
    }

    private func readV8SyncState() -> V8SyncState {
        guard let data = defaults.data(forKey: v8SyncedFieldsKey) else { return .init(records: []) }
        let decoder = JSONDecoder()
        if let state = try? decoder.decode(V8SyncState.self, from: data) { return state }
        return .init(records: (try? decoder.decode([V8SyncedFields].self, from: data)) ?? [])
    }

    private func saveV8SyncState(_ state: V8SyncState) throws {
        defaults.set(try JSONEncoder().encode(state), forKey: v8SyncedFieldsKey)
    }

    /// 只按新鲜的磁盘快照重建归属，不发送请求、不回调接受状态、不推断运行目录已更新。
    func reconcileV8ProviderSync(source: Data) throws {
        var state = readV8SyncState()
        guard let pending = state.pending else { return }
        switch try pending.match(source: source) {
        case .after:
            state.records = Array(pending.applying(to: Self.indexedFields(state.records)).values)
        case .before:
            break
        case .ambiguous:
            // 同一标记被外部修改、复制或移到别处时不认领，也不自动覆盖。其它未标记账号不参与匹配。
            throw ManagementAPIClient.ProviderConfigError.conflict
        }
        state.pending = nil
        try saveV8SyncState(state)
    }

    func stageV8ProviderSync(source: Data, patch: Data, providers: [CustomProvider]) throws {
        var state = readV8SyncState()
        guard state.pending == nil else { throw ManagementAPIClient.ProviderConfigError.conflict }
        state.pending = try makeV8PendingSync(source: source, patch: patch, providers: providers)
        try saveV8SyncState(state)
    }

    func finishV8ProviderSync(accepted: Bool) throws {
        var state = readV8SyncState()
        guard let pending = state.pending else { return }
        if accepted { state.records = Array(pending.applying(to: Self.indexedFields(state.records)).values) }
        state.pending = nil
        try saveV8SyncState(state)
    }

    private static func indexedFields(_ records: [V8SyncedFields]) -> [UUID: V8SyncedFields] {
        records.reduce(into: [:]) { $0[$1.id] = $1 }
    }

    nonisolated private static func v8Families(_ data: Data) throws -> [String: Any] {
        guard let yaml = String(data: data, encoding: .utf8), let root = try Yams.load(yaml: yaml) as? [String: Any] else {
            throw ManagementAPIClient.ProviderConfigError.conflict
        }
        guard let node = root["api-keys"], !(node is NSNull) else { return [:] }
        guard let families = node as? [String: Any] else { throw ManagementAPIClient.ProviderConfigError.conflict }
        return families
    }

    nonisolated private static let v8ManagedFamilies = ["openai-compatibility", "claude", "gemini", "codex"]
    nonisolated private static let v8OwnerMarker = #" \(Quotio [0-9A-Fa-f-]{36}\)$"#

    nonisolated private static func v8OwnerID(_ group: [String: Any]) -> UUID? {
        guard let name = group["name"] as? String else { return nil }
        return v8OwnerID(in: name, options: .regularExpression)
    }

    /// CPA 会把 OpenAI 兼容执行通道的组名转成小写；仅在读用量时允许标记大小写不同。
    nonisolated static func v8ReportedOwnerID(in name: String) -> UUID? {
        v8OwnerID(in: name, options: [.regularExpression, .caseInsensitive])
    }

    nonisolated private static func v8OwnerID(in name: String, options: String.CompareOptions) -> UUID? {
        guard let range = name.range(of: v8OwnerMarker, options: options) else { return nil }
        return UUID(uuidString: String(name[range].dropFirst(" (Quotio ".count).dropLast()))
    }

    /// 从同一 CPA 管理 API 已接受的 v8 配置读取注册证据。仅对唯一管理标记、
    /// 所属协议族及已配置密钥吻合的条目归因；注册投影离开此方法时不携带任何密钥。
    nonisolated static func configuredModelRegistrations(yaml: String, providers: [CustomProvider]) throws
        -> (registrations: [AgentModelSourceCatalog.Registration], checkedAccounts: Set<String>) {
        let families = try v8Families(Data(yaml.utf8))
        let groups = try v8ManagedFamilies.flatMap { family -> [(String, [String: Any])] in
            guard let value = families[family] else { return [] }
            guard let entries = value as? [[String: Any]] else { throw ManagementAPIClient.ProviderConfigError.conflict }
            return entries.map { (family, $0) }
        }
        let ownedGroups = Dictionary(grouping: groups.compactMap { family, group in
            v8OwnerID(group).map { (id: $0, family: family, group: group) }
        }, by: \.id)
        var checkedAccounts = Set<String>()
        let registrations = providers.flatMap { provider -> [AgentModelSourceCatalog.Registration] in
            let accountID = "configured:\(provider.id)"
            let matches = ownedGroups[provider.id] ?? []
            if matches.isEmpty || (matches.count == 1 && matches[0].group["disabled"] as? Bool == true) {
                checkedAccounts.insert(accountID)
                return []
            }
            guard provider.isEnabled, matches.count == 1, let match = matches.first,
                  match.family == Self.v8Family(for: provider),
                  let entries = match.group["keys"] as? [[String: Any]] else { return [] }
            let group = match.group
            let official = (provider.type == .openaiCompatibility || provider.type == .codexCompatibility)
                && provider.isOfficialOpenAIEndpoint
                && (group["base-url"] as? String).map(CustomProvider.isOfficialOpenAIEndpoint) == true
            // 本地草稿可能已切换基址，但尚未被 CPA 接受。只读当前组的实际基址与协议。
            if provider.isOfficialOpenAIEndpoint && !official { return [] }
            if let base = group["base-url"] as? String, !official, base != provider.cpaBaseURL { return [] }

            let platform = official ? "OpenAI Official API Key" : provider.type.displayName
            // 账号管理用连接 UUID 和名称展示，一条连接的多把 Key 仍归同一组。
            let account = AvailableModel.AccountRegistration(id: accountID, name: provider.name,
                                                             platform: platform)
            let prefix = group["prefix"] as? String ?? ""
            // 动态列表、重复密钥或未经确认的覆盖策略只给正向投影，不能反推某个 ID 已经不提供。
            var checked = true
            let registrations = provider.apiKeys.compactMap { key -> AgentModelSourceCatalog.Registration? in
                let owned = entries.filter { $0["api-key"] as? String == key.apiKey }
                guard !key.apiKey.isEmpty, owned.count <= 1 else { checked = false; return nil }
                guard let entry = owned.first, entry["disabled"] as? Bool != true else { return nil }
                if official {
                    // 自定义 Host／Authorization 会改变上游身份，不能当作已核实的官方 Key。
                    let overrideNames = Array(((group["headers"] as? [String: String]) ?? [:]).keys)
                        + Array(((entry["headers"] as? [String: String]) ?? [:]).keys)
                    guard !overrideNames.contains(where: { ["host", "authorization"].contains($0.lowercased()) }) else {
                        checked = false
                        return nil
                    }
                }
                let groupExclusions = group["excluded-models"] as? [String] ?? []
                let keyExclusions = entry["excluded-models"] as? [String] ?? []
                // 有额外排除策略时保留未知，避免以同名的另一注册反推当前密钥可用。
                guard groupExclusions.isEmpty, keyExclusions.isEmpty else { checked = false; return nil }
                let groupModels = group["models"] as? [[String: Any]] ?? []
                let keyModels = entry["models"] as? [[String: Any]] ?? []
                let rows = keyModels.isEmpty ? groupModels : keyModels
                let models = rows.flatMap { row -> [AuthFileModelInfo] in
                    guard let name = row["name"] as? String, !name.isEmpty else { return [] }
                    let alias = row["alias"] as? String ?? ""
                    let selector = alias.isEmpty ? name : alias
                    // 仅投影注册给客户端的别名；前缀形式仍须与 /v1/models 精确匹配。
                    let selectors = prefix.isEmpty ? [selector] : ["\(prefix)/\(selector)"]
                    return selectors.map { .init(id: $0, ownedBy: nil, type: nil, displayName: row["display-name"] as? String) }
                }
                if rows.isEmpty || models.count != rows.count { checked = false }
                guard !models.isEmpty else { return nil }
                return .init(credentialID: "configured:\(provider.id):\(key.id)", platform: platform,
                             account: nil, models: models, accountRegistration: account)
            }
            if checked { checkedAccounts.insert(accountID) }
            return registrations
        }
        return (registrations, checkedAccounts)
    }

    private static func v8MarkedGroupFingerprints(in families: [String: Any]) throws -> [UUID: [String]] {
        var fingerprints: [UUID: [String]] = [:]
        // 只会写入本应用支持的族；仍检查其它数组中的标记，避免跨族复制被误判成唯一归属。
        for (family, node) in families {
            if v8ManagedFamilies.contains(family), !(node is [[String: Any]]), !(node is NSNull) {
                throw ManagementAPIClient.ProviderConfigError.conflict
            }
            for group in families[family] as? [[String: Any]] ?? [] {
                guard let id = v8OwnerID(group) else { continue }
                // 完整组（含族、键顺序及外部字段）都须精确吻合，不能以相同名称或密钥存在作为接管条件。
                let canonical = try JSONSerialization.data(withJSONObject: [family, group], options: [.sortedKeys])
                fingerprints[id, default: []].append(ManagementAPIClient.providerConfigETag(canonical))
                let keys = (group["keys"] as? [[String: Any]] ?? []).compactMap { $0["api-key"] as? String }
                if Set(keys).count != keys.count { fingerprints[id, default: []].append("ambiguous") }
            }
        }
        return fingerprints
    }

    func makeV8PendingSync(source: Data, patch: Data, providers: [CustomProvider]) throws -> V8PendingSync? {
        let prior = try Self.v8Families(source)
        let updates = try Self.v8Families(patch)
        let before = try Self.v8MarkedGroupFingerprints(in: prior)
        let after = try Self.v8MarkedGroupFingerprints(in: prior.merging(updates) { _, updated in updated })
        let fields = Self.indexedFields(v8Fields(providers))
        var changes: [V8PendingSync.Change] = []
        for id in Set(before.keys).union(after.keys) where before[id] != after[id] {
            guard (before[id]?.count ?? 0) <= 1, (after[id]?.count ?? 0) <= 1 else {
                throw ManagementAPIClient.ProviderConfigError.conflict
            }
            changes.append(.init(id: id, before: before[id]?.first, after: after[id]?.first, fields: fields[id]))
        }
        return changes.isEmpty ? nil : V8PendingSync(changes: changes)
    }

    private func v8Fields(_ providers: [CustomProvider]) -> [V8SyncedFields] {
        providers.map {
            V8SyncedFields(id: $0.id, models: $0.models.map {
                V8ModelIdentity(id: $0.id, name: $0.name, alias: $0.effectiveAlias)
            },
                           headerNames: $0.effectiveHeaders.map(\.key),
                           keyDigests: $0.isEnabled ? $0.apiKeys.map { keyDigest($0.apiKey) } : [],
                           keyWeights: $0.apiKeys.reduce(into: [String: Int]()) { result, key in
                               if let weight = key.weight { result[keyDigest(key.apiKey)] = weight }
                           },
                           keyWeightRevisions: $0.apiKeys.reduce(into: [String: UUID]()) { result, key in
                               if let revision = key.weightRevision { result[keyDigest(key.apiKey)] = revision }
                           })
        }
    }

    /// 只把旧文件中位于 Quotio 专属注释区块的服务商视为可接管对象。
    /// 单凭迁移后的名称和密钥相同无法区分手工配置，误认后未来删除会丢失用户分组。
    func legacyOwnedProviderIDs(in yaml: String, managedProviders: [CustomProvider]? = nil) -> Set<UUID> {
        guard let marker = yaml.range(of: "# Custom Providers (managed by Quotio)"),
              let block = try? Yams.load(yaml: String(yaml[marker.upperBound...])) as? [String: Any] else {
            return []
        }
        let candidates = managedProviders ?? providers
        return Set(candidates.compactMap { provider -> UUID? in
            // 旧版生成器只输出当时启用的服务商，但用户可能在服务停止期间将其停用；
            // 此时磁盘仍留有旧区块，归属必须以磁盘内容而非当前开关状态为准。
            let groups = block[provider.type.yamlSectionKey] as? [[String: Any]] ?? []
            let configuredKeys = Set(provider.apiKeys.map(\.apiKey))
            guard !configuredKeys.isEmpty else { return nil }
            // 同族且同密钥的两个本地对象无法从旧 YAML 唯一对应到各自分组；一律不自动接管。
            let ambiguous = candidates.contains {
                $0.id != provider.id && $0.type.yamlSectionKey == provider.type.yamlSectionKey
                    && Set($0.apiKeys.map(\.apiKey)) == configuredKeys
            }
            guard !ambiguous else { return nil }
            let found: Bool
            if provider.type == .openaiCompatibility || provider.type == .clinePass
                || provider.type == .deepseekCompatibility || provider.type == .moonshotCompatibility || provider.type == .minimaxCompatibility {
                found = groups.contains { group in
                    let keys = (group["api-key-entries"] as? [[String: Any]] ?? [])
                        .compactMap { $0["api-key"] as? String }
                    return group["name"] as? String == provider.name && Set(keys) == configuredKeys
                }
            } else {
                let keys = Set(groups.compactMap { $0["api-key"] as? String })
                found = configuredKeys.isSubset(of: keys)
            }
            return found ? provider.id : nil
        })
    }

    /// 迁移前读取 Quotio 专属旧区块的密钥：已删除的本地对象不再有 ID，只能借此
    /// 在官方迁移后辨认其残留凭据。只保存于本轮调用内，绝不写入偏好或日志。
    func legacyOwnedKeys(in yaml: String) -> [String: Set<String>] {
        guard let marker = yaml.range(of: "# Custom Providers (managed by Quotio)"),
              let block = try? Yams.load(yaml: String(yaml[marker.upperBound...])) as? [String: Any] else {
            return [:]
        }
        var result: [String: Set<String>] = [:]
        for type in CustomProviderType.allCases {
            let groups = block[type.yamlSectionKey] as? [[String: Any]] ?? []
            let keys: [String]
            if type == .openaiCompatibility || type == .clinePass
                || type == .deepseekCompatibility || type == .moonshotCompatibility || type == .minimaxCompatibility {
                keys = groups.flatMap { ($0["api-key-entries"] as? [[String: Any]] ?? [])
                    .compactMap { $0["api-key"] as? String } }
            } else {
                keys = groups.compactMap { $0["api-key"] as? String }
            }
            result[Self.v8Family(for: type), default: []].formUnion(keys)
        }
        return result
    }

    /// 显式传入服务商列表，供迁移测试在临时文件上验证，不读取或改动当前用户的账号数据。
    func makeV8ProviderPatch(
        configPath: String,
        managedProviders: [CustomProvider],
        previouslySynced: [UUID: V8SyncedFields] = [:],
        legacyOwnedProviderIDs: Set<UUID> = [],
        legacyOwnedKeys: [String: Set<String>] = [:]
    ) throws -> Data? {
        try makeV8ProviderPatch(source: Data(contentsOf: URL(fileURLWithPath: configPath)),
                                managedProviders: managedProviders, previouslySynced: previouslySynced,
                                legacyOwnedProviderIDs: legacyOwnedProviderIDs, legacyOwnedKeys: legacyOwnedKeys)
    }

    private func makeV8ProviderPatch(
        source: Data, managedProviders: [CustomProvider], previouslySynced: [UUID: V8SyncedFields],
        legacyOwnedProviderIDs: Set<UUID>, legacyOwnedKeys: [String: Set<String>]
    ) throws -> Data? {
        guard let yaml = String(data: source, encoding: .utf8), let root = try Yams.load(yaml: yaml) as? [String: Any],
              CPAConfigLayout.isMigratedV8(root) else {
            throw CustomProviderError.invalidProvider("CPA 配置尚未完成 v8 迁移")
        }
        let families = root["api-keys"] as? [String: Any] ?? [:]
        let marker = Self.v8OwnerMarker
        func ownerID(_ group: [String: Any]) -> UUID? { Self.v8OwnerID(group) }
        let knownIDs = Set(previouslySynced.keys).union(managedProviders.map(\.id))
        let markedIDs = Self.v8ManagedFamilies.flatMap { family in
            (families[family] as? [[String: Any]] ?? []).compactMap(ownerID)
        }.filter { knownIDs.contains($0) }
        guard Set(markedIDs).count == markedIDs.count else { throw ManagementAPIClient.ProviderConfigError.conflict }
        // 协议切换是同一份 v8 PATCH 内的迁移：先取得旧组的完整高级字段作为目标组基线，
        // 再由原循环只撤下原族中本应用拥有的密钥；手工密钥留在旧族，不复制到新通道。
        var protocolSeeds: [UUID: [String: Any]] = [:]
        var departingLegacyKeys: [String: Set<String>] = [:]
        var protocolMigrations: [CPAModelAliasService.ProtocolMigration] = []
        for provider in managedProviders where provider.type == .openaiCompatibility || provider.type == .codexCompatibility {
            let target = Self.v8Family(for: provider)
            let source = target == "codex" ? "openai-compatibility" : "codex"
            let sourceGroups = families[source] as? [[String: Any]] ?? []
            var sources = sourceGroups.filter { ownerID($0) == provider.id }
            if sources.isEmpty, legacyOwnedProviderIDs.contains(provider.id) {
                // v7 专属区块的归属证明仍有效；只有名称与完整密钥集合唯一吻合才迁移，不接管手工同名组。
                let wanted = Set(provider.apiKeys.map(\.apiKey))
                sources = sourceGroups.filter { group in
                    ownerID(group) == nil && group["name"] as? String == provider.name
                        && Set((group["keys"] as? [[String: Any]] ?? []).compactMap { $0["api-key"] as? String }) == wanted
                        && !wanted.isEmpty
                }
                if sources.count == 1 { departingLegacyKeys[source, default: []].formUnion(wanted) }
            }
            guard !sources.isEmpty else { continue }
            let targets = (families[target] as? [[String: Any]] ?? []).filter { ownerID($0) == provider.id }
            guard sources.count == 1, targets.isEmpty,
                  let sourceGroup = sources.first, let keys = sourceGroup["keys"] as? [[String: Any]] else {
                throw CustomProviderError.invalidProvider("服务商协议迁移存在重复标记或无效密钥结构，已保留原配置")
            }
            let owned = Set(provider.apiKeys.map { keyDigest($0.apiKey) })
                .union(previouslySynced[provider.id]?.keyDigests ?? [])
            var seed = sourceGroup
            seed["keys"] = keys.filter { entry in
                (entry["api-key"] as? String).map { owned.contains(keyDigest($0)) } ?? false
            }
            protocolSeeds[provider.id] = seed
            if provider.isEnabled {
                let perKeyModels = (seed["keys"] as? [[String: Any]] ?? []).flatMap { $0["models"] as? [[String: Any]] ?? [] }
                let aliases = ((seed["models"] as? [[String: Any]] ?? []) + perKeyModels).reduce(into: [String: Set<String>]()) { result, model in
                    if let name = model["name"] as? String {
                        result[(model["alias"] as? String) ?? name, default: []].insert(name)
                    }
                }
                protocolMigrations.append(.init(groupName: managedName(for: provider), aliases: aliases,
                    source: source == "codex" ? "codex" : "openai", target: target == "codex" ? "codex" : "openai"))
            }
        }
        var changedFamilies: [String: Any] = [:]
        for family in ["openai-compatibility", "claude", "gemini", "codex"] {
            if let existing = families[family], !(existing is [[String: Any]]) {
                throw CustomProviderError.invalidProvider("CPA 8 的 \(family) 分组结构无效，已拒绝覆盖")
            }
            let originalGroups = families[family] as? [[String: Any]] ?? []
            var groups: [[String: Any]] = []
            for var group in originalGroups {
                let name = group["name"] as? String ?? ""
                guard let markerRange = name.range(of: marker, options: .regularExpression),
                      let id = ownerID(group),
                      previouslySynced[id] != nil || managedProviders.contains(where: { $0.id == id }),
                      !managedProviders.contains(where: {
                          Self.v8Family(for: $0) == family && $0.id == id
                      }) else {
                    groups.append(group)
                    continue
                }
                // 用户删除了本地服务商时，只能撤销上次成功同步的密钥。旧快照没有摘要，
                // 或该分组后来被用户手工加过密钥时，都不能把整组凭据直接删除。
                let current = managedProviders.first { $0.id == id }
                let digests = current.map { provider in
                    provider.apiKeys.map { keyDigest($0.apiKey) } + (previouslySynced[id]?.keyDigests ?? [])
                } ?? previouslySynced[id]?.keyDigests
                guard let digests else {
                    // 升级前的同步快照没有密钥摘要；保留整组并继续启动，不让一个无法
                    // 判定归属的旧组阻断其他服务商与代理。用户可在 CPA 管理页手工处理。
                    NSLog("[CustomProviderService] 保留旧快照无法确认归属的服务商组：%@", id.uuidString)
                    groups.append(group)
                    continue
                }
                let owned = Set(digests)
                guard var keys = group["keys"] as? [[String: Any]] else {
                    throw CustomProviderError.invalidProvider("CPA 8 的 \(family) 密钥结构无效，已拒绝删除服务商分组")
                }
                keys.removeAll { entry in
                    guard let key = entry["api-key"] as? String else { return false }
                    return owned.contains(keyDigest(key))
                }
                if !keys.isEmpty {
                    group["keys"] = keys
                    // 剩余密钥不归 Quotio 管理，移除名称标记，后续同步不会再碰它们。
                    let plainName = name[..<markerRange.lowerBound].trimmingCharacters(in: .whitespaces)
                    if plainName.isEmpty { group.removeValue(forKey: "name") }
                    else { group["name"] = plainName }
                    groups.append(group)
                }
            }
            // 本地对象在服务停止期间被删除或移走了单条密钥，旧 Quotio 区块仍可能
            // 在官方迁移后生成有效分组。只从唯一匹配的未标记组撤销这些旧密钥；
            // 若同一密钥出现于多个组，归属有歧义，宁可中止迁移也不能误删手工凭据。
            let configuredKeys = Set(managedProviders.filter { Self.v8Family(for: $0) == family }
                .flatMap { $0.apiKeys.map(\.apiKey) })
            let orphanedKeys = (legacyOwnedKeys[family] ?? []).union(departingLegacyKeys[family] ?? []).subtracting(configuredKeys)
            var emptiedOrphanIndices = Set<Int>()
            for key in orphanedKeys {
                let matches = groups.indices.filter { index in
                    let name = groups[index]["name"] as? String ?? ""
                    guard name.range(of: marker, options: .regularExpression) == nil else { return false }
                    return (groups[index]["keys"] as? [[String: Any]] ?? [])
                        .contains { $0["api-key"] as? String == key }
                }
                guard matches.count <= 1 else {
                    throw CustomProviderError.invalidProvider("旧版 \(family) 密钥在多个分组出现，已拒绝自动清理")
                }
                if let index = matches.first, var keys = groups[index]["keys"] as? [[String: Any]] {
                    keys.removeAll { $0["api-key"] as? String == key }
                    groups[index]["keys"] = keys
                    if keys.isEmpty { emptiedOrphanIndices.insert(index) }
                }
            }
            groups = groups.enumerated().compactMap { emptiedOrphanIndices.contains($0.offset) ? nil : $0.element }
            let preexistingGroupCount = groups.count
            var claimedLegacyIndices = Set<Int>()
            var mergedLegacyIndices = Set<Int>()

            for provider in managedProviders where Self.v8Family(for: provider) == family {
                let markedName = managedName(for: provider)
                let markedMatch = groups.firstIndex {
                    ($0["name"] as? String ?? "").hasSuffix("(Quotio \(provider.id.uuidString))")
                }
                let requestedKeys = Set(provider.apiKeys.map(\.apiKey))
                // v7 的 Claude/Gemini/Codex 生成器按密钥拆成多个条目，上游迁移器也会
                // 保留为多个组。只有旧文件的专属区块证明归属、且这些组恰好覆盖全部密钥，
                // 才能合并；相交但不完整或包含重复密钥时拒绝同步，避免复制凭据。
                let legacyMatches: [Int] = markedMatch == nil && protocolSeeds[provider.id] == nil && legacyOwnedProviderIDs.contains(provider.id)
                    ? (0..<preexistingGroupCount).filter { index in
                        guard !claimedLegacyIndices.contains(index), !mergedLegacyIndices.contains(index),
                              (groups[index]["name"] as? String ?? "").range(of: marker, options: .regularExpression) == nil else {
                            return false
                        }
                        let keys = Set((groups[index]["keys"] as? [[String: Any]] ?? [])
                            .compactMap { $0["api-key"] as? String })
                        return !keys.isEmpty && keys.isSubset(of: requestedKeys)
                    } : []
                let legacyKeys = legacyMatches.flatMap { index in
                    (groups[index]["keys"] as? [[String: Any]] ?? []).compactMap { $0["api-key"] as? String }
                }
                if !legacyMatches.isEmpty {
                    guard Set(legacyKeys) == requestedKeys, legacyKeys.count == requestedKeys.count else {
                        throw CustomProviderError.invalidProvider("旧版 \(provider.name) 密钥分组无法安全合并，请检查重复或缺失的密钥")
                    }
                    let settings = try legacyMatches.map { index -> Data in
                        var comparable = groups[index]
                        comparable.removeValue(forKey: "name")
                        comparable.removeValue(forKey: "keys")
                        // v7 的单密钥代理被上游提升为组代理，各组代理允许不同。
                        comparable.removeValue(forKey: "proxy-url")
                        return try JSONSerialization.data(withJSONObject: comparable, options: [.sortedKeys])
                    }
                    guard settings.dropFirst().allSatisfy({ $0 == settings[0] }) else {
                        throw CustomProviderError.invalidProvider("旧版 \(provider.name) 密钥分组设置不一致，已停止自动合并")
                    }
                    claimedLegacyIndices.formUnion(legacyMatches)
                    mergedLegacyIndices.formUnion(legacyMatches.dropFirst())
                }
                let match = markedMatch ?? legacyMatches.first
                var group = match.map { groups[$0] } ?? protocolSeeds[provider.id] ?? [:]
                let previous = previouslySynced[provider.id]
                if match != nil && !(group["keys"] is [[String: Any]]) {
                    throw CustomProviderError.invalidProvider("CPA 8 的 \(family) 密钥结构无效，已拒绝覆盖服务商分组")
                }
                var oldKeys = group["keys"] as? [[String: Any]] ?? []
                if markedMatch == nil, !legacyMatches.isEmpty {
                    oldKeys += legacyMatches.dropFirst().flatMap { groups[$0]["keys"] as? [[String: Any]] ?? [] }
                    // 上游将 v7 的每条 proxy-url 提升为组属性；接管后按 UI 的单密钥设置
                    // 重新写入，防止用户清空代理时仍继承旧的组代理。
                    group.removeValue(forKey: "proxy-url")
                }
                let currentDigests = Set(provider.apiKeys.map { keyDigest($0.apiKey) })
                let ownedDigests = Set(previous?.keyDigests ?? []).union(currentDigests)
                let unmanagedKeys = oldKeys.filter { entry in
                    guard let key = entry["api-key"] as? String else { return true }
                    return !ownedDigests.contains(keyDigest(key))
                }
                if !provider.isEnabled {
                    // CPA 8 的 Claude/Gemini/Codex 组不接受 disabled 字段；停用意味着
                    // 从配置移除本应用管理的密钥，手工加入的密钥则拆成独立组保留。
                    if !unmanagedKeys.isEmpty {
                        group["keys"] = unmanagedKeys
                        let plainName = provider.name.trimmingCharacters(in: .whitespaces)
                        if plainName.isEmpty { group.removeValue(forKey: "name") }
                        else { group["name"] = plainName }
                        group.removeValue(forKey: "disabled")
                        if let match { groups[match] = group }
                        else { groups.append(group) }
                    } else if let match {
                        mergedLegacyIndices.insert(match)
                    }
                    continue
                }
                group["name"] = markedName
                group.removeValue(forKey: "disabled")
                // 未见于同步快照的密钥可能由用户通过 CPA 管理页添加；保留其完整字段。
                // 按原顺序留下手工密钥和仍在 UI 中的密钥，避免改变 CPA 的轮转顺序；
                // 对 UI 管理项只覆盖代理地址与明确设置的权重，新加入的密钥再追加到末尾。
                var nextKeys = oldKeys.filter { entry in
                    guard let key = entry["api-key"] as? String else { return true }
                    let digest = keyDigest(key)
                    return !ownedDigests.contains(digest) || currentDigests.contains(digest)
                }
                for key in provider.apiKeys {
                    let index = nextKeys.firstIndex { $0["api-key"] as? String == key.apiKey }
                    var entry = index.map { nextKeys[$0] } ?? [:]
                    entry["api-key"] = key.apiKey
                    if let weight = key.weight {
                        let digest = keyDigest(key.apiKey)
                        let explicitEdit = key.weightRevision != nil && previous?.keyWeightRevisions?[digest] != key.weightRevision
                        // 重新启用或新增条目必须带回权重；明确编辑即使恢复旧值，也需要写入。
                        // 没有修改的既有条目则保留 CPA 当前值，避免无关编辑撤销外部更改。
                        if index == nil || previous?.keyWeights?[digest] != weight || explicitEdit {
                            _ = try CPAAccountWeight.parse(String(weight))
                            entry["weight"] = weight
                        }
                    }
                    // nil 不能当成删除：旧本地数据没有该字段，必须保留手工设置的既有权重。
                    // 与成功同步快照相同的权重也不重复写回，避免无关编辑覆盖外部刚更新的值。
                    if let proxy = key.proxyURL, !proxy.isEmpty { entry["proxy-url"] = proxy }
                    else { entry.removeValue(forKey: "proxy-url") }
                    if let index { nextKeys[index] = entry }
                    else { nextKeys.append(entry) }
                }
                group["keys"] = nextKeys
                if !provider.baseURL.isEmpty,
                   (family == "openai-compatibility" || family == "codex" || provider.baseURL != provider.type.defaultBaseURL) {
                    group["base-url"] = provider.cpaBaseURL
                } else {
                    group.removeValue(forKey: "base-url")
                }
                if let prefix = provider.prefix, !prefix.isEmpty {
                    group["prefix"] = prefix
                } else {
                    group.removeValue(forKey: "prefix")
                }
                var models = group["models"] as? [[String: Any]] ?? []
                let currentModelIDs = Set(provider.models.map(\.id))
                let removedModels = (previous?.models ?? []).filter { !currentModelIDs.contains($0.id) }
                models.removeAll { entry in
                    removedModels.contains {
                        $0.name == entry["name"] as? String && $0.alias == entry["alias"] as? String
                    }
                }
                for model in provider.models {
                    let prior = previous?.models.first { $0.id == model.id }
                    let index = models.firstIndex {
                        $0["name"] as? String == model.name && $0["alias"] as? String == model.effectiveAlias
                    } ?? models.firstIndex {
                        guard let prior else { return false }
                        return $0["name"] as? String == prior.name && $0["alias"] as? String == prior.alias
                    } ?? models.firstIndex {
                        // 无同步快照的首次接管才按上游名称寻找旧条目。
                        previous == nil && $0["name"] as? String == model.name
                    }
                    if let index {
                        models[index]["name"] = model.name
                        models[index]["alias"] = model.effectiveAlias
                    } else {
                        models.append(["name": model.name, "alias": model.effectiveAlias])
                    }
                }
                // 首次接管旧组时，模型中的额外条目可能是用户手工添加的，故不凭空删除。
                // 已标记组只清理上次快照记录的模型，保留其它模型及其高级字段。
                // 明确选空由表单草稿拒绝；迁移旧配置时仍保留原来的无列表语义。
                if models.isEmpty { group.removeValue(forKey: "models") }
                else { group["models"] = models }

                var headers = group["headers"] as? [String: String] ?? [:]
                let currentHeaderNames = Set(provider.effectiveHeaders.map(\.key))
                let removedHeaderNames = Set(previous?.headerNames ?? []).subtracting(currentHeaderNames)
                for name in removedHeaderNames { headers.removeValue(forKey: name) }
                for header in provider.effectiveHeaders { headers[header.key] = header.value }
                if headers.isEmpty { group.removeValue(forKey: "headers") }
                else {
                    group["headers"] = headers
                }
                if let match { groups[match] = group } else { groups.append(group) }
            }
            groups = groups.enumerated().compactMap { mergedLegacyIndices.contains($0.offset) ? nil : $0.element }
            let before = try JSONSerialization.data(withJSONObject: originalGroups, options: [.sortedKeys])
            let after = try JSONSerialization.data(withJSONObject: groups, options: [.sortedKeys])
            if before != after { changedFamilies[family] = groups }
        }
        guard !changedFamilies.isEmpty else { return nil }
        // 别名与凭据族必须在原来的同一 PATCH 中提交；否则切换后的首个请求会丢失推理等级。
        // 纯规则投影复用别名服务，不调用其网络入口，也不改变当前同步锁与成功快照顺序。
        var nextFamilies = families
        nextFamilies.merge(changedFamilies) { _, next in next }
        var patch: [String: Any] = ["api-keys": changedFamilies]
        if let overrides = try CPAModelAliasService.migratedEffortOverrides(in: root, families: nextFamilies, migrations: protocolMigrations) {
            patch["requests"] = ["payload": ["override": overrides]]
        }
        // CPA 8 的 /config 虽然先检查 JSON 有效性，实际却用 YAML 解析器读取正文。
        // Foundation 默认把 base-url 中的斜杠编码为 \/；这是合法 JSON，但上游
        // YAML 解析器会返回 invalid_body。保留普通斜杠，确保 URL 仍能被 CPA 接受。
        return try JSONSerialization.data(
            withJSONObject: patch,
            options: [.sortedKeys, .withoutEscapingSlashes]
        )
    }

    /// 只观察已确认单组引起的选择器变化；公共目录无法区分共享选择器的具体路由账号。
    struct V8CatalogObservation: Sendable {
        let providerID: UUID
        let added: Set<String>
        let removed: Set<String>

        /// 其他账号的正向证据可立即确认共享。其余移除项须逐个确认消失或有其余启用账号注册。
        func expectation(before: Set<String>?, priorAccounts: [String: Set<String>] = [:]) -> ModelCatalog.ExpectedRegistrationChanges {
            let editedAccountID = "configured:\(providerID)"
            let otherAccounts = priorAccounts.compactMapValues { accounts -> Set<String>? in
                let others = accounts.subtracting([editedAccountID])
                return others.isEmpty ? nil : others
            }.filter { removed.contains($0.key) }
            let hasVisibleDelta = before.map {
                !added.isSubset(of: $0) || !removed.subtracting(otherAccounts.keys).isDisjoint(with: $0)
            } ?? false
            return .init(present: added, absent: removed, hasVisibleDelta: hasVisibleDelta,
                         editedAccountID: editedAccountID, priorAccounts: otherAccounts)
        }

    }

    func v8CatalogObservation(source: Data, patch: Data) -> V8CatalogObservation? {
        guard let yaml = String(data: source, encoding: .utf8),
              let before = (try? Yams.load(yaml: yaml)) as? [String: Any],
              let payload = (try? JSONSerialization.jsonObject(with: patch)) as? [String: Any], payload.count == 1,
              let changes = payload["api-keys"] as? [String: Any], changes.count == 1,
              let family = changes.keys.first, ["openai-compatibility", "claude", "codex"].contains(family),
              let next = changes[family] as? [[String: Any]] else { return nil }
        let previous = (before["api-keys"] as? [String: Any])?[family] as? [[String: Any]] ?? []
        func split(_ groups: [[String: Any]], id: UUID) -> (group: [String: Any]?, other: Data)? {
            let matching = groups.filter { Self.v8OwnerID($0) == id }
            guard matching.count <= 1,
                  let other = try? JSONSerialization.data(withJSONObject: groups.filter { Self.v8OwnerID($0) != id },
                                                           options: [.sortedKeys]) else { return nil }
            return (matching.first, other)
        }
        func selectors(_ group: [String: Any]?, among groups: [[String: Any]]) -> Set<String>? {
            guard let group else { return [] }
            guard let name = group["name"] as? String,
                  groups.filter({ ($0["name"] as? String)?.caseInsensitiveCompare(name) == .orderedSame }).count == 1,
                  let keys = group["keys"] as? [[String: Any]], !keys.isEmpty,
                  (group["excluded-models"] as? [String] ?? []).isEmpty,
                  keys.allSatisfy({ ($0["models"] as? [[String: Any]] ?? []).isEmpty
                      && ($0["excluded-models"] as? [String] ?? []).isEmpty }) else { return nil }
            if group["disabled"] as? Bool == true || keys.allSatisfy({ $0["disabled"] as? Bool == true }) { return [] }
            let prefix = group["prefix"] as? String ?? ""
            guard prefix.isEmpty || family == "claude",
                  let models = group["models"] as? [[String: Any]], !models.isEmpty else { return nil }
            var result = Set<String>()
            for row in models {
                let alias = row["alias"] as? String
                guard let selector = alias?.isEmpty == false ? alias : row["name"] as? String,
                      !selector.isEmpty else { return nil }
                result.insert(selector)
                // Claude 组可注册裸 ID 和前缀 ID；两者均由实际 /v1/models 读回确认。
                if !prefix.isEmpty { result.insert("\(prefix)/\(selector)") }
            }
            return result
        }
        let ids = Set((previous + next).compactMap(Self.v8OwnerID))
        let candidates = ids.compactMap { id -> V8CatalogObservation? in
            guard let prior = split(previous, id: id), let update = split(next, id: id), prior.other == update.other,
                  let oldIDs = selectors(prior.group, among: previous), let newIDs = selectors(update.group, among: next),
                  oldIDs != newIDs else { return nil }
            return V8CatalogObservation(providerID: id, added: newIDs.subtracting(oldIDs), removed: oldIDs.subtracting(newIDs))
        }
        return candidates.count == 1 ? candidates.first : nil
    }

    private func managedName(for provider: CustomProvider) -> String {
        "\(provider.name) (Quotio \(provider.id.uuidString))"
    }

    /// 编辑旧连接时读取 CPA 文件里已有的权重供 UI 回填，不读写令牌、不迁移配置。
    /// 优先按 Quotio 的 UUID 标记定位；未标记旧组只有名称与密钥均匹配且唯一时才读取，
    /// 避免同名服务商或重复密钥把其他组的权重误展示成当前账号的值。
    func routingWeights(for provider: CustomProvider, configPath: String) -> [UUID: Int] {
        guard let yaml = try? String(contentsOfFile: configPath, encoding: .utf8),
              let root = try? Yams.load(yaml: yaml) as? [String: Any],
              let families = root["api-keys"] as? [String: Any] else { return [:] }
        // 首次升级尚未迁移时仍读取旧通道的权重；只读候选同时有两个归属组时继续拒绝歧义。
        let candidateFamilies = provider.type == .openaiCompatibility || provider.type == .codexCompatibility
            ? Set(["openai-compatibility", "codex"]) : Set([Self.v8Family(for: provider.type)])
        let groups = candidateFamilies.flatMap { families[$0] as? [[String: Any]] ?? [] }
        let marked = groups.filter { $0["name"] as? String == managedName(for: provider) }
        let candidates = marked.isEmpty ? groups.filter { group in
            guard group["name"] as? String == provider.name, let keys = group["keys"] as? [[String: Any]] else { return false }
            let configured = Set(keys.compactMap { $0["api-key"] as? String })
            return !provider.apiKeys.isEmpty && provider.apiKeys.allSatisfy { configured.contains($0.apiKey) }
        } : marked
        guard candidates.count == 1, let keys = candidates.first?["keys"] as? [[String: Any]] else { return [:] }
        var result: [UUID: Int] = [:]
        for key in provider.apiKeys {
            let matching = keys.filter { $0["api-key"] as? String == key.apiKey }
            if matching.count == 1, let entry = matching.first {
                if let weight = entry["weight"] as? Int { result[key.id] = weight }
                else if entry["weight"] == nil || entry["weight"] is NSNull {
                    // 已确认命中的凭据缺省为 1；不能用旧本地 5 掩盖外部删除字段后的真实比例。
                    result[key.id] = 1
                }
            }
        }
        return result
    }

    /// 把 UI 保留的服务商类型映射到 CPA 8 的凭据族；GLM、ClinePass 与主流 OpenAI 兼容平台使用 openai-compatibility 执行器。
    nonisolated private static func v8Family(for type: CustomProviderType) -> String {
        switch type {
        case .claudeCompatibility: return "claude"
        case .geminiCompatibility: return "gemini"
        case .codexCompatibility: return "codex"
        case .openaiCompatibility, .clinePass, .glmCompatibility,
             .deepseekCompatibility, .moonshotCompatibility, .minimaxCompatibility:
            return "openai-compatibility"
        }
    }

    /// 官方 OpenAI Key 使用 CPA 现有 Responses 执行器，避免 Anthropic max_tokens 被原样送入 Chat API。
    /// 界面类型和持久账号 ID 不变，通用第三方默认仍走旧执行器；用户可明确覆盖以兼容旧型号。
    nonisolated private static func v8Family(for provider: CustomProvider) -> String {
        provider.type == .openaiCompatibility && provider.usesResponsesAPI ? "codex" : v8Family(for: provider.type)
    }

    // MARK: - Validation
    
    /// Validate a provider before saving
    func validateProvider(_ provider: CustomProvider) -> [String] {
        var errors = provider.validate()
        
        // Check for duplicate names (excluding current provider if updating)
        let existingNames = providers
            .filter { $0.id != provider.id }
            .map { $0.name.lowercased() }
        
        if existingNames.contains(provider.name.lowercased()) {
            errors.append("A provider with this name already exists")
        }
        
        return errors
    }

    // MARK: - Connection Testing

    /// 官方添加表单的目录读取和保存校验共用此入口。主机、协议和认证头都不接收表单参数，
    /// 继续使用表单原来的共享会话，避免应用代理配置或旧缓存替代本次官方认证结果。
    static func fetchOfficialOpenAIModels(apiKey: String, session: URLSession = .shared) async throws -> [AvailableModel] {
        let key = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { throw CustomProviderTestError.noAPIKey }
        guard key.utf8.allSatisfy({ (0x21...0x7E).contains($0) }) else {
            throw CustomProviderTestError.unauthorized
        }
        do {
            return try await fetchProviderModels(providerType: .openaiCompatibility,
                baseURL: CustomProvider.officialOpenAIBaseURL, apiKey: key, session: session, verifiesCredential: true)
        } catch let error as CustomProviderTestError {
            throw error
        } catch let error as URLError where error.code == .timedOut {
            throw URLError(.timedOut)
        } catch {
            // 传输及解码错误的内部详情不进入界面，避免暴露可能含认证数据的请求或响应字段。
            throw CustomProviderTestError.invalidResponse
        }
    }

    /// 专用账号弹窗读取上游公开目录，不使用 CPA 管理密钥，不注入固定型号。
    /// 目录解析与原连接测试分开：200 的非目录正文仍可通过连接测试，但不能当作可注册模型。
    static func fetchProviderModels(providerType: CustomProviderType, baseURL: String, apiKey: String,
                                    session: URLSession? = nil, verifiesCredential: Bool = false) async throws -> [AvailableModel] {
        let key = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { throw CustomProviderTestError.noAPIKey }
        guard let url = makeModelsURL(baseURL: baseURL, providerType: providerType) else {
            throw CustomProviderTestError.invalidURL
        }
        let (data, response) = try await ModelCatalogClient.fetch(url: url, apiKey: key,
            session: session, verifiesCredential: verifiesCredential)
        guard let http = response as? HTTPURLResponse else { throw CustomProviderTestError.invalidResponse }
        guard http.statusCode == 200 else {
            if http.statusCode == 401 || http.statusCode == 403 { throw CustomProviderTestError.unauthorized }
            if http.statusCode == 404 { throw CustomProviderTestError.endpointNotFound }
            throw CustomProviderTestError.serverError(http.statusCode, "HTTP \(http.statusCode)")
        }
        return ModelCatalog.agentSetupModels(from: try ModelCatalog.parse(data))
    }

    /// 通用表单的兼容目录允许旧端点的 models 封套、Gemini 查询鉴权和自定义头。
    /// 未识别的成功正文仍可通过连接探测，但不能被当作空目录。
    static func fetchCompatibleProviderModels(providerType: CustomProviderType, baseURL: String, apiKey: String,
                                              headers: [CustomHeader]) async throws -> [AvailableModel] {
        struct Catalog: Decodable {
            struct Item: Decodable {
                let id: String
                let name: String?
                let owned_by: String?
            }
            let data: [Item]?
            let models: [Item]?
        }
        let data = try await compatibleModelsResponse(providerType: providerType, baseURL: baseURL,
                                                      apiKey: apiKey, headers: headers, requiresDirectory: true)
        let catalog = try JSONDecoder().decode(Catalog.self, from: data)
        guard let items = catalog.data ?? catalog.models else { throw CustomProviderTestError.invalidResponse }
        return items.map { AvailableModel(id: $0.id, name: $0.name ?? $0.id,
                                         provider: $0.owned_by ?? "unknown", isDefault: false) }
    }

    static func probeCompatibleProvider(providerType: CustomProviderType, baseURL: String, apiKey: String,
                                        headers: [CustomHeader]) async throws {
        _ = try await compatibleModelsResponse(providerType: providerType, baseURL: baseURL,
                                               apiKey: apiKey, headers: headers, requiresDirectory: false)
    }

    private static func compatibleModelsResponse(providerType: CustomProviderType, baseURL: String, apiKey: String,
                                                 headers: [CustomHeader], requiresDirectory: Bool) async throws -> Data {
        guard let url = makeModelsURL(baseURL: baseURL, providerType: providerType) else {
            throw CustomProviderTestError.invalidURL
        }
        var request = URLRequest(url: url, timeoutInterval: 15)
        if providerType == .geminiCompatibility {
            var components = URLComponents(url: url, resolvingAgainstBaseURL: false)
            components?.queryItems = [URLQueryItem(name: "key", value: apiKey)]
            request.url = components?.url ?? url
        } else {
            request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
            if providerType == .claudeCompatibility {
                request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
            }
        }
        request.applyCustomHeaders(headers)
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw CustomProviderTestError.invalidResponse }
        if requiresDirectory ? http.statusCode == 200 : (200..<300).contains(http.statusCode) { return data }
        switch http.statusCode {
        case 401, 403: throw CustomProviderTestError.unauthorized
        case 404: throw CustomProviderTestError.endpointNotFound
        default: throw CustomProviderTestError.serverError(http.statusCode, "HTTP \(http.statusCode)")
        }
    }

    /// 统一的服务商连接性测试：向目标服务商的模型列表接口发起轻量探测，返回连通性与响应延迟。
    static func testConnection(
        providerType: CustomProviderType,
        baseURL rawBaseURL: String,
        apiKey: String,
        customHeaders: [CustomHeader] = []
    ) async throws -> (success: Bool, latencyMs: Int?) {
        let trimmedKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedKey.isEmpty else {
            throw CustomProviderTestError.noAPIKey
        }

        if providerType == .clinePass {
            let start = Date()
            let quota = try await ClinePassQuotaFetcher().fetchQuota(apiKey: trimmedKey)
            guard !quota.isForbidden else {
                throw CustomProviderTestError.unauthorized
            }
            let latency = Int(Date().timeIntervalSince(start) * 1000)
            return (true, latency)
        }

        let effectiveBaseURL = rawBaseURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? (providerType.defaultBaseURL ?? "")
            : rawBaseURL.trimmingCharacters(in: .whitespacesAndNewlines)

        guard let modelsURL = makeModelsURL(baseURL: effectiveBaseURL, providerType: providerType) else {
            throw CustomProviderTestError.invalidURL
        }

        var request = URLRequest(url: modelsURL)
        request.httpMethod = "GET"
        request.timeoutInterval = 12

        switch providerType {
        case .openaiCompatibility, .codexCompatibility, .clinePass,
             .deepseekCompatibility, .moonshotCompatibility, .minimaxCompatibility, .glmCompatibility:
            request.setValue("Bearer \(trimmedKey)", forHTTPHeaderField: "Authorization")
        case .claudeCompatibility:
            request.setValue("Bearer \(trimmedKey)", forHTTPHeaderField: "Authorization")
            request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        case .geminiCompatibility:
            var components = URLComponents(url: modelsURL, resolvingAgainstBaseURL: false)
            components?.queryItems = [URLQueryItem(name: "key", value: trimmedKey)]
            if let newURL = components?.url {
                request.url = newURL
            }
        }

        for header in customHeaders where !header.key.trimmingCharacters(in: .whitespaces).isEmpty {
            request.setValue(header.value, forHTTPHeaderField: header.key.trimmingCharacters(in: .whitespaces))
        }

        let start = Date()
        let (data, response) = try await URLSession.shared.data(for: request)
        let latency = max(1, Int(Date().timeIntervalSince(start) * 1000))

        guard let httpResponse = response as? HTTPURLResponse else {
            throw CustomProviderTestError.invalidResponse
        }

        switch httpResponse.statusCode {
        case 200..<300:
            return (true, latency)
        case 401, 403:
            throw CustomProviderTestError.unauthorized
        case 404:
            throw CustomProviderTestError.endpointNotFound
        default:
            if let errorMessage = String(data: data, encoding: .utf8), !errorMessage.isEmpty {
                let trimmed = errorMessage.trimmingCharacters(in: .whitespacesAndNewlines)
                let shortError = trimmed.count > 120 ? String(trimmed.prefix(120)) + "..." : trimmed
                throw CustomProviderTestError.serverError(httpResponse.statusCode, shortError)
            }
            throw CustomProviderTestError.serverError(httpResponse.statusCode, "HTTP \(httpResponse.statusCode)")
        }
    }

    /// 规范化构建各服务商的模型探测 URL
    static func makeModelsURL(baseURL rawBaseURL: String, providerType: CustomProviderType) -> URL? {
        let trimmed = rawBaseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed) else { return nil }
        let path = url.path
        let hasVersion = path.split(separator: "/").last.map { segment in
            segment.first == "v" && segment.dropFirst().first?.isNumber == true
        } ?? false
        let endpoint = hasVersion ? "models" : "v1/models"
        return url.appendingPathComponent(endpoint)
    }

}

// MARK: - Errors

enum CustomProviderError: LocalizedError {
    case invalidProvider(String)
    
    var errorDescription: String? {
        switch self {
        case .invalidProvider(let message):
            return "Invalid provider: \(message)"
        }
    }
}

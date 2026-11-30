import Foundation
import Yams

/// 参考 EasyCLIProxyAPI 的 core_config/aliases.rs：配置来源优先、按协议写入 override，
/// 别名与推理策略通过同一次 CPA 强版本条件提交；运行目录不充当配置回执。
actor CPAModelAliasService {
    private let client: ManagementAPIClient
    private let isCurrent: @Sendable () async -> Bool
    private var isSaving = false

    init(client: ManagementAPIClient, isCurrent: @escaping @Sendable () async -> Bool) {
        self.client = client
        self.isCurrent = isCurrent
    }

    /// 已接受与目录已观察是两个事实。没有写后版本或写前对照证据时，仅报告已接受。
    nonisolated struct Receipt: Sendable {
        let version: ManagementAPIClient.ConfigVersion?
        let alias: String
        let shouldExist: Bool
        let baselineConfirmed: Bool
    }

    private func checkSession() async throws {
        try Task.checkCancellation()
        guard await isCurrent() else { throw CancellationError() }
    }

    private func config() async throws -> (root: [String: Any], version: ManagementAPIClient.ConfigVersion?) {
        try await checkSession()
        let view = try await client.fetchVersionedConfigYAML()
        try await checkSession()
        return (try parse(view.yaml), view.version)
    }

    private func catalogIDs() async throws -> Set<String> {
        Set(try await client.fetchCurrentLocalModelCatalog(isCurrent: isCurrent).map(\.id))
    }

    func confirms(_ receipt: Receipt, snapshot: CPAModelAliasSnapshot) async -> Bool {
        guard receipt.baselineConfirmed, let version = receipt.version, snapshot.revision == version,
              let ids = snapshot.catalogIDs, ids.contains(receipt.alias) == receipt.shouldExist else { return false }
        // 别名定义的加载和目录请求会挂起。再次核对原盘强版本，拒绝写后被其他提交覆盖的迟到结果。
        guard let current = try? await client.fetchVersionedConfigYAML(), current.version == version else { return false }
        guard !Task.isCancelled else { return false }
        return await isCurrent()
    }

    /// 协议迁移只携带已有分组的身份与别名，不持有客户端、凭据或异步任务。
    /// 与别名的参数生成规则放在同一业务入口，避免提供商服务另造一套 effort 字段映射。
    struct ProtocolMigration {
        let groupName: String
        /// 一个别名可以对应模型池；候选身份须包含所有原上游名称。
        let aliases: [String: Set<String>]
        let source: String
        let target: String
    }

    /// 返回需要追加后的 override 数组；nil 表示原策略无需修改。
    /// 历史规则没有归属标记，因此不能删除或改写源规则。只投影当前已知的纯 effort 契约，
    /// 同一源规则中的其它模型、条件和未知字段都留在原处；有歧义时拒绝整轮 PATCH。
    nonisolated static func migratedEffortOverrides(
        in root: [String: Any], families: [String: Any], migrations: [ProtocolMigration]
    ) throws -> [[String: Any]]? {
        guard !migrations.isEmpty,
              let requests = root["requests"] as? [String: Any],
              let payload = requests["payload"] as? [String: Any] else { return nil }
        let original = payload["override"] as? [[String: Any]] ?? []
        var result = original
        func failure(_ alias: String) -> NSError {
            NSError(domain: "CPAModelAliases", code: 2, userInfo: [NSLocalizedDescriptionKey:
                "别名 \(alias) 的协议策略存在共享来源或复杂规则，已保留配置；请先在模型别名设置中确认目标协议策略"])
        }
        func matches(_ selector: [String: Any], alias: String, protocolName: String) -> Bool {
            let selectedProtocol = (selector["protocol"] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
            // CPA 的空协议表示不限定协议，不能漏掉这类全局规则后再追加覆盖它。
            guard let rawName = selector["name"] as? String,
                  selectedProtocol.isEmpty || selectedProtocol == protocolName else { return false }
            let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
            let pattern = NSRegularExpression.escapedPattern(for: name.lowercased())
                .replacingOccurrences(of: "\\*", with: ".*").replacingOccurrences(of: "\\?", with: ".")
            return alias.lowercased().range(of: "^" + pattern + "$", options: .regularExpression) != nil
        }
        func effort(_ rule: [String: Any], alias: String, protocolName: String) -> String? {
            let path = protocolName == "openai" ? "reasoning_effort" : "reasoning.effort"
            guard Set(rule.keys) == ["models", "params"], let selectors = rule["models"] as? [[String: Any]],
                  selectors.contains(where: {
                      Set($0.keys) == ["name", "protocol"] && ($0["name"] as? String)?.lowercased() == alias.lowercased()
                          && ($0["protocol"] as? String)?.lowercased() == protocolName
                  }), let params = rule["params"] as? [String: Any], params.count == 1,
                  let value = params[path] as? String, !value.isEmpty else { return nil }
            return value
        }
        func isEffortPath(_ path: String) -> Bool {
            path == "reasoning_effort" || path == "reasoning" || path.hasPrefix("reasoning.")
        }
        func rejectComplexRules(alias: String, candidates: Set<String>, protocolName: String) throws {
            // raw 覆盖和 filter 会在普通 override 之后改变最终值，源端与目标端均须核对。
            // 即使已有等价目标规则，也不能先返回而跳过过滤／父对象覆盖的检查。
            for kind in ["filter", "override-raw"] {
                for rule in payload[kind] as? [[String: Any]] ?? [] where
                    (rule["models"] as? [[String: Any]] ?? []).contains(where: { selector in
                        candidates.contains { candidate in matches(selector, alias: candidate, protocolName: protocolName) }
                    }) {
                    let paths = (rule["params"] as? [String]) ?? Array((rule["params"] as? [String: Any] ?? [:]).keys)
                    if paths.contains(where: isEffortPath) { throw failure(alias) }
                }
            }
        }
        for migration in migrations {
            let family = migration.target == "openai" ? "openai-compatibility" : "codex"
            let targetGroup = (families[family] as? [[String: Any]] ?? []).first { $0["name"] as? String == migration.groupName }
            let perKeyModels = (targetGroup?["keys"] as? [[String: Any]] ?? []).flatMap { $0["models"] as? [[String: Any]] ?? [] }
            let finalAliases = ((targetGroup?["models"] as? [[String: Any]] ?? []) + perKeyModels).reduce(into: [String: Set<String>]()) { result, model in
                if let name = model["name"] as? String {
                    result[(model["alias"] as? String) ?? name, default: []].insert(name)
                }
            }
            // 模型删除／改名可与协议切换同次保存；旧 seed 不代表模型最终仍会注册。
            for alias in migration.aliases.keys.sorted() where finalAliases[alias] != nil {
                let candidates = (migration.aliases[alias] ?? []).union(finalAliases[alias] ?? []).union([alias])
                try rejectComplexRules(alias: alias, candidates: candidates, protocolName: migration.source)
                let sourceRules = original.filter { rule in
                    (rule["models"] as? [[String: Any]] ?? []).contains {
                        let selector = $0
                        return candidates.contains { matches(selector, alias: $0, protocolName: migration.source) }
                    } && (rule["params"] as? [String: Any] ?? [:]).keys.contains(where: isEffortPath)
                }
                guard !sourceRules.isEmpty else { continue }
                // override 按先后执行，以最后一项为准；不能把前面的旧 effort 误当作生效值。
                guard sourceRules.allSatisfy({ effort($0, alias: alias, protocolName: migration.source) != nil }),
                      let value = effort(sourceRules.last!, alias: alias, protocolName: migration.source) else { throw failure(alias) }
                try rejectComplexRules(alias: alias, candidates: candidates, protocolName: migration.target)
                let targets = result.filter { rule in
                    (rule["models"] as? [[String: Any]] ?? []).contains {
                        let selector = $0
                        return candidates.contains { matches(selector, alias: $0, protocolName: migration.target) }
                    }
                }
                if !targets.isEmpty {
                    // 已有等价规则无需追加；条件规则或不同的目标意图不能被新规则覆盖。
                    guard targets.allSatisfy({ effort($0, alias: alias, protocolName: migration.target) != nil }),
                          effort(targets.last!, alias: alias, protocolName: migration.target) == value else { throw failure(alias) }
                    continue
                }
                // payload 的协议规则是全局的。目标组若与未迁移组共享别名，补规则会误改其它账号。
                let movingGroups = Set(migrations.filter { $0.target == migration.target }.map(\.groupName))
                // CPA 同时按上游 name 和客户端 alias 匹配；同协议的其他族、密钥级模型覆盖也要保护。
                let protocolFamilies = migration.target == "codex" ? ["codex", "xai"] : ["openai-compatibility", "kimi"]
                let shared = protocolFamilies.contains { key in
                    (families[key] as? [[String: Any]] ?? []).contains { group in
                        guard !movingGroups.contains(group["name"] as? String ?? "") else { return false }
                        let perKey = (group["keys"] as? [[String: Any]] ?? []).flatMap { $0["models"] as? [[String: Any]] ?? [] }
                        return ((group["models"] as? [[String: Any]] ?? []) + perKey).contains {
                            ($0["alias"] as? String)?.lowercased() == alias.lowercased()
                                || ($0["name"] as? String)?.lowercased() == alias.lowercased()
                        }
                    }
                }
                let oauth = root["oauth"] as? [String: Any] ?? [:]
                let oauthAliases = oauth["model-alias"] as? [String: Any] ?? [:]
                let channels = migration.target == "codex" ? ["codex", "xai"] : ["kimi"]
                let sharedOAuth = channels.contains { channel in
                    (oauthAliases[channel] as? [[String: Any]] ?? []).contains {
                        ($0["alias"] as? String)?.lowercased() == alias.lowercased()
                            || ($0["name"] as? String)?.lowercased() == alias.lowercased()
                    }
                }
                guard !shared, !sharedOAuth else { throw failure(alias) }
                result.append(["models": [["name": alias, "protocol": migration.target]],
                               "params": [migration.target == "openai" ? "reasoning_effort" : "reasoning.effort": value]])
            }
        }
        return result.count == original.count ? nil : result
    }

    private struct Channel {
        let key: String
        let protocolName: String
    }

    private let channels: [Channel] = [
        .init(key: "vertex", protocolName: "gemini"), .init(key: "aistudio", protocolName: "gemini"),
        .init(key: "antigravity", protocolName: "antigravity"), .init(key: "claude", protocolName: "claude"),
        .init(key: "codex", protocolName: "codex"), .init(key: "kimi", protocolName: "openai"),
        .init(key: "xai", protocolName: "codex")
    ]
    private let sections = [
        ("codex-api-key", "Codex API", "codex-api", "codex"),
        ("openai-compatibility", "OpenAI API", "openai-compatible", "openai"),
        ("claude-api-key", "Claude API", "claude-api", "claude"),
        ("gemini-api-key", "Gemini API", "gemini-api", "gemini")
    ]

    private func usesV8(_ root: [String: Any]) -> Bool {
        CPAConfigLayout.isMigratedV8(root)
    }

    /// v8 的 API 密钥分组位于 api-keys 下，旧字段只供尚未迁移的配置读取。
    /// 来源 ID 保留完整路径，创建和删除时不会把新别名写回失效的顶层旧字段。
    private func sectionPath(_ legacy: String, in root: [String: Any]) -> String {
        guard usesV8(root) else { return legacy }
        let family: String
        switch legacy {
        case "codex-api-key": family = "codex"
        case "claude-api-key": family = "claude"
        case "gemini-api-key": family = "gemini"
        default: family = legacy
        }
        return "api-keys.\(family)"
    }

    private func providers(_ section: String, in root: [String: Any]) -> [[String: Any]] {
        guard section.hasPrefix("api-keys.") else { return root[section] as? [[String: Any]] ?? [] }
        let families = root["api-keys"] as? [String: Any] ?? [:]
        return families[String(section.dropFirst("api-keys.".count))] as? [[String: Any]] ?? []
    }

    private func setProviders(_ groups: [[String: Any]], section: String, in root: inout [String: Any]) {
        guard section.hasPrefix("api-keys.") else { root[section] = groups; return }
        var families = root["api-keys"] as? [String: Any] ?? [:]
        families[String(section.dropFirst("api-keys.".count))] = groups
        root["api-keys"] = families
    }

    private func oauthAliases(in root: [String: Any]) -> [String: Any] {
        if usesV8(root) {
            let oauth = root["oauth"] as? [String: Any] ?? [:]
            return oauth["model-alias"] as? [String: Any] ?? [:]
        }
        return root["oauth-model-alias"] as? [String: Any] ?? [:]
    }

    private func setOAuthAliases(_ aliases: [String: Any], in root: inout [String: Any]) {
        if usesV8(root) {
            var oauth = root["oauth"] as? [String: Any] ?? [:]
            oauth["model-alias"] = aliases
            root["oauth"] = oauth
        } else { root["oauth-model-alias"] = aliases }
    }

    private func payload(in root: [String: Any]) -> [String: Any] {
        if usesV8(root) {
            let requests = root["requests"] as? [String: Any] ?? [:]
            return requests["payload"] as? [String: Any] ?? [:]
        }
        return root["payload"] as? [String: Any] ?? [:]
    }

    nonisolated struct ValidationError: LocalizedError {
        let key: String
        var errorDescription: String? { key.localizedStatic() }
    }

    private func failure(_ key: String) -> ValidationError { ValidationError(key: key) }

    private func parse(_ yaml: String) throws -> [String: Any] {
        // 完整解析器保留未被 UI 建模的字段；拒绝非映射配置，不靠正则改写敏感配置内容。
        guard let root = (try? Yams.load(yaml: yaml)) as? [String: Any] else {
            throw failure("cpaAliases.invalidConfig")
        }
        return root
    }

    private func text(_ value: Any?) -> String? {
        guard let value = value as? String else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private func identity(_ value: Any) -> (name: String, alias: String)? {
        if let name = text(value) { return (name, name) }
        guard let item = value as? [String: Any], let name = text(item["name"]) else { return nil }
        return (name, text(item["alias"]) ?? name)
    }

    private func levels(_ value: Any?, protocolName: String, apiFallback: Bool) -> [String] {
        let item = value as? [String: Any] ?? [:]
        let thinking = item["thinking"] as? [String: Any] ?? [:]
        let raw = thinking["levels"] as? [String] ?? item["reasoning_levels"] as? [String] ?? []
        var seen = Set<String>()
        let result = raw.compactMap(text).map { $0.lowercased() }.filter { seen.insert($0).inserted }
        // 与官方当前 API 来源兼容回退一致；OAuth 不猜测等级，只使用模型定义。
        return result.isEmpty && apiFallback && ["codex", "openai"].contains(protocolName)
            ? ["low", "medium", "high", "xhigh", "max"] : result
    }

    func load() async throws -> CPAModelAliasSnapshot {
        let view = try await config()
        let ids = try? await catalogIDs()
        try await checkSession()
        return try await snapshot(root: view.root, version: view.version, ids: ids)
    }

    private func snapshot(root: [String: Any], version: ManagementAPIClient.ConfigVersion?,
                          ids: Set<String>?) async throws -> CPAModelAliasSnapshot {
        // 配置仍可浏览或删除明确条目；失败目录不等于成功空目录，也不能提供新增来源。
        guard let ids else {
            return .init(revision: version, sources: [], aliases: aliases(root), unavailableChannels: [], catalogIDs: nil)
        }
        let catalog = Set(ids.map { $0.lowercased() })
        var sources: [CPAModelAliasSource] = []
        for (legacySection, fallback, kind, protocolName) in sections {
            let section = sectionPath(legacySection, in: root)
            for (providerIndex, rawProvider) in providers(section, in: root).enumerated() {
                guard rawProvider["disabled"] as? Bool != true else { continue }
                let provider = text(rawProvider["name"]) ?? "\(fallback) \(providerIndex + 1)"
                for (modelIndex, rawModel) in (rawProvider["models"] as? [Any] ?? []).enumerated() {
                    guard let model = identity(rawModel), catalog.contains(model.alias.lowercased()) else { continue }
                    if model.name != model.alias, effort(root, alias: model.alias, protocolName: protocolName) != nil { continue }
                    sources.append(.init(
                        id: "\(section):\(providerIndex):\(modelIndex)", model: model.alias, provider: provider,
                        kind: kind, protocolName: protocolName,
                        levels: levels(rawModel, protocolName: protocolName, apiFallback: true),
                        channel: nil, section: section, providerIndex: providerIndex, modelIndex: modelIndex
                    ))
                }
            }
        }
        let configuredCodex = Set(sources.filter { $0.kind == "codex-api" }.map { $0.model.lowercased() })
        let authFiles = try? await client.fetchAuthFiles()
        let active = authFiles.map { files in Set(files.filter { !$0.disabled }.map { normalizedChannel($0.provider) }) }
        var unavailable: [String] = []
        for channel in channels where active == nil || active!.contains(channel.key) {
            do {
                let data = try await client.fetchModelAliasDefinitions(channel: channel.key)
                let object = try JSONSerialization.jsonObject(with: data)
                let wrapper = object as? [String: Any]
                guard let definitions = object as? [[String: Any]] ?? wrapper?["models"] as? [[String: Any]] ?? wrapper?["data"] as? [[String: Any]] else {
                    throw failure("cpaAliases.invalidConfig")
                }
                for definition in definitions {
                    guard let name = text(definition["id"]), catalog.contains(name.lowercased()),
                          channel.key != "codex" || !configuredCodex.contains(name.lowercased()) else { continue }
                    sources.append(.init(
                        id: "\(channel.key)-oauth:\(name)", model: name, provider: "\(channel.key) OAuth",
                        kind: "\(channel.key)-oauth", protocolName: channel.protocolName,
                        levels: levels(definition, protocolName: channel.protocolName, apiFallback: false),
                        channel: channel.key, section: nil, providerIndex: nil, modelIndex: nil
                    ))
                }
            } catch is CancellationError { throw CancellationError() }
            catch { unavailable.append(channel.key) }
        }
        try await checkSession()
        return .init(revision: version, sources: sources.sorted { $0.id < $1.id },
                     aliases: aliases(root), unavailableChannels: unavailable, catalogIDs: ids)
    }

    private func normalizedChannel(_ provider: String) -> String {
        switch provider.lowercased().replacingOccurrences(of: "_", with: "-") {
        case "vertex-ai": return "vertex"
        case "gemini", "gemini-cli", "ai-studio": return "aistudio"
        case "anthropic": return "claude"
        case "anti-gravity": return "antigravity"
        case "moonshot": return "kimi"
        case "grok", "x-ai": return "xai"
        default: return provider.lowercased()
        }
    }

    private func effort(_ root: [String: Any], alias: String, protocolName: String) -> String? {
        let payload = payload(in: root)
        for rule in payload["override"] as? [[String: Any]] ?? [] {
            let models = rule["models"] as? [[String: Any]] ?? []
            guard models.contains(where: {
                text($0["name"])?.lowercased() == alias.lowercased()
                    && text($0["protocol"])?.lowercased() == protocolName.lowercased()
            }), let params = rule["params"] as? [String: Any] else { continue }
            for key in ["reasoning.effort", "reasoning_effort", "output_config.effort", "generationConfig.thinkingConfig.thinkingLevel", "thinking.effort"] {
                if let value = text(params[key]) { return value.lowercased() }
            }
            if text(params["thinking.type"]) == "disabled" { return "none" }
            if protocolName == "claude", text(params["thinking.type"]) == "adaptive" { return "auto" }
        }
        return nil
    }

    private func aliases(_ root: [String: Any]) -> [CPAModelAlias] {
        var result: [CPAModelAlias] = []
        for (channel, raw) in oauthAliases(in: root) {
            let protocolName = channels.first { $0.key == channel }?.protocolName ?? channel
            for (index, value) in (raw as? [[String: Any]] ?? []).enumerated() {
                guard let model = identity(value), model.alias != model.name else { continue }
                result.append(.init(id: "oauth:\(channel):\(index)", model: model.name, alias: model.alias,
                                    provider: "\(channel) OAuth", protocolName: protocolName,
                                    effort: effort(root, alias: model.alias, protocolName: protocolName),
                                    channel: channel, section: nil, providerIndex: nil, modelIndex: index))
            }
        }
        for (legacySection, fallback, _, protocolName) in sections {
            let section = sectionPath(legacySection, in: root)
            for (providerIndex, provider) in providers(section, in: root).enumerated() {
                for (index, value) in (provider["models"] as? [Any] ?? []).enumerated() {
                    guard let model = identity(value), model.alias != model.name else { continue }
                    result.append(.init(id: "\(section):\(providerIndex):\(index)", model: model.name, alias: model.alias,
                                        provider: text(provider["name"]) ?? "\(fallback) \(providerIndex + 1)", protocolName: protocolName,
                                        effort: effort(root, alias: model.alias, protocolName: protocolName),
                                        channel: nil, section: section, providerIndex: providerIndex, modelIndex: index))
                }
            }
        }
        return result.sorted { $0.alias.localizedStandardCompare($1.alias) == .orderedAscending }
    }

    func create(source: CPAModelAliasSource, alias rawAlias: String, effort rawEffort: String,
                expectedRevision: ManagementAPIClient.ConfigVersion) async throws -> Receipt {
        guard !isSaving else { throw failure("cpaAliases.busy") }
        isSaving = true
        defer { isSaving = false }
        let alias = rawAlias.trimmingCharacters(in: .whitespacesAndNewlines)
        let selectedEffort = rawEffort.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !alias.isEmpty, alias.rangeOfCharacter(from: .whitespacesAndNewlines) == nil,
              !alias.contains("*"), !alias.contains("?"), !alias.contains("("), !alias.contains(")"),
              alias.caseInsensitiveCompare(source.model) != .orderedSame else { throw failure("cpaAliases.invalidAlias") }
        let view = try await config()
        let version = try writableVersion(view.version, expected: expectedRevision, root: view.root)
        let ids = try await catalogIDs()
        let fresh = try await snapshot(root: view.root, version: version, ids: ids)
        guard fresh.sources.contains(source) else { throw failure("cpaAliases.changed") }
        guard selectedEffort.isEmpty || source.levels.contains(selectedEffort) else { throw failure("cpaAliases.unsupportedEffort") }
        guard !ids.contains(where: { $0.caseInsensitiveCompare(alias) == .orderedSame }),
              !fresh.aliases.contains(where: { $0.alias.caseInsensitiveCompare(alias) == .orderedSame }) else {
            throw failure("cpaAliases.duplicate")
        }
        var patch: [String: Any] = [:]
        if let channel = source.channel {
            var entries = try list(oauthAliases(in: view.root)[channel])
            var entry: [String: Any] = ["name": source.model, "alias": alias, "fork": true]
            if channel == "antigravity" { entry["force-mapping"] = true }
            entries.append(entry)
            patch["oauth"] = ["model-alias": [channel: entries]]
        } else if let section = source.section, let p = source.providerIndex, let m = source.modelIndex {
            var groups = providers(section, in: view.root)
            guard groups.indices.contains(p), var models = groups[p]["models"] as? [Any], models.indices.contains(m),
                  let original = identity(models[m]), original.alias == source.model else { throw failure("cpaAliases.changed") }
            var entry = models[m] as? [String: Any] ?? ["name": original.name]
            entry["alias"] = alias
            if !selectedEffort.isEmpty, let display = text(entry["display-name"]) { entry["display-name"] = "\(display) (\(selectedEffort))" }
            models.append(entry)
            groups[p]["models"] = models
            patch["api-keys"] = [String(section.dropFirst("api-keys.".count)): groups]
        } else { throw failure("cpaAliases.changed") }
        if !selectedEffort.isEmpty {
            var rules = try list(payload(in: view.root)["override"])
            rules.append(["models": [["name": alias, "protocol": source.protocolName]],
                          "params": params(source: source, effort: selectedEffort)])
            patch["requests"] = ["payload": ["override": rules]]
        }
        let accepted = try await persist(patch, version: version)
        return .init(version: accepted, alias: alias, shouldExist: true, baselineConfirmed: true)
    }

    private func params(source: CPAModelAliasSource, effort: String) -> [String: String] {
        switch source.kind {
        case "claude-oauth", "claude-api":
            if effort == "none" { return ["thinking.type": "disabled"] }
            return effort == "auto" ? ["thinking.type": "adaptive"] : ["thinking.type": "adaptive", "output_config.effort": effort]
        case "aistudio-oauth", "vertex-oauth", "gemini-api", "antigravity-oauth":
            return ["generationConfig.thinkingConfig.thinkingLevel": effort]
        case "kimi-oauth":
            return effort == "none" ? ["thinking.type": "disabled"] : ["thinking.type": "enabled", "thinking.effort": effort]
        case "openai-compatible":
            var result = ["reasoning_effort": effort]
            if source.model.lowercased().hasPrefix("deepseek") { result["thinking.type"] = "enabled" }
            return result
        default: return ["reasoning.effort": effort]
        }
    }

    func delete(_ entry: CPAModelAlias, expectedRevision: ManagementAPIClient.ConfigVersion) async throws -> Receipt {
        guard !isSaving else { throw failure("cpaAliases.busy") }
        isSaving = true
        defer { isSaving = false }
        let view = try await config()
        let version = try writableVersion(view.version, expected: expectedRevision, root: view.root)
        var root = view.root
        guard aliases(root).contains(entry) else { throw failure("cpaAliases.changed") }
        var patch: [String: Any] = [:]
        if let channel = entry.channel {
            var oauth = oauthAliases(in: root)
            var entries = try list(oauth[channel])
            entries.remove(at: entry.modelIndex)
            oauth[channel] = entries
            setOAuthAliases(oauth, in: &root)
            // CPA 递归合并映射、整段替换列表。只提交变化频道，最后一项用显式 [] 删除。
            patch["oauth"] = ["model-alias": [channel: entries]]
        } else if let section = entry.section, let p = entry.providerIndex {
            var groups = providers(section, in: root)
            guard groups.indices.contains(p), var models = groups[p]["models"] as? [Any],
                  models.indices.contains(entry.modelIndex) else { throw failure("cpaAliases.changed") }
            models.remove(at: entry.modelIndex)
            groups[p]["models"] = models
            setProviders(groups, section: section, in: &root)
            patch["api-keys"] = [String(section.dropFirst("api-keys.".count)): groups]
        } else { throw failure("cpaAliases.changed") }
        if !hasRemainingSelector(entry, in: root), let rules = try removingEffortTarget(entry, from: root) {
            patch["requests"] = ["payload": ["override": rules]]
        }
        // 目录不可读不阻止配置删除；没有写前存在的证据则不能把一次空结果称作删除已生效。
        let baseline = try? await catalogIDs()
        let accepted = try await persist(patch, version: version)
        return .init(version: accepted, alias: entry.alias, shouldExist: false, baselineConfirmed: baseline?.contains(entry.alias) == true)
    }

    private func hasRemainingSelector(_ entry: CPAModelAlias, in root: [String: Any]) -> Bool {
        func matches(_ value: Any) -> Bool {
            guard let model = identity(value) else { return false }
            return model.name.caseInsensitiveCompare(entry.alias) == .orderedSame
                || model.alias.caseInsensitiveCompare(entry.alias) == .orderedSame
        }
        let sameProtocolOAuth = oauthAliases(in: root).contains { channel, models in
            let name = channels.first { $0.key == channel }?.protocolName
            return (name == nil || name == entry.protocolName) && (models as? [Any] ?? []).contains(where: matches)
        }
        if sameProtocolOAuth { return true }
        let families = root["api-keys"] as? [String: Any] ?? [:]
        let knownProtocols = ["codex": "codex", "xai": "codex", "openai-compatibility": "openai",
                              "kimi": "openai", "claude": "claude", "gemini": "gemini", "vertex": "gemini"]
        // 同协议的上游 name 和 key 级模型也可能使用该策略；未知执行族仅做保守保留。
        return families.contains { family, groups in
            guard knownProtocols[family].map({ $0 == entry.protocolName }) != false else { return false }
            return (groups as? [[String: Any]] ?? []).contains { group in
                let models = group["models"] as? [Any] ?? []
                let perKey = (group["keys"] as? [[String: Any]] ?? []).flatMap { $0["models"] as? [Any] ?? [] }
                return (models + perKey).contains(where: matches)
            }
        }
    }

    private func removingEffortTarget(_ entry: CPAModelAlias, from root: [String: Any]) throws -> [[String: Any]]? {
        let rules = try list(payload(in: root)["override"])
        guard entry.effort != nil else { return nil }
        let effortKeys: Set<String> = ["reasoning.effort", "reasoning_effort", "output_config.effort",
                                       "generationConfig.thinkingConfig.thinkingLevel", "thinking.effort", "thinking.type"]
        var changed = false
        let updated = rules.compactMap { rule -> [String: Any]? in
            guard let models = rule["models"] as? [[String: Any]], let values = rule["params"] as? [String: Any],
                  !values.isEmpty, Set(values.keys).isSubset(of: effortKeys) else { return rule }
            // 不认领协议通配或含额外选择条件的手工目标。更新共享规则时保留其余目标及字段。
            let kept = models.filter { selector in
                !(Set(selector.keys) == ["name", "protocol"]
                    && text(selector["name"])?.caseInsensitiveCompare(entry.alias) == .orderedSame
                    && text(selector["protocol"])?.caseInsensitiveCompare(entry.protocolName) == .orderedSame)
            }
            guard kept.count != models.count else { return rule }
            if kept.isEmpty {
                guard Set(rule.keys) == ["models", "params"] else { return rule }
                changed = true
                return nil
            }
            var copy = rule
            copy["models"] = kept
            changed = true
            return copy
        }
        return changed ? updated : nil
    }

    private func list(_ value: Any?) throws -> [[String: Any]] {
        guard let value else { return [] }
        guard let list = value as? [[String: Any]] else { throw failure("cpaAliases.invalidConfig") }
        return list
    }

    private func writableVersion(_ version: ManagementAPIClient.ConfigVersion?, expected: ManagementAPIClient.ConfigVersion,
                                 root: [String: Any]) throws -> ManagementAPIClient.ConfigVersion {
        guard usesV8(root) else { throw failure("cpaAliases.invalidConfig") }
        guard let version else { throw failure("cpaAliases.versionUnavailable") }
        guard version == expected else { throw ManagementAPIClient.ProviderConfigError.conflict }
        return version
    }

    private func persist(_ patch: [String: Any], version: ManagementAPIClient.ConfigVersion) async throws -> ManagementAPIClient.ConfigVersion? {
        // 只序列化修改的序列和祖先映射，其他节点由 CPA 保留；失败后不尝试恢复或重放。
        guard let body = try? JSONSerialization.data(withJSONObject: patch, options: [.sortedKeys, .withoutEscapingSlashes]) else {
            throw failure("cpaAliases.invalidConfig")
        }
        try await checkSession()
        return try await client.patchV8Config(body, ifMatch: version)
    }
}

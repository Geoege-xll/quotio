import Foundation
import CryptoKit

/// 托管归属是应用与用户文件之间的协议，不是 Claude modelPicker 的一部分。
/// Claude 会规范化已知嵌套对象，但保留顶层未知键；因此把小型归属凭证放在根命名空间，
/// 避免用户一次 /model 保存就失去账号变更同步。凭证只含连接指纹，不存原始密钥。
nonisolated enum ClaudeCatalogOwnership {
    static let rootKey = "quotioClaudeCatalog"
    static let legacyKeys = ["quotioManaged", "quotioCatalogVersion", "quotioCatalogSource"]

    static func source(in settings: [String: Any]) -> String? {
        if let root = settings[rootKey] {
            guard let fields = root as? [String: Any], isSupported(fields), boolean(fields["managed"]) == true else { return nil }
            return fields["source"] as? String
        }
        // 兼容已经生成的旧菜单：只认完整、有效的旧标记，不从模型名称或菜单相似度猜归属。
        guard let fields = settings["modelPicker"] as? [String: Any],
              boolean(fields["quotioManaged"]) == true,
              integerVersion(fields["quotioCatalogVersion"]) == 1,
              let source = fields["quotioCatalogSource"] as? String, !source.isEmpty else { return nil }
        return source
    }

    static func isSupported(_ fields: [String: Any]) -> Bool {
        integerVersion(fields["version"]) == 1 && boolean(fields["managed"]) != nil
            && (fields["source"] as? String).map { !$0.isEmpty } == true
    }

    static func canWrite(in settings: [String: Any]) -> Bool {
        guard let root = settings[rootKey] else { return true }
        guard let fields = root as? [String: Any] else { return false }
        // 官方恢复只撤下已知归属键，可能留下未知扩展；再次应用可安全合并这种无归属对象。
        // 若仍含任何保留键，则必须是当前完整协议，不能覆盖残缺或未来版本的归属。
        let reserved = ["managed", "version", "source"]
        return (isSupported(fields) || reserved.allSatisfy { fields[$0] == nil })
            && ClaudeCatalogProjection.canRead(fields[ClaudeCatalogProjection.key])
    }

    static func recording(in settings: [String: Any], source: String) -> [String: Any] {
        var result = settings
        // 同命名空间内的未知扩展也保留；调用前由 canWrite 拒绝无法理解的未来结构。
        var fields = settings[rootKey] as? [String: Any] ?? [:]
        fields["managed"] = true
        fields["version"] = 1
        fields["source"] = source
        result[rootKey] = fields
        return result
    }

    static func removingKnownFields(in settings: [String: Any]) -> [String: Any] {
        var result = settings
        guard var fields = settings[rootKey] as? [String: Any], isSupported(fields) else { return result }
        for key in ["managed", "version", "source"] { fields.removeValue(forKey: key) }
        // 自动值来源与托管归属一起退出，未知扩展继续保留，不能在再次应用时恢复已经撤下的旧策略。
        if ClaudeCatalogProjection.canRead(fields[ClaudeCatalogProjection.key]) {
            if let retained = ClaudeCatalogProjection.removingKnownFields(fields[ClaudeCatalogProjection.key]) {
                fields[ClaudeCatalogProjection.key] = retained
            } else { fields.removeValue(forKey: ClaudeCatalogProjection.key) }
        }
        if fields.isEmpty { result.removeValue(forKey: rootKey) }
        else { result[rootKey] = fields }
        return result
    }

    /// 已有 SavedAgentConfig 的投影字段保持兼容；磁盘新格式不再依赖这些嵌套扩展。
    static func picker(in settings: [String: Any]) -> ClaudeModelPickerConfiguration {
        var picker = ClaudeModelPickerConfiguration.read(settings["modelPicker"])
        if settings[rootKey] != nil {
            // 根协议一旦存在即具有优先权；不能让旧嵌套投影绕过未来／无效根协议的拒绝接管。
            picker.isQuotioManaged = false
            for key in legacyKeys { picker.extraFields.removeValue(forKey: key) }
        }
        if let source = source(in: settings) {
            picker.isQuotioManaged = true
            picker.extraFields["quotioCatalogVersion"] = .integer(1)
            picker.extraFields["quotioCatalogSource"] = .string(source)
        }
        return picker
    }

    /// Foundation 会把数字 1 桥接成 Bool；磁盘协议仍要求真正 JSON 布尔，避免残缺标记被误接管。
    private static func boolean(_ value: Any?) -> Bool? {
        guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else { return nil }
        return number.boolValue
    }

    private static func integerVersion(_ value: Any?) -> Int? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        return Int(number.stringValue)
    }
}

/// 新发布协议按完整行核对归属。只有显式应用才可按旧版同源菜单策略建立首批行记录。
nonisolated enum ClaudePublishedMenu {
    static let key = "publishedRows"
    private static let vendorRowsKey = "generatedVendorRows"

    static func source(url: String, token: String, apiKey: String?) -> String? {
        guard let endpoint = ModelCatalogClient.claudeModelsURL(baseURL: url),
              !token.isEmpty || !(apiKey?.isEmpty ?? true),
              let encoded = try? JSONEncoder().encode([endpoint.absoluteString, token, apiKey ?? ""]) else { return nil }
        return digest(encoded)
    }

    static func source(in settings: [String: Any]) -> String? {
        guard let env = settings["env"] as? [String: Any], let url = env["ANTHROPIC_BASE_URL"] as? String,
              ["ANTHROPIC_AUTH_TOKEN", "ANTHROPIC_API_KEY"].allSatisfy({ env[$0] == nil || env[$0] is String }),
              settings["apiKeyHelper"] == nil, env["ANTHROPIC_CUSTOM_HEADERS"] == nil else { return nil }
        return source(url: url, token: env["ANTHROPIC_AUTH_TOKEN"] as? String ?? "",
                      apiKey: env["ANTHROPIC_API_KEY"] as? String)
    }

    static func canPublish(in settings: [String: Any]) -> Bool {
        guard ClaudeCatalogOwnership.canWrite(in: settings) else { return false }
        let root = settings[ClaudeCatalogOwnership.rootKey] as? [String: Any]
        return root?[key] == nil || marker(in: settings) != nil
    }

    private static func marker(in settings: [String: Any]) -> [String: Any]? {
        guard let root = settings[ClaudeCatalogOwnership.rootKey] as? [String: Any],
              let marker = root[key] as? [String: Any],
              let version = marker["version"] as? NSNumber, CFGetTypeID(version) != CFBooleanGetTypeID(),
              version.stringValue == "1", marker["source"] is String, marker["rows"] is [String: String],
              marker[vendorRowsKey] == nil || marker[vendorRowsKey] is [String: [String]] else { return nil }
        return marker
    }

    static func records(in settings: [String: Any], source: String) -> [String: String]? {
        guard ClaudeCatalogOwnership.canWrite(in: settings), let marker = marker(in: settings),
              marker["source"] as? String == source else { return nil }
        return marker["rows"] as? [String: String]
    }

    static func hasMarker(in settings: [String: Any]) -> Bool {
        (settings[ClaudeCatalogOwnership.rootKey] as? [String: Any])?[key] != nil
    }

    /// 旧标记仅绑定 Bearer 凭据。存在未记入旧标记的独立 API key 时，不能据此认领历史行。
    private static func matchingCatalogSource(in settings: [String: Any]) -> String? {
        guard let owner = ClaudeCatalogOwnership.source(in: settings),
              let env = settings["env"] as? [String: Any], let url = env["ANTHROPIC_BASE_URL"] as? String,
              let token = env["ANTHROPIC_AUTH_TOKEN"] as? String, !token.isEmpty,
              (env["ANTHROPIC_API_KEY"] as? String ?? "").isEmpty || env["ANTHROPIC_API_KEY"] as? String == token,
              owner == ClaudeConfigurationPlan.sourceID(url: ClaudeConfigurationSource.modelAPIBaseURL(url), key: token)
        else { return nil }
        return owner
    }

    private static func legacySource(in settings: [String: Any]) -> String? {
        hasMarker(in: settings) ? nil : matchingCatalogSource(in: settings)
    }

    static func canSynchronize(in settings: [String: Any], source: String, allowsLegacyMigration: Bool) -> Bool {
        guard Self.source(in: settings) == source, canPublish(in: settings) else { return false }
        let mode = ClaudeModelPickerConfiguration.read(settings["modelPicker"]).mode
        guard mode == .append || mode == .curated else { return false }
        return records(in: settings, source: source) != nil
            || (allowsLegacyMigration && legacySource(in: settings) != nil)
    }

    /// 自动应用与逐行同步共用一份内存合并规则，由调用者在各自的原文件事务中提交。
    /// 旧精选替换策略认领字面模型，保留角色和特殊选择器；旧追加策略只登记实际新增的行。
    static func reconciling(in settings: [String: Any], source: String, models: [AvailableModel],
                            allowsLegacyMigration: Bool = false) throws -> [String: Any]? {
        guard canSynchronize(in: settings, source: source, allowsLegacyMigration: allowsLegacyMigration),
              var menu = settings["modelPicker"] as? [String: Any],
              let existing = menu["options"] as? [[String: Any]] else { return nil }
        let incoming = literalModels(from: models)
        let live = Dictionary(uniqueKeysWithValues: incoming.map { ($0.id, $0) })
        // 空目录或只有特殊选择器的目录不具备删行资格。
        guard !live.isEmpty else { return nil }
        let curated = boolean(menu["replaceBuiltInOptions"])
        let groups = Dictionary(grouping: existing.indices) { existing[$0]["model"] as? String }
        let published = records(in: settings, source: source)
        let priorVendorRows = published == nil ? [:] : marker(in: settings)?[vendorRowsKey] as? [String: [String]] ?? [:]
        var vendorRows: [String: [String]] = [:]
        let manual = Self.manual
        var prior = published ?? [:]
        if published == nil, curated {
            for (id, indices) in groups {
                guard let id, ClaudeModelReference(id).isLiteral else { continue }
                prior[id] = try fingerprint(group: indices.map { existing[$0] })
            }
        }
        var owned = prior.filter { $0.value == manual || groups[$0.key] == nil }.mapValues { _ in manual }
        var withdrawn: Set<String> = []
        var next = existing
        for (id, record) in prior {
            guard record != manual, let indices = groups[id] else { continue }
            // 仅匹配完整指纹的组可以整体删行；外部增删或改写同行后，仍按原规则交回用户持有。
            guard try fingerprint(group: indices.map { existing[$0] }) == record else {
                owned[id] = manual
                continue
            }
            // 角色不依赖目录存续。后台目录同步保留其归属，由配置 Apply 校正说明。
            guard let wire = ClaudeModelReference(id).wireModelID else {
                owned[id] = record
                continue
            }
            guard let model = live[wire] else {
                withdrawn.insert(id)
                continue
            }
            owned[id] = record
            // 完整行凭证允许原有撤下和空说明补全。旧版也用它登记有手工说明的迁入行，
            // 因此非空说明只在有独立生成证明时刷新。保留同一选择器组中未获授权的行。
            guard published != nil else { continue }
            let generated = Set(priorVendorRows[id] ?? [])
            let vendor = ClaudeModelPresentation.publishedVendor(for: model)
            var fingerprints: Set<String> = []
            for index in indices {
                let original = try fingerprint(existing[index])
                let hasGeneratedDescription = generated.contains(original)
                let note = existing[index]["description"] as? String
                let isBlank = note?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? (existing[index]["description"] == nil)
                if let vendor, hasGeneratedDescription || isBlank {
                    next[index]["description"] = vendor
                    fingerprints.insert(try fingerprint(next[index]))
                } else if hasGeneratedDescription {
                    // 目录确认型号仍在，但没有可信厂商时保留原说明与生成凭证，等下一次权威描述。
                    fingerprints.insert(original)
                }
            }
            guard !fingerprints.isEmpty else { continue }
            vendorRows[id] = fingerprints.sorted()
            // 行与新指纹一起提交，下一次有效目录撤下该模型时仍能校验完整组。
            owned[id] = try fingerprint(group: indices.map { next[$0] })
        }

        // 在原数组中过滤；有效组的所有行及邻接的角色／手选项保持原顺序和字段。
        next.removeAll { row in
            guard let id = row["model"] as? String else { return false }
            return withdrawn.contains(id)
        }
        var seen = Set(next.compactMap { $0["model"] as? String })
        if curated {
            // 旧精选菜单由角色和显式 1M 行共同覆盖目录，不再为同一 wire ID 重复生成普通行。
            let env = settings["env"] as? [String: Any] ?? [:]
            let roles = ClaudeModelPresentation.roleSelectors(in: env)
            let covered = seen.compactMap { ClaudeModelReference($0).resolvingRoles(in: roles)?.wireModelID }
            let optedOut = owned.compactMap { id, value in value == manual ? ClaudeModelReference(id).wireModelID : nil }
            seen.formUnion(covered)
            seen.formUnion(optedOut)
        }
        for model in incoming {
            let id = model.id
            guard owned[id] != manual, seen.insert(id).inserted else { continue }
            let row = makeRow(from: model)
            next.append(row)
            let hash = try fingerprint(row)
            owned[id] = hash
            vendorRows[id] = [hash]
        }
        // 两次应用相同完整目录时跳过序列化和文件提交，连原始字节与备份数量也保持稳定。
        guard published == nil || owned != prior || vendorRows != priorVendorRows || next.count != existing.count else { return nil }
        menu["options"] = next
        var updated = settings
        if published == nil, let legacy = legacySource(in: settings) {
            updated = ClaudeCatalogOwnership.recording(in: updated, source: legacy)
            for key in ClaudeCatalogOwnership.legacyKeys { menu.removeValue(forKey: key) }
        }
        updated["modelPicker"] = menu
        return recording(in: updated, source: source, rows: owned, generatedVendorRows: vendorRows)
    }

    private static let manual = "manual"

    /// 旧精选菜单的标准角色由同源目录计划生成；普通追加菜单只认逐行凭证。
    /// 仅修改原行的说明，首次修正后记录行指纹，后续外部改写交回用户保留。
    static func updatingRoleDescriptions(in settings: [String: Any],
                                         presentation: ClaudeModelPresentation.RoleProjection) throws -> [String: Any]? {
        guard canPublish(in: settings), let source = source(in: settings),
              let rawMenu = settings["modelPicker"], var menu = rawMenu as? [String: Any],
              let rows = menu["options"] as? [[String: Any]] else { return nil }
        let mode = ClaudeModelPickerConfiguration.read(rawMenu).mode
        guard mode == .curated || mode == .append else { return nil }
        let prior = records(in: settings, source: source)
        // 凭证属于另一套连接时保持整组说明。历史同源精选标记只能授予原生角色的说明写入。
        guard prior != nil || !hasMarker(in: settings) else { return nil }
        let canRepairLegacyRoles = mode == .curated && matchingCatalogSource(in: settings) != nil
        var next = rows
        var owned = prior ?? [:]
        var changed = false
        let groups = Dictionary(grouping: rows.indices) { rows[$0]["model"] as? String }
        for (id, indices) in groups {
            guard let id else { continue }
            let reference = ClaudeModelReference(id)
            // CLI 另行生成 Default；旧目录计划只生成四个标准角色，不能从精选标记认领特殊选择器。
            guard reference.role != nil else { continue }
            if let record = owned[id] {
                guard record != manual else { continue }
                if try fingerprint(group: indices.map { rows[$0] }) != record {
                    owned[id] = manual
                    changed = true
                    continue
                }
            } else {
                // 旧角色没有逐行记录；同 ID 多行不可区分原生角色与手工追加项。
                guard canRepairLegacyRoles, indices.count == 1 else { continue }
            }
            let description = presentation.description(for: id)
            let outdated = indices.filter { rows[$0]["description"] as? String != description }
            guard !outdated.isEmpty else { continue }
            for index in outdated { next[index]["description"] = description }
            owned[id] = try fingerprint(group: indices.map { next[$0] })
            changed = true
        }
        guard changed else { return nil }
        menu["options"] = next
        var updated = settings
        // 尚未迁移的精选菜单留给原完整目录同步认领其字面模型；避免因为修说明而提前结束迁移。
        updated["modelPicker"] = menu
        return prior == nil ? updated : recording(in: updated, source: source, rows: owned)
    }

    private static func boolean(_ value: Any?) -> Bool {
        guard let value = value as? NSNumber, CFGetTypeID(value) == CFBooleanGetTypeID() else { return false }
        return value.boolValue
    }

    static func recording(in settings: [String: Any], source: String, rows: [String: String],
                          generatedVendorRows: [String: [String]]? = nil) -> [String: Any] {
        var updated = settings
        var root = settings[ClaudeCatalogOwnership.rootKey] as? [String: Any] ?? [:]
        var marker = root[key] as? [String: Any] ?? [:]
        if marker["source"] as? String != source { marker.removeValue(forKey: vendorRowsKey) }
        marker["version"] = 1
        marker["source"] = source
        marker["rows"] = rows
        if let generatedVendorRows {
            marker[vendorRowsKey] = generatedVendorRows.isEmpty ? nil : generatedVendorRows
        }
        root[key] = marker
        updated[ClaudeCatalogOwnership.rootKey] = root
        return updated
    }

    static func rows(from models: [AvailableModel]) -> [[String: String]] {
        literalModels(from: models).map(makeRow)
    }

    private static func literalModels(from models: [AvailableModel]) -> [AvailableModel] {
        var seen = Set<String>()
        return models.sorted { $0.id == $1.id ? $0.displayName < $1.displayName : $0.id < $1.id }.filter { model in
            let reference = ClaudeModelReference(model.id)
            return reference.isLiteral && !reference.uses1M && seen.insert(model.id).inserted
        }
    }

    private static func makeRow(from model: AvailableModel) -> [String: String] {
        ["model": model.id, "label": model.displayName,
         "description": ClaudeModelPresentation.publishedVendor(for: model) ?? "agents.claudeMenu.sourceUnknown".localizedStatic()]
    }

    static func fingerprint(_ row: [String: Any]) throws -> String {
        digest(try JSONSerialization.data(withJSONObject: row, options: [.sortedKeys]))
    }

    /// 保留已有单行凭证格式。组凭证包含每行完整指纹及重复次数，重排不撤销归属。
    /// 没有旧精选归属的同 ID 手工追加行不会生成组凭证。
    private static func fingerprint(group: [[String: Any]]) throws -> String {
        if group.count == 1, let row = group.first { return try fingerprint(row) }
        let hashes = try group.map(fingerprint).sorted()
        return "group:" + digest(try JSONEncoder().encode(hashes))
    }

    private static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

/// 记录应用生成的值而非另一份配置：跨 CLI /model 保存后仍可区别“自动投影”与用户显式选择。
/// 仅精确匹配同一来源、选择器和已生成文本才恢复自动输入；无记录的历史值一律保持显式兼容。
/// 放在根托管命名空间，避免 CLI 规范化 modelPicker 时丢失；不持有服务、状态或任务。
nonisolated struct ClaudeCatalogProjection {
    static let key = "projection"
    var contexts: [String: String] = [:]
    var menuLabels: [String: String] = [:]
    var menuContexts: [String: String] = [:]

    static func canRead(_ object: Any?) -> Bool {
        guard let object else { return true }
        guard let fields = object as? [String: Any] else { return false }
        if fields["version"] == nil {
            // 官方恢复可留下纯未知扩展壳；再次应用可合并，但不能把它读成有效的自动值凭证。
            let contexts = fields["contexts"] as? [String: String] ?? [:]
            return fields["menuLabels"] == nil && fields["menuContexts"] == nil
                && (fields["contexts"] == nil || fields["contexts"] is [String: String])
                && contexts.keys.allSatisfy { !knownContextNames.contains($0) }
        }
        guard let version = fields["version"] as? NSNumber,
              CFGetTypeID(version) != CFBooleanGetTypeID(), version.stringValue == "1" else { return false }
        return ["contexts", "menuLabels", "menuContexts"].allSatisfy {
            fields[$0] == nil || fields[$0] is [String: String]
        }
    }

    static func read(in settings: [String: Any]) -> Self? {
        guard let env = settings["env"] as? [String: Any],
              let url = env["ANTHROPIC_BASE_URL"] as? String, let key = env["ANTHROPIC_AUTH_TOKEN"] as? String,
              ClaudeCatalogOwnership.source(in: settings) == ClaudeConfigurationPlan.sourceID(
                url: ClaudeConfigurationSource.modelAPIBaseURL(url), key: key),
              let root = settings[ClaudeCatalogOwnership.rootKey] as? [String: Any],
              let fields = root[Self.key] as? [String: Any], fields["version"] != nil, canRead(fields) else { return nil }
        return Self(contexts: fields["contexts"] as? [String: String] ?? [:],
                    menuLabels: fields["menuLabels"] as? [String: String] ?? [:],
                    menuContexts: fields["menuContexts"] as? [String: String] ?? [:])
    }

    func isAutomaticContext(_ name: String, selector: String) -> Bool {
        let reference = ClaudeModelReference(selector)
        guard reference.uses1M else { return false }
        // Default 原本就显式开启时，即使目录恰好也生成同名自动菜单项，仍不能吞掉历史独立声明。
        if name == "default", contexts["default-explicit"] == reference.selector { return false }
        // CLI 从自动菜单项选择并保存为新 Default 时同样继承自动规则；角色仍由自己的映射决定。
        return contexts[name] == reference.selector
            || (name == "default" && reference.isLiteral && menuContexts[reference.selector] == reference.base)
    }

    func isExplicitNormalContext(_ role: ModelSlot, selector: String) -> Bool {
        contexts["normal-" + role.rawValue] == ClaudeModelReference(selector).selector
    }

    func restoringMenu(_ picker: ClaudeModelPickerConfiguration) -> ClaudeModelPickerConfiguration {
        var result = picker
        for index in result.options.indices {
            let original = result.options[index]
            let selector = original.selector
            if menuLabels[selector] == original.label { result.options[index].label = "" }
            if menuContexts[selector] == ClaudeModelReference(selector).base {
                result.options[index].model = ClaudeModelReference(selector).base
            }
        }
        return result
    }

    /// 比较计划输入和最终输出，只登记本轮确实自动生成的部分；用户名称和旧显式 1M 不取得管理权。
    static func generated(input: AgentConfiguration, output: AgentConfiguration) -> Self {
        var result = Self()
        for role in output.configuredClaudeSlots {
            let before = input.resolvedClaudeReference(role.rawValue)
            let after = output.claudeRequestModel(for: role)
            if before?.uses1M == false, ClaudeModelReference(after).uses1M {
                result.contexts[role.rawValue] = after
            } else if input.claudeModel1M[role] == false, !ClaudeModelReference(after).uses1M {
                // JSON 只有裸 ID 无法区分“明确普通窗口”和“尚未推导”；保存这一最小绑定以兼容旧 false。
                result.contexts["normal-" + role.rawValue] = after
            }
        }
        if input.claudeDefaultModelSlot == nil, !input.claudeDefaultUses1MContext,
           output.claudeDefaultModelSlot == nil, output.claudeDefaultUses1MContext {
            result.contexts["default"] = output.claudeDefaultModelSelector
        } else if input.claudeDefaultModelSlot == nil, input.claudeDefaultUses1MContext {
            result.contexts["default-explicit"] = output.claudeDefaultModelSelector
        }
        if let before = input.claudeSubagentSelector, let after = output.claudeSubagentSelector,
           !ClaudeModelReference(before).uses1M, ClaudeModelReference(after).uses1M {
            result.contexts["subagent"] = after
        }
        for row in output.claudeEffectivePickerOptions where ClaudeModelReference(row.selector).isLiteral {
            let original = input.claudeModelPicker.options.first { $0.id == row.id }
            let name = original?.label.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if original == nil || name.isEmpty || name == original?.selector
                || name == original.map({ ClaudeModelReference($0.selector).base }) {
                result.menuLabels[row.selector] = output.claudePickerLabel(for: row)
            }
            if ClaudeModelReference(row.selector).uses1M,
               original == nil || !ClaudeModelReference(original!.selector).uses1M {
                result.menuContexts[row.selector] = ClaudeModelReference(row.selector).base
            }
        }
        return result
    }

    func recording(in settings: [String: Any]) -> [String: Any] {
        var result = settings
        var root = settings[ClaudeCatalogOwnership.rootKey] as? [String: Any] ?? [:]
        var fields = root[Self.key] as? [String: Any] ?? [:]
        fields["version"] = 1
        // 上下文名是有限契约；未来客户端的其他上下文成员不在本轮已知集合内，继续原样保留。
        var allContexts = fields["contexts"] as? [String: String] ?? [:]
        for name in Self.knownContextNames { allContexts.removeValue(forKey: name) }
        allContexts.merge(contexts) { _, new in new }
        fields["contexts"] = allContexts
        fields["menuLabels"] = menuLabels
        fields["menuContexts"] = menuContexts
        root[Self.key] = fields
        result[ClaudeCatalogOwnership.rootKey] = root
        return result
    }

    private static var knownContextNames: [String] {
        ModelSlot.allCases.map(\.rawValue) + ModelSlot.allCases.map { "normal-" + $0.rawValue }
            + ["default", "default-explicit", "subagent"]
    }

    /// 恢复官方配置只撤下本协议成员，不能把同命名空间的未来扩展一起删除。
    static func removingKnownFields(_ object: Any?) -> [String: Any]? {
        guard var fields = object as? [String: Any] else { return nil }
        for key in ["version", "menuLabels", "menuContexts"] { fields.removeValue(forKey: key) }
        if var contexts = fields["contexts"] as? [String: String] {
            for name in knownContextNames { contexts.removeValue(forKey: name) }
            if contexts.isEmpty { fields.removeValue(forKey: "contexts") } else { fields["contexts"] = contexts }
        }
        return fields.isEmpty ? nil : fields
    }
}

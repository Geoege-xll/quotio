import Foundation

/// 来源是同一 CPA 注册元数据与实际客户端目录的交集，不产生模型 ID 或可指定账号的路由。
nonisolated enum AgentModelSourceCatalog {
    struct Registration: Sendable {
        let credentialID: String
        let platform: String
        let account: String?
        let models: [AuthFileModelInfo]
        var accountRegistration: AvailableModel.AccountRegistration? = nil
        /// 别名页只有在凭据类型或存储来源得到确认时，才可把注册模型用作 OAuth 候选。
        var oauthChannel: String? = nil
    }

    /// 成功枚举 OAuth 后，缺失或停用的账号也在查证范围内；仅保留无法查证的文件身份。
    /// 自定义账号由解析器逐组记录核实范围。两类来源各自报告覆盖度，展示的 partial 不参与判定。
    struct SourceSnapshot: Sendable {
        var registrations: [Registration] = []
        var uncheckedRuntimeAccounts: Set<String>?
        var checkedConfiguredAccounts: Set<String> = []
        var issue: AvailableModel.SourceIssue?

        func checked(_ accountID: String) -> Bool {
            if accountID.hasPrefix("runtime:") {
                return uncheckedRuntimeAccounts?.contains(accountID) == false
            }
            return checkedConfiguredAccounts.contains(accountID)
        }

        func accountsByModel() -> [String: Set<String>] {
            var accounts: [String: Set<String>] = [:]
            for registration in registrations {
                guard let account = registration.accountRegistration else { continue }
                for model in registration.models { accounts[model.id, default: []].insert(account.id) }
            }
            return accounts
        }
    }

    @concurrent
    static func enrich(_ selection: AgentModelCatalogService.Selection, client: ManagementAPIClient,
                       configuredProviders: [CustomProvider] = []) async throws -> AgentModelCatalogService.Selection {
        guard !selection.catalog.isEmpty else { return selection }
        return projecting(selection, sources: try await readSources(client: client, configuredProviders: configuredProviders))
    }

    @concurrent
    static func readSources(client: ManagementAPIClient, configuredProviders: [CustomProvider]) async throws -> SourceSnapshot {
        async let oauth = oauthMetadata(client: client)
        async let configured = configMetadata(client: client, providers: configuredProviders)
        let (files, configuration) = try await (oauth, configured)
        try Task.checkCancellation()
        let issue: AvailableModel.SourceIssue? = [files.issue, configuration.issue].contains(.timedOut)
            ? .timedOut : files.issue ?? configuration.issue
        return SourceSnapshot(registrations: files.registrations + configuration.registrations,
            uncheckedRuntimeAccounts: files.uncheckedRuntimeAccounts,
            checkedConfiguredAccounts: configuration.checkedConfiguredAccounts, issue: issue)
    }

    /// 别名候选只需要运行时凭据的注册信息，无需读取或接管本地提供商配置。
    @concurrent
    static func runtimeRegistrations(client: ManagementAPIClient) async throws -> (registrations: [Registration], complete: Bool) {
        let snapshot = try await oauthMetadata(client: client)
        return (snapshot.registrations, snapshot.issue == nil)
    }

    static func projecting(_ selection: AgentModelCatalogService.Selection, sources: SourceSnapshot,
                           usedPriorAccounts: Bool = false)
        -> AgentModelCatalogService.Selection {
        let issue = sources.issue ?? (usedPriorAccounts ? .partial : nil)
        // 完整的两次管理读取也不能枚举所有动态来源（例如无显式列表的密钥），因此永不声明独占。
        return projecting(selection, registrations: sources.registrations, complete: issue == nil,
                          includesAllRuntimeSources: false, sourceIssue: issue)
    }

    @concurrent
    private static func configMetadata(client: ManagementAPIClient, providers: [CustomProvider]) async throws -> SourceSnapshot {
        guard !providers.isEmpty else { return SourceSnapshot() }
        do {
            let (yaml, _) = try await client.fetchVersionedConfigYAML()
            let (registrations, checkedAccounts) = try CustomProviderService.configuredModelRegistrations(
                yaml: yaml, providers: providers)
            return SourceSnapshot(registrations: registrations, checkedConfiguredAccounts: checkedAccounts)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            return SourceSnapshot(issue: issue(for: error))
        }
    }

    @concurrent
    private static func oauthMetadata(client: ManagementAPIClient) async throws -> SourceSnapshot {
        let allFiles: [AuthFile]
        do {
            allFiles = try await client.fetchAuthFiles()
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            return SourceSnapshot(issue: issue(for: error))
        }

        // CPA 查询同时接受 ID 和文件名。每条记录对同一值只计一次，避免 ID 等于文件名时误判歧义。
        // 必须在过滤前统计，停用或不可用的记录仍可能与可用记录的查询参数冲突。
        var lookupCounts: [String: Int] = [:]
        for file in allFiles {
            lookupCounts[file.id, default: 0] += 1
            if file.name != file.id { lookupCounts[file.name, default: 0] += 1 }
        }
        let files = allFiles.filter {
            !$0.disabled && !$0.unavailable && $0.runtimeOnly != true
                && $0.accountType?.lowercased().replacingOccurrences(of: "_", with: "-") != "api-key"
        }
        var result = SourceSnapshot(uncheckedRuntimeAccounts: [])
        // 复用结构化任务；每批至多四个请求，歧义 ID 不用文件名猜测。
        for start in stride(from: 0, to: files.count, by: 4) {
            try Task.checkCancellation()
            let batch = files[start..<min(start + 4, files.count)]
            let results = try await withThrowingTaskGroup(of: SourceSnapshot.self) { group in
                for file in batch {
                    let id = "runtime:\(file.id)"
                    guard !file.id.isEmpty, lookupCounts[file.id] == 1 else {
                        result.uncheckedRuntimeAccounts?.insert(id)
                        if result.issue == nil { result.issue = .partial }
                        continue
                    }
                    group.addTask {
                        do {
                            let models = try await client.fetchAuthFileModels(name: file.id)
                            // CPA 文件来源或明确 OAuth 类型才能认定 Codex OAuth；单看执行族无法证明。
                            let oauthChannel = file.source == "file" || file.accountType?.lowercased() == "oauth"
                                ? file.provider : nil
                            let isCodexOAuth = oauthChannel?.lowercased() == "codex"
                            let platform = isCodexOAuth ? "Codex OAuth" : file.provider
                            let registration = Registration(credentialID: id, platform: platform,
                                account: nil, models: models,
                                // 与 AccountRowData.from(authFile:) 同口径；显示时再应用当前隐私偏好。
                                accountRegistration: .init(id: id, name: file.email ?? file.name, platform: platform),
                                oauthChannel: oauthChannel)
                            return SourceSnapshot(registrations: [registration])
                        } catch is CancellationError {
                            throw CancellationError()
                        } catch {
                            return SourceSnapshot(uncheckedRuntimeAccounts: [id], issue: issue(for: error))
                        }
                    }
                }
                var output: [SourceSnapshot] = []
                for try await entry in group { output.append(entry) }
                return output
            }
            for entry in results {
                result.registrations += entry.registrations
                if let unchecked = entry.uncheckedRuntimeAccounts {
                    result.uncheckedRuntimeAccounts?.formUnion(unchecked)
                }
                if entry.issue == .timedOut || result.issue == nil { result.issue = entry.issue }
            }
        }
        return result
    }

    private static func issue(for error: Error) -> AvailableModel.SourceIssue {
        (error as? URLError)?.code == .timedOut ? .timedOut : .partial
    }

    /// 每个实际 ID 只保留一条候选，同时保存所有确证来源。部分读取失败不抹去正向证据。
    static func projecting(_ selection: AgentModelCatalogService.Selection, registrations: [Registration], complete: Bool,
                           includesAllRuntimeSources: Bool = true, sourceIssue: AvailableModel.SourceIssue? = nil)
        -> AgentModelCatalogService.Selection {
        // 同时建立来源与显示名索引，供目录和选择器共用。一个账号重复声明同一模型时，
        // 只登记一次来源，但仍收集所有非空名称以识别冲突，避免误选其中一个名称。
        var byID: [String: [Registration]] = [:]
        var namesByID: [String: Set<String>] = [:]
        for registration in registrations {
            var seen = Set<String>()
            for model in registration.models {
                if seen.insert(model.id).inserted { byID[model.id, default: []].append(registration) }
                if let name = model.displayName?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty {
                    namesByID[model.id, default: []].insert(name)
                }
            }
        }
        func project(_ model: AvailableModel) -> AvailableModel {
            var result = model
            result.sourceIssue = sourceIssue ?? (includesAllRuntimeSources ? nil : .unconfirmed)
            result.displaySource = nil
            guard let matches = byID[model.id] else { return result }
            result.sourceIssue = sourceIssue
            let platforms = Set(matches.map(\.platform).filter { !$0.isEmpty }).sorted()
            guard !platforms.isEmpty else { return result }
            let identities = Set(matches.map(\.credentialID))
            let accounts = Set(matches.compactMap(\.account))
            let single = complete && includesAllRuntimeSources && identities.count == 1 && accounts.count == 1 && platforms.count == 1
            let groupedAccounts = AvailableModel.AccountRegistration.ordered(matches.compactMap(\.accountRegistration))
            result.displaySource = .init(platforms: platforms, account: single ? accounts.first : nil,
                                         isAccountPool: identities.count > 1 && platforms.count == 1,
                                         accounts: groupedAccounts.isEmpty ? nil : groupedAccounts)
            if let names = namesByID[model.id], names.count == 1, let name = names.first {
                result = .init(id: model.id, name: name, provider: model.provider, isDefault: model.isDefault,
                               displayPlatform: model.displayPlatform, displaySource: result.displaySource,
                               contextWindow: model.contextWindow, sourceIssue: sourceIssue)
            }
            return result
        }
        return .init(catalog: unique(selection.catalog).map(project), candidates: unique(selection.candidates).map(project))
    }

    private static func unique(_ models: [AvailableModel]) -> [AvailableModel] {
        var seen = Set<String>()
        return models.filter { !$0.id.isEmpty && seen.insert($0.id).inserted }
    }
}

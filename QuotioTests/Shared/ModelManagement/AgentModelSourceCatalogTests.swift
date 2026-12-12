import Foundation
import SwiftUI
import XCTest
@testable import QuotioPlus

/// 当前来源只从后端注册证据产生，离线验证单账号、账号池、缺失及部分失败，不读取真实凭据。
final class AgentModelSourceCatalogTests: XCTestCase {
    private func selection() -> AgentModelCatalogService.Selection {
        let model = AvailableModel(id: "shared-id", name: "shared-id", provider: "openai", isDefault: false)
        return .init(catalog: [model], candidates: [model])
    }
    private func registration(_ id: String, account: String) -> AgentModelSourceCatalog.Registration {
        .init(credentialID: id, platform: "codex", account: account,
              models: [.init(id: "shared-id", ownedBy: "openai", type: nil, displayName: "Friendly Model")])
    }
    func testDuplicateDeclarationsKeepOneSourceWithoutGuessingConflictingNames() throws {
        let source = AgentModelSourceCatalog.Registration(credentialID: "a", platform: "codex", account: "fixture",
            models: ["First", " First ", "", "Second"].map {
                .init(id: "shared-id", ownedBy: "openai", type: nil, displayName: $0)
            })
        let result = AgentModelSourceCatalog.projecting(selection(), registrations: [source], complete: true)
        let model = try XCTUnwrap(result.catalog.first)
        XCTAssertEqual(model.name, "shared-id")
        XCTAssertEqual(model.displaySource?.account, "fixture")
        XCTAssertEqual(model.displaySource?.isAccountPool, false)
        XCTAssertEqual(result.catalog, result.candidates)
    }

    func testSingleCompleteSourceShowsAccountAndFriendlyNameWithoutChangingID() throws {
        let result = AgentModelSourceCatalog.projecting(selection(), registrations: [registration("a", account: "work@example.test")], complete: true)
        let model = try XCTUnwrap(result.catalog.first)
        XCTAssertEqual(model.id, "shared-id")
        XCTAssertEqual(model.name, "Friendly Model")
        XCTAssertEqual(model.displaySource?.account, "work@example.test")
        XCTAssertEqual(model.displaySource?.isAccountPool, false)
        XCTAssertEqual(result.catalog, result.candidates)
        let row = ClaudeModelPresentation.catalogOption(.init(model: model.id), models: result.catalog)
        XCTAssertEqual(row.label, "Friendly Model")
        XCTAssertEqual(row.description, "Codex · work@example.test")
    }
    func testTwoCredentialIdentitiesArePoolEvenWhenTheirEmailMatches() throws {
        let result = AgentModelSourceCatalog.projecting(selection(), registrations: [registration("a", account: "same@test.invalid"), registration("b", account: "same@test.invalid")], complete: true)
        let model = try XCTUnwrap(result.catalog.first)
        XCTAssertTrue(model.displaySource?.isAccountPool == true)
        XCTAssertNil(model.displaySource?.account)
        let row = ClaudeModelPresentation.catalogOption(.init(model: model.id), models: result.catalog)
        XCTAssertEqual(row.description, "Codex · " + "agents.claudeMenu.accountPool".localizedStatic())
        XCTAssertFalse(row.description.contains("same@"))
    }
    func testPartialEvidenceKeepsProvenSourcesWithoutClaimingAnExclusiveAccount() throws {
        let partial = AgentModelSourceCatalog.projecting(selection(),
            registrations: [registration("a", account: "work@test.invalid")], complete: false, sourceIssue: .timedOut)
        XCTAssertEqual(partial.catalog.first?.displaySource?.platforms, ["codex"])
        XCTAssertNil(partial.catalog.first?.displaySource?.account)
        XCTAssertEqual(partial.catalog.first?.sourceIssue, .timedOut)
        let missing = AgentModelSourceCatalog.projecting(selection(), registrations: [], complete: false)
        XCTAssertNil(missing.catalog.first?.displaySource)
    }

    @MainActor
    func testManagedRemovalUsesOAuthEvidenceIndependentlyOfConfigFailure() async throws {
        let provider = CustomProvider(name: "Synthetic", type: .openaiCompatibility,
            apiKeys: [.init(apiKey: "fixture-upstream")])
        let expected = ModelCatalog.ExpectedRegistrationChanges(present: [], absent: ["shared-id"],
            hasVisibleDelta: false, editedAccountID: "configured:\(provider.id)",
            priorAccounts: ["shared-id": ["runtime:prior"]])
        for mode in ["disabled", "no-model", "model-unavailable", "another-account"] {
            let host = UUID().uuidString.lowercased() + ".invalid"
            let disabled = mode == "disabled" || mode == "another-account"
            let other = mode == "another-account"
                ? #",{"id":"other","name":"other.json","provider":"codex","source":"file"}"# : ""
            let files = """
                {"files":[{"id":"prior","name":"prior.json","provider":"codex","source":"file","disabled":\(disabled)}\(other)]}
                """
            LifecycleHTTPProtocol.register(LifecycleHTTPState { request, _ in
                switch request.url?.path {
                case "/v8/management/config.yaml": return .replyStatus("{}", 503)
                case "/v8/management/credentials": return .reply(files)
                case "/v8/management/credentials/models":
                    if mode == "model-unavailable" { return .replyStatus("{}", 503) }
                    if mode == "no-model" { return .reply(#"{"models":[]}"#) }
                    return .reply(#"{"models":[{"id":"shared-id"}]}"#)
                default: return .fail(.unsupportedURL)
                }
            }, host: host)
            let transport = URLSessionConfiguration.ephemeral
            transport.protocolClasses = [LifecycleHTTPProtocol.self]
            let client = ManagementAPIClient(baseURL: "https://" + host + ManagementAPIClient.managementPath,
                authKey: "fixture-management", configuration: transport)
            addTeardownBlock { await client.invalidate(); LifecycleHTTPProtocol.remove(host: host) }
            let sources = try await AgentModelSourceCatalog.readSources(client: client, configuredProviders: [provider])
            let observation = expected.observing(["shared-id"], sources: sources)
            XCTAssertEqual(observation.matches, mode == "model-unavailable" || mode == "another-account", mode)
            XCTAssertEqual(observation.usedPriorAccounts, mode == "model-unavailable", mode)
            XCTAssertEqual(observation.changes.priorAccounts.isEmpty, mode != "model-unavailable", mode)
        }
    }

    /// 已接受配置与 OAuth 经过同一管理身份读取，两处各提供一个独占 ID，以及一个真实共享 ID。
    @MainActor
    func testConfiguredOfficialKeyAndOAuthShareOneSelectorAndRemovedSourceDoesNotLeaveGhosts() async throws {
        let provider = CustomProvider(name: "Synthetic official connection", type: .openaiCompatibility,
            baseURL: CustomProvider.officialOpenAIBaseURL, apiKeys: [CustomAPIKeyEntry(apiKey: "fixture-upstream")])
        let yaml = """
        api-keys:
          codex:
            - name: "Fixture (Quotio \(provider.id))"
              base-url: https://api.openai.com/v1
              keys: [{api-key: fixture-upstream}]
              models:
                - {name: upstream, alias: shared-id}
                - {name: official-only, alias: official-only}
            - name: "Unowned codex executor"
              base-url: https://api.openai.com/v1
              keys: [{api-key: fixture-other}]
              models: [{name: oauth-only, alias: oauth-only}]
        """
        for hasOAuth in [true, false] {
            let host = UUID().uuidString.lowercased() + ".invalid"
            let state = LifecycleHTTPState { request, _ in
                XCTAssertTrue(request.value(forHTTPHeaderField: "Authorization") == "Bearer fixture-management")
                switch request.url?.path {
                case "/v8/management/config.yaml": return .reply(yaml)
                case "/v8/management/credentials":
                    return .reply(hasOAuth
                        ? #"{"files":[{"id":"fixture-auth","name":"oauth.json","provider":"codex","source":"file"}]}"#
                        : #"{"files":[]}"#)
                case "/v8/management/credentials/models":
                    return .reply(#"{"models":[{"id":"shared-id"},{"id":"oauth-only"},{"id":"not-in-client-catalog"}]}"#)
                default: return .fail(.unsupportedURL)
                }
            }
            LifecycleHTTPProtocol.register(state, host: host)
            let transport = URLSessionConfiguration.ephemeral
            transport.protocolClasses = [LifecycleHTTPProtocol.self]
            let client = ManagementAPIClient(baseURL: "https://" + host + ManagementAPIClient.managementPath,
                authKey: "fixture-management", configuration: transport)
            addTeardownBlock { await client.invalidate(); LifecycleHTTPProtocol.remove(host: host) }
            let ids = hasOAuth ? ["shared-id", "official-only", "oauth-only"] : ["shared-id", "official-only"]
            let entries = ids.map { ModelCatalogEntry(id: $0, owner: "codex") }
            let directory = try await AgentModelCatalogService.registeredLocalCatalog(entries, client: client,
                configuredProviders: [provider])
            XCTAssertEqual(directory.map(\.id), ids)
            let titles = hasOAuth ? ["Codex OAuth", "OpenAI Official API Key"] : ["OpenAI Official API Key"]
            XCTAssertEqual(directory.first?.displaySource?.platforms, titles)
            XCTAssertNil(directory.first?.displaySource?.account)
            let models = ModelCatalog.agentSetupModels(from: directory)
            for agent in [CLIAgent.claudeCode, .codexCLI] {
                let picker = AgentModelCandidatePolicy(agent: agent, models: models, aliases: [], selectedModel: "oauth-only")
                XCTAssertEqual(Set(picker.modelIDs), Set(ids))
                let description = try XCTUnwrap(picker.registrationDescription(for: "shared-id", hidingSensitiveInfo: false))
                XCTAssertTrue(description.contains("agents.models.officialOpenAIKey".localizedStatic()))
                XCTAssertEqual(description.contains("Codex OAuth"), hasOAuth)
                XCTAssertFalse(description.contains("fixture-"))
            }
        }
    }

    @MainActor
    func testThreeRegisteredAccountsDriveOverviewAndClaudeSidebarWithSharedIDs() async throws {
        var official = CustomProvider(name: "OpenAI work key", type: .openaiCompatibility,
            baseURL: CustomProvider.officialOpenAIBaseURL, apiKeys: [.init(apiKey: "synthetic-openai")])
        let deepSeek = CustomProvider(name: "DeepSeek account", type: .deepseekCompatibility,
            apiKeys: [.init(apiKey: "synthetic-deepseek")])
        let oauthIDs = (1...20).map { "gpt-fixture-\($0)" }
        let shared = Array(oauthIDs.prefix(4))
        let deepSeekIDs = ["deepseek-reasoner", "deepseek-chat"]
        func modelRows(_ ids: [String]) -> String { ids.map { "{name: \($0)}" }.joined(separator: ", ") }
        let yaml = """
        api-keys:
          codex:
            - name: "OpenAI work key (Quotio \(official.id))"
              base-url: https://api.openai.com/v1
              keys: [{api-key: synthetic-openai}]
              models: [\(modelRows(shared))]
          openai-compatibility:
            - name: "DeepSeek account (Quotio \(deepSeek.id))"
              keys: [{api-key: synthetic-deepseek}]
              models: [\(modelRows(deepSeekIDs))]
        """
        let oauthModels = oauthIDs.map { "{\"id\":\"\($0)\"}" }.joined(separator: ",")
        let host = UUID().uuidString.lowercased() + ".invalid"
        LifecycleHTTPProtocol.register(LifecycleHTTPState { request, _ in
            switch request.url?.path {
            case "/v8/management/config.yaml": return .reply(yaml)
            case "/v8/management/credentials":
                return .reply(#"{"files":[{"id":"oauth-id","name":"oauth.json","email":"OAuth@example.test","provider":"codex","source":"file"}]}"#)
            case "/v8/management/credentials/models": return .reply("{\"models\":[\(oauthModels)]}")
            default: return .fail(.unsupportedURL)
            }
        }, host: host)
        let transport = URLSessionConfiguration.ephemeral
        transport.protocolClasses = [LifecycleHTTPProtocol.self]
        let client = ManagementAPIClient(baseURL: "https://" + host + ManagementAPIClient.managementPath,
            authKey: "fixture-management", configuration: transport)
        addTeardownBlock { await client.invalidate(); LifecycleHTTPProtocol.remove(host: host) }
        // 普通目录的 owner 刻意相同，防止误用执行族获得表面上正确的分类。
        let entries = (oauthIDs + deepSeekIDs + shared).map { ModelCatalogEntry(id: $0, owner: "codex") }
        let result = try await AgentModelCatalogService.registeredLocalCatalog(entries, client: client,
            configuredProviders: [official, deepSeek])
        let groups = ModelCatalog.groups(result)
        XCTAssertEqual(groups.count, 3)
        XCTAssertEqual(Dictionary(uniqueKeysWithValues: groups.compactMap { group in
            group.account.map { ($0.name, group.entries.count) }
        }), ["OAuth@example.test": 20, "OpenAI work key": 4, "DeepSeek account": 2])
        XCTAssertEqual(ModelCatalog.displayEntries(result).count, 22)

        let models = ModelCatalog.agentSetupModels(from: result)
        let picker = AgentDefaultModelPicker(agent: .claudeCode, selectedModel: .constant("opus"),
            availableModels: models, isFetchingModels: false, onRefresh: {})
        XCTAssertEqual(picker.availableCategories.count, 5)
        XCTAssertEqual(Array(picker.availableCategories.prefix(2)), [.all, .roles])
        let policy = AgentModelCandidatePolicy(agent: .claudeCode, models: models, aliases: [], selectedModel: "opus")
        XCTAssertEqual(policy.modelIDs.count, 22)
        XCTAssertTrue(Set(shared).isSubset(of: policy.modelIDs(for: "runtime:oauth-id")))
        XCTAssertEqual(policy.modelIDs(for: "configured:\(official.id)"), Set(shared))
        XCTAssertTrue(policy.registrationDescription(for: shared[0], hidingSensitiveInfo: false)?.contains("OpenAI work key") == true)
        XCTAssertTrue(policy.registrationDescription(for: shared[0], hidingSensitiveInfo: false)?.contains("OAuth@example.test") == true)
        let masked = try XCTUnwrap(policy.registrationDescription(for: shared[0], hidingSensitiveInfo: true))
        let accountNames = ["OpenAI work key", "OAuth@example.test"]
        for name in accountNames {
            XCTAssertFalse(masked.contains(name))
            XCTAssertTrue(masked.contains(name.masked()))
        }
        for category in picker.availableCategories.dropFirst(2) {
            let original = category.title(hidingSensitiveInfo: false)
            XCTAssertEqual(category.title(hidingSensitiveInfo: true), original.masked())
        }

        official.isEnabled = false
        let refreshed = try await AgentModelCatalogService.registeredLocalCatalog(entries, client: client,
            configuredProviders: [official, deepSeek])
        XCTAssertEqual(ModelCatalog.groups(refreshed).count, 2)
        XCTAssertEqual(ModelCatalog.displayEntries(refreshed).count, 22)
        XCTAssertEqual(refreshed.first?.displaySource?.accounts?.map(\.id), ["runtime:oauth-id"])
    }

    func testV8EnrichmentExcludesDisabledCredentialsAndUsesOnlyManagementAuthentication() async throws {
        let host = UUID().uuidString.lowercased() + ".invalid"
        let state = LifecycleHTTPState { request, _ in
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer fixture-management")
            if request.url?.path == "/v8/management/credentials" {
                return .reply(#"{"files":[{"id":"a","name":"a.json","provider":"codex","email":"work@test.invalid"},{"id":"b","name":"b.json","provider":"codex","disabled":true}]}"#)
            }
            XCTAssertEqual(request.url?.path, "/v8/management/credentials/models")
            XCTAssertEqual(URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems?.first?.value, "a")
            return .reply(#"{"models":[{"id":"shared-id","display_name":"Friendly Model"}]}"#)
        }
        LifecycleHTTPProtocol.register(state, host: host)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [LifecycleHTTPProtocol.self]
        let client = ManagementAPIClient(baseURL: "https://" + host + ManagementAPIClient.managementPath,
                                         authKey: "fixture-management", configuration: configuration)
        addTeardownBlock { await client.invalidate(); LifecycleHTTPProtocol.remove(host: host) }
        let result = try await AgentModelSourceCatalog.enrich(selection(), client: client)
        let model = try XCTUnwrap(result.catalog.first)
        XCTAssertNil(model.displaySource?.account, "凭据目录未覆盖所有配置内密钥，不能声明此 ID 只归一个账号")
        XCTAssertEqual(model.displaySource?.platforms, ["codex"])
        XCTAssertEqual(model.displaySource?.isAccountPool, false)
        XCTAssertEqual(model.name, "Friendly Model")
        XCTAssertEqual(state.requestCount, 2, "禁用账号不能贡献名称、来源或额外请求")
    }

    /// 官方 name 参数兼容 ID；同名但不同凭据必须分别读取，不能成功查询两次却拿到同一账号的模型。
    func testDisabledFilenameStillConflictsWithActiveIDButSelfMatchCountsOnce() async throws {
        let host = UUID().uuidString.lowercased() + ".invalid"
        let state = LifecycleHTTPState { request, _ in
            if request.url?.path.hasSuffix("/credentials") == true {
                return .reply(#"{"files":[{"id":"a","name":"a.json","provider":"codex"},{"id":"off","name":"a","provider":"codex","disabled":true},{"id":"b","name":"b","provider":"codex"}]}"#)
            }
            XCTAssertEqual(URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems?.first?.value, "b")
            return .reply(#"{"models":[{"id":"shared-id","display_name":"From B"}]}"#)
        }
        LifecycleHTTPProtocol.register(state, host: host)
        defer { LifecycleHTTPProtocol.remove(host: host) }
        let transport = URLSessionConfiguration.ephemeral
        transport.protocolClasses = [LifecycleHTTPProtocol.self]
        let client = ManagementAPIClient(baseURL: "https://" + host + ManagementAPIClient.managementPath,
                                         authKey: "fixture-only", configuration: transport)
        let result = try await AgentModelSourceCatalog.enrich(selection(), client: client)
        await client.invalidate()
        XCTAssertEqual(state.requestCount, 2)
        XCTAssertEqual(result.catalog.first?.name, "From B")
        XCTAssertEqual(result.catalog.first?.sourceIssue, .partial)
    }

    func testSameFilenameUsesUniqueBackendIDAndAmbiguousFallbackDoesNotClaimSource() async throws {
        for ambiguous in [false, true] {
            let host = UUID().uuidString.lowercased() + ".invalid"
            let state = LifecycleHTTPState { request, _ in
                if request.url?.path.hasSuffix("/credentials") == true {
                    return ambiguous
                        ? .reply(#"{"files":[{"name":"same.json","provider":"codex"},{"name":"same.json","provider":"codex"}]}"#)
                        : .reply(#"{"files":[{"id":"a","name":"same.json","provider":"codex","email":"a@test.invalid"},{"id":"b","name":"same.json","provider":"codex","email":"b@test.invalid"}]}"#)
                }
                let query = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems?.first?.value
                XCTAssertTrue(query == "a" || query == "b")
                return .reply(query == "a" ? #"{"models":[{"id":"model-a","display_name":"Fixture A"}]}"#
                                           : #"{"models":[{"id":"model-b","display_name":"Fixture B"}]}"#)
            }
            LifecycleHTTPProtocol.register(state, host: host)
            let transport = URLSessionConfiguration.ephemeral
            transport.protocolClasses = [LifecycleHTTPProtocol.self]
            let client = ManagementAPIClient(baseURL: "https://" + host + ManagementAPIClient.managementPath,
                                             authKey: "fixture-only", configuration: transport)
            let models = ["model-a", "model-b"].map { AvailableModel(id: $0, name: $0, provider: "fixture", isDefault: false) }
            let result = try await AgentModelSourceCatalog.enrich(.init(catalog: models, candidates: models), client: client)
            await client.invalidate()
            LifecycleHTTPProtocol.remove(host: host)
            if ambiguous {
                XCTAssertTrue(result.catalog.allSatisfy { $0.displaySource == nil })
                XCTAssertEqual(state.requestCount, 1, "歧义身份不能反复按同一文件名查询后冒充账号池")
            } else {
                XCTAssertEqual(result.catalog.map(\.name), ["Fixture A", "Fixture B"], "应分别请求两个唯一后端 ID")
                XCTAssertEqual(state.requestCount, 3)
                XCTAssertTrue(result.catalog.allSatisfy { $0.displaySource?.account == nil && $0.displaySource?.isAccountPool == false },
                              "查到两份不同注册元数据不代表已穷尽这两个模型的运行来源")
            }
        }
    }
    func testExplicitMetadataIsOptionalAndOldModelEncodingStillDecodes() throws {
        let data = Data(#"{"data":[{"id":"long-id","display_name":"Long Model","max_input_tokens":1048576},{"id":"plain","name":42,"context_length":"unknown"}]}"#.utf8)
        let entries = try ModelCatalog.parse(data)
        let models = ModelCatalog.agentSetupModels(from: entries)
        XCTAssertEqual(models.map(\.id), ["long-id", "plain"])
        XCTAssertEqual(models[0].name, "Long Model")
        XCTAssertEqual(models[0].contextWindow, 1_048_576)
        XCTAssertNil(models[1].contextWindow)
        let old = try JSONDecoder().decode(AvailableModel.self, from: Data(#"{"id":"old","name":"old","provider":"fixture","isDefault":false}"#.utf8))
        XCTAssertNil(old.displaySource)
        XCTAssertNil(old.contextWindow)
    }

    /// 来源补充属于原目录请求的同一轮：管理客户端已替换时，即使没有新页面请求，也不能提交旧来源。
    /// 注入离线传输和独立偏好，既不启动 CPA，也不接触真实账号与授权文件。
    @MainActor
    func testLateSourceResponseCannotCommitAfterManagementClientChanges() async throws {
        let suite = "ClaudeModelSourceIsolation-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        let root = QuotaViewModel(directAuthService: DirectAuthFileService(authDirectory: directory),
            startsBackgroundServices: false, modeManager: OperatingModeManager(defaults: defaults),
            menuBarSettings: MenuBarSettingsManager(defaults: defaults), refreshSettings: RefreshSettingsManager(defaults: defaults),
            warmupSettings: WarmupSettingsManager(defaults: defaults),
            notificationManager: NotificationManager(testDefaults: defaults, notificationSink: { _ in }),
            proxyManager: CLIProxyManager(testingDirectory: directory))
        let gate = LifecycleHTTPResponseGate()
        let started = expectation(description: "旧客户端的来源请求已挂起")
        let host = UUID().uuidString.lowercased() + ".invalid"
        let state = LifecycleHTTPState { request, _ in
            if request.url?.path.hasSuffix("/credentials") == true {
                return .reply(#"{"files":[{"id":"a","name":"a.json","provider":"codex","email":"old@test.invalid"}]}"#)
            }
            started.fulfill()
            return .deferred(gate)
        }
        LifecycleHTTPProtocol.register(state, host: host)
        let transport = URLSessionConfiguration.ephemeral
        transport.protocolClasses = [LifecycleHTTPProtocol.self]
        let old = ManagementAPIClient(baseURL: "https://" + host + ManagementAPIClient.managementPath,
            authKey: "old-management", configuration: transport)
        let replacement = ManagementAPIClient(baseURL: "https://unused.invalid" + ManagementAPIClient.managementPath,
            authKey: "new-management", configuration: transport)
        addTeardownBlock { @MainActor in
            gate.release(.fail(.cancelled))
            root.setAuthImportClientForTesting(nil)
            await old.invalidate(); await replacement.invalidate()
            LifecycleHTTPProtocol.remove(host: host)
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        root.customProvidersForTesting = []
        root.setAuthImportClientForTesting(old)
        let model = selection().catalog[0]
        let setup = AgentSetupViewModel(configurationService: AgentConfigurationService(homeDirectory: directory),
            fetchModels: { _, _ in [model] }, configurationEndpoint: { "https://fixture.invalid" })
        setup.quotaViewModel = root
        setup.selectedAgent = .claudeCode
        setup.currentConfiguration = .init(agent: .claudeCode, proxyURL: "https://fixture.invalid/v1", apiKey: "client-only")
        let request = Task { await setup.loadModels() }
        await fulfillment(of: [started], timeout: 2)
        root.setAuthImportClientForTesting(replacement)
        gate.release(.reply(#"{"models":[{"id":"shared-id","display_name":"Old Account Model"}]}"#))
        let committed = await request.value
        XCTAssertFalse(committed)
        XCTAssertTrue(setup.availableModels.isEmpty)
        XCTAssertTrue(setup.claudeCompatibilityModels.isEmpty)
        XCTAssertFalse(setup.isFetchingModels, "失效请求仍应释放自己持有的加载状态")
        XCTAssertEqual(setup.currentConfiguration?.apiKey, "client-only")
    }
}

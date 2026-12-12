import XCTest
@testable import QuotioPlus

/// 真实账号启停入口的离线集成回归：管理 API 使用 URLProtocol，配置目录使用注入的当前服务响应。
/// 不启动／停止 CPA，不读取真实认证目录；隔离偏好且禁止额度后台批次，验证成功、失败和迟到响应边界。
@MainActor
final class AccountModelCatalogRefreshTests: XCTestCase {
    private actor Catalog {
        private(set) var count = 0
        func fetch() -> [AvailableModel] {
            count += 1
            let ids = count == 2 ? ["shared-model"] : ["shared-model", "exclusive-model"]
            return ids.map { AvailableModel(id: $0, name: $0, provider: "fixture", isDefault: false) }
        }
    }
    private struct Fixture {
        let root: QuotaViewModel
        let setup: AgentSetupViewModel
        let catalog: Catalog
        let state: LifecycleHTTPState
        let mode: OperatingModeManager
        let disabled: AuthFile
        let enabled: AuthFile
    }

    private func fixture(status: Int = 200, gate: LifecycleHTTPResponseGate? = nil,
                         started: XCTestExpectation? = nil) async throws -> Fixture {
        let suite = "quotio-account-models-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.set(OperatingMode.localProxy.rawValue, forKey: "operatingMode")
        let mode = OperatingModeManager(defaults: defaults)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        // 测试管理器不初始化系统钥匙串或真实代理的配置目录；响应仍走下方离线注入。
        let manager = CLIProxyManager(testingDirectory: directory)
        let root = QuotaViewModel(directAuthService: DirectAuthFileService(authDirectory: directory),
            startsBackgroundServices: false, modeManager: mode, menuBarSettings: MenuBarSettingsManager(defaults: defaults),
            refreshSettings: RefreshSettingsManager(defaults: defaults), warmupSettings: WarmupSettingsManager(defaults: defaults),
            notificationManager: NotificationManager(testDefaults: defaults, notificationSink: { _ in }),
            proxyManager: manager)
        root.customProvidersForTesting = []
        // refreshData 保持生产路径，但最近刷新时间阻止其创建额外额度取数 Task。
        root.recordQuotaRefreshStart()
        manager.setRuntimeStateForTesting(running: true, sessionID: UUID())
        let host = UUID().uuidString.lowercased() + ".invalid"
        let state = LifecycleHTTPState { request, _ in
            switch request.url?.path {
            case "/v8/management/routing/cooldown/reset":
                return .replyStatus(#"{"status":"ok","config-version":8}"#, status)
            case "/v8/management/credentials/status":
                XCTAssertEqual(request.httpMethod, "PATCH")
                if let gate { started?.fulfill(); return .deferred(gate) }
                return .replyStatus(#"{"status":"ok","config-version":8}"#, status)
            case "/v8/management/credentials":
                if request.httpMethod == "POST" { return .replyStatus(#"{"status":"ok","config-version":8}"#, status) }
                if request.httpMethod == "DELETE" { return .replyStatus(#"{"status":"ok","config-version":8}"#, status) }
                return .reply(#"{"files":[]}"#)
            case "/v8/management/config/access/api-keys": return .reply(#"["fixture-client-key"]"#)
            default: return .fail(.unsupportedURL)
            }
        }
        LifecycleHTTPProtocol.register(state, host: host)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [LifecycleHTTPProtocol.self]
        let client = ManagementAPIClient(baseURL: "https://" + host + ManagementAPIClient.managementPath,
            authKey: "fixture-management-key", configuration: configuration)
        root.setAuthImportClientForTesting(client)
        let catalog = Catalog()
        let setup = AgentSetupViewModel(configurationService: AgentConfigurationService(homeDirectory: directory),
            fetchModels: { _, _ in await catalog.fetch() })
        setup.selectedAgent = .codexCLI
        var config = AgentConfiguration(agent: .codexCLI, proxyURL: manager.baseURL + "/v1", apiKey: "fixture-client-key")
        config.codexModel = "exclusive-model"
        setup.currentConfiguration = config
        root.setAgentSetupViewModelForTesting(setup)
        let name = "isolated-" + UUID().uuidString + ".json"
        let enabled = try JSONDecoder().decode(AuthFile.self, from: Data("{\"name\":\"\(name)\",\"provider\":\"codex\",\"disabled\":false}".utf8))
        let disabled = try JSONDecoder().decode(AuthFile.self, from: Data("{\"name\":\"\(name)\",\"provider\":\"codex\",\"disabled\":true}".utf8))
        let oldDisabled = UserDefaults.standard.stringArray(forKey: "persisted.disabledAuthFiles")
        addTeardownBlock { @MainActor in
            root.stopQuotaAutoRefresh()
            manager.setRuntimeStateForTesting(running: false, sessionID: UUID())
            await client.invalidate()
            LifecycleHTTPProtocol.remove(host: host)
            defaults.removePersistentDomain(forName: suite)
            if let oldDisabled { UserDefaults.standard.set(oldDisabled, forKey: "persisted.disabledAuthFiles") }
            else { UserDefaults.standard.removeObject(forKey: "persisted.disabledAuthFiles") }
            try? FileManager.default.removeItem(at: directory)
        }
        // 启停和删除入口依赖当前会话已确认的 CPA 账号目录；通过注入的 v8 客户端完成该前置条件。
        let confirmed = await root.refreshData(refreshQuotas: false)
        XCTAssertTrue(confirmed)
        XCTAssertTrue(root.hasCurrentCPAAccountDirectory)
        let loaded = await setup.loadModels()
        XCTAssertTrue(loaded)
        return Fixture(root: root, setup: setup, catalog: catalog, state: state, mode: mode, disabled: disabled, enabled: enabled)
    }

    /// 真实文件事务只接触临时用户目录。回环地址与生产校验一致，所有流量由协议夹具拦截，
    /// 让账号注册、普通目录和已保存的菜单可以分别变化，避免仅测合并函数而遗漏刷新入口。
    private func publishedMenu(_ f: Fixture, token: String = "fixture-client-key", managed: Bool = true,
                               catalog: String = #"{"data":[{"id":"gpt-6.3-astra","owned_by":"openai"}]}"#,
                               gate: LifecycleHTTPResponseGate? = nil, started: XCTestExpectation? = nil)
        throws -> (file: URL, state: LifecycleHTTPState) {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let file = home.appendingPathComponent(".claude/settings.json")
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: home) }
        let url = f.root.proxyManager.baseURL
        let source = try XCTUnwrap(ClaudePublishedMenu.source(url: url, token: token, apiKey: nil))
        let old = ["model": "withdrawn", "label": "Retired"]
        let manual = ["model": "personal", "description": "My description"]
        let role = ["model": "opus", "label": "Opus"]
        var settings: [String: Any] = [
            "env": ["ANTHROPIC_BASE_URL": url, "ANTHROPIC_AUTH_TOKEN": token, "ANTHROPIC_DEFAULT_OPUS_MODEL": "assigned"],
            "model": "personal", "modelPicker": ["replaceBuiltInOptions": true, "options": [role, old, manual]]
        ]
        if managed {
            settings = ClaudePublishedMenu.recording(in: settings, source: source,
                rows: ["withdrawn": try ClaudePublishedMenu.fingerprint(old)])
        }
        try JSONSerialization.data(withJSONObject: settings).write(to: file)
        let state = LifecycleHTTPState { request, _ in
            switch request.url?.path {
            case "/v8/management/config/access/api-keys": return .reply(#"["fixture-client-key"]"#)
            case "/v8/management/credentials":
                return .reply(#"{"files":[{"name":"test.json","provider":"codex","source":"file"}]}"#)
            case "/v8/management/credentials/models": return .reply(#"{"models":[{"id":"gpt-6.3-astra"}]}"#)
            case "/v1/models":
                XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer fixture-client-key")
                if let gate { started?.fulfill(); return .deferred(gate) }
                return .reply(catalog)
            default: return .fail(.unsupportedURL)
            }
        }
        let host = "127.0.0.1"
        LifecycleHTTPProtocol.register(state, host: host)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [LifecycleHTTPProtocol.self]
        let client = ManagementAPIClient(baseURL: ManagementAPIClient.managementURL(for: url),
            authKey: "fixture-management-key", configuration: configuration)
        addTeardownBlock { await client.invalidate(); LifecycleHTTPProtocol.remove(host: host) }
        f.root.setAuthImportClientForTesting(client)
        f.root.apiKeys = ["fixture-client-key"]
        let setup = AgentSetupViewModel(configurationService: AgentConfigurationService(homeDirectory: home))
        setup.setup(proxyManager: f.root.proxyManager, quotaViewModel: f.root)
        f.root.setAgentSetupViewModelForTesting(setup)
        return (file, state)
    }

    func testDashboardRefreshReconcilesPublishedRowsOnceWithoutChangingRolesOrManualItems() async throws {
        let f = try await fixture()
        let (file, state) = try publishedMenu(f)
        await f.root.refreshDashboardModels()
        XCTAssertEqual(f.root.modelCatalog.entries.map(\.id), ["gpt-6.3-astra"])
        XCTAssertEqual(state.requests.filter { $0.url.path == "/v1/models" }.count, 1)
        let data = try Data(contentsOf: file)
        let settings = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let rows = try XCTUnwrap((settings["modelPicker"] as? [String: Any])?["options"] as? [[String: Any]])
        XCTAssertEqual(rows.compactMap { $0["model"] as? String }, ["opus", "personal", "gpt-6.3-astra"])
        XCTAssertEqual(rows.last?["description"] as? String, "OpenAI")
        XCTAssertEqual(rows.first { $0["model"] as? String == "personal" }?["description"] as? String, "My description")
        XCTAssertEqual(settings["model"] as? String, "personal")
        XCTAssertEqual((settings["env"] as? [String: String])?["ANTHROPIC_DEFAULT_OPUS_MODEL"], "assigned")
        await f.root.refreshDashboardModels()
        XCTAssertEqual(try Data(contentsOf: file), data)
    }

    func testAccountChangeUpdatesPublishedMenuWithoutOpeningDashboardOnlyAfterConfirmation() async throws {
        let f = try await fixture()
        let (file, _) = try publishedMenu(f)
        let before = try Data(contentsOf: file)
        for id in ["still-missing", "gpt-6.3-astra"] {
            let receipt = try XCTUnwrap(f.root.invalidateModelsAfterCPAAccountChange(source: f.root.refreshContext()))
            let expected = ModelCatalog.ExpectedRegistrationChanges(present: [id], absent: [], hasVisibleDelta: true)
            await f.root.refreshModelsAfterCPAAccountChange(receipt, expecting: expected)
            XCTAssertEqual(try Data(contentsOf: file) == before, id == "still-missing")
            XCTAssertFalse(f.root.modelCatalog.hasCompletedFetch)
        }
    }

    func testIncompleteOrUnownedDirectoryNeverChangesPublishedMenu() async throws {
        for (token, managed, json) in [
            ("fixture-client-key", true, #"{"data":[{"id":"gpt-6.3-astra"}],"has_more":true}"#),
            ("fixture-client-key", true, #"{"data":[]}"#),
            ("fixture-client-key", true, #"{"data":[{"id":"unconfirmed"}]}"#),
            ("fixture-client-key", false, #"{"data":[{"id":"gpt-6.3-astra"}]}"#),
            ("different-client", true, #"{"data":[{"id":"gpt-6.3-astra"}]}"#)
        ] {
            let f = try await fixture()
            let (file, _) = try publishedMenu(f, token: token, managed: managed, catalog: json)
            let before = try Data(contentsOf: file)
            await f.root.refreshDashboardModels()
            XCTAssertTrue(f.root.modelCatalog.hasCompletedFetch)
            XCTAssertFalse(f.root.modelCatalog.lastFetchFailed)
            XCTAssertEqual(try Data(contentsOf: file), before)
        }
    }

    func testOpeningDraftOrReplacingSessionDuringRefreshRevokesMenuWrite() async throws {
        for opensDraft in [true, false] {
            let f = try await fixture()
            let gate = LifecycleHTTPResponseGate()
            let started = expectation(description: "等待目录响应")
            let (file, _) = try publishedMenu(f, gate: gate, started: started)
            let before = try Data(contentsOf: file)
            let refresh = Task { await f.root.refreshDashboardModels() }
            await fulfillment(of: [started], timeout: 3)
            if opensDraft {
                f.root.agentSetupViewModel.selectedAgent = .claudeCode
            } else {
                f.root.proxyManager.setRuntimeStateForTesting(running: true, sessionID: UUID())
            }
            gate.release(.reply(#"{"data":[{"id":"gpt-6.3-astra"}]}"#))
            await refresh.value
            XCTAssertEqual(try Data(contentsOf: file), before)
        }
    }

    func testDisableAndEnableReloadCatalogAndRetainSharedModelAndOldSelection() async throws {
        let f = try await fixture()
        XCTAssertEqual(Set(f.setup.currentModelCandidates.map(\.id)), ["shared-model", "exclusive-model"])
        await f.root.toggleAuthFileDisabled(f.enabled)
        XCTAssertEqual(f.setup.currentModelCandidates.map(\.id), ["shared-model"], "其它账号仍提供的模型继续保留")
        XCTAssertEqual(f.setup.currentConfiguration?.codexModel, "exclusive-model", "停用账号不能删除旧配置")
        let unconfirmed = AgentModelCandidatePolicy(agent: .codexCLI, models: f.setup.currentModelCandidates,
            aliases: [], selectedModel: "exclusive-model")
        XCTAssertTrue(unconfirmed.hasUnconfirmedSelection)
        XCTAssertEqual(unconfirmed.selectionWarning(in: f.setup.modelCatalogStatus), "agents.models.savedUnavailable")
        await f.root.toggleAuthFileDisabled(f.disabled)
        XCTAssertEqual(Set(f.setup.currentModelCandidates.map(\.id)), ["shared-model", "exclusive-model"])
        let count = await f.catalog.count
        XCTAssertEqual(count, 3, "初次、停用后、启用后各请求一轮目录")
        let bodies = try f.state.requests.filter { $0.url.path.hasSuffix("/credentials/status") }.map {
            try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap($0.body)) as? [String: Any])
        }
        XCTAssertEqual(bodies.compactMap { $0["disabled"] as? Bool }, [true, false])
        XCTAssertNil(f.root.errorMessage)
    }

    func testProviderRefreshNeverPublishesSnapshotThatHasNotConverged() async throws {
        let f = try await fixture()
        f.setup.proxyManager = f.root.proxyManager
        f.root.apiKeys = ["fixture-client-key"]
        let changes = ModelCatalog.ExpectedRegistrationChanges(present: ["shared-model", "exclusive-model"],
                                                               absent: [], hasVisibleDelta: true)
        let stale = try XCTUnwrap(f.root.invalidateModelsAfterCPAAccountChange(source: f.root.refreshContext()))
        await f.root.refreshModelsAfterCPAAccountChange(stale, expecting: changes)
        XCTAssertTrue(f.setup.currentModelCandidates.isEmpty, "首个旧目录仍缺少刚恢复的独占 ID")
        XCTAssertNil(f.setup.currentModelCatalogRevision)
        XCTAssertEqual(f.setup.currentConfiguration?.codexModel, "exclusive-model")

        let settled = try XCTUnwrap(f.root.invalidateModelsAfterCPAAccountChange(source: f.root.refreshContext()))
        await f.root.refreshModelsAfterCPAAccountChange(settled, expecting: changes)
        XCTAssertEqual(Set(f.setup.currentModelCandidates.map(\.id)), ["shared-model", "exclusive-model"])
        XCTAssertNotNil(f.setup.currentModelCatalogRevision)
        XCTAssertEqual(f.setup.currentConfiguration?.codexModel, "exclusive-model")
    }

    func testFailedToggleDoesNotInvalidateOrReloadCurrentDirectory() async throws {
        let f = try await fixture(status: 403)
        let before = f.setup.currentModelCandidates
        let revision = f.setup.currentModelCatalogRevision
        await f.root.toggleAuthFileDisabled(f.enabled)
        XCTAssertNotNil(f.root.errorMessage)
        XCTAssertEqual(f.setup.currentModelCandidates, before)
        XCTAssertEqual(f.setup.currentModelCatalogRevision, revision)
        let count = await f.catalog.count
        XCTAssertEqual(count, 1)
    }

    func testOldToggleResponseCannotInvalidateNewProxySessionModels() async throws {
        let started = expectation(description: "旧代理会话的停用请求挂起")
        let gate = LifecycleHTTPResponseGate()
        let f = try await fixture(gate: gate, started: started)
        let mutation = Task { await f.root.toggleAuthFileDisabled(f.enabled) }
        await fulfillment(of: [started], timeout: 2)
        f.root.proxyManager.setRuntimeStateForTesting(running: true, sessionID: UUID())
        let refreshed = await f.setup.loadModels()
        XCTAssertTrue(refreshed)
        let before = f.setup.currentModelCandidates
        let revision = f.setup.currentModelCatalogRevision
        gate.release(.reply(#"{"status":"ok","config-version":8}"#))
        await mutation.value
        XCTAssertEqual(f.setup.currentModelCandidates, before)
        XCTAssertEqual(f.setup.currentModelCatalogRevision, revision)
        let count = await f.catalog.count
        XCTAssertEqual(count, 2)
        XCTAssertNil(f.root.errorMessage)
    }
    func testDeletionReloadsModelCatalogAndPreservesExistingSelection() async throws {
        let f = try await fixture()
        await f.root.deleteAuthFile(f.enabled)
        XCTAssertEqual(f.setup.currentModelCandidates.map(\.id), ["shared-model"])
        XCTAssertEqual(f.setup.currentConfiguration?.codexModel, "exclusive-model")
        let count = await f.catalog.count
        XCTAssertEqual(count, 2)
        XCTAssertTrue(f.state.requests.contains { $0.method == "DELETE" && $0.url.path.hasSuffix("/credentials") })
    }

    func testSingleAndBatchCooldownRecoveryReloadModelSourcesOnlyAfterSuccess() async throws {
        for batch in [false, true] {
            let f = try await fixture()
            f.root.authFiles = [.init(id: "cooling", name: "cooling.json", provider: "codex", authIndex: "cooling-index",
                cooldowns: [.init(scope: "credential", remainingSeconds: 60)])]
            if batch { await f.root.resetAllCooldowns() }
            else { await f.root.resetAuthFileCooldown(authIndex: "cooling-index") }
            let count = await f.catalog.count
            XCTAssertEqual(count, 2)
            XCTAssertEqual(f.setup.currentModelCandidates.map(\.id), ["shared-model"])
            XCTAssertEqual(f.setup.currentConfiguration?.codexModel, "exclusive-model")
        }
        let failed = try await fixture(status: 403)
        await failed.root.resetAuthFileCooldown(authIndex: "cooling-index")
        let count = await failed.catalog.count
        XCTAssertEqual(count, 1, "失败重置不能失效已有目录或多做模型请求")
    }

    func testSuccessfulCredentialUploadUsesSameModelSourceRefreshBridge() async throws {
        let f = try await fixture()
        try await f.root.uploadAuthFile(name: "new-fixture.json", content: Data("{}".utf8))
        let count = await f.catalog.count
        XCTAssertEqual(count, 2)
        XCTAssertEqual(f.setup.currentConfiguration?.codexModel, "exclusive-model")
    }

}

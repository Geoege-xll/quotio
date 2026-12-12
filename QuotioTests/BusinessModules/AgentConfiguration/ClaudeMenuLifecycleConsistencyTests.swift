import Foundation
import XCTest
@testable import QuotioPlus

/// 用生产配置 actor 验证菜单跨“应用、磁盘回读、账号目录同步”的完整往返，不只测试内存纯计划。
/// 全部文件位于临时目录，来源与容量均由离线目录提供，不接触用户配置或真实账号。
final class ClaudeMenuLifecycleConsistencyTests: XCTestCase {
    private actor CatalogGate {
        let started: XCTestExpectation
        var continuation: CheckedContinuation<[AvailableModel], Never>?
        init(_ started: XCTestExpectation) { self.started = started }
        func wait() async -> [AvailableModel] {
            await withCheckedContinuation { continuation = $0; started.fulfill() }
        }
        func release(_ models: [AvailableModel]) { continuation?.resume(returning: models); continuation = nil }
    }
    private func fixture() throws -> (URL, AgentConfigurationService, AgentConfiguration) {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("ClaudeMenuLifecycle-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        var config = AgentConfiguration(agent: .claudeCode, proxyURL: "https://fixture.invalid/v1", apiKey: "fixture-only")
        config.claudeCatalogManaged = true
        config.modelSlots = [.opus: "base", .sonnet: "base", .haiku: "base"]
        return (directory.appendingPathComponent(".claude/settings.json"), AgentConfigurationService(homeDirectory: directory), config)
    }
    private func models(name: String = "First Name", capacity: Int = 1_048_576, pool: Bool = true) -> [AvailableModel] {
        [.init(id: "base", name: "Base", provider: "fixture", isDefault: false),
         .init(id: "extra", name: name, provider: "fixture", isDefault: false,
               displaySource: .init(platforms: ["codex"], account: pool ? nil : "single@test.invalid", isAccountPool: pool),
               contextWindow: capacity)]
    }
    private func object(_ file: URL) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
    }
    private func row(_ object: [String: Any]) throws -> [String: Any] {
        let rows = try XCTUnwrap((object["modelPicker"] as? [String: Any])?["options"] as? [[String: Any]])
        return try XCTUnwrap(rows.first { ($0["model"] as? String)?.hasPrefix("extra") == true })
    }
    private func sync(_ service: AgentConfigurationService, config: AgentConfiguration, models: [AvailableModel]) async throws {
        let result = await service.synchronizeManagedClaudeCatalog(
            sourceID: ClaudeConfigurationPlan.sourceID(url: config.proxyURL, key: config.apiKey),
            serviceBaseURLs: ["https://fixture.invalid"], models: models)
        XCTAssertEqual(result?.success, true, result?.error ?? "未进入受管同步")
    }

    func testCPAApplyCatalogRejectsPartialResponsesBeforeMissingRowsCanBeInferred() async throws {
        let host = UUID().uuidString.lowercased() + ".invalid"
        let state = LifecycleHTTPState { request, index in
            XCTAssertEqual(request.url?.path, "/v1/models")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer fixture-token")
            XCTAssertNil(request.value(forHTTPHeaderField: "x-api-key"))
            return index == 1 ? .reply(#"{"data":[{"id":"canary"}],"has_more":true}"#)
                : .reply(#"{"data":[{"id":"canary"},{"id":"retained"}],"has_more":false}"#)
        }
        LifecycleHTTPProtocol.register(state, host: host)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [LifecycleHTTPProtocol.self]
        let session = URLSession(configuration: configuration)
        defer {
            session.invalidateAndCancel()
            LifecycleHTTPProtocol.remove(host: host)
        }
        let base = "https://" + host + "/v1"
        do {
            _ = try await AgentModelCatalogService.fetchCPAClaudeMenuSelection(baseURL: base, token: "fixture-token",
                                                                               session: session)
            XCTFail("非空的未完成分页也不能证明旧行缺失")
        } catch { XCTAssertEqual((error as? URLError)?.code, .badServerResponse) }
        let complete = try await AgentModelCatalogService.fetchCPAClaudeMenuSelection(baseURL: base, token: "fixture-token",
                                                                                      session: session)
        XCTAssertEqual(complete.catalog.map(\.id), ["canary", "retained"])
        XCTAssertEqual(state.requestCount, 2)
    }

    func testPublishedMenuOnlyChangesUneditedOwnedRowsWithCurrentSourcePermission() async throws {
        let (file, service, config) = try fixture()
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        let source = try XCTUnwrap(ClaudePublishedMenu.source(url: config.proxyURL, token: config.apiKey, apiKey: nil))
        let removed = ["model": "glm-removed", "label": "GLM"]
        let untouched = ["model": "edited-row", "label": "Original label"]
        let edited: [String: Any] = ["model": "edited-row", "label": "User label", "future": ["keep": true]]
        let manual: [String: Any] = ["model": "manual-id", "label": "Manual", "future": 42]
        let env = ["ANTHROPIC_BASE_URL": config.proxyURL, "ANTHROPIC_AUTH_TOKEN": config.apiKey,
                   "ANTHROPIC_MODEL": "forced", "ANTHROPIC_DEFAULT_OPUS_MODEL": "role", "CLAUDE_CODE_SUBAGENT_MODEL": "worker"]
        let input = ClaudePublishedMenu.recording(in: ["model": "default", "env": env,
            "future": true, "modelPicker": ["replaceBuiltInOptions": true, "future": "flag", "options": [manual, removed, edited]]],
            source: source, rows: ["glm-removed": try ClaudePublishedMenu.fingerprint(removed),
                                   "edited-row": try ClaudePublishedMenu.fingerprint(untouched)])
        let before = try JSONSerialization.data(withJSONObject: input)
        try before.write(to: file)
        let catalog: [AvailableModel] = [.init(id: "gemini-new", name: "Gemini fixture", provider: "fixture", isDefault: false)]
        let revoked = ClaudeCatalogCommitAuthorization()
        revoked.invalidate()
        let wrongSource = await service.synchronizePublishedClaudeMenu(source: "other", models: catalog,
                                                                      authorization: .init())
        let empty = await service.synchronizePublishedClaudeMenu(source: source, models: [], authorization: .init())
        let late = await service.synchronizePublishedClaudeMenu(source: source, models: catalog, authorization: revoked)
        XCTAssertNil(wrongSource)
        XCTAssertNil(empty)
        XCTAssertNil(late)
        XCTAssertEqual(try Data(contentsOf: file), before)
        let backupsBefore = await service.listBackups(agent: .claudeCode)
        XCTAssertTrue(backupsBefore.isEmpty)

        let result = await service.synchronizePublishedClaudeMenu(source: source, models: catalog, authorization: .init())
        XCTAssertEqual(result?.success, true, result?.error ?? "未写入获准目录")
        let disk = try object(file)
        let menu = try XCTUnwrap(disk["modelPicker"] as? [String: Any])
        let rows = try XCTUnwrap(menu["options"] as? [[String: Any]])
        XCTAssertEqual(rows.compactMap { $0["model"] as? String }, ["manual-id", "edited-row", "gemini-new"])
        XCTAssertEqual(rows[0] as NSDictionary, manual as NSDictionary)
        XCTAssertEqual(rows[1] as NSDictionary, edited as NSDictionary)
        XCTAssertEqual(menu["replaceBuiltInOptions"] as? Bool, true)
        XCTAssertEqual(menu["future"] as? String, "flag")
        XCTAssertEqual(disk["model"] as? String, "default")
        XCTAssertEqual(disk["env"] as? [String: String], env)
        XCTAssertEqual(disk["future"] as? Bool, true)
        let backups = await service.listBackups(agent: .claudeCode)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: XCTUnwrap(backups.first).path)), before)

        // 目录证实再启用时恢复此前由程序撤下的 ID。用户编辑的行继续由用户持有。
        let reenabled = AvailableModel(id: "glm-removed", name: "Enabled again", provider: "fixture", isDefault: false)
        let again = await service.synchronizePublishedClaudeMenu(source: source, models: catalog + [reenabled],
                                                                authorization: .init())
        XCTAssertEqual(again?.success, true)
        let restored = try object(file)
        let restoredMenu = try XCTUnwrap(restored["modelPicker"] as? [String: Any])
        let restoredRows = try XCTUnwrap(restoredMenu["options"] as? [[String: Any]])
        XCTAssertEqual(restoredRows.compactMap { $0["model"] as? String },
                       ["manual-id", "edited-row", "gemini-new", "glm-removed"])
        XCTAssertEqual(restoredRows[1] as NSDictionary, edited as NSDictionary)
    }

    func testPublishedMenuBackfillsOwnedBlankDescriptionsAndCanStillWithdrawRows() async throws {
        let (file, service, config) = try fixture()
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        let source = try XCTUnwrap(ClaudePublishedMenu.source(url: config.proxyURL, token: config.apiKey, apiKey: nil))
        let env = ["ANTHROPIC_BASE_URL": config.proxyURL, "ANTHROPIC_AUTH_TOKEN": config.apiKey]
        let role = ["model": "opus", "label": "原生角色"]
        let manual = ["model": "manual", "label": "手工菜单", "description": ""]
        let owned: [String: Any] = ["model": "old[1m]", "label": "原保留标题", "futureRow": ["keep": true]]
        let blank = ["model": "blank", "label": "另一标题", "description": " \t"]
        let custom = ["model": "custom", "label": "自定义", "description": "用户说明"]
        let originalEdited = ["model": "edited", "label": "未编辑时的标题"]
        let edited = ["model": "edited", "label": "已由用户改名"]
        let input = ClaudePublishedMenu.recording(in: ["env": env, "modelPicker": [
            "options": [role, manual, owned, blank, custom, edited], "replaceBuiltInOptions": true, "futureMenu": true
        ]], source: source, rows: ["old[1m]": try ClaudePublishedMenu.fingerprint(owned),
                                   "blank": try ClaudePublishedMenu.fingerprint(blank),
                                   "custom": try ClaudePublishedMenu.fingerprint(custom),
                                   "edited": try ClaudePublishedMenu.fingerprint(originalEdited)])
        let before = try JSONSerialization.data(withJSONObject: input)
        try before.write(to: file)
        let catalog = ["old", "blank", "manual", "custom", "edited", "added", "opus"].map {
            AvailableModel(id: $0, name: "Catalog label", provider: "openai", isDefault: false,
                           displayPlatform: $0 == "blank" ? "deepseek" : "openai")
        }
        let result = await service.synchronizePublishedClaudeMenu(source: source, models: catalog, authorization: .init())
        XCTAssertEqual(result?.success, true)
        var filled = owned
        filled["description"] = "OpenAI"
        var filledBlank = blank
        filledBlank["description"] = "DeepSeek"
        let added = ["model": "added", "label": "Catalog Label", "description": "OpenAI"]
        let disk = try object(file)
        let menu = try XCTUnwrap(disk["modelPicker"] as? [String: Any])
        XCTAssertEqual(menu["options"] as? NSArray, [role, manual, filled, filledBlank, custom, edited, added] as NSArray)
        XCTAssertEqual(menu["futureMenu"] as? Bool, true)
        XCTAssertEqual(disk["env"] as? [String: String], env)
        let records = try XCTUnwrap(ClaudePublishedMenu.records(in: disk, source: source))
        XCTAssertEqual(records["old[1m]"], try ClaudePublishedMenu.fingerprint(filled))
        XCTAssertEqual(records["blank"], try ClaudePublishedMenu.fingerprint(filledBlank))
        XCTAssertEqual(records["added"], try ClaudePublishedMenu.fingerprint(added))

        let bytes = try Data(contentsOf: file)
        let backups = await service.listBackups(agent: .claudeCode)
        let repeated = await service.synchronizePublishedClaudeMenu(source: source, models: catalog, authorization: .init())
        XCTAssertNil(repeated)
        XCTAssertEqual(try Data(contentsOf: file), bytes)
        let repeatBackups = await service.listBackups(agent: .claudeCode)
        XCTAssertEqual(repeatBackups.count, backups.count)

        let withdrawal = await service.synchronizePublishedClaudeMenu(source: source,
            models: catalog.filter { !["old", "blank", "added"].contains($0.id) }, authorization: .init())
        XCTAssertEqual(withdrawal?.success, true)
        let withdrawn = try object(file)
        let withdrawnMenu = try XCTUnwrap(withdrawn["modelPicker"] as? [String: Any])
        XCTAssertEqual(withdrawnMenu["options"] as? NSArray, [role, manual, custom, edited] as NSArray)
    }

    func testOnlyProvenGeneratedVendorDescriptionsFollowAuthoritativeCatalogChanges() async throws {
        let (file, service, config) = try fixture()
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        let source = try XCTUnwrap(ClaudePublishedMenu.source(url: config.proxyURL, token: config.apiKey, apiKey: nil))
        let unknown = "agents.claudeMenu.sourceUnknown".localizedStatic()
        // v1 的逐行凭证可以来自带手工说明的旧菜单，即使文本恰好等于自动文案也没有字段写入权。
        let legacy: [String: Any] = ["model": "legacy", "label": "Legacy", "description": unknown,
                                     "future": ["keep": true]]
        let payload: [String: Any] = ["env": ["ANTHROPIC_BASE_URL": config.proxyURL, "ANTHROPIC_AUTH_TOKEN": config.apiKey],
                                       "modelPicker": ["options": [legacy]]]
        let initial = ClaudePublishedMenu.recording(in: payload, source: source,
            rows: ["legacy": try ClaudePublishedMenu.fingerprint(legacy)])
        try JSONSerialization.data(withJSONObject: initial).write(to: file)
        func model(_ id: String, platforms: [String] = []) -> AvailableModel {
            .init(id: id, name: id, provider: "openai", isDefault: false,
                  displaySource: platforms.isEmpty ? nil : .init(platforms: platforms, account: "fixture@test.invalid",
                                                                 isAccountPool: platforms.count > 1))
        }
        func entries(_ settings: [String: Any]) throws -> [String: [String: Any]] {
            let rows = try XCTUnwrap((settings["modelPicker"] as? [String: Any])?["options"] as? [[String: Any]])
            return try Dictionary(uniqueKeysWithValues: rows.map { (try XCTUnwrap($0["model"] as? String), $0) })
        }
        let first = await service.synchronizePublishedClaudeMenu(source: source,
            models: [model("legacy"), model("first"), model("shared", platforms: ["Codex OAuth", "deepseek"]),
                     model("edited", platforms: ["deepseek"])], authorization: .init())
        XCTAssertEqual(first?.success, true)
        var saved = try object(file)
        var originalRows = try entries(saved)
        XCTAssertEqual(originalRows["first"]?["description"] as? String, unknown)
        XCTAssertEqual(originalRows["shared"]?["description"] as? String, "DeepSeek / OpenAI")
        var edited = try XCTUnwrap(originalRows["edited"])
        edited["description"] = "手工说明"
        edited["future"] = ["extension": 42]
        originalRows["edited"] = edited
        saved["modelPicker"] = ["options": originalRows.keys.sorted().compactMap { originalRows[$0] }, "foreign": true]
        let before = try JSONSerialization.data(withJSONObject: saved)
        try before.write(to: file)

        let latest = [model("first", platforms: ["deepseek"]), model("shared", platforms: ["Codex OAuth"]),
                      model("legacy", platforms: ["deepseek"]), model("edited", platforms: ["Codex OAuth"])]
        let refresh = await service.synchronizePublishedClaudeMenu(source: source, models: latest, authorization: .init())
        XCTAssertEqual(refresh?.success, true)
        let disk = try object(file)
        let rows = try entries(disk)
        XCTAssertEqual(rows["first"]?["description"] as? String, "DeepSeek")
        XCTAssertEqual(rows["shared"]?["description"] as? String, "OpenAI")
        XCTAssertEqual(rows["legacy"] as NSDictionary?, legacy as NSDictionary)
        XCTAssertEqual(rows["edited"] as NSDictionary?, edited as NSDictionary)
        XCTAssertEqual((disk["modelPicker"] as? [String: Any])?["foreign"] as? Bool, true)
        let hashes = try XCTUnwrap(ClaudePublishedMenu.records(in: disk, source: source))
        for id in ["first", "shared", "legacy"] {
            XCTAssertEqual(hashes[id], try ClaudePublishedMenu.fingerprint(XCTUnwrap(rows[id])))
        }
        XCTAssertEqual(hashes["edited"], "manual")
        let bytes = try Data(contentsOf: file)
        let repeatRefresh = await service.synchronizePublishedClaudeMenu(source: source, models: latest, authorization: .init())
        XCTAssertNil(repeatRefresh)
        let noVendorEvidence = await service.synchronizePublishedClaudeMenu(source: source,
            models: latest.map { model($0.id) }, authorization: .init())
        XCTAssertNil(noVendorEvidence)
        XCTAssertEqual(try Data(contentsOf: file), bytes)
    }

    func testGeneratedNamePoolAndAutomaticContextFollowCatalogAfterDiskRoundTrip() async throws {
        let (file, service, config) = try fixture()
        let first = try await service.generateConfiguration(agent: .claudeCode, config: config, mode: .automatic,
            detectionService: AgentDetectionService(), availableModels: models())
        XCTAssertTrue(first.success)
        XCTAssertEqual(try row(object(file))["label"] as? String, "First Name[1m]")
        // 账号由池变为单一来源，容量降低；名称、来源和选择器应一起跟随当前目录。
        try await sync(service, config: config, models: models(name: "Second Name", capacity: 128_000, pool: false))
        let current = try row(object(file))
        XCTAssertEqual(current["model"] as? String, "extra")
        XCTAssertEqual(current["label"] as? String, "Second Name")
        XCTAssertEqual(current["description"] as? String, "Codex · single@test.invalid")
        // 再次启用第二个账号并恢复长窗口，不能一直保留第一次生成的名称或后缀。
        try await sync(service, config: config, models: models(name: "Third Name"))
        let latest = try row(object(file))
        XCTAssertEqual(latest["model"] as? String, "extra[1m]")
        XCTAssertEqual(latest["label"] as? String, "Third Name[1m]")
        XCTAssertEqual(latest["description"] as? String, "Codex · " + "agents.claudeMenu.accountPool".localizedStatic())
        // 用户直接改过已生成标题后，旧来源快照不能强行恢复该标题的自动管理权。
        var disk = try object(file)
        var menu = try XCTUnwrap(disk["modelPicker"] as? [String: Any])
        var rows = try XCTUnwrap(menu["options"] as? [[String: Any]])
        let index = try XCTUnwrap(rows.firstIndex { $0["model"] as? String == "extra[1m]" })
        rows[index]["label"] = "用户外部编辑名称"
        menu["options"] = rows; disk["modelPicker"] = menu
        try JSONSerialization.data(withJSONObject: disk).write(to: file)
        try await sync(service, config: config, models: models(name: "Fourth Name", capacity: 128_000))
        XCTAssertEqual(try row(object(file))["label"] as? String, "用户外部编辑名称")
    }

    func testAutomaticRoleDefaultAndSubagentDoNotBecomeExplicitAfterReadback() async throws {
        let (file, service, original) = try fixture()
        var config = original
        config.modelSlots[.opus] = "extra"
        config.claudeDefaultModel = "extra"
        config.claudeSubagentModel = "extra"
        let first = try await service.generateConfiguration(agent: .claudeCode, config: config, mode: .automatic,
            detectionService: AgentDetectionService(), availableModels: models())
        XCTAssertTrue(first.success)
        let read = await service.readConfiguration(agent: .claudeCode)
        XCTAssertNil(read?.claudeModel1M[.opus], "目录自动声明不能伪装成用户固定 true")
        XCTAssertEqual(read?.claudeDefaultModel1M, false)
        XCTAssertEqual(read?.claudeSubagentModel, "extra")
        try await sync(service, config: config, models: models(capacity: 128_000))
        let after = try object(file)
        let env = try XCTUnwrap(after["env"] as? [String: String])
        XCTAssertEqual(env["ANTHROPIC_DEFAULT_OPUS_MODEL"], "extra")
        XCTAssertEqual(after["model"] as? String, "extra")
        XCTAssertEqual(env["CLAUDE_CODE_SUBAGENT_MODEL"], "extra")
    }

    func testExternalLabelAndExplicitContextsSurviveWhileUnknownFieldsAndBackupRemainIntact() async throws {
        let (file, service, original) = try fixture()
        var config = original
        config.modelSlots[.opus] = "extra"
        config.claudeModel1M[.opus] = true
        config.claudeModel = "extra[1m]"
        config.claudeSubagentModel = "extra[1m]"
        config.claudeModelPicker.options.append(.init(model: "extra[1m]", label: "用户名称",
            extraFields: ["futureRow": .unsignedInteger(UInt64.max)]))
        config.claudeModelPicker.shouldWrite = true
        let first = try await service.generateConfiguration(agent: .claudeCode, config: config, mode: .automatic,
            detectionService: AgentDetectionService(), availableModels: models())
        XCTAssertTrue(first.success)
        var disk = try object(file)
        var ownership = try XCTUnwrap(disk["quotioClaudeCatalog"] as? [String: Any])
        var projection = try XCTUnwrap(ownership["projection"] as? [String: Any])
        projection["futureProjection"] = ["keep": true]
        ownership["projection"] = projection; ownership["futureOwner"] = ["keep": true]
        disk["quotioClaudeCatalog"] = ownership; disk["futureRoot"] = ["keep": true]
        let before = try JSONSerialization.data(withJSONObject: disk, options: [.sortedKeys])
        try before.write(to: file)
        try await sync(service, config: config, models: models(name: "Changed", capacity: 128_000))
        let after = try object(file), current = try row(after)
        XCTAssertEqual(current["model"] as? String, "extra[1m]")
        XCTAssertEqual(current["label"] as? String, "用户名称")
        XCTAssertEqual((current["futureRow"] as? NSNumber)?.uint64Value, UInt64.max)
        XCTAssertEqual(after["model"] as? String, "extra[1m]")
        let env = try XCTUnwrap(after["env"] as? [String: String])
        XCTAssertEqual(env["ANTHROPIC_DEFAULT_OPUS_MODEL"], "extra[1m]")
        XCTAssertEqual(env["CLAUDE_CODE_SUBAGENT_MODEL"], "extra[1m]")
        XCTAssertEqual(after["futureRoot"] as? NSDictionary, ["keep": true])
        let owner = try XCTUnwrap(after["quotioClaudeCatalog"] as? [String: Any])
        XCTAssertEqual(owner["futureOwner"] as? NSDictionary, ["keep": true])
        XCTAssertEqual((owner["projection"] as? [String: Any])?["futureProjection"] as? NSDictionary, ["keep": true])
        let backups = await service.listBackups(agent: .claudeCode)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: XCTUnwrap(backups.first).path)), before)
    }

    func testFutureProjectionIsPreservedAndFailsBeforeBackupOrWrite() async throws {
        let (file, service, config) = try fixture()
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        let input: [String: Any] = ["quotioClaudeCatalog": ["managed": true, "version": 1,
            "source": ClaudeConfigurationPlan.sourceID(url: config.proxyURL, key: config.apiKey),
            "projection": ["version": 2, "future": ["keep": true]]]]
        let before = try JSONSerialization.data(withJSONObject: input)
        try before.write(to: file)
        let result = try await service.generateConfiguration(agent: .claudeCode, config: config, mode: .automatic,
            detectionService: AgentDetectionService(), availableModels: models())
        XCTAssertFalse(result.success)
        XCTAssertEqual(try Data(contentsOf: file), before)
        let backups = await service.listBackups(agent: .claudeCode)
        XCTAssertTrue(backups.isEmpty)
    }

    func testExplicitDefaultAndNormalRoleStayIndependentFromSameAutomaticMenu() async throws {
        let (file, service, original) = try fixture()
        var config = original
        config.claudeModel = "extra[1m]"
        config.modelSlots[.sonnet] = "extra"
        config.claudeModel1M[.sonnet] = false
        config.claudeModelPicker.options.append(.init(model: "extra"))
        config.claudeModelPicker.shouldWrite = true
        let first = try await service.generateConfiguration(agent: .claudeCode, config: config, mode: .automatic,
            detectionService: AgentDetectionService(), availableModels: models())
        XCTAssertTrue(first.success)
        for capacity in [128_000, 1_048_576] {
            let read = await service.readConfiguration(agent: .claudeCode)
            XCTAssertEqual(read?.claudeDefaultModel1M, true, "同名自动菜单不应吸收历史 Default 显式后缀")
            XCTAssertEqual(read?.claudeModel1M[.sonnet], false, "同一型号各用途的普通／长窗口声明必须独立回填")
            try await sync(service, config: config, models: models(capacity: capacity))
            let disk = try object(file)
            XCTAssertEqual(disk["model"] as? String, "extra[1m]")
            XCTAssertEqual((disk["env"] as? [String: String])?["ANTHROPIC_DEFAULT_SONNET_MODEL"], "extra")
        }
    }

    func testOfficialRestorePreservesUnknownProjectionAndCanApplyAgain() async throws {
        let (file, service, config) = try fixture()
        let applied = try await service.generateConfiguration(agent: .claudeCode, config: config, mode: .automatic,
            detectionService: AgentDetectionService(), availableModels: models())
        XCTAssertTrue(applied.success)
        var disk = try object(file)
        var owner = try XCTUnwrap(disk["quotioClaudeCatalog"] as? [String: Any])
        var projection = try XCTUnwrap(owner["projection"] as? [String: Any])
        projection["future"] = ["keep": true]
        projection["contexts"] = ["future-context": "keep"]
        owner["projection"] = projection; disk["quotioClaudeCatalog"] = owner
        try JSONSerialization.data(withJSONObject: disk).write(to: file)
        var official = config
        official.setupMode = .defaultSetup
        let restored = try await service.generateConfiguration(agent: .claudeCode, config: official, mode: .automatic,
            detectionService: AgentDetectionService(), availableModels: models())
        XCTAssertTrue(restored.success, restored.error ?? "")
        let remaining = try XCTUnwrap((object(file)["quotioClaudeCatalog"] as? [String: Any])?["projection"] as? [String: Any])
        XCTAssertEqual(remaining["future"] as? NSDictionary, ["keep": true])
        XCTAssertEqual(remaining["contexts"] as? NSDictionary, ["future-context": "keep"])
        XCTAssertNil(remaining["version"])
        let again = try await service.generateConfiguration(agent: .claudeCode, config: config, mode: .automatic,
            detectionService: AgentDetectionService(), availableModels: models())
        XCTAssertTrue(again.success, again.error ?? "")
    }

    func testLegacyUnmanagedServiceCallKeepsManagedMenuTextAndContextUntouched() async throws {
        let (file, service, config) = try fixture()
        let first = try await service.generateConfiguration(agent: .claudeCode, config: config, mode: .automatic,
            detectionService: AgentDetectionService(), availableModels: models())
        XCTAssertTrue(first.success)
        let menu = try XCTUnwrap(object(file)["modelPicker"] as? NSDictionary)
        var compatible = config
        compatible.claudeCatalogManaged = false
        compatible.claudeModelPicker.shouldWrite = false
        let result = try await service.generateConfiguration(agent: .claudeCode, config: compatible, mode: .automatic,
            detectionService: AgentDetectionService(), availableModels: models())
        XCTAssertTrue(result.success)
        XCTAssertEqual(try object(file)["modelPicker"] as? NSDictionary, menu)
    }

    /// 配置 actor 被其他事务占用时更换 CPA，旧许可必须在替换的同步入口失效，不能先备份再拒绝。
    @MainActor
    func testClientReplacementRevokesPendingCommitBeforeConfigurationActorIsReleased() async throws {
        let (file, service, config) = try fixture()
        let result = try await service.generateConfiguration(agent: .claudeCode, config: config, mode: .automatic,
            detectionService: AgentDetectionService(), availableModels: models())
        XCTAssertTrue(result.success)
        let before = try Data(contentsOf: file), home = file.deletingLastPathComponent().deletingLastPathComponent()
        let backups = await service.listBackups(agent: .claudeCode)
        let suite = "ClaudeMenuCommit-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let root = QuotaViewModel(directAuthService: DirectAuthFileService(authDirectory: home.appendingPathComponent("auth")),
            startsBackgroundServices: false, modeManager: OperatingModeManager(defaults: defaults),
            menuBarSettings: MenuBarSettingsManager(defaults: defaults), refreshSettings: RefreshSettingsManager(defaults: defaults),
            warmupSettings: WarmupSettingsManager(defaults: defaults),
            notificationManager: NotificationManager(testDefaults: defaults, notificationSink: { _ in }),
            proxyManager: CLIProxyManager(testingDirectory: home.appendingPathComponent("proxy")))
        let client = ManagementAPIClient(baseURL: "https://unused.invalid/v8/management", authKey: "fixture-only")
        root.setAuthImportClientForTesting(client)
        addTeardownBlock { @MainActor in await client.invalidate(); defaults.removePersistentDomain(forName: suite) }
        let fetched = expectation(description: "旧目录正在等待返回")
        let gate = CatalogGate(fetched)
        let entered = expectation(description: "配置 actor 被另一客户端事务占用")
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let isolated = AgentConfigurationService(homeDirectory: home, writeConfigurationData: { data, url in
            if url.lastPathComponent == "config.toml" { entered.fulfill(); release.wait() }
            try data.write(to: url, options: .atomic)
        })
        let setup = AgentSetupViewModel(configurationService: isolated, fetchModels: { _, _ in await gate.wait() })
        root.setAgentSetupViewModelForTesting(setup)
        let task = Task { await setup.synchronizeManagedClaudeCatalog(serviceBaseURLs: ["https://fixture.invalid"], canCommit: { true }) }
        await fulfillment(of: [fetched], timeout: 2)
        let permission = try XCTUnwrap(setup.managedCatalogAuthorizationForTesting())
        let codex = home.appendingPathComponent(".codex/config.toml")
        try FileManager.default.createDirectory(at: codex.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("model = \"old\"".utf8).write(to: codex)
        let backup = codex.path + ".backup.1"
        try Data("model = \"new\"".utf8).write(to: URL(fileURLWithPath: backup))
        let holder = Task { try await isolated.restoreFromBackup(.init(path: backup, timestamp: Date(timeIntervalSince1970: 1), agent: .codexCLI)) }
        await fulfillment(of: [entered], timeout: 2)
        await gate.release(models(name: "Stale Name"))
        root.setAuthImportClientForTesting(nil)
        XCTAssertNil(permission.withPermission { true }, "原客户端退出应同步撤销原许可，而不依赖迟到响应的返回检查")
        release.signal()
        try await holder.value
        _ = await task.value
        XCTAssertEqual(try Data(contentsOf: file), before)
        let after = await service.listBackups(agent: .claudeCode)
        XCTAssertEqual(after.count, backups.count)
    }
}

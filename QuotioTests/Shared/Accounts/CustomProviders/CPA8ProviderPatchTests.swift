import Foundation
import CryptoKit
import XCTest
@testable import QuotioPlus

@MainActor
final class CPA8ProviderPatchTests: XCTestCase {
    func testSingleGroupObservationRequiresExactCatalogDelta() throws {
        let id = UUID()
        let yaml = """
        api-keys:
          openai-compatibility:
            - name: "Managed (Quotio \(id.uuidString))"
              keys: [{api-key: fixture}]
              models: [{name: upstream, alias: published}]
        """
        let removal = Data(#"{"api-keys":{"openai-compatibility":[]}}"#.utf8)
        let observation = try XCTUnwrap(CustomProviderService.shared.v8CatalogObservation(source: Data(yaml.utf8), patch: removal))
        let expected = observation.expectation(before: ["published", "manual-glm"])
        XCTAssertTrue(expected.hasVisibleDelta)
        XCTAssertFalse(expected.matches(["published", "manual-glm"]), "未确认共享的迟到目录不足以确认移除")
        XCTAssertTrue(expected.matches(["manual-glm"]))
        XCTAssertFalse(observation.expectation(before: ["codex/published"]).hasVisibleDelta,
                       "不替目录合成前缀")
        let withPrefix = yaml + "\n      prefix: namespaced"
        XCTAssertNil(CustomProviderService.shared.v8CatalogObservation(source: Data(withPrefix.utf8), patch: removal))
        let withExternalName = yaml.replacingOccurrences(of: " (Quotio \(id.uuidString))", with: "")
        XCTAssertNil(CustomProviderService.shared.v8CatalogObservation(source: Data(withExternalName.utf8), patch: removal))

        // 官方 OpenAI Key 注册到 Responses 执行器，客户端仍以 CPA 返回的裸 ID 选择模型。
        let before = Data("api-keys: {codex: []}".utf8)
        let officialPatch = Data("""
        {"api-keys":{"codex":[{"name":"Official (Quotio \(id.uuidString))",
          "base-url":"https://api.openai.com/v1","keys":[{"api-key":"fixture"}],
          "models":[{"name":"gpt-fixture","alias":"gpt-fixture"}]}]}}
        """.utf8)
        let official = try XCTUnwrap(CustomProviderService.shared.v8CatalogObservation(source: before, patch: officialPatch))
        let registered = official.expectation(before: ["existing"])
        XCTAssertTrue(registered.hasVisibleDelta)
        XCTAssertFalse(registered.matches(["codex/gpt-fixture"]))
        XCTAssertTrue(registered.matches(["existing", "gpt-fixture"]))
    }

    func testManagedModelEditsWaitForExclusiveChangesAndKeepConfirmedSharedIDs() throws {
        let id = UUID()
        func group(_ ids: [String]) -> String {
            let rows = ids.map { "{\"name\":\"\($0)\"}" }.joined(separator: ",")
            return """
            {"name":"Mixed (Quotio \(id))","keys":[{"api-key":"fixture"}],"models":[\(rows)]}
            """
        }
        func config(_ groups: [String]) -> Data {
            Data("{\"api-keys\":{\"codex\":[\(groups.joined(separator: ","))]}}".utf8)
        }
        func observation(from before: [String], to after: [String]) throws -> CustomProviderService.V8CatalogObservation {
            try XCTUnwrap(CustomProviderService.shared.v8CatalogObservation(
                source: config(before.isEmpty ? [] : [group(before)]),
                patch: config(after.isEmpty ? [] : [group(after)])))
        }

        let added = try observation(from: ["kept"], to: ["kept", "shared", "new-exclusive"])
        let adding = added.expectation(before: ["kept", "shared"])
        XCTAssertTrue(adding.hasVisibleDelta)
        XCTAssertFalse(adding.matches(["kept", "shared"]), "共享项已可见时仍须等独占项注册")
        XCTAssertTrue(adding.matches(["kept", "shared", "new-exclusive"]))

        let removed = try observation(from: ["kept", "shared", "old-exclusive"], to: ["kept"])
        let removing = removed.expectation(before: ["kept", "shared", "old-exclusive"], priorAccounts: ["shared": ["runtime:fixture"]])
        XCTAssertTrue(removing.hasVisibleDelta)
        XCTAssertFalse(removing.matches(["kept", "shared", "old-exclusive"]), "写入后第一次旧目录不能作为最终结果")
        XCTAssertTrue(removing.matches(["kept"]), "已从实际目录消失的移除项满足条件")
        XCTAssertFalse(removing.matches(["kept", "shared"]), "裸目录不能核实仍可见项的来源")
        XCTAssertFalse(removed.expectation(before: nil).matches(["kept", "shared"]),
                       "观察窗口内需要等待迟到的独占 ID 消失")
        let baseline: Set<String> = ["kept", "shared", "old-exclusive"]
        let unresolved = removed.expectation(before: baseline)
        let incomplete = unresolved.afterIncompleteObservation()
        XCTAssertFalse(incomplete.hasVisibleDelta, "未收敛的观察不能宣称完整增删")
        XCTAssertFalse(incomplete.matches(baseline), "超时或无观察时仍须拒绝写前目录")
        XCTAssertFalse(incomplete.matches(baseline.union(["unrelated"])), "无关新增不能充当本次移除的证据")
        let unknownBaseline = removed.expectation(before: nil)
            .afterIncompleteObservation()
        XCTAssertFalse(unknownBaseline.matches(baseline))
        XCTAssertTrue(unknownBaseline.matches(["kept"]))

        let two = try observation(from: ["first", "second"], to: [])
        let removingBoth = two.expectation(before: ["first", "second"])
            .afterIncompleteObservation()
        XCTAssertFalse(removingBoth.matches(["second"]), "A 消失不能证明 B 已同步")
        XCTAssertFalse(removingBoth.matches(["first"]), "B 消失也不能解除 A 的约束")
        XCTAssertTrue(removingBoth.matches([]))

        func source(_ accountID: String) -> AgentModelSourceCatalog.SourceSnapshot {
            .init(registrations: [.init(credentialID: accountID, platform: "test", account: nil,
                models: [.init(id: "shared", ownedBy: nil, type: nil, displayName: nil)],
                accountRegistration: .init(id: accountID, name: "Fixture", platform: "test"))],
                issue: .partial)
        }
        let absentMetadata = AgentModelSourceCatalog.SourceSnapshot(issue: .partial)
        let stopped = AgentModelSourceCatalog.SourceSnapshot(uncheckedRuntimeAccounts: [], issue: .partial)
        let confirmedShared = source("runtime:fixture")
        XCTAssertFalse(incomplete.observing(["kept", "shared"], sources: absentMetadata).matches)
        XCTAssertFalse(incomplete.observing(["kept", "shared"], sources: source("configured:\(id)")).matches,
                       "本次编辑的账号不能证明共享")
        XCTAssertFalse(incomplete.observing(baseline, sources: confirmedShared).matches,
                       "共享项的正向证据只解除该 ID")
        XCTAssertTrue(incomplete.observing(["kept", "shared"], sources: confirmedShared).matches)

        let onlyShared = try observation(from: ["shared"], to: [])
        let retaining = onlyShared.expectation(before: ["shared"], priorAccounts: ["shared": ["runtime:fixture"]])
        XCTAssertFalse(retaining.hasVisibleDelta)
        let unknown = retaining.observing(["shared"], sources: absentMetadata)
        XCTAssertTrue(unknown.matches)
        XCTAssertTrue(unknown.usedPriorAccounts)
        let revoked = retaining.observing(["shared"], sources: stopped)
        XCTAssertFalse(revoked.matches)
        XCTAssertFalse(revoked.changes.observing(["shared"], sources: absentMetadata).matches,
                       "部分失败不能让已明确失效的写前证据复活")
        XCTAssertTrue(revoked.changes.observing([], sources: stopped).matches)
        let replacement = revoked.changes.observing(["shared"], sources: source("runtime:other"))
        XCTAssertTrue(replacement.matches)
        XCTAssertFalse(replacement.usedPriorAccounts)
        let restoring = try observation(from: [], to: ["shared"]).expectation(before: ["shared"])
        XCTAssertFalse(restoring.hasVisibleDelta)
        XCTAssertTrue(restoring.matches(["shared"]))
    }

    // 让临时 MainActor 服务在 XCTest 的 Swift Task 内释放，规避较旧运行时的同步测试析构崩溃（swiftlang/swift#87316）。
    func testExplicitClaudeProviderRemovalUsesAcceptedOwnershipAndPreservesSharedRegistrations() async throws {
        let domain = "CPA8ProviderPatchTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let service = CustomProviderService(defaults: defaults)
        let provider = CustomProvider(name: "GLM fixture", type: .claudeCompatibility,
                                      apiKeys: [CustomAPIKeyEntry(apiKey: "managed-fixture")])
        XCTAssertTrue(service.addProvider(provider))
        let before = Data("api-keys: {claude: []}".utf8)
        let registration = Data("""
        api-keys:
          claude:
            - name: GLM fixture (Quotio \(provider.id.uuidString))
              prefix: team
              keys: [{api-key: managed-fixture}]
              models: [{name: upstream, alias: glm-fixture}]
        """.utf8)
        try service.stageV8ProviderSync(source: before, patch: registration, providers: [provider])
        try service.finishV8ProviderSync(accepted: true)
        XCTAssertTrue(service.deleteProvider(id: provider.id))

        let removal = try XCTUnwrap(service.makeV8ProviderRemoval(source: registration, id: provider.id))
        XCTAssertTrue(try groups(in: removal, family: "claude").isEmpty)
        let observation = try XCTUnwrap(service.v8CatalogObservation(source: registration, patch: removal))
        let expected = observation.expectation(before: ["glm-fixture", "team/glm-fixture", "other"])
        XCTAssertTrue(expected.hasVisibleDelta)
        XCTAssertFalse(expected.matches(["team/glm-fixture", "other"]))
        XCTAssertTrue(expected.matches(["other"]))

        let mixed = String(decoding: registration, as: UTF8.self)
            .replacingOccurrences(of: "keys: [{api-key: managed-fixture}]",
                with: "keys: [{api-key: managed-fixture}, {api-key: manual-fixture, weight: 7}]") + """

            - name: independent
              keys: [{api-key: managed-fixture}]
          gemini: [{name: unrelated, keys: [{api-key: unrelated-fixture}]}]
        """
        let partial = try XCTUnwrap(service.makeV8ProviderRemoval(source: Data(mixed.utf8), id: provider.id))
        let result = try groups(in: partial, family: "claude")
        XCTAssertEqual(result.compactMap { $0["name"] as? String }, ["GLM fixture", "independent"])
        XCTAssertEqual(result.first?["prefix"] as? String, "team")
        XCTAssertEqual((result.first?["keys"] as? [[String: Any]])?.first?["weight"] as? Int, 7)
        XCTAssertEqual((result.last?["keys"] as? [[String: Any]])?.first?["api-key"] as? String, "managed-fixture")
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: partial) as? [String: Any])
        XCTAssertEqual(Set(try XCTUnwrap(root["api-keys"] as? [String: Any]).keys), ["claude"])

        XCTAssertNil(try service.makeV8ProviderRemoval(source: registration, id: UUID()))
        let duplicate = mixed.replacingOccurrences(of: "name: independent", with: "name: Copy (Quotio \(provider.id.uuidString))")
        XCTAssertThrowsError(try service.makeV8ProviderRemoval(source: Data(duplicate.utf8), id: provider.id))
    }

    func testUnrelatedEditKeepsExternalWeightButExplicitRestoreUsesRevision() throws {
        var key = CustomAPIKeyEntry(apiKey: "weight-fixture", weight: 5)
        let oldRevision = UUID()
        key.weightRevision = oldRevision
        var provider = CustomProvider(name: "Weight Fixture", type: .claudeCompatibility, apiKeys: [key])
        let yaml = """
        config-version: 8
        server: {port: 8317}
        management: {secret-key: fixture}
        api-keys:
          claude:
            - name: "Weight Fixture (Quotio \(provider.id.uuidString))"
              keys:
                - {api-key: weight-fixture, weight: 7, priority: 9, proxy-url: direct}

        """
        let file = try temporaryConfig(yaml)
        defer { try? FileManager.default.removeItem(at: file) }
        let hash = digest(key.apiKey)
        let saved = CustomProviderService.V8SyncedFields(id: provider.id, models: [], headerNames: [],
            keyDigests: [hash], keyWeights: [hash: 5], keyWeightRevisions: [hash: oldRevision])
        provider.apiKeys[0].proxyURL = "http://new-proxy"
        let patch = try XCTUnwrap(CustomProviderService.shared.makeV8ProviderPatch(configPath: file.path,
            managedProviders: [provider], previouslySynced: [provider.id: saved]))
        let unedited = try XCTUnwrap(try groups(in: patch, family: "claude")[0]["keys"] as? [[String: Any]])
        XCTAssertEqual(unedited[0]["weight"] as? Int, 7, "改代理地址不能撤销外部权重更新")
        XCTAssertEqual(unedited[0]["priority"] as? Int, 9)
        provider.apiKeys = try CustomAPIKeyEntry.applyingRoutingWeights(provider.apiKeys,
            drafts: [key.id: "5"], observed: [key.id: 7])
        XCTAssertNotEqual(provider.apiKeys[0].weightRevision, oldRevision)
        let restore = try XCTUnwrap(CustomProviderService.shared.makeV8ProviderPatch(configPath: file.path,
            managedProviders: [provider], previouslySynced: [provider.id: saved]))
        XCTAssertEqual((try groups(in: restore, family: "claude")[0]["keys"] as? [[String: Any]])?.first?["weight"] as? Int, 5)
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), yaml, "生成补丁不能直接改写磁盘")
    }

    func testReenablingProviderRestoresExplicitWeightForNewKeyEntry() throws {
        let key = CustomAPIKeyEntry(apiKey: "reenabled-fixture", weight: 5)
        let provider = CustomProvider(name: "Reenabled", type: .claudeCompatibility, apiKeys: [key])
        let yaml = """
        config-version: 8
        server: {port: 8317}
        management: {secret-key: fixture}
        api-keys:
          claude:
            - name: "Reenabled (Quotio \(provider.id.uuidString))"
              keys: []

        """
        let file = try temporaryConfig(yaml)
        defer { try? FileManager.default.removeItem(at: file) }
        let saved = CustomProviderService.V8SyncedFields(id: provider.id, models: [], headerNames: [],
            keyDigests: [], keyWeights: [digest(key.apiKey): 5])
        let patch = try XCTUnwrap(CustomProviderService.shared.makeV8ProviderPatch(configPath: file.path,
            managedProviders: [provider], previouslySynced: [provider.id: saved]))
        let keys = try XCTUnwrap(try groups(in: patch, family: "claude")[0]["keys"] as? [[String: Any]])
        XCTAssertEqual(keys.first?["weight"] as? Int, 5, "重建凭据不能掉回缺省权重 1")
    }

    func testWeightObservationRequiresUniqueProviderAndKeepsLocalIntentUntouched() throws {
        let key = CustomAPIKeyEntry(apiKey: "observed-fixture")
        let provider = CustomProvider(name: "Observed", type: .claudeCompatibility, apiKeys: [key])
        let yaml = """
        config-version: 8
        server: {port: 8317}
        management: {secret-key: fixture}
        api-keys:
          claude:
            - name: Observed
              keys: [{api-key: observed-fixture, weight: 9}]

        """
        let file = try temporaryConfig(yaml)
        defer { try? FileManager.default.removeItem(at: file) }
        let observed = CustomProviderService.shared.routingWeights(for: provider, configPath: file.path)
        XCTAssertEqual(observed[key.id], 9)
        XCTAssertNil(provider.apiKeys[0].weight)
        try yaml.replacingOccurrences(of: ", weight: 9", with: "").write(to: file, atomically: true, encoding: .utf8)
        XCTAssertEqual(CustomProviderService.shared.routingWeights(for: provider, configPath: file.path)[key.id], 1)
        let ambiguous = yaml + "    - name: Observed\n      keys: [{api-key: observed-fixture, weight: 3}]\n"
        try ambiguous.write(to: file, atomically: true, encoding: .utf8)
        XCTAssertTrue(CustomProviderService.shared.routingWeights(for: provider, configPath: file.path).isEmpty)
    }

    func testProviderPatchKeepsBaseURLSlashesForCPA8Parser() throws {
        let provider = CustomProvider(
            name: "Fixture Claude", type: .claudeCompatibility,
            baseURL: "https://example.invalid/v1",
            apiKeys: [CustomAPIKeyEntry(apiKey: "fixture-secret")]
        )
        let yaml = """
        config-version: 8
        server: {port: 8317}
        management: {secret-key: fixture}
        api-keys: {}

        """
        let file = FileManager.default.temporaryDirectory
            .appendingPathComponent("cpa-v8-slash-\(UUID().uuidString).yaml")
        try yaml.write(to: file, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: file) }

        let patch = try XCTUnwrap(CustomProviderService.shared.makeV8ProviderPatch(
            configPath: file.path, managedProviders: [provider]
        ))
        let body = try XCTUnwrap(String(data: patch, encoding: .utf8))
        // CPA 8 的 YAML 解码器拒绝 Foundation 默认生成的转义斜杠；
        // 这个断言覆盖从模型数据到实际 HTTP 正文的序列化边界。
        XCTAssertTrue(body.contains(#""base-url":"https://example.invalid/v1""#))
        XCTAssertFalse(body.contains(#"\/"#))
    }

    func testAdoptingLegacyGroupKeepsUnknownSettingsAndOtherProviders() throws {
        let provider = CustomProvider(
            name: "Private Claude", type: .claudeCompatibility,
            apiKeys: [CustomAPIKeyEntry(apiKey: "fake-secret")],
            models: [ModelMapping(name: "model-a", alias: "new-alias")]
        )
        let yaml = """
        # 用户希望保留的注释
        config-version: 8
        server:
          port: 8317
        management:
          secret-key: "fake-management"
        access:
          api-keys: ["fake-client"]
        api-keys:
          claude:
            - name: Private Claude
              priority: 7
              keys:
                - api-key: fake-secret
                  weight: 5
              models:
                - name: model-a
                  alias: old-alias
                  display-name: My Model
                - name: manually-added
                  alias: manual-alias
            - name: Unmanaged Claude
              keys:
                - api-key: other-secret

        """
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("cpa-v8-provider-\(UUID().uuidString).yaml")
        try yaml.write(to: file, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: file) }

        let patch = try XCTUnwrap(CustomProviderService.shared.makeV8ProviderPatch(
            configPath: file.path, managedProviders: [provider],
            legacyOwnedProviderIDs: [provider.id]
        ))
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: patch) as? [String: Any])
        let families = try XCTUnwrap(root["api-keys"] as? [String: Any])
        let groups = try XCTUnwrap(families["claude"] as? [[String: Any]])
        XCTAssertEqual(groups.count, 2)
        let adopted = groups[0]
        XCTAssertEqual(adopted["priority"] as? Int, 7)
        XCTAssertEqual((adopted["keys"] as? [[String: Any]])?.first?["weight"] as? Int, 5)
        let models = try XCTUnwrap(adopted["models"] as? [[String: Any]])
        XCTAssertEqual(models.count, 2)
        XCTAssertEqual(models[0]["alias"] as? String, "new-alias")
        XCTAssertEqual(models[0]["display-name"] as? String, "My Model")
        XCTAssertEqual(models[1]["alias"] as? String, "manual-alias")
        XCTAssertEqual(groups[1]["name"] as? String, "Unmanaged Claude")
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), yaml)
    }

    func testUnmarkedManualGroupIsNeverClaimedByNameAndKeyAlone() throws {
        let provider = CustomProvider(name: "Private Claude", type: .claudeCompatibility,
                                      apiKeys: [CustomAPIKeyEntry(apiKey: "fake-secret")])
        let yaml = """
        config-version: 8
        server: {port: 8317}
        management: {secret-key: test}
        api-keys:
          claude:
            - name: Private Claude
              priority: 9
              keys: [{api-key: fake-secret}]

        """
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("cpa-v8-unowned-\(UUID().uuidString).yaml")
        try yaml.write(to: file, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: file) }
        let patch = try XCTUnwrap(CustomProviderService.shared.makeV8ProviderPatch(
            configPath: file.path, managedProviders: [provider]
        ))
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: patch) as? [String: Any])
        let families = try XCTUnwrap(root["api-keys"] as? [String: Any])
        let groups = try XCTUnwrap(families["claude"] as? [[String: Any]])
        XCTAssertEqual(groups.count, 2)
        XCTAssertEqual(groups[0]["name"] as? String, "Private Claude")
        XCTAssertEqual(groups[0]["priority"] as? Int, 9)
        XCTAssertTrue((groups[1]["name"] as? String ?? "").contains("Quotio \(provider.id.uuidString)"))
    }

    func testClearingManagedFieldsKeepsManualAliasesAndHeaders() throws {
        let modelID = UUID()
        let provider = CustomProvider(name: "Private Claude", type: .claudeCompatibility,
                                      prefix: nil, apiKeys: [CustomAPIKeyEntry(apiKey: "fake-secret")],
                                      models: [], headers: [])
        let snapshot = CustomProviderService.V8SyncedFields(
            id: provider.id,
            models: [.init(id: modelID, name: "same-upstream", alias: "managed-alias")],
            headerNames: ["X-Managed"]
        )
        let yaml = """
        config-version: 8
        server: {port: 8317}
        management: {secret-key: test}
        api-keys:
          claude:
            - name: Private Claude (Quotio \(provider.id.uuidString))
              prefix: old-prefix
              keys:
                - api-key: fake-secret
                  proxy-url: http://old-proxy
                  weight: 5
              models:
                - {name: same-upstream, alias: managed-alias}
                - {name: same-upstream, alias: manual-alias}
              headers: {X-Managed: old-value, X-Manual: keep-me}

        """
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("cpa-v8-clear-\(UUID().uuidString).yaml")
        try yaml.write(to: file, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: file) }
        let patch = try XCTUnwrap(CustomProviderService.shared.makeV8ProviderPatch(
            configPath: file.path, managedProviders: [provider], previouslySynced: [provider.id: snapshot]
        ))
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: patch) as? [String: Any])
        let families = try XCTUnwrap(root["api-keys"] as? [String: Any])
        let groups = try XCTUnwrap(families["claude"] as? [[String: Any]])
        let group = try XCTUnwrap(groups.first)
        XCTAssertNil(group["prefix"])
        let key = try XCTUnwrap((group["keys"] as? [[String: Any]])?.first)
        XCTAssertNil(key["proxy-url"])
        XCTAssertEqual(key["weight"] as? Int, 5)
        let models = try XCTUnwrap(group["models"] as? [[String: Any]])
        XCTAssertEqual(models.count, 1)
        XCTAssertEqual(models[0]["alias"] as? String, "manual-alias")
        XCTAssertEqual(group["headers"] as? [String: String], ["X-Manual": "keep-me"])
    }

    func testLegacyOwnershipRequiresQuotioMarkerBlock() {
        let provider = CustomProvider(name: "Private OpenAI", type: .openaiCompatibility,
                                      baseURL: "https://example.invalid/v1",
                                      apiKeys: [CustomAPIKeyEntry(apiKey: "fake-secret")])
        let oldGroup = """
        openai-compatibility:
          - name: Private OpenAI
            base-url: https://example.invalid/v1
            api-key-entries:
              - api-key: fake-secret

        """
        let service = CustomProviderService.shared
        XCTAssertTrue(service.legacyOwnedProviderIDs(in: oldGroup, managedProviders: [provider]).isEmpty)
        let generated = "port: 8317\n# Custom Providers (managed by Quotio)\n" + oldGroup
        XCTAssertEqual(service.legacyOwnedProviderIDs(in: generated, managedProviders: [provider]), [provider.id])
    }

    func testUnknownMarkedGroupSurvivesLostLocalStorage() throws {
        let id = UUID()
        let yaml = """
        config-version: 8
        server: {port: 8317}
        management: {secret-key: test}
        api-keys:
          claude:
            - name: Old Account (Quotio \(id.uuidString))
              keys: [{api-key: fake-secret}]

        """
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("cpa-v8-unknown-\(UUID().uuidString).yaml")
        try yaml.write(to: file, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: file) }
        let service = CustomProviderService.shared
        XCTAssertNil(try service.makeV8ProviderPatch(configPath: file.path, managedProviders: []))
        // 历史快照没有密钥摘要时，原样保留该组，但不能因此阻断整个代理启动。
        let legacySnapshot = CustomProviderService.V8SyncedFields(id: id, models: [], headerNames: [])
        XCTAssertNil(try service.makeV8ProviderPatch(
            configPath: file.path, managedProviders: [], previouslySynced: [id: legacySnapshot]
        ))
        let known = CustomProviderService.V8SyncedFields(
            id: id, models: [], headerNames: [], keyDigests: [digest("fake-secret")]
        )
        let deletion = try XCTUnwrap(service.makeV8ProviderPatch(
            configPath: file.path, managedProviders: [], previouslySynced: [id: known]
        ))
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: deletion) as? [String: Any])
        let families = try XCTUnwrap(root["api-keys"] as? [String: Any])
        XCTAssertEqual((families["claude"] as? [Any])?.count, 0)
    }

    func testStoppedLegacyProviderDisabledBeforeMigrationRemovesItsKey() throws {
        let disabled = CustomProvider(name: "Old Claude", type: .claudeCompatibility,
                                      apiKeys: [CustomAPIKeyEntry(apiKey: "old-managed")], isEnabled: false)
        let legacy = """
        port: 8317
        # Custom Providers (managed by Quotio)
        claude-api-key:
          - api-key: old-managed
            proxy-url: http://old-proxy

        """
        let service = CustomProviderService.shared
        XCTAssertEqual(service.legacyOwnedProviderIDs(in: legacy, managedProviders: [disabled]), [disabled.id])
        let yaml = """
        config-version: 8
        server: {port: 8317}
        management: {secret-key: test}
        api-keys:
          claude:
            - proxy-url: http://old-proxy
              keys: [{api-key: old-managed}]

        """
        let file = try temporaryConfig(yaml)
        defer { try? FileManager.default.removeItem(at: file) }
        let patch = try XCTUnwrap(service.makeV8ProviderPatch(
            configPath: file.path, managedProviders: [disabled],
            legacyOwnedProviderIDs: [disabled.id], legacyOwnedKeys: service.legacyOwnedKeys(in: legacy)
        ))
        XCTAssertTrue(try groups(in: patch, family: "claude").isEmpty)
    }

    func testDeletedLegacyProviderIsRemovedButManualKeySurvivesMigration() throws {
        let legacy = """
        port: 8317
        # Custom Providers (managed by Quotio)
        claude-api-key:
          - api-key: old-managed

        """
        let yaml = """
        config-version: 8
        server: {port: 8317}
        management: {secret-key: test}
        api-keys:
          claude:
            - name: Old Claude
              keys:
                - {api-key: old-managed}
                - {api-key: manual-key, weight: 7}

        """
        let file = try temporaryConfig(yaml)
        defer { try? FileManager.default.removeItem(at: file) }
        let service = CustomProviderService.shared
        let patch = try XCTUnwrap(service.makeV8ProviderPatch(
            configPath: file.path, managedProviders: [], legacyOwnedKeys: service.legacyOwnedKeys(in: legacy)
        ))
        let remaining = try groups(in: patch, family: "claude")
        XCTAssertEqual(remaining.count, 1)
        XCTAssertEqual((remaining[0]["keys"] as? [[String: Any]])?.first?["api-key"] as? String, "manual-key")
        XCTAssertEqual((remaining[0]["keys"] as? [[String: Any]])?.first?["weight"] as? Int, 7)
    }

    func testManualKeySurvivesManagedUpdateAndDeletion() throws {
        let provider = CustomProvider(name: "Private Claude", type: .claudeCompatibility,
                                      apiKeys: [CustomAPIKeyEntry(apiKey: "managed-key", proxyURL: "http://new-proxy")])
        let yaml = """
        config-version: 8
        server: {port: 8317}
        management: {secret-key: test}
        api-keys:
          claude:
            - name: Private Claude (Quotio \(provider.id.uuidString))
              keys:
                - {api-key: managed-key, weight: 4}
                - {api-key: manual-key, weight: 9}

        """
        let file = try temporaryConfig(yaml)
        defer { try? FileManager.default.removeItem(at: file) }
        let snapshot = CustomProviderService.V8SyncedFields(
            id: provider.id, models: [], headerNames: [], keyDigests: [digest("managed-key")]
        )
        let service = CustomProviderService.shared
        let updated = try XCTUnwrap(service.makeV8ProviderPatch(
            configPath: file.path, managedProviders: [provider], previouslySynced: [provider.id: snapshot]
        ))
        let updatedGroups = try groups(in: updated, family: "claude")
        XCTAssertEqual(updatedGroups.count, 1)
        let updatedKeys = try XCTUnwrap(updatedGroups[0]["keys"] as? [[String: Any]])
        XCTAssertEqual(Set(updatedKeys.compactMap { $0["api-key"] as? String }), ["managed-key", "manual-key"])
        XCTAssertEqual(updatedKeys.first { $0["api-key"] as? String == "manual-key" }?["weight"] as? Int, 9)
        XCTAssertEqual(updatedKeys.first { $0["api-key"] as? String == "managed-key" }?["proxy-url"] as? String,
                       "http://new-proxy")
        XCTAssertNil(updatedGroups[0]["disabled"], "CPA 8 的 Claude 分组不允许 disabled 字段")

        let deleted = try XCTUnwrap(service.makeV8ProviderPatch(
            configPath: file.path, managedProviders: [], previouslySynced: [provider.id: snapshot]
        ))
        let remaining = try groups(in: deleted, family: "claude")
        XCTAssertEqual(remaining.count, 1)
        XCTAssertEqual((remaining[0]["keys"] as? [[String: Any]])?.first?["api-key"] as? String, "manual-key")
        XCTAssertFalse((remaining[0]["name"] as? String ?? "").contains("Quotio"))
    }

    func testDisabledProviderRemovesOnlyManagedKeyWithoutUnsupportedField() throws {
        let provider = CustomProvider(name: "Private Gemini", type: .geminiCompatibility,
                                      apiKeys: [CustomAPIKeyEntry(apiKey: "managed-key")], isEnabled: false)
        let yaml = """
        config-version: 8
        server: {port: 8317}
        management: {secret-key: test}
        api-keys:
          gemini:
            - name: Private Gemini (Quotio \(provider.id.uuidString))
              keys:
                - {api-key: managed-key}
                - {api-key: manual-key}

        """
        let file = try temporaryConfig(yaml)
        defer { try? FileManager.default.removeItem(at: file) }
        let snapshot = CustomProviderService.V8SyncedFields(
            id: provider.id, models: [], headerNames: [], keyDigests: [digest("managed-key")]
        )
        let patch = try XCTUnwrap(CustomProviderService.shared.makeV8ProviderPatch(
            configPath: file.path, managedProviders: [provider], previouslySynced: [provider.id: snapshot]
        ))
        let remaining = try groups(in: patch, family: "gemini")
        XCTAssertEqual((remaining[0]["keys"] as? [[String: Any]])?.count, 1)
        XCTAssertEqual((remaining[0]["keys"] as? [[String: Any]])?.first?["api-key"] as? String, "manual-key")
        XCTAssertNil(remaining[0]["disabled"])
        XCTAssertFalse((remaining[0]["name"] as? String ?? "").contains("Quotio"))
    }

    func testLegacyMultiKeyGroupsMergeAndClearPromotedProxy() throws {
        let provider = CustomProvider(name: "Private Claude", type: .claudeCompatibility,
                                      apiKeys: [CustomAPIKeyEntry(apiKey: "first-key"),
                                                CustomAPIKeyEntry(apiKey: "second-key", proxyURL: "http://new-proxy")])
        let yaml = """
        config-version: 8
        server: {port: 8317}
        management: {secret-key: test}
        api-keys:
          claude:
            - priority: 7
              proxy-url: http://old-proxy-one
              keys: [{api-key: first-key, weight: 3}]
            - priority: 7
              proxy-url: http://old-proxy-two
              keys: [{api-key: second-key, weight: 5}]

        """
        let file = try temporaryConfig(yaml)
        defer { try? FileManager.default.removeItem(at: file) }
        let patch = try XCTUnwrap(CustomProviderService.shared.makeV8ProviderPatch(
            configPath: file.path, managedProviders: [provider], legacyOwnedProviderIDs: [provider.id]
        ))
        let adopted = try XCTUnwrap(groups(in: patch, family: "claude").first)
        XCTAssertEqual(try groups(in: patch, family: "claude").count, 1)
        XCTAssertNil(adopted["proxy-url"])
        XCTAssertNil(adopted["disabled"])
        let keys = try XCTUnwrap(adopted["keys"] as? [[String: Any]])
        XCTAssertEqual(Set(keys.compactMap { $0["api-key"] as? String }), ["first-key", "second-key"])
        XCTAssertNil(keys.first { $0["api-key"] as? String == "first-key" }?["proxy-url"])
        XCTAssertEqual(keys.first { $0["api-key"] as? String == "second-key" }?["proxy-url"] as? String,
                       "http://new-proxy")
        XCTAssertEqual(keys.first { $0["api-key"] as? String == "second-key" }?["weight"] as? Int, 5)
    }

    /// 所有样本密钥均为无效占位值；测试只检验 PATCH 的归属与字段形状，不访问用户配置。
    private func temporaryConfig(_ yaml: String) throws -> URL {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("cpa-v8-provider-\(UUID().uuidString).yaml")
        try yaml.write(to: file, atomically: true, encoding: .utf8)
        return file
    }

    private func groups(in patch: Data, family: String) throws -> [[String: Any]] {
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: patch) as? [String: Any])
        let families = try XCTUnwrap(root["api-keys"] as? [String: Any])
        return try XCTUnwrap(families[family] as? [[String: Any]])
    }

    private func digest(_ key: String) -> String {
        SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    func testOneLegacyGroupCannotBeClaimedByTwoProvidersSharingKey() throws {
        let first = CustomProvider(name: "First", type: .claudeCompatibility,
                                   apiKeys: [CustomAPIKeyEntry(apiKey: "fake-secret")])
        let second = CustomProvider(name: "Second", type: .claudeCompatibility,
                                    apiKeys: [CustomAPIKeyEntry(apiKey: "fake-secret")])
        let yaml = """
        config-version: 8
        server: {port: 8317}
        management: {secret-key: test}
        api-keys:
          claude:
            - priority: 9
              keys: [{api-key: fake-secret}]

        """
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("cpa-v8-claim-\(UUID().uuidString).yaml")
        try yaml.write(to: file, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: file) }
        let patch = try XCTUnwrap(CustomProviderService.shared.makeV8ProviderPatch(
            configPath: file.path, managedProviders: [first, second],
            legacyOwnedProviderIDs: [first.id, second.id]
        ))
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: patch) as? [String: Any])
        let families = try XCTUnwrap(root["api-keys"] as? [String: Any])
        let groups = try XCTUnwrap(families["claude"] as? [[String: Any]])
        XCTAssertEqual(groups.count, 2)
        XCTAssertEqual(groups[0]["priority"] as? Int, 9)
        XCTAssertTrue((groups[0]["name"] as? String ?? "").contains(first.id.uuidString))
        XCTAssertTrue((groups[1]["name"] as? String ?? "").contains(second.id.uuidString))
    }
}

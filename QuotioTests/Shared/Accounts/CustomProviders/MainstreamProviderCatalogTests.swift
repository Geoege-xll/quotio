import XCTest
@testable import QuotioPlus

/// 从真实请求构造到 v8 注册补丁的离线契约回归，禁止连接真实账号或修改本机 CPA 配置。
@MainActor
final class MainstreamProviderCatalogTests: XCTestCase {
    private func fixture(_ body: String, status: Int = 200) -> (URLSession, String, LifecycleHTTPState) {
        let host = UUID().uuidString.lowercased() + ".invalid"
        let state = LifecycleHTTPState { _, _ in .replyStatus(body, status) }
        LifecycleHTTPProtocol.register(state, host: host)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [LifecycleHTTPProtocol.self]
        let session = URLSession(configuration: configuration)
        addTeardownBlock { session.invalidateAndCancel(); LifecycleHTTPProtocol.remove(host: host) }
        return (session, "https://" + host + "/v1", state)
    }

    func testThreeCatalogChoicesPublishOnlyTwoAndRetainOldMapping() async throws {
        let (session, base, state) = fixture(#"{"data":[{"id":"live-model","owned_by":"fixture"},{"id":"old-model"},{"id":"never-enabled"}]}"#)
        let yaml = "config-version: 8\nserver: {port: 8317}\nmanagement: {secret-key: fixture}\napi-keys: {}\n"
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".yaml")
        try yaml.write(to: file, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: file) }
        for type in [CustomProviderType.deepseekCompatibility, .moonshotCompatibility, .minimaxCompatibility, .glmCompatibility] {
            let catalog = try await CustomProviderService.fetchProviderModels(providerType: type, baseURL: base,
                apiKey: "fixture-client", session: session)
            let old = ModelMapping(name: "old-model", alias: "my-old-alias", thinkingBudget: "4096")
            let draft = CustomProvider(name: "Fixture", type: type, baseURL: base,
                apiKeys: [CustomAPIKeyEntry(apiKey: "fixture-client")])
            var fresh = ProviderModelSelection()
            fresh.replaceCatalog(catalog)
            XCTAssertTrue(fresh.selectedIDs.isEmpty, "读取目录不能自动启用新型号")
            XCTAssertNil(fresh.applying(to: draft, existing: nil))
            fresh.setEnabled(true, id: "old-model")
            fresh.setEnabled(true, id: "live-model")
            XCTAssertEqual(fresh.applying(to: draft, existing: nil)?.models.count, 2)

            var existing = draft
            existing.models = [old]
            var edit = ProviderModelSelection(mappings: existing.models)
            edit.replaceCatalog(catalog)
            XCTAssertEqual(edit.selectedIDs, ["old-model"])
            edit.setEnabled(true, id: "live-model")
            edit.setEnabled(false, id: old.name)
            edit.setEnabled(true, id: old.name)
            let provider = try XCTUnwrap(edit.applying(to: draft, existing: existing))
            XCTAssertEqual(provider.models.first, old, "恢复勾选必须复用已有 UUID、别名和预算")
            let patch = try XCTUnwrap(CustomProviderService.shared.makeV8ProviderPatch(configPath: file.path,
                managedProviders: [provider], previouslySynced: [:]))
            let root = try XCTUnwrap(JSONSerialization.jsonObject(with: patch) as? [String: Any])
            let families = try XCTUnwrap(root["api-keys"] as? [String: Any])
            let groups = try XCTUnwrap(families["openai-compatibility"] as? [[String: Any]])
            let registered = try XCTUnwrap(groups.first?["models"] as? [[String: Any]])
            XCTAssertEqual(Set(registered.compactMap { $0["name"] as? String }), ["old-model", "live-model"])
            XCTAssertTrue(registered.contains { $0["alias"] as? String == "my-old-alias(4096)" })
        }
        XCTAssertEqual(state.requestCount, 4)
        XCTAssertTrue(state.requests.allSatisfy { $0.url.path == "/v1/models" && $0.authorization == "Bearer fixture-client" })
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), yaml)
    }

    func testFailedOrEmptyDirectoryNeverErasesExistingModelsOrAddsDefaults() async throws {
        let existing = [ModelMapping(name: "manual/model", alias: "my-alias")]
        let (empty, base, _) = fixture(#"{"data":[]}"#)
        let catalog = try await CustomProviderService.fetchProviderModels(providerType: .deepseekCompatibility,
            baseURL: base, apiKey: "fixture", session: empty)
        XCTAssertTrue(catalog.isEmpty)
        var selection = ProviderModelSelection(mappings: existing)
        selection.replaceCatalog(catalog)
        XCTAssertEqual(selection.enabledMappings, existing)
        for (body, status) in [("not a catalog", 200), (#"{"error":"invalid key"}"#, 401)] {
            let (session, base, _) = fixture(body, status: status)
            do {
                _ = try await CustomProviderService.fetchProviderModels(providerType: .moonshotCompatibility,
                    baseURL: base, apiKey: "fixture", session: session)
                XCTFail("目录失败不能被当成成功或静态候选")
            } catch { }
            selection.begin(baseURL: base, apiKey: "fixture")
            let request = try XCTUnwrap(selection.request)
            selection.complete(request, baseURL: base, apiKey: "fixture", models: nil)
            XCTAssertEqual(selection.enabledMappings, existing)
            XCTAssertEqual(selection.feedbackKey, "agents.models.failed")
        }
    }

    func testSupersededCatalogCannotChangeDraftOrReleaseNewRequest() async throws {
        let old = ModelMapping(name: "manual/model", alias: "my-alias", thinkingBudget: "4096")
        var draft = ProviderModelSelection(mappings: [old])
        let base = "https://fixture.invalid/v1"
        let unsolicited = AvailableModel(id: "late-model", name: "Late", provider: "fixture", isDefault: false)
        draft.begin(baseURL: base, apiKey: "fixture-old")
        let previous = try XCTUnwrap(draft.request)
        draft.complete(previous, baseURL: base, apiKey: "fixture-new", models: [unsolicited])
        XCTAssertTrue(draft.catalog.isEmpty)
        draft.begin(baseURL: base, apiKey: "fixture-new")
        let current = try XCTUnwrap(draft.request)
        draft.complete(previous, baseURL: base, apiKey: "fixture-new", models: [unsolicited])
        XCTAssertEqual(draft.request, current)
        draft.complete(current, baseURL: base, apiKey: "fixture-new", models: nil,
                       failureKey: "agents.models.requestTimedOut")
        XCTAssertEqual(draft.feedbackKey, "agents.models.requestTimedOut")
        XCTAssertEqual(draft.enabledMappings, [old])
    }

    func testLegacyUnrestrictedEditRetainsSemanticsUntilSelectionIsExplicit() async throws {
        let legacy = CustomProvider(name: "Legacy", type: .glmCompatibility, limitToSelectedModels: false)
        var selection = ProviderModelSelection()
        selection.replaceCatalog([AvailableModel(id: "example", name: "Example", provider: "fixture", isDefault: false)])
        XCTAssertEqual(selection.applying(to: legacy, existing: legacy)?.limitToSelectedModels, false)
        selection.setEnabled(true, id: "example")
        let explicit = try XCTUnwrap(selection.applying(to: legacy, existing: legacy))
        XCTAssertTrue(explicit.limitToSelectedModels)
        selection.setEnabled(false, id: "example")
        XCTAssertNil(selection.applying(to: legacy, existing: legacy))

        var edit = ProviderModelSelection(mappings: explicit.models)
        edit.setEnabled(false, id: "example")
        XCTAssertNil(edit.applying(to: explicit, existing: explicit), "已有显式列表也不能保存为空")
    }
}

import AppKit
import Foundation
import CryptoKit
import SwiftUI
import Yams
import XCTest
@testable import QuotioPlus

/// 验证协议选择及同一 v8 PATCH 的迁移语义，不读取真实账号、偏好或密钥。
@MainActor
final class OpenAIProtocolRoutingTests: XCTestCase {
    private func provider(url: String = "https://api.openai.com/v1", mode: CustomProviderAPIProtocol = .automatic) -> CustomProvider {
        CustomProvider(name: "Official fixture", type: .openaiCompatibility, baseURL: url,
            apiKeys: [.init(apiKey: "fixture-upstream", weight: 3)],
            models: [.init(name: "gpt-6.1-sol", alias: "fixture-route")], apiProtocol: mode)
    }
    private func patch(_ yaml: String, provider: CustomProvider, legacy: Bool = false) throws -> [String: Any] {
        try XCTUnwrap(fullPatch(yaml, provider: provider, legacy: legacy)["api-keys"] as? [String: Any])
    }
    private func fullPatch(_ yaml: String, provider: CustomProvider, legacy: Bool = false,
                           previous: [UUID: CustomProviderService.V8SyncedFields] = [:]) throws -> [String: Any] {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".yaml")
        try yaml.write(to: file, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: file) }
        // 业务错误先直接传播，供拒绝迁移的测试断言；不能交给 XCTUnwrap 的自动闭包记成意外失败。
        let optionalData = try CustomProviderService.shared.makeV8ProviderPatch(configPath: file.path,
            managedProviders: [provider], previouslySynced: previous, legacyOwnedProviderIDs: legacy ? [provider.id] : [])
        let data = try XCTUnwrap(optionalData)
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), yaml)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }
    private var empty: String { "config-version: 8\nserver: {port: 8317}\nmanagement: {secret-key: fixture}\napi-keys: {}\n" }

    func testOfficialEndpointIsExactAndLegacyChatCanBeSelectedExplicitly() throws {
        for url in ["https://api.openai.com", "https://API.OPENAI.COM:443/v1/"] {
            let p = provider(url: url)
            XCTAssertTrue(p.usesResponsesAPI)
            let result = try patch(empty, provider: p)
            let groups = try XCTUnwrap(result["codex"] as? [[String: Any]])
            XCTAssertEqual(groups.first?["base-url"] as? String, "https://api.openai.com/v1")
        }
        for url in ["https://api.openai.com.evil.invalid/v1", "http://api.openai.com/v1", "https://api.openai.com:8443/v1",
                    "https://api.openai.com/third-party/v1", "https://api.openai.com/v1?route=x", "https://user@api.openai.com/v1",
                    "https://third-party.invalid/v1"] { XCTAssertFalse(provider(url: url).usesResponsesAPI, url) }
        let chat = provider(mode: .chatCompletions)
        XCTAssertFalse(chat.usesResponsesAPI)
        XCTAssertNotNil(try patch(empty, provider: chat)["openai-compatibility"])
        XCTAssertTrue(provider(url: "http://127.0.0.1:1234/v1", mode: .responses).usesResponsesAPI)
    }

    /// 用离线会话执行表单读取目录和保存校验共用的网络路径，核对认证、动态型号与错误反馈。
    func testOfficialAdditionUsesFixedCatalogAndRejectsUnauthorizedKeys() async throws {
        let host = "api.openai.com"
        let outsideHost = UUID().uuidString.lowercased() + ".invalid"
        let state = LifecycleHTTPState { request, _ in
            guard request.cachePolicy == .reloadIgnoringLocalCacheData else {
                return .replyStatus("fixture-expected-fresh-authentication", 500)
            }
            switch request.value(forHTTPHeaderField: "Authorization") {
            case "Bearer fixture-valid":
                return .reply(#"{"data":[{"id":"fixture-model-from-catalog","owned_by":"openai"}]}"#)
            case "Bearer fixture-forbidden":
                return .replyStatus("fixture-forbidden", 403)
            case "Bearer fixture-redirect":
                return .redirect("https://\(outsideHost)/models")
            default:
                return .replyStatus("fixture-unauthorized", 401)
            }
        }
        LifecycleHTTPProtocol.register(state, host: host)
        defer { LifecycleHTTPProtocol.remove(host: host) }
        let redirected = LifecycleHTTPState { _, _ in .reply(#"{"data":[]}"#) }
        LifecycleHTTPProtocol.register(redirected, host: outsideHost)
        defer { LifecycleHTTPProtocol.remove(host: outsideHost) }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [LifecycleHTTPProtocol.self]
        // URLProtocol 在 Foundation 拒绝跳转后可能不再完成伪造响应；缩短测试会话的等待，
        // 并用假目的地主机收到零个请求来验证未转发认证，而不是要求传输必须保留 302。
        configuration.timeoutIntervalForResource = 1
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }

        let models = try await CustomProviderService.fetchOfficialOpenAIModels(apiKey: " fixture-valid\n ", session: session)
        XCTAssertEqual(models.map(\.id), ["fixture-model-from-catalog"])
        // 使用真实保存回调前的同一门槛，已认证但未选模、目录为空或有失效选择时都不能生成配置。
        var draft = provider()
        draft.models = []
        let modelID = try XCTUnwrap(models.first?.id)
        XCTAssertNil(CustomProviderSheet.verifiedOfficialOpenAIProvider(draft, selectedIDs: [], catalog: models))
        XCTAssertNil(CustomProviderSheet.verifiedOfficialOpenAIProvider(draft, selectedIDs: [modelID], catalog: []))
        XCTAssertNil(CustomProviderSheet.verifiedOfficialOpenAIProvider(
            draft, selectedIDs: [modelID, "no-longer-in-catalog"], catalog: models
        ))
        let verified = try XCTUnwrap(CustomProviderSheet.verifiedOfficialOpenAIProvider(
            draft, selectedIDs: [modelID], catalog: models
        ))
        XCTAssertEqual(verified.models.map(\.name), [modelID])
        let groups = try XCTUnwrap(try patch(empty, provider: verified)["codex"] as? [[String: Any]])
        let registrations = try XCTUnwrap(groups.first?["models"] as? [[String: Any]])
        XCTAssertEqual(registrations.compactMap { $0["name"] as? String }, [modelID])

        let authMessageKey = "customProviders.openAIOfficial.unauthorized"
        for key in ["fixture-unauthorized", "fixture-forbidden", "fixture\ninvalid"] {
            do {
                _ = try await CustomProviderService.fetchOfficialOpenAIModels(apiKey: key, session: session)
                XCTFail("无效密钥不得通过保存前校验")
            } catch let error as CustomProviderTestError {
                guard case .unauthorized = error else { throw error }
                let message = CustomProviderSheet.officialOpenAIErrorMessage(error)
                XCTAssertEqual(message, authMessageKey.localized())
                XCTAssertNotEqual(message, authMessageKey, "认证提示必须解析为真实的本地化资源")
            }
        }
        let chineseBundlePath = try XCTUnwrap(Bundle.main.path(forResource: "zh-Hans", ofType: "lproj"))
        let chineseBundle = try XCTUnwrap(Bundle(path: chineseBundlePath))
        let chineseAuthMessage = chineseBundle.localizedString(forKey: authMessageKey, value: nil, table: nil)
        XCTAssertTrue(chineseAuthMessage.contains("权限"))

        do {
            _ = try await CustomProviderService.fetchOfficialOpenAIModels(apiKey: " \n", session: session)
            XCTFail("空密钥不得发出请求")
        } catch CustomProviderTestError.noAPIKey {}

        do {
            _ = try await CustomProviderService.fetchOfficialOpenAIModels(apiKey: "fixture-redirect", session: session)
            XCTFail("携带密钥的请求不得跟随重定向")
        } catch CustomProviderTestError.serverError(302, _) {
        } catch CustomProviderTestError.invalidResponse {
        } catch let error as URLError where error.code == .timedOut {
            // Foundation 可能在拒绝夹具的重定向后等到资源超时；继续核对外部目的地从未收到请求。
        }
        XCTAssertEqual(redirected.requestCount, 0)
        XCTAssertEqual(state.requests.map(\.url.absoluteString), Array(repeating: "https://api.openai.com/v1/models", count: 4))
        XCTAssertEqual(state.requests.map(\.method), ["GET", "GET", "GET", "GET"])
        XCTAssertEqual(state.requests.map(\.authorization), [
            "Bearer fixture-valid", "Bearer fixture-unauthorized", "Bearer fixture-forbidden", "Bearer fixture-redirect"
        ])
    }

    /// 像表单关闭时一样取消持有目录请求的任务。夹具本身不返回结果，
    /// 因而任务必须通过 URLSession 的取消传播结束，而不能等待目录或超时。
    func testOfficialAdditionCancelsPendingCatalogBeforeTimeout() async {
        let host = "api.openai.com"
        let started = expectation(description: "离线目录收到请求")
        let finished = expectation(description: "取消结束目录任务")
        let state = LifecycleHTTPState { _, _ in
            started.fulfill()
            return .hold
        }
        LifecycleHTTPProtocol.register(state, host: host)
        defer { LifecycleHTTPProtocol.remove(host: host) }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [LifecycleHTTPProtocol.self]
        configuration.timeoutIntervalForResource = 10
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }

        let task = Task {
            defer { finished.fulfill() }
            return try await CustomProviderService.fetchOfficialOpenAIModels(apiKey: "fixture-cancel", session: session)
        }
        await fulfillment(of: [started], timeout: 2)
        task.cancel()
        await fulfillment(of: [finished], timeout: 2)
        if case .success = await task.result {
            XCTFail("取消的目录请求不得返回模型")
        }
        XCTAssertEqual(state.requestCount, 1)
    }

    /// 在 XCTest 宿主中布局真实账号选择器与官方表单，不启动真实账号页、代理或授权服务。
    func testOfficialAdditionEntryAndFormRenderInNativeHost() throws {
        let mode = CustomProviderSheetMode.addOfficialOpenAI
        XCTAssertNil(mode.provider)
        XCTAssertEqual(mode.initialProviderType, .openaiCompatibility)
        XCTAssertTrue(mode.isAddingOfficialOpenAI)

        let picker = NSHostingView(rootView: AddProviderPopover(providers: [.codex], existingCounts: [:],
            onSelectProvider: { _ in }, onScanIDEs: {}, onAddOfficialOpenAI: {}, onAddCustomProvider: {}, onDismiss: {}))
        let form = NSHostingView(rootView: CustomProviderSheet(provider: mode.provider,
            initialProviderType: mode.initialProviderType, isAddingOfficialOpenAI: mode.isAddingOfficialOpenAI) { _ in
                XCTFail("展示或关闭空表单不得调用保存回调")
            })
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 600, height: 700),
            styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = picker
        picker.layoutSubtreeIfNeeded()
        XCTAssertEqual(picker.fittingSize.width, 320)
        XCTAssertGreaterThan(picker.fittingSize.height, 0)
        window.contentView = form
        form.layoutSubtreeIfNeeded()
        XCTAssertEqual(form.fittingSize, CGSize(width: 600, height: 700))
        window.contentView = nil
    }

    func testProtocolRoundTripAndMissingOldFieldKeepIDsAndKeys() throws {
        let original = provider(mode: .chatCompletions)
        let encoded = try JSONEncoder().encode(original)
        XCTAssertEqual(try JSONDecoder().decode(CustomProvider.self, from: encoded), original)
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        object.removeValue(forKey: "api-protocol")
        let old = try JSONDecoder().decode(CustomProvider.self, from: JSONSerialization.data(withJSONObject: object))
        XCTAssertEqual(old.apiProtocol, .automatic)
        XCTAssertEqual(old.id, original.id)
        XCTAssertEqual(old.apiKeys, original.apiKeys)
        object["api-protocol"] = "future-unknown"
        XCTAssertThrowsError(try JSONDecoder().decode(CustomProvider.self, from: JSONSerialization.data(withJSONObject: object)))
    }

    func testReversePendingMigrationReadsDiskWeightAndRejectsAmbiguousOwners() throws {
        let p = provider(url: "https://third-party.invalid/v1", mode: .chatCompletions)
        let group = """
            - name: "Official fixture (Quotio \(p.id.uuidString))"
              keys: [{api-key: fixture-upstream, weight: 17}]
        """
        let yaml = empty.replacingOccurrences(of: "api-keys: {}", with: "api-keys:\n  codex:\n" + group)
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".yaml")
        defer { try? FileManager.default.removeItem(at: file) }
        try yaml.write(to: file, atomically: true, encoding: .utf8)
        XCTAssertEqual(CustomProviderService.shared.routingWeights(for: p, configPath: file.path)[p.apiKeys[0].id], 17)
        try (yaml + "\n  openai-compatibility:\n" + group).write(to: file, atomically: true, encoding: .utf8)
        XCTAssertTrue(CustomProviderService.shared.routingWeights(for: p, configPath: file.path).isEmpty)
        XCTAssertEqual(p.apiKeys[0].weight, 3, "只读观察不能覆盖原本地草稿")
    }

    func testExplicitThirdPartyResponsesAndTypeSwitchKeepAdvancedFields() throws {
        var p = provider(url: "https://third-party.invalid/deployment/v1", mode: .responses)
        let yaml = empty.replacingOccurrences(of: "api-keys: {}", with: """
        api-keys:
          openai-compatibility:
            - name: "Official fixture (Quotio \(p.id.uuidString))"
              base-url: https://third-party.invalid/deployment/v1
              future-option: {keep: true}
              headers: {X-External: keep}
              models: [{name: gpt-6.1-sol, alias: fixture-route, display-name: Keep}]
              keys: [{api-key: fixture-upstream, priority: 9}]
        """)
        for type in [CustomProviderType.openaiCompatibility, .codexCompatibility] {
            p.type = type
            let groups = try XCTUnwrap(try patch(yaml, provider: p)["codex"] as? [[String: Any]])
            XCTAssertEqual(groups.first?["base-url"] as? String, p.baseURL)
            XCTAssertEqual(groups.first?["future-option"] as? NSDictionary, ["keep": true])
            XCTAssertEqual((groups.first?["models"] as? [[String: Any]])?.first?["display-name"] as? String, "Keep")
            XCTAssertEqual((groups.first?["keys"] as? [[String: Any]])?.first?["priority"] as? Int, 9)
        }
        p.type = .openaiCompatibility; p.apiProtocol = .automatic
        XCTAssertNil(try patch(yaml, provider: p)["codex"], "第三方自动模式不能转入 Responses")
    }

    /// 完整配置夹具故意混入共享规则与未知字段，验证同一 PATCH 仅追加目标协议投影。
    private func aliasConfig(_ p: CustomProvider, extra: String = "") -> String {
        """
        config-version: 8
        server: {port: 8317}
        management: {secret-key: fixture}
        api-keys:
          openai-compatibility:
            - name: "Official fixture (Quotio \(p.id.uuidString))"
              base-url: \(p.baseURL)
              models: [{name: gpt-6.1-sol, alias: fixture-route}]
              keys: [{api-key: fixture-upstream}, {api-key: manual-fixture}]
        \(extra)
        requests:
          future-option: keep
          payload:
            default: [{models: [{name: unrelated}], params: {future: keep}}]
            override:
              - models: [{name: fixture-route, protocol: openai}, {name: shared-other, protocol: openai}]
                params: {reasoning_effort: high}
              - models: [{name: fixture-route, protocol: openai}]
                params: {reasoning_effort: xhigh}
              - models: [{name: unrelated, protocol: codex}]
                params: {future-field: keep}
                future-rule: keep
        """
    }

    func testEffortRulesMigrateInSamePatchPreserveSourceAndReverseIdempotently() throws {
        var p = provider(url: "https://third-party.invalid/v1", mode: .responses)
        let yaml = aliasConfig(p)
        let generated = try fullPatch(yaml, provider: p)
        let requests = try XCTUnwrap(generated["requests"] as? [String: Any])
        let payload = try XCTUnwrap(requests["payload"] as? [String: Any])
        let rules = try XCTUnwrap(payload["override"] as? [[String: Any]])
        let old = try XCTUnwrap(try Yams.load(yaml: yaml) as? [String: Any])
        let oldRequests = old["requests"] as! [String: Any]
        let oldPayload = oldRequests["payload"] as! [String: Any]
        XCTAssertEqual(Array(rules.prefix(3)) as NSArray, oldPayload["override"] as? NSArray)
        XCTAssertEqual(rules.count, 4)
        XCTAssertEqual(rules.last?["params"] as? NSDictionary, ["reasoning.effort": "xhigh"])
        XCTAssertNil(requests["future-option"], "局部 PATCH 不重复写入其它设置")
        XCTAssertNil(payload["default"], "其它 payload 策略保留在 CPA 原配置中")
        // 将同一个 PATCH 递归合并成磁盘样本，再逆向迁移；等价源规则不重复追加。
        var next = old
        next["api-keys"] = generated["api-keys"]
        var nextPayload = oldPayload; nextPayload["override"] = rules
        var nextRequests = oldRequests; nextRequests["payload"] = nextPayload
        next["requests"] = nextRequests
        p.apiProtocol = .chatCompletions
        let reversed = try fullPatch(try Yams.dump(object: next), provider: p)
        XCTAssertNil(reversed["requests"])
        XCTAssertEqual(nextRequests["future-option"] as? String, "keep")
    }

    func testEffortMigrationRejectsSharedTargetAndConflictingOrConditionalPolicies() throws {
        let p = provider()
        let shared = """
          codex:
            - name: Manual
              keys: [{api-key: manual-target}]
              models: [{name: other-model, alias: fixture-route}]
        """
        XCTAssertThrowsError(try fullPatch(aliasConfig(p, extra: shared), provider: p))
        let yaml = aliasConfig(p)
        for rule in [
            "\n      - models: [{name: fixture-route, protocol: codex}]\n        params: {reasoning.effort: low}",
            "\n      - models: [{name: 'fixture-*', protocol: codex}]\n        params: {reasoning.effort: xhigh}",
            "\n      - models: [{name: fixture-route, protocol: ''}]\n        params: {reasoning.effort: low}",
            "\n      - models: [{name: ' fixture-route ', protocol: '  '}]\n        params: {reasoning.effort: low}",
            "\n      - models: [{name: fixture-route, protocol: codex, headers: {X-Tier: premium}}]\n        params: {reasoning.effort: xhigh}"
        ] { XCTAssertThrowsError(try fullPatch(yaml + rule + "\n", provider: p)) }
        let equivalent = yaml + "\n      - models: [{name: fixture-route, protocol: codex}]\n        params: {reasoning.effort: xhigh}\n"
        XCTAssertNil(try fullPatch(equivalent, provider: p)["requests"])
    }

    func testEffortMigrationChecksRawFilterAndParentObjectOnBothSides() throws {
        let p = provider()
        let equivalent = "\n      - models: [{name: fixture-route, protocol: codex}]\n        params: {reasoning.effort: xhigh}\n"
        for proto in ["openai", "codex"] {
            for complex in [
                "\n    filter:\n      - models: [{name: fixture-route, protocol: \(proto)}]\n        params: [reasoning]",
                "\n    override-raw:\n      - models: [{name: fixture-route, protocol: \(proto)}]\n        params: {reasoning: '{\"effort\":\"low\"}'}"
            ] { XCTAssertThrowsError(try fullPatch(aliasConfig(p) + equivalent + complex + "\n", provider: p)) }
        }
        let parent = "\n      - models: [{name: fixture-route, protocol: openai}]\n        params: {reasoning: {effort: low}}\n"
        XCTAssertThrowsError(try fullPatch(aliasConfig(p) + parent, provider: p))
    }

    func testEffortMigrationProtectsUpstreamNamesPerKeyOverridesAndSameProtocolFamilies() throws {
        let p = provider()
        let upstreamPolicy = "\n      - models: [{name: gpt-6.1-sol, protocol: openai}]\n        params: {reasoning_effort: low}\n"
        XCTAssertThrowsError(try fullPatch(aliasConfig(p) + upstreamPolicy, provider: p))
        for extra in [
            "  codex:\n    - name: Manual\n      keys: [{api-key: target}]\n      models: [{name: fixture-route, alias: manual-other}]",
            "  codex:\n    - name: Manual\n      keys: [{api-key: target, models: [{name: fixture-route, alias: manual-other}]}]",
            "  xai:\n    - name: Manual\n      keys: [{api-key: target}]\n      models: [{name: fixture-route, alias: manual-other}]"
        ] { XCTAssertThrowsError(try fullPatch(aliasConfig(p, extra: extra), provider: p)) }
    }

    func testProtocolSwitchDoesNotProjectRemovedOrRenamedAliases() throws {
        var p = provider()
        let oldModel = p.models[0]
        let previous = [p.id: CustomProviderService.V8SyncedFields(id: p.id,
            models: [.init(id: oldModel.id, name: oldModel.name, alias: oldModel.alias)], headerNames: [])]
        let yaml = aliasConfig(p)
        p.models = []
        XCTAssertNil(try fullPatch(yaml, provider: p, previous: previous)["requests"])
        p.models = [oldModel]; p.models[0].alias = "new-alias"
        XCTAssertNil(try fullPatch(yaml, provider: p, previous: previous)["requests"])
    }

    func testOwnedKeyModelOverrideKeepsAliasEffortAndUnknownFields() throws {
        let p = provider()
        let yaml = aliasConfig(p)
            .replacingOccurrences(of: "{api-key: fixture-upstream}", with:
                "{api-key: fixture-upstream, future-key: keep, models: [{name: per-key-model, alias: per-key-alias}]}")
            + "\n      - models: [{name: per-key-alias, protocol: openai}]\n        params: {reasoning_effort: high}\n"
        let generated = try fullPatch(yaml, provider: p)
        let requests = generated["requests"] as? [String: Any]
        let payload = requests?["payload"] as? [String: Any]
        let rules = try XCTUnwrap(payload?["override"] as? [[String: Any]])
        XCTAssertTrue(rules.contains { rule in
            (rule["params"] as? [String: String])?["reasoning.effort"] == "high"
                && ((rule["models"] as? [[String: String]])?.first?["name"] == "per-key-alias")
        })
        let families = generated["api-keys"] as? [String: Any]
        let group = (families?["codex"] as? [[String: Any]])?.first
        let key = (group?["keys"] as? [[String: Any]])?.first
        XCTAssertEqual(key?["future-key"] as? String, "keep")
        XCTAssertEqual((key?["models"] as? [[String: String]])?.first?["alias"], "per-key-alias")
    }

    func testFamilyRoundTripIsIdempotentAndDisableOrDeleteOnlyRemovesOwnedKey() throws {
        var p = provider()
        p.apiKeys[0].weight = nil
        p.apiKeys[0].proxyURL = "direct"
        let group: [String: Any] = ["name": "Official fixture (Quotio \(p.id.uuidString))",
            "base-url": "https://api.openai.com/v1", "priority": 9, "future-option": ["keep": true],
            "keys": [["api-key": "fixture-upstream", "weight": 7, "proxy-url": "direct"], ["api-key": "manual-fixture"]],
            "models": [["name": "gpt-6.1-sol", "alias": "fixture-route", "display-name": "Keep Name"]]]
        var root: [String: Any] = ["config-version": 8, "server": ["port": 8317], "management": ["secret-key": "fixture"],
            "api-keys": ["openai-compatibility": [group]]]
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".json")
        defer { try? FileManager.default.removeItem(at: file) }
        func save() throws { try JSONSerialization.data(withJSONObject: root, options: [.sortedKeys, .withoutEscapingSlashes]).write(to: file) }
        for mode in [CustomProviderAPIProtocol.automatic, .chatCompletions, .responses] {
            p.apiProtocol = mode
            try save()
            let data = try XCTUnwrap(CustomProviderService.shared.makeV8ProviderPatch(configPath: file.path, managedProviders: [p]))
            let patch = try XCTUnwrap((JSONSerialization.jsonObject(with: data) as? [String: Any])?["api-keys"] as? [String: Any])
            var families = root["api-keys"] as! [String: Any]
            families.merge(patch) { _, new in new }; root["api-keys"] = families
            let target = mode == .chatCompletions ? "openai-compatibility" : "codex"
            let group = try XCTUnwrap((families[target] as? [[String: Any]])?.first { ($0["name"] as? String)?.contains(p.id.uuidString) == true })
            XCTAssertEqual(group["priority"] as? Int, 9)
            XCTAssertEqual(group["future-option"] as? NSDictionary, ["keep": true])
            XCTAssertEqual((group["keys"] as? [[String: Any]])?.first?["weight"] as? Int, 7)
            XCTAssertEqual((group["keys"] as? [[String: Any]])?.first?["proxy-url"] as? String, "direct")
            XCTAssertEqual((group["models"] as? [[String: Any]])?.first?["display-name"] as? String, "Keep Name")
            try save()
            XCTAssertNil(try CustomProviderService.shared.makeV8ProviderPatch(configPath: file.path, managedProviders: [p]))
        }
        let digest = SHA256.hash(data: Data("fixture-upstream".utf8)).map { String(format: "%02x", $0) }.joined()
        let previous = [p.id: CustomProviderService.V8SyncedFields(id: p.id, models: [], headerNames: [], keyDigests: [digest])]
        for deleting in [false, true] {
            p.isEnabled = false
            let data = try XCTUnwrap(CustomProviderService.shared.makeV8ProviderPatch(configPath: file.path,
                managedProviders: deleting ? [] : [p], previouslySynced: previous))
            let families = try XCTUnwrap((JSONSerialization.jsonObject(with: data) as? [String: Any])?["api-keys"] as? [String: Any])
            XCTAssertEqual((families["codex"] as? [[String: Any]])?.count, 0)
            XCTAssertNil(families["openai-compatibility"], "旧族中保留的手工 key 不应受停用或删除影响")
        }
    }

    func testAtomicMigrationKeepsModelAdvancedFieldsWeightsAndUnmanagedKeys() throws {
        let p = provider()
        let yaml = """
        config-version: 8
        server: {port: 8317}
        management: {secret-key: fixture}
        api-keys:
          openai-compatibility:
            - name: "Official fixture (Quotio \(p.id.uuidString))"
              base-url: https://api.openai.com/v1
              priority: 9
              headers: {X-External: keep}
              models: [{name: gpt-6.1-sol, alias: fixture-route, display-name: Keep Name}]
              keys:
                - {api-key: fixture-upstream, weight: 7, priority: 4, proxy-url: direct}
                - {api-key: unmanaged-fixture, weight: 6}
        """
        let result = try patch(yaml, provider: p)
        let source = try XCTUnwrap((result["openai-compatibility"] as? [[String: Any]])?.first)
        XCTAssertEqual((source["keys"] as? [[String: Any]])?.count, 1)
        XCTAssertEqual((source["keys"] as? [[String: Any]])?.first?["api-key"] as? String, "unmanaged-fixture")
        let target = try XCTUnwrap((result["codex"] as? [[String: Any]])?.first)
        XCTAssertEqual(target["priority"] as? Int, 9)
        XCTAssertEqual((target["headers"] as? [String: String])?["X-External"], "keep")
        XCTAssertEqual((target["models"] as? [[String: Any]])?.first?["display-name"] as? String, "Keep Name")
        let keys = try XCTUnwrap(target["keys"] as? [[String: Any]])
        XCTAssertEqual(keys.count, 1)
        XCTAssertEqual(keys[0]["priority"] as? Int, 4)
        XCTAssertFalse(keys.contains { $0["api-key"] as? String == "unmanaged-fixture" })
    }

    func testExplicitLegacyOwnershipMovesOnceAndUnmarkedManualGroupIsUntouched() throws {
        let p = provider()
        let yaml = """
        config-version: 8
        server: {port: 8317}
        management: {secret-key: fixture}
        api-keys:
          openai-compatibility:
            - name: Official fixture
              keys: [{api-key: fixture-upstream}]
              base-url: https://api.openai.com/v1
        """
        let owned = try patch(yaml, provider: p, legacy: true)
        XCTAssertEqual((owned["openai-compatibility"] as? [[String: Any]])?.count, 0)
        XCTAssertEqual((owned["codex"] as? [[String: Any]])?.count, 1)
        let manual = try patch(yaml, provider: p)
        XCTAssertNil(manual["openai-compatibility"], "没有归属证明的原组不能被删除或改写")
        let withManualTarget = yaml + "\n  codex:\n    - name: Manual Target\n      priority: 99\n      keys: [{api-key: fixture-upstream}]\n"
        let moved = try patch(withManualTarget, provider: p, legacy: true)
        let targets = try XCTUnwrap(moved["codex"] as? [[String: Any]])
        XCTAssertEqual(targets.count, 2, "跨族旧归属证明不能用于认领目标族的手工同密钥组")
        XCTAssertEqual(targets[0]["name"] as? String, "Manual Target")
        XCTAssertEqual(targets[0]["priority"] as? Int, 99)
    }

    /// 可显式指定独立 CPA，也可沿用安装器当前激活的版本。解析链接后固定本轮路径，
    /// 不回退到某个历史目录，也不从 PATH 里任意挑选同名程序。
    private func runtimeBinary(override: String?, home: URL) throws -> URL {
        if let override {
            guard override.hasPrefix("/") else { throw CocoaError(.fileReadInvalidFileName) }
            return URL(fileURLWithPath: override).resolvingSymlinksInPath()
        }
        return home.appendingPathComponent("Library/Application Support/Quotio/proxy/upstream/current/CLIProxyAPI")
            .resolvingSymlinksInPath()
    }

    func testRuntimeUsesActiveInstallationOrExplicitAbsoluteBinary() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let active = try runtimeBinary(override: nil, home: root)
        XCTAssertTrue(active.path.hasSuffix("/proxy/upstream/current/CLIProxyAPI"))
        XCTAssertEqual(try runtimeBinary(override: "/opt/cpa/test-binary", home: root).lastPathComponent, "test-binary")
        XCTAssertThrowsError(try runtimeBinary(override: "CLIProxyAPI", home: root))
    }

    /// 版本必须来自二进制自身，目录名或软链接名称不是版本证据。探测只用临时 HOME，
    /// 清空继承环境并拒绝全部网络访问，兼容范围沿用应用的 CPA 版本策略。
    private func verifyRuntime(_ binary: URL, in directory: URL) throws {
        let process = Process(), output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/sandbox-exec")
        process.arguments = ["-p", "(version 1) (allow default) (deny network*)", binary.path, "-help"]
        process.currentDirectoryURL = directory
        process.environment = ["HOME": directory.path, "TMPDIR": directory.path, "PATH": "/usr/bin:/bin"]
        process.standardOutput = output
        process.standardError = output
        try process.run()
        let help = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        let prefix = "CLIProxyAPI Version: "
        let line = try XCTUnwrap(help.split(separator: "\n").first { $0.hasPrefix(prefix) })
        let version = String(line.dropFirst(prefix.count).prefix { $0 != "," })
        guard process.terminationStatus == 0, ProxyVersionInfo(version: version, sha256: "").isSupportedMajorVersion
        else { throw CocoaError(.executableRuntimeMismatch) }
        print("Isolated CLIProxyAPI \(version)")
    }

    private struct RecoveryFixture: Decodable {
        let before: String
        let patch: String
        let after: String
    }

    private func runtimeProbe(_ data: Data) throws -> (output: [String: Any], recovery: RecoveryFixture?) {
        let files = FileManager.default, environment = ProcessInfo.processInfo.environment
        let binary = try runtimeBinary(override: environment["QUOTIO_CPA_TEST_BINARY"], home: files.homeDirectoryForCurrentUser)
        guard files.isExecutableFile(atPath: binary.path), files.isExecutableFile(atPath: "/usr/bin/sandbox-exec")
        else {
            XCTFail("请提供可执行的 QUOTIO_CPA_TEST_BINARY 或安装兼容 CPA，并确认 sandbox-exec 可用")
            throw CocoaError(.fileNoSuchFile)
        }
        let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Support/CPA/openai_protocol_gateway.py")
        // 无论入口是否指定父目录，都只创建和清理本次私有子目录，避免并发测试复用配置和回执。
        let parent = environment["QUOTIO_CPA_FIXTURE_ROOT"].map { URL(fileURLWithPath: $0, isDirectory: true) }
            ?? files.temporaryDirectory
        let scratch = parent.appendingPathComponent("quotio-cpa-" + UUID().uuidString, isDirectory: true)
        try files.createDirectory(at: scratch, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? files.removeItem(at: scratch) }
        try verifyRuntime(binary, in: scratch)
        let path = scratch.appendingPathComponent("request.json")
        let receipt = path.appendingPathExtension("recovery")
        try data.write(to: path)
        let process = Process(), pipe = Pipe(), errors = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = ["-I", fixture.path, binary.path, path.path, scratch.path]
        process.standardOutput = pipe; process.standardError = errors
        try process.run()
        let output = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let error = String(data: errors.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        XCTAssertEqual(process.terminationStatus, 0, error)
        let report = try XCTUnwrap(JSONSerialization.jsonObject(with: output) as? [String: Any])
        let recovery = FileManager.default.fileExists(atPath: receipt.path)
            ? try JSONDecoder().decode(RecoveryFixture.self, from: Data(contentsOf: receipt)) : nil
        return (report, recovery)
    }

    func testGeneratedProtocolReachesResponsesWithRealCPAForBothStreamingModes() throws {
        let p = provider()
        let yaml = aliasConfig(p).replacingOccurrences(of: ", {api-key: manual-fixture}", with: "")
        let data = try JSONSerialization.data(withJSONObject: fullPatch(yaml, provider: p))
        let object = try runtimeProbe(data).output
        let results = try XCTUnwrap(object["results"] as? [[String: Any]])
        XCTAssertEqual(results.count, 6)
        XCTAssertTrue(results.allSatisfy { $0["status"] as? Int == 200 && $0["content_ok"] as? Bool == true })
        let requests = try XCTUnwrap(object["requests"] as? [[String: Any]])
        XCTAssertEqual(requests.count, 6)
        for request in requests {
            XCTAssertEqual(request["path"] as? String, "/v1/responses")
            XCTAssertEqual(request["model"] as? String, "gpt-6.1-sol")
            XCTAssertEqual(request["uses_fixture_key"] as? Bool, true)
            XCTAssertEqual(request["has_legacy_limit"] as? Bool, false)
            XCTAssertEqual((request["reasoning"] as? [String: String])?["effort"], "xhigh")
            XCTAssertTrue((request["tools"] as? [[String: Any]] ?? []).contains { $0["name"] as? String == "fixture_tool" })
            XCTAssertEqual((request["tool_choice"] as? [String: String])?["name"], "fixture_tool")
            XCTAssertEqual(request["parallel_tool_calls"] as? Bool, false)
        }
        // 本轮明确等待官方修复内核。仅记录实测能力，不把固定默认值伪装成原样透传，
        // 也不写一个永远要求预算丢失的断言；未来官方修复后此夹具仍可验证其它转换契约。
        print("CPA output budget observations (messages/chat/responses):", requests.map { $0["max_output_tokens"] ?? NSNull() })
        let observations = try XCTUnwrap(object["observations"] as? [String: Any])
        let usage = try XCTUnwrap(observations["usage"] as? [String: Int])
        XCTAssertGreaterThanOrEqual(usage["successful"] ?? 0, 6)
        // 有些 CPA 版本不在队列记录凭据类型，记录覆盖度以区分真实上报与合成显示用例。
        print("CPA synthetic credential metadata:", usage["has_auth_type"] ?? 0, "/", usage["count"] ?? 0)
        let errors = try XCTUnwrap(observations["error_paths"] as? [String: Int])
        // 只输出隔离进程的计数与状态，不输出凭据标识或原始事件。
        print("CPA synthetic retry/failure aggregates:", errors)
        XCTAssertGreaterThanOrEqual(errors["transient_upstream_attempts"] ?? 0, 1)
    }

    func testOwnershipJournalReopensAndOnlyRecoversExactCommittedGroup() throws {
        let p = provider(url: "https://third-party.invalid/deployment/v1")
        let before = """
        config-version: 8
        server: {port: 8317}
        management: {secret-key: fixture}
        api-keys:
          openai-compatibility: []
          claude:
            - name: Fixture manual GLM
              keys: [{api-key: fixture-manual}]
              models: [{name: fixture-glm-bare}, {name: fixture/manual-glm}]
        """
        let update = try fullPatch(before, provider: p)
        var after = try XCTUnwrap(try Yams.load(yaml: before) as? [String: Any])
        var families = try XCTUnwrap(after["api-keys"] as? [String: Any])
        families.merge(try XCTUnwrap(update["api-keys"] as? [String: Any])) { _, new in new }
        after["api-keys"] = families
        let patch = try JSONSerialization.data(withJSONObject: update)
        try verifyRecovery(.init(before: before, patch: String(decoding: patch, as: UTF8.self),
                                 after: Yams.dump(object: after)), provider: p)
    }

    /// 重放写前、请求和写后三份快照；本地归属只写入专用偏好域。真实 CPA 用例也复用此检查。
    private func verifyRecovery(_ fixture: RecoveryFixture, provider: CustomProvider) throws {
        let before = Data(fixture.before.utf8), patch = Data(fixture.patch.utf8), after = Data(fixture.after.utf8)
        let family = "openai-compatibility"
        let persisted = try XCTUnwrap(try Yams.load(yaml: fixture.after) as? [String: Any])
        let families = try XCTUnwrap(persisted["api-keys"] as? [String: Any])
        let groups = try XCTUnwrap(families[family] as? [[String: Any]])
        var local = provider
        local.baseURL = try XCTUnwrap(groups.first?["base-url"] as? String)
        let suite = "quotio.cpa-recovery.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let writer = CustomProviderService(defaults: defaults)
        writer.addProvider(local)
        let pending = try XCTUnwrap(writer.makeV8PendingSync(source: before, patch: patch, providers: [local]))
        XCTAssertEqual(try pending.match(source: before), .before)
        XCTAssertEqual(try pending.match(source: after), .after)
        try writer.stageV8ProviderSync(source: before, patch: patch, providers: [local])
        // 写未落盘时不认领，且取消暂存后可以从新快照开始一次明确同步。
        try writer.reconcileV8ProviderSync(source: before)
        try writer.stageV8ProviderSync(source: before, patch: patch, providers: [local])

        var changed = groups, duplicateKey = groups
        changed[0]["priority"] = 1234
        let keys = try XCTUnwrap(groups.first?["keys"] as? [[String: Any]])
        duplicateKey[0]["keys"] = keys + keys
        var ambiguousFamilies = [changed, groups + groups, duplicateKey].map { modified in
            families.merging([family: modified]) { _, latest in latest }
        }
        ambiguousFamilies.append(families.merging(["xai": groups]) { _, latest in latest })
        for externalFamilies in ambiguousFamilies {
            var external = persisted
            external["api-keys"] = externalFamilies
            let externalBytes = try JSONSerialization.data(withJSONObject: external)
            let reopened = CustomProviderService(defaults: try XCTUnwrap(UserDefaults(suiteName: suite)))
            XCTAssertEqual(try pending.match(source: externalBytes), .ambiguous)
            XCTAssertThrowsError(try reopened.reconcileV8ProviderSync(source: externalBytes)) {
                guard case ManagementAPIClient.ProviderConfigError.conflict = $0 else {
                    return XCTFail("歧义必须保留待对账记录并阻止写入")
                }
            }
        }
        let reopened = CustomProviderService(defaults: try XCTUnwrap(UserDefaults(suiteName: suite)))
        try reopened.reconcileV8ProviderSync(source: after)
        // 新服务实例从暂存状态恢复；相同本地设置不产生另一份 PATCH，也不意味着 CPA 接受了任何新写入。
        XCTAssertNil(try reopened.makeV8ProviderPatch(source: after))
        reopened.deleteProvider(id: local.id)
        let deletion = try XCTUnwrap(reopened.makeV8ProviderPatch(source: after))
        let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: deletion) as? [String: Any])
        let changedFamilies = try XCTUnwrap(payload["api-keys"] as? [String: Any])
        XCTAssertEqual((changedFamilies[family] as? [[String: Any]])?.count, 0)
        XCTAssertNil(changedFamilies["claude"], "删除只触及精确恢复的归属，未知来源的 GLM 组不应进入补丁")
    }

    func testThirdPartyAutomaticChatKeepsDeploymentPrefixAndOutputBudgetsWithRealCPA() throws {
        let p = provider(url: "https://third-party.invalid/deployment/v1")
        let data = try JSONSerialization.data(withJSONObject: fullPatch(empty, provider: p))
        let probe = try runtimeProbe(data)
        let object = probe.output
        let keyless = try XCTUnwrap((object["observations"] as? [String: Any])?["keyless"] as? [String: Any])
        print("CPA fixture keyless observations:", keyless)
        try verifyRecovery(try XCTUnwrap(probe.recovery), provider: p)
        let results = try XCTUnwrap(object["results"] as? [[String: Any]])
        XCTAssertEqual(results.count, 4)
        XCTAssertTrue(results.allSatisfy { $0["status"] as? Int == 200 && $0["content_ok"] as? Bool == true })
        let requests = try XCTUnwrap(object["requests"] as? [[String: Any]])
        XCTAssertEqual(requests.count, 4)
        let observations = try XCTUnwrap(object["observations"] as? [String: Any])
        let usage = try XCTUnwrap(observations["usage"] as? [String: Int])
        XCTAssertEqual(usage["matches_managed_group"], results.count, "运行时用量记录应携带 Quotio 注册组的 UUID")
        let conditional = try XCTUnwrap(observations["conditional"] as? [String: Any])
        XCTAssertEqual(conditional["external_status"] as? Int, 200)
        XCTAssertEqual(conditional["stale_status"] as? Int, 412)
        XCTAssertEqual(conditional["fresh_status"] as? Int, 200)
        // /credentials 不包含这类 API Key 时，只确认公开目录变化，不将其当作凭据快照。
        XCTAssertEqual(conditional["credential_directory_has_match"] as? Bool, false)
        for key in ["exact_tag", "stale_preserved_external_bytes", "accepted_tag_matches_saved_bytes",
                    "runtime_catalog_removal_observed", "manual_models_before_and_after", "external_strategy_preserved",
                    "restart_preserved_catalog_and_strategy"] {
            XCTAssertEqual(conditional[key] as? Bool, true, key)
        }
        XCTAssertEqual(usage["successful"], results.count, "独立进程应记录四次成功执行")
        for (index, request) in requests.enumerated() {
            XCTAssertEqual(request["path"] as? String, "/deployment/v1/chat/completions")
            XCTAssertEqual(request["uses_fixture_key"] as? Bool, true)
            XCTAssertEqual(request["model"] as? String, "gpt-6.1-sol")
            let budget = (request["max_completion_tokens"] as? Int) ?? (request["max_tokens"] as? Int)
            XCTAssertEqual(budget, index < 2 ? 65536 : 1234)
        }
    }
}

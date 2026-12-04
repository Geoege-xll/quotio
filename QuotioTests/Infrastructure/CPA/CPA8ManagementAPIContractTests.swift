import Foundation
import os
import XCTest
@testable import QuotioPlus

/// 按官方 v8 路由、原始 JSON 值和副作用验证实际 URLSession 请求，不访问真实账号或外部服务。
/// 共用生命周期夹具，使 API 契约检查同时经过生产的鉴权、取消和重试实现。
final class CPA8ManagementAPIContractTests: XCTestCase {
    private func fixture(local: Bool = false, _ response: @escaping @Sendable (URLRequest, Int) -> LifecycleHTTPState.Response)
        -> (ManagementAPIClient, LifecycleHTTPState) {
        let host = local ? "127.0.0.1" : UUID().uuidString.lowercased() + ".invalid"
        let state = LifecycleHTTPState(response: response)
        LifecycleHTTPProtocol.register(state, host: host)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [LifecycleHTTPProtocol.self]
        let client = ManagementAPIClient(baseURL: ManagementAPIClient.managementURL(for: (local ? "http://" : "https://") + host),
            authKey: "fixture-management", configuration: config)
        addTeardownBlock { await client.invalidate(); LifecycleHTTPProtocol.remove(host: host) }
        return (client, state)
    }

    private func versionedFixture(tag: String?, nextTag: String? = nil, host: String = "127.0.0.1", baseURL: String = "http://127.0.0.1",
                                  _ response: @escaping @Sendable (URLRequest, Int) -> LifecycleHTTPState.Response)
        -> (ManagementAPIClient, LifecycleHTTPState) {
        let state = LifecycleHTTPState(response: response)
        VersionedConfigFixtureProtocol.register(state, tag: tag, nextTag: nextTag, host: host)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [VersionedConfigFixtureProtocol.self]
        let client = ManagementAPIClient(baseURL: ManagementAPIClient.managementURL(for: baseURL),
                                         authKey: "fixture-management", configuration: config)
        addTeardownBlock { await client.invalidate(); VersionedConfigFixtureProtocol.remove(host: host) }
        return (client, state)
    }

    private func json(_ record: LifecycleHTTPState.Record) throws -> Any {
        try JSONSerialization.jsonObject(with: XCTUnwrap(record.body), options: [.fragmentsAllowed])
    }

    func testManagementRootAndCredentialOperationsUseV8Routes() async throws {
        XCTAssertEqual(ManagementAPIClient.managementURL(for: "http://127.0.0.1:8317/"), "http://127.0.0.1:8317/v8/management")
        let (client, state) = fixture { request, _ in
            if request.url?.path.hasSuffix("/credentials/models") == true { return .reply(#"{"models":[{"id":"fixture"}]}"#) }
            if request.httpMethod == "GET", request.url?.path.hasSuffix("/credentials") == true {
                return .reply(#"{"files":[{"name":"fixture.json","provider":"claude","status":"ready"}]}"#)
            }
            return .reply(#"{"status":"ok"}"#)
        }
        let name = "user+tag@example.com&team=one.json"
        let files = try await client.fetchAuthFiles()
        XCTAssertEqual(files.first?.name, "fixture.json")
        let models = try await client.fetchAuthFileModels(name: name)
        XCTAssertEqual(models.first?.id, "fixture")
        _ = try await client.downloadAuthFile(name: name)
        try await client.uploadAuthFile(name: name, content: Data(#"{"type":"claude"}"#.utf8))
        try await client.setAuthFileDisabled(name: name, disabled: true)
        try await client.deleteAuthFile(name: name)
        try await client.deleteAllAuthFiles()
        XCTAssertEqual(state.requests.map { $0.method + " " + $0.url.path }, [
            "GET /v8/management/credentials", "GET /v8/management/credentials/models",
            "GET /v8/management/credentials/download", "POST /v8/management/credentials",
            "PATCH /v8/management/credentials/status", "DELETE /v8/management/credentials", "DELETE /v8/management/credentials"
        ])
        for record in state.requests { XCTAssertEqual(record.authorization, "Bearer fixture-management") }
        for index in [1, 2, 3, 5] {
            XCTAssertEqual(URLComponents(url: state.requests[index].url, resolvingAgainstBaseURL: false)?.queryItems?.first?.value, name)
            XCTAssertTrue(state.requests[index].url.absoluteString.contains("%2B"))
        }
        let status = try XCTUnwrap(try json(state.requests[4]) as? [String: Any])
        XCTAssertEqual(status["name"] as? String, name)
        XCTAssertEqual(status["disabled"] as? Bool, true)
    }

    func testConfigurationReadsDecodeRawV8ScalarValues() async throws {
        let (client, state) = fixture { request, _ in
            switch request.url?.path.components(separatedBy: "/config/").last {
            case "observability/logs/debug", "observability/logs/logging-to-file", "observability/logs/request-log", "observability/usage/usage-statistics-enabled": return .reply("true")
            case "routing/strategy": return .reply(#""fill-first""#)
            case "requests/proxy-url": return .reply(#""socks5://127.0.0.1:1080""#)
            case "routing/retry/request-retry": return .reply("2")
            case "routing/retry/max-retry-interval": return .reply("25")
            case "access/api-keys": return .reply(#"["fixture-client"]"#)
            default: return .replyStatus("unexpected endpoint", 404)
            }
        }
        let debug = try await client.getDebug(), logs = try await client.getLoggingToFile()
        let requests = try await client.getRequestLog(), usage = try await client.getUsageStatisticsEnabled()
        let strategy = try await client.getRoutingStrategy(), proxy = try await client.getProxyURL()
        let retry = try await client.getRequestRetry(), interval = try await client.getMaxRetryInterval()
        let keys = try await client.fetchAPIKeys()
        XCTAssertTrue(debug && logs && requests && usage)
        XCTAssertEqual(strategy, "fill-first"); XCTAssertEqual(proxy, "socks5://127.0.0.1:1080")
        XCTAssertEqual(retry, 2); XCTAssertEqual(interval, 25); XCTAssertEqual(keys, ["fixture-client"])
        XCTAssertEqual(state.requestCount, 9)
    }

    func testStrictClientKeyReadOnlyAcceptsAnExplicitArray() async throws {
        let (client, state) = fixture { _, index in
            switch index {
            case 1: return .reply("[]")
            case 2: return .reply(#"["fixture-client"]"#)
            case 3: return .reply("null")
            case 4: return .replyStatus(#"{"error":"not_found"}"#, 404)
            default: return .replyStatus("fixture unauthorized", 401)
            }
        }
        let empty = try await client.fetchConfirmedClientAPIKeys()
        let keyed = try await client.fetchConfirmedClientAPIKeys()
        XCTAssertTrue(empty.isEmpty)
        XCTAssertEqual(keyed, ["fixture-client"])
        for _ in 0..<3 {
            do { _ = try await client.fetchConfirmedClientAPIKeys(); XCTFail("缺失、null 或失败不能授权匿名读取") }
            catch {}
        }
        XCTAssertEqual(state.requestCount, 5)
    }

    @MainActor
    func testKeylessConfirmationRejectsAnotherEndpointAndLateRuntimeReply() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let manager = CLIProxyManager(testingDirectory: directory)
        defer { try? FileManager.default.removeItem(at: directory) }
        let session = UUID(), nextSession = UUID()
        manager.setRuntimeStateForTesting(running: true, sessionID: session)
        let endpoint = try XCTUnwrap(ModelCatalogClient.modelsURL(baseURL: manager.baseURL + "/v1"))
        let gate = LifecycleHTTPResponseGate()
        let started = expectation(description: "同源管理节点收到读取")
        let host = try XCTUnwrap(endpoint.host)
        let state = LifecycleHTTPState { request, index in
            guard request.url?.path == "/v8/management/config/access/api-keys" else { return .replyStatus("wrong path", 404) }
            if index == 1 { return .reply("[]") }
            started.fulfill()
            return .deferred(gate)
        }
        LifecycleHTTPProtocol.register(state, host: host)
        defer { LifecycleHTTPProtocol.remove(host: host) }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [LifecycleHTTPProtocol.self]
        let management = ManagementAPIClient.managementURL(for: manager.baseURL)
        let same = ManagementAPIClient(baseURL: management, authKey: "fixture-management", configuration: configuration)
        let other = ManagementAPIClient(baseURL: "http://fixture.invalid" + ManagementAPIClient.managementPath,
            authKey: "fixture-management", configuration: configuration)
        addTeardownBlock { await same.invalidate(); await other.invalidate() }
        do {
            try await manager.confirmKeylessLocalCatalog(endpoint, session: session, using: other)
            XCTFail("不能使用其它端点的空密钥响应")
        } catch let error as URLError { XCTAssertEqual(error.code, .badURL) }
        let nearby = endpoint.appendingPathComponent("shadow")
        do {
            try await manager.confirmKeylessLocalCatalog(nearby, session: session, using: same)
            XCTFail("相似客户端目录不能接受原端点的密钥确认")
        } catch is CancellationError {}
        XCTAssertEqual(state.requestCount, 0)
        try await manager.confirmKeylessLocalCatalog(endpoint, session: session, using: same)
        let late = Task { try await manager.confirmKeylessLocalCatalog(endpoint, session: session, using: same) }
        await fulfillment(of: [started], timeout: 2)
        manager.setRuntimeStateForTesting(running: true, sessionID: nextSession)
        gate.release(.reply("[]"))
        do { try await late.value; XCTFail("同端口的新代理会话不能继承旧会话的空密钥确认") }
        catch is CancellationError {}
        XCTAssertEqual(state.requests.map(\.authorization), ["Bearer fixture-management", "Bearer fixture-management"])
    }

    func testConfirmedKeylessTransportOmitsAuthorizationAndRejectsOtherEndpoints() async throws {
        let host = "127.0.0.1"
        let state = LifecycleHTTPState { request, _ in
            guard request.url?.path == "/v1/models" else { return .replyStatus("wrong route", 404) }
            return .reply(#"{"data":[]}"#)
        }
        LifecycleHTTPProtocol.register(state, host: host)
        defer { LifecycleHTTPProtocol.remove(host: host) }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [LifecycleHTTPProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let endpoint = try XCTUnwrap(URL(string: "http://127.0.0.1:8317/v1/models"))
        let (body, _) = try await ModelCatalogClient.fetchConfirmedKeylessLocalCPA(url: endpoint, session: session)
        XCTAssertTrue(try ModelCatalog.parse(body).isEmpty)
        _ = try await ModelCatalogClient.fetch(url: endpoint, apiKey: "fixture-client", session: session)
        for invalid in ["https://fixture.invalid/v1/models", "http://127.0.0.1:8317/v8/management/config",
                        "http://127.0.0.1:8317/v1/models?external=1"] {
            do {
                _ = try await ModelCatalogClient.fetchConfirmedKeylessLocalCPA(url: XCTUnwrap(URL(string: invalid)), session: session)
                XCTFail("非本机标准目录端点不能接受无密钥证明")
            } catch let error as URLError { XCTAssertEqual(error.code, .badURL) }
        }
        XCTAssertEqual(state.requests.map(\.authorization), [nil, "Bearer fixture-client"])
    }

    func testNewSettingsAndWeightUseV8ValuesWithoutRewritingCredentials() async throws {
        let (client, state) = fixture { request, _ in
            if request.httpMethod == "GET" { return .reply(#"{"files":[{"id":"fixture.json","name":"fixture.json","weight":0}]}"#) }
            return .reply(#"{"status":"ok","config-version":8}"#)
        }
        let routing = try await client.fetchAuthFileRouting(name: "fixture.json")
        XCTAssertEqual(routing.weight, 0)
        try await client.setAuthFileRouting(name: "fixture.json", weight: -1, priority: routing.priority)
        try await client.setRoutingStrategy("weighted-round-robin")
        try await client.setSessionAffinity(false)
        var draft = CPAAdvancedSettingsDraft()
        draft.maxRetryCredentials = "3"; draft.keepaliveSeconds = "15"; draft.bootstrapRetries = "2"
        try await client.patchV8Config(XCTUnwrap(draft.patch(comparedTo: .init(), scope: .requests)))
        XCTAssertEqual(state.requests.map { $0.url.path }, [
            "/v8/management/credentials", "/v8/management/credentials/fields",
            "/v8/management/config/routing/strategy", "/v8/management/config/routing/session-affinity",
            "/v8/management/config"
        ])
        let body = try XCTUnwrap(try json(state.requests[1]) as? [String: Any])
        XCTAssertEqual(Set(body.keys), ["name", "weight", "priority"])
        XCTAssertEqual(body["weight"] as? Int, -1)
        XCTAssertEqual(state.requests[1].method, "PATCH")
        XCTAssertEqual(try json(state.requests[2]) as? String, "weighted-round-robin")
        XCTAssertEqual(try json(state.requests[3]) as? Bool, false)
    }

    func testWeightReadCannotUseAnotherCredentialAndFailedSaveIsNotSuccess() async throws {
        let (client, state) = fixture { request, _ in
            request.httpMethod == "GET" ? .reply(#"{"files":[{"name":"another.json","weight":9}]}"#)
                : .reply(#"{"status":"error"}"#)
        }
        do { _ = try await client.fetchAuthFileRouting(name: "fixture+tag&key.json"); XCTFail("不能借用其他账号权重") }
        catch APIError.invalidResponse {}
        let query = URLComponents(url: state.requests[0].url, resolvingAgainstBaseURL: false)?.queryItems?.first?.value
        XCTAssertEqual(query, "fixture+tag&key.json")
        do { try await client.setAuthFileRouting(name: "fixture.json", weight: 4, priority: 0); XCTFail("失败确认不能标记为成功") }
        catch APIError.invalidResponse {}
        let count = state.requestCount
        do { try await client.setAuthFileRouting(name: "fixture.json", weight: 1_000_001, priority: 0); XCTFail("超出权重上限") }
        catch CPASettingsValidationError.invalidWeight {}
        XCTAssertEqual(state.requestCount, count, "本地校验失败不得发送请求")
    }

    func testProviderWriteUsesExactByteETagAndDoesNotRetryOrExposeConflictBody() async throws {
        let source = Data("abc".utf8)
        let etag = "\"ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad\""
        let (client, state) = fixture { request, _ in
            guard request.httpMethod == "PATCH", request.url?.path == "/v8/management/config",
                  request.value(forHTTPHeaderField: "If-Match") == etag else { return .replyStatus("{}", 400) }
            return .replyStatus(#"{"message":"fixture-sensitive-diagnostic"}"#, 412)
        }
        do {
            _ = try await client.patchV8ProviderConfig(Data("{}".utf8), basedOn: source)
            XCTFail("陈旧补丁不能成功或在同一次操作中重试")
        } catch ManagementAPIClient.ProviderConfigError.conflict {
            XCTAssertEqual(state.requestCount, 1)
        }
    }

    func testProviderWriteRequiresNewStrongReceiptAndDoesNotRetryUnclearOrRejectedWrites() async throws {
        let source = Data("previous source".utf8)
        let old = ManagementAPIClient.providerConfigETag(source)
        let new = ManagementAPIClient.providerConfigETag(Data("accepted source".utf8))
        let cases: [(tag: String?, status: Int, hasAcceptedReceipt: Bool)] = [
            (new, 200, true), (nil, 200, false), ("W/" + new, 200, false),
            (old, 200, false), (new, 400, false)
        ]
        for item in cases {
            let host = UUID().uuidString.lowercased() + ".invalid"
            let (client, state) = versionedFixture(tag: item.tag, host: host, baseURL: "https://" + host) { _, _ in
                .replyStatus(#"{"status":"ok","config-version":8}"#, item.status)
            }
            do {
                let receipt = try await client.patchV8ProviderConfig(Data("{}".utf8), basedOn: source)
                XCTAssertTrue(item.hasAcceptedReceipt)
                XCTAssertEqual(receipt, new)
            } catch ManagementAPIClient.ProviderConfigError.rejected {
                XCTAssertEqual(item.status, 400)
            } catch ManagementAPIClient.ProviderConfigError.receiptUnknown {
                XCTAssertEqual(item.status, 200)
                XCTAssertFalse(item.hasAcceptedReceipt)
            }
            XCTAssertEqual(state.requests.map(\.method), ["PATCH"])
        }
    }

    @MainActor
    func testAliasCreateUsesSameResponseETagAndOnePatchIncludingEffort() async throws {
        // 版本号本身不能证明结构已完成 v8 迁移；模拟官方 GET 返回的嵌套映射。
        let projected = "config-version: 8\nserver: {}\nmanagement: {}\noauth: {}\n"
        let tag = ManagementAPIClient.ConfigVersion(rawSource: Data("# raw source".utf8))
        XCTAssertNotEqual(tag, ManagementAPIClient.ConfigVersion(rawSource: Data(projected.utf8)))
        let (client, state) = versionedFixture(tag: tag.etag) { request, _ in
            switch request.url?.path {
            case "/v8/management/config.yaml": return .reply(projected)
            case "/v8/management/config/access/api-keys": return .reply("[]")
            case "/v1/models": return .reply(#"{"data":[{"id":"base-model"}]}"#)
            case "/v8/management/credentials": return .reply(#"{"files":[{"id":"fixture.json","name":"fixture.json","source":"file","provider":"codex","disabled":false}]}"#)
            case "/v8/management/credentials/models":
                XCTAssertEqual(request.url?.query, "name=fixture.json")
                return .reply(#"{"models":[{"id":"base-model"}]}"#)
            case "/v8/management/routing/model-definitions/codex": return .reply(#"{"channel":"codex","models":[{"id":"base-model","reasoning_levels":["high"]}]}"#)
            case "/v8/management/config":
                XCTAssertEqual(request.value(forHTTPHeaderField: "If-Match"), tag.etag)
                return .reply(#"{"status":"ok","config-version":8}"#)
            default: return .fail(.unsupportedURL)
            }
        }
        let service = CPAModelAliasService(client: client, isCurrent: { true })
        let before = try await service.load()
        let version = try XCTUnwrap(before.revision)
        let result = try await service.create(source: XCTUnwrap(before.sources.first), alias: "base-high",
                                              effort: "high", expectedRevision: version)
        XCTAssertEqual(result.alias, "base-high")
        let writes = state.requests.filter { $0.method != "GET" }
        XCTAssertEqual(writes.map(\.method), ["PATCH"])
        XCTAssertEqual(state.requests.filter { $0.url.path.hasSuffix("/config.yaml") }.count, 2, "加载和提交各读取一次版本")
        let body = try XCTUnwrap(json(XCTUnwrap(writes.first)) as? [String: Any])
        let oauth = (body["oauth"] as? [String: Any])?["model-alias"] as? [String: [[String: Any]]]
        XCTAssertEqual(oauth?["codex"]?.first?["alias"] as? String, "base-high")
        let rules = ((body["requests"] as? [String: Any])?["payload"] as? [String: [[String: Any]]])?["override"]
        XCTAssertEqual((rules?.first?["params"] as? [String: String])?["reasoning.effort"], "high")
    }

    @MainActor
    func testAliasSourcesUseCredentialRegistrationBeforeStaticMetadata() async throws {
        let yaml = """
        config-version: 8
        server: {}
        management: {}
        api-keys:
          openai-compatibility:
            - name: Fixture API
              models: [{name: api-only, alias: api-only}, {name: shared, alias: shared}]
        """
        for offline in [false, true] {
            let (client, state) = versionedFixture(tag: nil) { request, _ in
                switch request.url?.path {
                case "/v8/management/config.yaml": return .reply(yaml)
                case "/v8/management/config/access/api-keys": return .reply("[]")
                case "/v1/models": return .reply(#"{"data":[{"id":"api-only"},{"id":"shared"},{"id":"withdrawn"}]}"#)
                case "/v8/management/credentials":
                    if offline { return .replyStatus("{}", 503) }
                    return .reply(#"{"files":[{"id":"active","name":"active","source":"file","provider":"codex"},{"id":"disabled","name":"disabled","source":"file","provider":"codex","disabled":true}]}"#)
                case "/v8/management/credentials/models":
                    XCTAssertEqual(request.url?.query, "name=active")
                    return .reply(#"{"models":[{"id":"shared"}]}"#)
                case "/v8/management/routing/model-definitions/codex":
                    return .reply(#"{"channel":"codex","models":[{"id":"api-only"},{"id":"shared","thinking":{"levels":["high"]}},{"id":"withdrawn"}]}"#)
                default: return .fail(.unsupportedURL)
                }
            }
            let service = CPAModelAliasService(client: client, isCurrent: { true })
            let snapshot = try await service.load()
            let oauth = snapshot.sources.filter { $0.channel == "codex" }
            XCTAssertEqual(oauth.map(\.model), offline ? [] : ["shared"])
            XCTAssertEqual(oauth.first?.levels, offline ? nil : ["high"])
            XCTAssertEqual(snapshot.sources.filter { $0.kind == "openai-compatible" }.map(\.model).sorted(), ["api-only", "shared"])
            XCTAssertEqual(state.requests.filter { $0.url.path.contains("model-definitions") }.count, offline ? 0 : 1)
        }
    }

    @MainActor
    func testAliasDeleteClearsOnlyItsChannelAndPreservesSharedRuleTargets() async throws {
        let tag = ManagementAPIClient.ConfigVersion(rawSource: Data("raw source".utf8))
        for shared in [false, true] {
            let models = shared ? #"[{name: tuned, protocol: codex}, {name: tuned, protocol: openai, future-selector: yes}]"#
                                : #"[{name: tuned, protocol: codex}]"#
            let extra = shared ? "        future-rule: keep\n" : ""
            let yaml = """
            config-version: 8
            server: {}
            management: {}
            oauth:
              model-alias:
                codex: [{name: base, alias: tuned, fork: true}]
                claude: [{name: manual, alias: unrelated, future-alias: keep}]
            requests:
              payload:
                override:
                  - models: \(models)
                    params: {reasoning.effort: high}
            """ + "\n" + extra
            let (client, state) = versionedFixture(tag: tag.etag) { request, _ in
                switch request.url?.path {
                case "/v8/management/config.yaml": return .reply(yaml)
                case "/v8/management/config/access/api-keys": return .reply("[]")
                case "/v1/models": return .reply(#"{"data":[{"id":"tuned"}]}"#)
                case "/v8/management/credentials": return .reply(#"{"files":[]}"#)
                case "/v8/management/config": return .reply(#"{"status":"ok","config-version":8}"#)
                default: return .fail(.unsupportedURL)
                }
            }
            let service = CPAModelAliasService(client: client, isCurrent: { true })
            let before = try await service.load()
            let tuned = try XCTUnwrap(before.aliases.first { $0.alias == "tuned" })
            _ = try await service.delete(tuned, expectedRevision: XCTUnwrap(before.revision))
            let writes = state.requests.filter { $0.method != "GET" }
            XCTAssertEqual(writes.map(\.method), ["PATCH"])
            let body = try XCTUnwrap(json(XCTUnwrap(writes.first)) as? [String: Any])
            let channels = try XCTUnwrap((body["oauth"] as? [String: Any])?["model-alias"] as? [String: [[String: Any]]])
            XCTAssertEqual(Array(channels.keys), ["codex"])
            XCTAssertEqual(channels["codex"]?.count, 0)
            let rules = try XCTUnwrap(((body["requests"] as? [String: Any])?["payload"] as? [String: [[String: Any]]])?["override"])
            if !shared { XCTAssertTrue(rules.isEmpty); continue }
            XCTAssertEqual(rules.first?["future-rule"] as? String, "keep")
            let selectors = try XCTUnwrap(rules.first?["models"] as? [[String: Any]])
            XCTAssertEqual(selectors.count, 1)
            XCTAssertEqual(selectors.first?["protocol"] as? String, "openai")
            XCTAssertNotNil(selectors.first?["future-selector"])
        }
    }

    @MainActor
    func testAliasDeleteSkipsWriteWithoutStrongETagAndNeverRetriesConflictOrUnknownReceipt() async throws {
        let strong = ManagementAPIClient.ConfigVersion(rawSource: Data("raw".utf8))
        let yaml = "config-version: 8\nserver: {}\nmanagement: {}\noauth: {model-alias: {codex: [{name: base, alias: tuned}]}}\n"
        for (tag, code) in [(nil as String?, 200), ("W/" + strong.etag, 200), ("\"not-a-hash\"", 200),
                            (strong.etag, 409), (strong.etag, 412), (strong.etag, 200)] {
            let (client, state) = versionedFixture(tag: tag) { request, _ in
                switch request.url?.path {
                case "/v8/management/config.yaml": return .reply(yaml)
                case "/v8/management/config/access/api-keys": return .reply("[]")
                case "/v1/models": return .reply(#"{"data":[{"id":"tuned"}]}"#)
                case "/v8/management/credentials": return .reply(#"{"files":[]}"#)
                case "/v8/management/config": return .replyStatus(#"{"message":"fixture-sensitive-diagnostic"}"#, code)
                default: return .fail(.unsupportedURL)
                }
            }
            let service = CPAModelAliasService(client: client, isCurrent: { true })
            let before = try await service.load()
            do {
                _ = try await service.delete(XCTUnwrap(before.aliases.first), expectedRevision: strong)
                XCTFail("缺少版本、冲突或丢回执不能当成已接受")
            } catch let error as CPAModelAliasService.ValidationError {
                XCTAssertNotEqual(tag, strong.etag)
                XCTAssertEqual(error.key, "cpaAliases.versionUnavailable")
            } catch let error as ManagementAPIClient.ProviderConfigError {
                XCTAssertEqual(error, code == 200 ? .receiptUnknown : .conflict)
                XCTAssertFalse(error.localizedDescription.contains("fixture-sensitive-diagnostic"))
            }
            XCTAssertEqual(state.requests.filter { $0.method != "GET" }.map(\.method), tag == strong.etag ? ["PATCH"] : [])
        }
    }

    @MainActor
    func testAliasAcceptanceSurvivesFailedAndSupersededCatalogAndPreservesIndependentDraft() async throws {
        let defaultsName = "quotio-alias-catalog-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: defaultsName))
        let temporaryHome = FileManager.default.temporaryDirectory.appendingPathComponent(defaultsName)
        let root = QuotaViewModel(directAuthService: DirectAuthFileService(authDirectory: temporaryHome),
            startsBackgroundServices: false, modeManager: OperatingModeManager(defaults: defaults),
            menuBarSettings: MenuBarSettingsManager(defaults: defaults), refreshSettings: RefreshSettingsManager(defaults: defaults),
            warmupSettings: WarmupSettingsManager(defaults: defaults),
            notificationManager: NotificationManager(testDefaults: defaults, notificationSink: { _ in }))
        let manager = root.proxyManager
        let previousRunning = manager.proxyStatus.running, previousSession = manager.runtimeSessionID
        defer {
            manager.setRuntimeStateForTesting(running: previousRunning, sessionID: previousSession)
            defaults.removePersistentDomain(forName: defaultsName)
            try? FileManager.default.removeItem(at: temporaryHome)
        }
        let setup = AgentSetupViewModel(configurationService: AgentConfigurationService(homeDirectory: temporaryHome),
            fetchModels: { _, _ in XCTFail("不能重读独立端点"); return [] })
        setup.selectedAgent = .codexCLI
        var draft = AgentConfiguration(agent: .codexCLI, proxyURL: "https://independent.invalid/v1", apiKey: "fixture-client")
        draft.codexModel = "saved-slot"
        setup.currentConfiguration = draft
        root.setAgentSetupViewModelForTesting(setup)
        let host = try XCTUnwrap(URL(string: manager.baseURL)?.host)
        let oldVersion = ManagementAPIClient.ConfigVersion(rawSource: Data("before".utf8))
        let newVersion = ManagementAPIClient.ConfigVersion(rawSource: Data("after".utf8))
        for scenario in ["failed", "replaced", "observed"] {
            manager.setRuntimeStateForTesting(running: true, sessionID: UUID())
            let gate = LifecycleHTTPResponseGate()
            let started = XCTestExpectation(description: "\(scenario) 的写后目录读取到达")
            let reads = OSAllocatedUnfairLock(initialState: 0)
            let committed = OSAllocatedUnfairLock(initialState: false)
            let after: LifecycleHTTPState.Response = scenario == "failed"
                ? .replyStatus("fixture-error", 503) : .reply(#"{"data":[]}"#)
            let (client, state) = versionedFixture(tag: oldVersion.etag, nextTag: newVersion.etag, host: host, baseURL: manager.baseURL) { request, _ in
                switch request.url?.path {
                case "/v8/management/config.yaml":
                    let aliases = committed.withLock { $0 } ? "[]" : "[{name: base, alias: tuned}]"
                    return .reply("config-version: 8\nserver: {}\nmanagement: {}\noauth: {model-alias: {codex: \(aliases)}}\n")
                case "/v8/management/config/access/api-keys": return .reply("[]")
                case "/v8/management/credentials": return .reply(#"{"files":[]}"#)
                case "/v8/management/config":
                    committed.withLock { $0 = true }
                    return .reply(#"{"status":"ok","config-version":8}"#)
                case "/v1/models":
                    if !committed.withLock({ $0 }) { return .reply(#"{"data":[{"id":"tuned"}]}"#) }
                    let i = reads.withLock { $0 += 1; return $0 }
                    if i == 1 {
                        started.fulfill()
                        return .deferred(gate)
                    }
                    return after
                default: return .fail(.unsupportedURL)
                }
            }
            root.setAuthImportClientForTesting(client)
            await root.refreshDashboardModels()
            XCTAssertEqual(root.modelCatalog.entries.map(\.id), ["tuned"])
            let store = CPAModelAliasesViewModel()
            await store.load(host: root)
            let entry = try XCTUnwrap(store.aliases.first)
            let deletion = Task { await store.delete(entry) }
            await fulfillment(of: [started], timeout: 2)
            XCTAssertEqual(store.status, .acceptedPending, "运行读取返回前必须已显示接受")
            XCTAssertTrue(root.modelCatalog.entries.isEmpty, "回执后应立即废弃共享目录中的旧 ID")
            if scenario == "observed" {
                let concurrent = root.invalidateModelsAfterCPAAccountChange(source: root.refreshContext())
                XCTAssertEqual(concurrent?.refreshVisibleCatalog, true, "原目录已清空时，并发回执仍需安排刷新")
                // 第二次回执废弃前一轮刷新令牌，按生产调用顺序由新令牌读取并提交共享目录。
                await root.refreshModelsAfterCPAAccountChange(concurrent)
                XCTAssertTrue(root.modelCatalog.isEmptyLiveResult)
            }
            if scenario == "replaced" { manager.setRuntimeStateForTesting(running: true, sessionID: UUID()) }
            gate.release(after)
            await deletion.value
            XCTAssertEqual(store.status, scenario == "observed" ? .observed : .acceptedPending)
            XCTAssertEqual(setup.currentConfiguration?.codexModel, "saved-slot")
            XCTAssertEqual(state.requests.filter { $0.method != "GET" }.map(\.method), ["PATCH"])
            XCTAssertEqual(root.modelCatalog.isEmptyLiveResult, scenario == "observed")
            XCTAssertEqual(root.modelCatalog.lastFetchFailed, scenario == "failed")
            if scenario == "failed" { XCTAssertEqual(store.errorMessage, "cpaAliases.catalogUnavailable".localized()) }
        }
    }

    func testCatalogFailsClosedBeforeBusinessRequestForInvalidKeysOrIndependentEndpoint() async throws {
        let (unbound, foreign) = fixture { _, _ in .reply("[]") }
        do { _ = try await unbound.fetchCurrentLocalModelCatalog { true }; XCTFail("独立端点不能借用本机目录读取") }
        catch APIError.invalidURL { }
        XCTAssertEqual(foreign.requestCount, 0)
        let bad: [(String, Int)] = [("null", 200), ("{}", 200), ("[]", 202), (#"{"error":"not_found"}"#, 404),
                                   (#"["valid"," "]"#, 200), (#"[""]"#, 200), (#"[false]"#, 200)]
        for (body, code) in bad {
            let (client, state) = fixture(local: true) { _, _ in .replyStatus(body, code) }
            do { _ = try await client.fetchCurrentLocalModelCatalog { true }; XCTFail("无效节点不能自动降级") }
            catch { }
            XCTAssertEqual(state.requests.map { $0.url.path }, ["/v8/management/config/access/api-keys"])
        }
        let (empty, state) = fixture(local: true) { request, _ in
            .reply(request.url?.path == "/v1/models" ? #"{"data":[]}"# : "[]")
        }
        let result = try await empty.fetchCurrentLocalModelCatalog { true }
        XCTAssertTrue(result.isEmpty, "成功的空目录是有效结果")
        XCTAssertEqual(state.requestCount, 2)
        XCTAssertNil(state.requests.last?.authorization)
    }

    func testConfigurationWritesUseRawValuesAndDeleteInsteadOfNull() async throws {
        let (client, state) = fixture { _, _ in .reply(#"{"status":"ok","config-version":8}"#) }
        try await client.setDebug(true)
        try await client.setLoggingToFile(false)
        try await client.setRequestLog(true)
        try await client.setUsageStatisticsEnabled(true)
        try await client.setRoutingStrategy("fill-first")
        try await client.setProxyURL("socks5://127.0.0.1:1080")
        try await client.setRequestRetry(0)
        try await client.setMaxRetryInterval(12)
        try await client.deleteProxyURL()
        let paths = state.requests.map { $0.url.path.replacingOccurrences(of: "/v8/management/config/", with: "") }
        XCTAssertEqual(paths, ["observability/logs/debug", "observability/logs/logging-to-file", "observability/logs/request-log",
            "observability/usage/usage-statistics-enabled", "routing/strategy", "requests/proxy-url", "routing/retry/request-retry",
            "routing/retry/max-retry-interval", "requests/proxy-url"])
        XCTAssertEqual(try json(state.requests[0]) as? Bool, true)
        XCTAssertEqual(try json(state.requests[1]) as? Bool, false)
        XCTAssertEqual(try json(state.requests[4]) as? String, "fill-first")
        XCTAssertEqual(try json(state.requests[6]) as? Int, 0)
        XCTAssertFalse(String(decoding: try XCTUnwrap(state.requests[5].body), as: UTF8.self).contains(#"\/"#))
        XCTAssertEqual(state.requests.last?.method, "DELETE"); XCTAssertNil(state.requests.last?.body)
        XCTAssertTrue(state.requests.dropLast().allSatisfy { $0.method == "PUT" })
    }

    func testClientKeyEditsReplaceOnlyTheAccessList() async throws {
        let tag = ManagementAPIClient.ConfigVersion(rawSource: Data("fixture".utf8)).etag
        let (client, state) = fixture { request, _ in
            if request.httpMethod == "GET" { return .replyWithHeaders(#"["one/a+b&c","two"]"#, ["ETag": tag]) }
            XCTAssertEqual(request.value(forHTTPHeaderField: "If-Match"), tag)
            return .replyWithHeaders(#"{"status":"ok","config-version":8}"#, ["ETag": tag])
        }
        try await client.addAPIKey("three")
        try await client.updateAPIKey(old: "one/a+b&c", new: "updated")
        try await client.deleteAPIKey(value: "one/a+b&c")
        try await client.deleteAPIKey(value: "two")
        let writes = state.requests.filter { $0.method == "PUT" }
        XCTAssertEqual(try writes.map { try json($0) as? [String] }, [
            ["one/a+b&c", "two", "three"], ["updated", "two"], ["two"], ["one/a+b&c"]
        ])
        XCTAssertTrue(state.requests.allSatisfy { $0.url.path == "/v8/management/config/access/api-keys" })
        do { try await client.deleteAPIKey(value: "missing"); XCTFail("无效密钥不得发出写入") }
        catch APIError.invalidResponse { }
        XCTAssertEqual(state.requests.filter { $0.method == "PUT" }.count, 4)
    }

    func testClientKeyEditRefusesMissingVersionAndNeverReplaysConflict() async throws {
        let tag = ManagementAPIClient.ConfigVersion(rawSource: Data("read-version".utf8)).etag
        for missing in [false, true] {
            let (client, state) = fixture { request, _ in
                if request.httpMethod == "GET" {
                    return missing ? .reply(#"["original"]"#) : .replyWithHeaders(#"["original"]"#, ["ETag": tag])
                }
                XCTAssertEqual(request.value(forHTTPHeaderField: "If-Match"), tag)
                return .replyStatus(#"{"error":"precondition_failed"}"#, 412)
            }
            do { try await client.addAPIKey("new"); XCTFail("旧版或冲突都不能报告保存成功") }
            catch APIError.invalidResponse { XCTAssertTrue(missing) }
            catch ManagementAPIClient.ProviderConfigError.conflict { XCTAssertFalse(missing) }
            XCTAssertEqual(state.requests.map(\.method), missing ? ["GET"] : ["GET", "PUT"])
        }
    }

    func testMissingClientKeyNodeReadsAndPreservesConcurrentRootValue() async throws {
        let tag = ManagementAPIClient.ConfigVersion(rawSource: Data("root-version".utf8)).etag
        let accessPath = "/v8/management/config/access/api-keys"
        let rootPath = "/v8/management/config"
        let (client, state) = fixture { request, _ in
            if request.httpMethod == "GET" {
                if request.url?.path == accessPath { return .replyStatus(#"{"error":"not_found"}"#, 404) }
                return .replyWithHeaders(#"{"config-version":8,"access":{"api-keys":["outside"]}}"#, ["ETag": tag])
            }
            XCTAssertEqual(request.value(forHTTPHeaderField: "If-Match"), tag)
            return .replyWithHeaders(#"{"status":"ok","config-version":8}"#, ["ETag": tag])
        }
        try await client.addAPIKey("new")
        XCTAssertEqual(state.requests.map(\.url.path), [accessPath, rootPath, accessPath])
        XCTAssertEqual(try json(XCTUnwrap(state.requests.last)) as? [String], ["outside", "new"])
    }

    func testTunnelOnlyChangesRemoteManagementWithVerifiedConditionalWrite() async throws {
        let tag = ManagementAPIClient.ConfigVersion(rawSource: Data("management-version".utf8)).etag
        for wasEnabled in [false, true] {
            let (client, state) = fixture { request, _ in
                if request.httpMethod == "GET" {
                    return .replyWithHeaders(wasEnabled
                        ? #"{"config-version":8,"management":{"allow-remote":true}}"#
                        : #"{"config-version":8,"management":{"allow-remote":false}}"#, ["ETag": tag])
                }
                XCTAssertEqual(request.value(forHTTPHeaderField: "If-Match"), tag)
                return .replyWithHeaders(#"{"status":"ok","config-version":8}"#, ["ETag": tag])
            }
            let changed = try await client.setManagementAllowRemote(true)
            XCTAssertEqual(changed, !wasEnabled)
            XCTAssertEqual(state.requests.map(\.url.path), wasEnabled
                ? ["/v8/management/config"] : ["/v8/management/config", "/v8/management/config/management/allow-remote"])
            if !wasEnabled { XCTAssertEqual(try json(XCTUnwrap(state.requests.last)) as? Bool, true) }
        }
    }

    func testOAuthProviderAndOpaqueStateQueriesUseUnifiedRoutes() async throws {
        // 成功夹具包含已注册的插件提供商，不能据此宣称 Qwen/iFlow 是 CPA 8 的内置能力。
        let (client, state) = fixture { _, _ in .reply(#"{"status":"ok","url":"https://example.invalid/login","state":"fixture"}"#) }
        for provider in [AIProvider.claude, .codex, .qwen, .iflow, .antigravity] { _ = try await client.getOAuthURL(for: provider) }
        _ = try await client.pollOAuthStatus(state: "state+opaque&next=wrong")
        XCTAssertEqual(state.requests.prefix(5).map { $0.url.path }, Array(repeating: "/v8/management/oauth/auth-url", count: 5))
        XCTAssertEqual(state.requests.prefix(5).map {
            URLComponents(url: $0.url, resolvingAgainstBaseURL: false)?.queryItems?.first?.value
        }, ["claude", "codex", "qwen", "iflow", "antigravity"])
        XCTAssertEqual(state.requests.last?.url.path, "/v8/management/oauth/status")
        XCTAssertEqual(URLComponents(url: state.requests.last!.url, resolvingAgainstBaseURL: false)?.queryItems?.first?.value, "state+opaque&next=wrong")
        XCTAssertTrue(state.requests.last!.url.absoluteString.contains("%2B"))
    }

    func testDeviceFlowFieldsAndGrokDevinRoutesUseRealV8JSON() async throws {
        let (client, state) = fixture { _, _ in
            .reply(#"{"status":"ok","url":"https://example.invalid/device","state":"fixture","flow":"device","user_code":"WXYZ-5678","expires_in":1800}"#)
        }
        for provider in [AIProvider.grok, .devin] {
            let response = try await client.getOAuthURL(for: provider)
            XCTAssertEqual(response.flow, "device")
            XCTAssertEqual(response.userCode, "WXYZ-5678")
            XCTAssertEqual(response.expiresIn, 1800)
        }
        let queries = state.requests.map { URLComponents(url: $0.url, resolvingAgainstBaseURL: false)?.queryItems ?? [] }
        XCTAssertEqual(queries.map { $0.first { $0.name == "provider" }?.value }, ["xai", "devin"])
        XCTAssertTrue(queries.allSatisfy { $0.contains(URLQueryItem(name: "is_webui", value: "true")) })
        XCTAssertTrue(state.requests.allSatisfy { $0.url.path == "/v8/management/oauth/auth-url" })
        let legacy = try JSONDecoder().decode(OAuthURLResponse.self, from: Data(#"{"status":"ok","url":"https://example.invalid/login","state":"legacy"}"#.utf8))
        XCTAssertNil(legacy.flow)
        XCTAssertNil(legacy.expiresIn)
    }

    func testManualCallbackPostPreservesProviderAndOpaqueParameters() async throws {
        let (client, state) = fixture { _, _ in .reply(#"{"status":"ok"}"#) }
        let redirect = try XCTUnwrap(ManagementAPIClient.resolveCallbackURL(provider: .devin,
            input: "code: A+B/C==", state: "opaque+state", defaultPort: 9000))
        try await client.submitOAuthCallback(provider: .devin, redirectURL: redirect)
        let record = try XCTUnwrap(state.requests.first)
        XCTAssertEqual(record.method, "POST")
        XCTAssertEqual(record.url.path, "/v8/management/oauth/callback")
        let body = try XCTUnwrap(try json(record) as? [String: String])
        XCTAssertEqual(body["provider"], "devin")
        XCTAssertEqual(body["redirect_url"], redirect)
        XCTAssertTrue(redirect.contains("%2B"))
        XCTAssertEqual(state.requestCount, 1)
    }

    func testUnregisteredOAuthPluginHasAnActionableErrorWithoutLegacyFallback() async {
        let (client, state) = fixture { _, _ in .replyStatus(#"{"error":"provider_not_found"}"#, 404) }
        for provider in [AIProvider.qwen, .iflow, .claude] {
            do { _ = try await client.getOAuthURL(for: provider); XCTFail("未注册提供商不能假装授权成功") }
            catch APIError.oauthUnavailable(let missing) { XCTAssertEqual(missing, provider) }
            catch { XCTFail("应保留提供商不可用原因：\(error)") }
        }
        XCTAssertEqual(state.requestCount, 3)
        XCTAssertTrue(AIProvider.qwen.requiresCPA8OAuthPlugin)
        XCTAssertTrue(AIProvider.iflow.requiresCPA8OAuthPlugin)
        XCTAssertFalse(AIProvider.claude.requiresCPA8OAuthPlugin)
    }

    func testOAuthCancellationUsesDeleteWithAnEncodedOpaqueState() async throws {
        let (client, state) = fixture { _, _ in .reply(#"{"status":"ok","cancelled":true}"#) }
        let cancelled = try await client.cancelOAuthSession(state: "fixture+state&next=wrong")
        XCTAssertTrue(cancelled)
        XCTAssertEqual(state.requests.first?.method, "DELETE")
        XCTAssertEqual(state.requests.first?.url.path, "/v8/management/oauth/session")
        XCTAssertEqual(URLComponents(url: state.requests.first!.url, resolvingAgainstBaseURL: false)?.queryItems?.first?.value, "fixture+state&next=wrong")
    }

    func testVertexImportUsesMultipartFileInsteadOfLegacyRawJSON() async throws {
        let (client, state) = fixture { _, _ in .reply(#"{"status":"ok"}"#) }
        let content = Data(#"{"type":"service_account","project_id":"fixture-project"}"#.utf8)
        try await client.uploadVertexServiceAccount(data: content)
        let record = try XCTUnwrap(state.requests.first)
        XCTAssertEqual(record.url.path, "/v8/management/oauth/import")
        XCTAssertEqual(record.url.query, "provider=vertex")
        XCTAssertTrue(record.contentType?.hasPrefix("multipart/form-data; boundary=QuotioVertex-") == true)
        let body = String(decoding: try XCTUnwrap(record.body), as: UTF8.self)
        XCTAssertTrue(body.contains("name=\"file\"; filename=\"service-account.json\""))
        XCTAssertTrue(body.contains(String(decoding: content, as: UTF8.self)))
    }

    func testLogsUsageModelsAndUpstreamCallUseOperationGroups() async throws {
        let (client, state) = fixture { request, _ in
            if request.httpMethod == "DELETE" { return .reply(#"{"success":true}"#) }
            if request.url?.path.hasSuffix("/usage/queue") == true { return .reply("[]") }
            if request.url?.path.hasSuffix("/api-call") == true { return .reply(#"{"status_code":200,"header":{},"body":"{}"}"#) }
            if request.url?.path.hasSuffix("/latest-version") == true { return .reply(#"{"latest-version":"v8.0.28"}"#) }
            if request.url?.path.contains("/model-definitions/") == true { return .reply(#"{"channel":"codex","models":[]}"#) }
            return .reply(#"{"lines":[],"next-cursor":"opaque"}"#)
        }
        _ = try await client.fetchLogs(cursor: "cursor+opaque&next=wrong")
        try await client.clearLogs()
        _ = try await client.fetchUsageQueue(count: 999)
        _ = try await client.fetchModelAliasDefinitions(channel: "codex")
        _ = try await client.apiCall(.init(authIndex: "fixture-auth", method: "GET", url: "https://example.invalid/quota", header: ["Authorization": "Bearer $TOKEN$"], data: nil))
        _ = try await client.fetchLatestVersion()
        XCTAssertEqual(state.requests.map { $0.url.path }, ["/v8/management/observability/logs", "/v8/management/observability/logs",
            "/v8/management/observability/usage/queue", "/v8/management/routing/model-definitions/codex",
            "/v8/management/requests/api-call", "/v8/management/server/latest-version"])
        XCTAssertEqual(state.requests[2].url.query, "count=500")
        let query = URLComponents(url: state.requests[0].url, resolvingAgainstBaseURL: false)?.queryItems
        XCTAssertEqual(query?.first(where: { $0.name == "cursor" })?.value, "cursor+opaque&next=wrong")
        let call = try XCTUnwrap(try json(state.requests[4]) as? [String: Any])
        XCTAssertEqual(call["auth_index"] as? String, "fixture-auth")
        XCTAssertEqual((call["header"] as? [String: String])?["Authorization"], "Bearer $TOKEN$")
    }

    func testCatalogUsesClientCredentialAndKeepsTheV1BusinessProtocol() async throws {
        let (client, state) = fixture(local: true) { request, _ in
            request.url?.path == "/v1/models" ? .reply(#"{"data":[{"id":"opaque-model"}]}"#) : .reply(#"["fixture-client"]"#)
        }
        let models = try await client.fetchCurrentLocalModelCatalog(isCurrent: { true })
        XCTAssertEqual(models.map(\.id), ["opaque-model"])
        XCTAssertEqual(state.requests.map { $0.url.path }, ["/v8/management/config/access/api-keys", "/v1/models"])
        XCTAssertEqual(state.requests.map(\.authorization), ["Bearer fixture-management", "Bearer fixture-client"])
    }

    func testMissingConfigNodeUsesDefaultButUnavailableAPIAndWrongTypeDoNot() async throws {
        let (missing, _) = fixture { _, _ in .replyStatus(#"{"error":"not_found"}"#, 404) }
        let enabled = try await missing.getDebug()
        XCTAssertFalse(enabled)
        let retry = try await missing.getRequestRetry(), interval = try await missing.getMaxRetryInterval()
        XCTAssertEqual(retry, 0); XCTAssertEqual(interval, 0)
        let (unavailable, state) = fixture { _, _ in .replyStatus("404 page not found", 404) }
        do { _ = try await unavailable.getDebug(); XCTFail("接口缺失不能当成默认关闭") }
        catch APIError.httpError(404) { }
        XCTAssertEqual(state.requestCount, 1)
        let (invalid, _) = fixture { _, _ in .reply(#"{"value":true}"#) }
        do { _ = try await invalid.getDebug(); XCTFail("旧包装对象必须拒绝解码") }
        catch is DecodingError { }
    }

    func testExplicitNullNodesUseEffectiveDefaultsWithoutTreatingNullAsDeletion() async throws {
        let (client, state) = fixture { _, _ in .reply("null") }
        let debug = try await client.getDebug(), keys = try await client.fetchAPIKeys()
        let retry = try await client.getRequestRetry(), interval = try await client.getMaxRetryInterval()
        let strategy = try await client.getRoutingStrategy()
        XCTAssertFalse(debug); XCTAssertTrue(keys.isEmpty)
        XCTAssertEqual(retry, 0); XCTAssertEqual(interval, 0); XCTAssertEqual(strategy, "round-robin")
        XCTAssertTrue(state.requests.allSatisfy { $0.method == "GET" }, "读取 null 不能修改或删除已保存节点")
    }

    func testSideEffectRequestsAreNotRetriedAfterTransportFailure() async {
        let (client, state) = fixture { _, _ in .fail(.networkConnectionLost) }
        let operations: [() async throws -> Void] = [
            { try await client.setDebug(true) },
            { _ = try await client.getOAuthURL(for: .claude) },
            { try await client.deleteAuthFile(name: "fixture.json") },
            { _ = try await client.apiCall(.init(authIndex: "fixture", method: "POST", url: "https://example.invalid", header: nil, data: nil)) }
        ]
        for operation in operations {
            do { try await operation(); XCTFail("网络故障应返回调用方") }
            catch { }
        }
        XCTAssertEqual(state.requestCount, 4, "写入、OAuth 会话和上游调用均只能执行一次")
    }

    func testNodeWriteValidationKeepsHTTPStatusAndReason() async {
        let (client, _) = fixture { _, _ in .replyStatus(#"{"error":"invalid_config","message":"routing.strategy: invalid strategy"}"#, 422) }
        do { try await client.setRoutingStrategy("invalid"); XCTFail("非法配置应失败") }
        catch APIError.configRejected(let status, let reason) {
            XCTAssertEqual(status, 422); XCTAssertTrue(reason.contains("routing.strategy"))
        } catch { XCTFail("丢失 v8 校验信息：\(error)") }
    }

    func testConfigurationWritesRequireTheOfficialV8Confirmation() async throws {
        let (valid, state) = fixture { _, _ in .reply(#"{"status":"ok","config-version":8}"#) }
        try await valid.migrateLegacyConfigToV8()
        try await valid.patchV8Config(Data(#"{"routing":{"strategy":"fill-first"}}"#.utf8))
        try await valid.putV8Config(path: ["requests", "payload", "override"], body: Data("[]".utf8))
        let version = ManagementAPIClient.ConfigVersion(rawSource: Data("raw".utf8))
        let receipt = try await valid.patchV8Config(Data("{}".utf8), ifMatch: version)
        XCTAssertNil(receipt, "合法接受回执缺 ETag 仍被接受，但不能确认运行态")
        XCTAssertEqual(state.requests.map { $0.url.path }, ["/v8/management/config", "/v8/management/config",
            "/v8/management/config/requests/payload/override", "/v8/management/config"])
        for response in [#"{"status":"ok","config-version":7}"#, #"{"status":"error","config-version":8}"#, "{}"] {
            let (invalid, attempts) = fixture { _, _ in .reply(response) }
            do { try await invalid.setDebug(true); XCTFail("不完整或非 v8 确认不能当成保存成功") }
            catch { }
            XCTAssertEqual(attempts.requestCount, 1)
        }
    }

    func testClearingAnAlreadyAbsentProxyIsIdempotentButOther404StillFails() async throws {
        let (missing, state) = fixture { _, _ in .replyStatus(#"{"error":"not_found"}"#, 404) }
        try await missing.deleteProxyURL()
        try await missing.deleteProxyURL()
        XCTAssertEqual(state.requestCount, 2)
        let (unavailable, _) = fixture { _, _ in .replyStatus("404 page not found", 404) }
        do { try await unavailable.deleteProxyURL(); XCTFail("管理 API 不可用不能视为清空成功") }
        catch APIError.httpError(404) { }
    }

    func testConcurrentClientKeyEditIsRejectedAndCancellationReleasesTheGuard() async throws {
        let started = expectation(description: "首个密钥修改正在等待读取")
        let tag = ManagementAPIClient.ConfigVersion(rawSource: Data("fixture".utf8)).etag
        let (client, state) = fixture { request, count in
            if count == 1 { started.fulfill(); return .hold }
            return request.httpMethod == "GET" ? .replyWithHeaders(#"["one"]"#, ["ETag": tag])
                : .replyWithHeaders(#"{"status":"ok","config-version":8}"#, ["ETag": tag])
        }
        let pending = Task { try await client.addAPIKey("first") }
        await fulfillment(of: [started], timeout: 3)
        do { try await client.addAPIKey("second"); XCTFail("并发读后写会覆盖第一份列表") }
        catch APIError.operationInProgress { }
        XCTAssertEqual(state.requestCount, 1)
        pending.cancel()
        do { try await pending.value; XCTFail("挂起请求应可取消") } catch is CancellationError { }
        try await client.addAPIKey("after-cancel")
        XCTAssertEqual(try json(XCTUnwrap(state.requests.last)) as? [String], ["one", "after-cancel"])
    }

    func testOldManagementRootsAreRejectedWithoutSendingCredentials() async throws {
        let host = UUID().uuidString.lowercased() + ".invalid"
        let state = LifecycleHTTPState { _, _ in .reply("true") }
        LifecycleHTTPProtocol.register(state, host: host)
        defer { LifecycleHTTPProtocol.remove(host: host) }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [LifecycleHTTPProtocol.self]
        let client = ManagementAPIClient(baseURL: "https://" + host + "/v0/management", authKey: "fixture", configuration: config)
        do { _ = try await client.getDebug(); XCTFail("不得继续使用旧管理根") } catch APIError.invalidURL { }
        do { _ = try await client.fetchUsageQueue(); XCTFail("队列也必须拒绝旧管理根") } catch APIError.invalidURL { }
        XCTAssertEqual(state.requestCount, 0)
        await client.invalidate()
    }

    func testFullConfigUsesV8NestedValuesWithoutLosingFalseOrZero() throws {
        let data = Data(#"{"observability":{"logs":{"debug":false,"logging-to-file":true,"request-log":false}},"requests":{"proxy-url":"direct"},"routing":{"strategy":"fill-first","retry":{"request-retry":0,"max-retry-interval":12}},"debug":true,"request-retry":7}"#.utf8)
        let value = try JSONDecoder().decode(ProxyConfig.self, from: data)
        XCTAssertEqual(value.debug, false); XCTAssertEqual(value.loggingToFile, true); XCTAssertEqual(value.requestLog, false)
        XCTAssertEqual(value.proxyURL, "direct"); XCTAssertEqual(value.routingStrategy, "fill-first")
        XCTAssertEqual(value.requestRetry, 0); XCTAssertEqual(value.maxRetryInterval, 12)
    }

    func testConfigReadAndHealthRejectSuccessfulHTTPWithAnInvalidVersion() async throws {
        let (valid, _) = fixture { _, _ in .reply(#"{"config-version":8,"observability":{"logs":{"debug":false}}}"#) }
        let config = try await valid.fetchConfig()
        XCTAssertEqual(config.debug, false)
        let healthy = await valid.checkProxyResponding()
        XCTAssertTrue(healthy)
        for body in ["{}", #"{"config-version":7}"#, "<html>different service</html>"] {
            let (invalid, _) = fixture { _, _ in .reply(body) }
            do { _ = try await invalid.fetchConfig(); XCTFail("必须读取到 v8 配置标记") } catch APIError.invalidResponse { }
            let healthy = await invalid.checkProxyResponding()
            XCTAssertFalse(healthy)
            XCTAssertFalse(ManagementAPIClient.isV8Configuration(Data(body.utf8)))
        }
    }

    func testCredentialAndLogMutationsValidateTheirOwnSuccessContract() async {
        let (invalid, state) = fixture { _, _ in .reply(#"{"status":"error","success":false}"#) }
        let operations: [() async throws -> Void] = [
            { try await invalid.deleteAuthFile(name: "fixture.json") },
            { try await invalid.setAuthFileDisabled(name: "fixture.json", disabled: true) },
            { try await invalid.clearLogs() }
        ]
        for operation in operations {
            do { try await operation(); XCTFail("HTTP 200 不能覆盖明确失败的运维确认") }
            catch APIError.invalidResponse { }
            catch { XCTFail("应报告无效确认：\(error)") }
        }
        XCTAssertEqual(state.requestCount, 3)
    }

    func testRedirectsCannotForwardKeysAcrossOriginsOrDowngradeTLS() {
        let origin = URL(string: "https://localhost/v8/management/config")
        XCTAssertTrue(ManagementAPIClient.allowsRedirect(from: origin, to: URL(string: "https://LOCALHOST:443/v8/management/config/")))
        for target in ["http://localhost/v8/management/config", "https://localhost:8317/config", "https://example.invalid/config", "file:///tmp/config"] {
            XCTAssertFalse(ManagementAPIClient.allowsRedirect(from: origin, to: URL(string: target)))
        }
        XCTAssertFalse(ManagementAPIClient.allowsRedirect(from: nil, to: origin))
    }

    func testDebugLoggingSavesAllThreeFieldsInOneV8Patch() async throws {
        let (client, state) = fixture { _, _ in .reply(#"{"status":"ok","config-version":8}"#) }
        try await client.setDebugLogging(true)
        try await client.setDebugLogging(false)
        XCTAssertEqual(state.requests.count, 2, "每次切换只允许一次写入，避免三个字段部分成功")
        for (index, enabled) in [true, false].enumerated() {
            let record = state.requests[index]
            XCTAssertEqual(record.url.path, "/v8/management/config")
            XCTAssertEqual(record.method, "PATCH")
            let root = try XCTUnwrap(try json(record) as? [String: [String: [String: Bool]]])
            XCTAssertEqual(root, ["observability": ["logs": ["debug": enabled, "logging-to-file": enabled, "request-log": enabled]]])
        }
    }

    func testRejectedDebugPatchIsNotSplitRetriedOrReportedAsSuccess() async {
        let (client, state) = fixture { _, _ in .replyStatus(#"{"error":"invalid_config","message":"fixture validation failure"}"#, 422) }
        do { try await client.setDebugLogging(true); XCTFail("拒绝的配置写入不能视为成功") }
        catch APIError.configRejected(let status, _) { XCTAssertEqual(status, 422) }
        catch { XCTFail("错误类型不符：\(error)") }
        XCTAssertEqual(state.requestCount, 1)
        XCTAssertEqual(state.requests.first?.method, "PATCH")
    }

    func testEmptyClientKeyListStillLoadsPublicModelCatalogWithoutManagementKey() async throws {
        let (client, state) = fixture(local: true) { request, _ in
            request.url?.path == "/v1/models" ? .reply(#"{"data":[{"id":"public-model"}]}"#) : .reply("[]")
        }
        let models = try await client.fetchCurrentLocalModelCatalog(isCurrent: { true })
        XCTAssertEqual(models.map(\.id), ["public-model"])
        XCTAssertEqual(state.requests.map { $0.url.path }, ["/v8/management/config/access/api-keys", "/v1/models"])
        XCTAssertEqual(state.requests.first?.authorization, "Bearer fixture-management")
        XCTAssertNil(state.requests.last?.authorization, "没有业务密钥时不使用管理密钥，也不发送空 Bearer")
    }

    func testAdditionalCatalogAuthenticationFailureRetainsHTTPStatusWithoutKeyFallback() async {
        let (client, state) = fixture(local: true) { request, _ in
            request.url?.path == "/v1/models" ? .replyStatus(#"{"error":"missing credentials"}"#, 401) : .reply("[]")
        }
        do { _ = try await client.fetchCurrentLocalModelCatalog(isCurrent: { true }); XCTFail("额外认证提供方的拒绝不能被忽略") }
        catch APIError.httpError(let status) { XCTAssertEqual(status, 401) }
        catch { XCTFail("应保留业务 HTTP 状态：\(error)") }
        XCTAssertEqual(state.requestCount, 2)
        XCTAssertNil(state.requests.last?.authorization)
    }

    func testNativeActiveAndLegacyReadyBothCountAsAvailableWithoutChangingRawStatus() async throws {
        let (client, _) = fixture { _, _ in .reply(#"{"files":[{"name":"active.json","provider":"xai","status":"active"},{"name":"legacy.json","provider":"claude","status":"ready"},{"name":"disabled.json","provider":"codex","status":"active","disabled":true},{"name":"unavailable.json","provider":"codex","status":"active","unavailable":true},{"name":"error.json","provider":"codex","status":"error"},{"name":"unknown.json","provider":"codex","status":"unknown"}]}"#) }
        let files = try await client.fetchAuthFiles()
        XCTAssertEqual(files.filter(\.isReady).map(\.name), ["active.json", "legacy.json"])
        XCTAssertEqual(files.first?.status, "active", "兼容判断不应把服务端状态重写成旧 ready")
        XCTAssertEqual(files.first?.providerType, .grok)
    }

    func testFetchAndSetAuthFileRoutingSendsPriorityAndWeight() async throws {
        let (client, state) = fixture { request, _ in
            if request.httpMethod == "GET" {
                return .reply(#"{"files":[{"name":"target.json","weight":5,"priority":100}]}"#)
            }
            return .reply(#"{"status":"ok"}"#)
        }
        let routing = try await client.fetchAuthFileRouting(name: "target.json")
        XCTAssertEqual(routing.weight, 5)
        XCTAssertEqual(routing.priority, 100)

        try await client.setAuthFileRouting(name: "target.json", weight: 3, priority: 50)
        XCTAssertEqual(state.requests.map(\.method), ["GET", "PATCH"])
        XCTAssertEqual(state.requests[1].url.path, "/v8/management/credentials/fields")
        let body = try XCTUnwrap(try json(state.requests[1]) as? [String: Any])
        XCTAssertEqual(body["name"] as? String, "target.json")
        XCTAssertEqual(body["weight"] as? Int, 3)
        XCTAssertEqual(body["priority"] as? Int, 50)

        // 校验超出上限或负数优先级失败且不发送请求
        let count = state.requestCount
        do { try await client.setAuthFileRouting(name: "target.json", weight: 1, priority: -1); XCTFail("负数优先级应校验失败") }
        catch CPASettingsValidationError.invalidPriority {}
        do { try await client.setAuthFileRouting(name: "target.json", weight: 1, priority: 1_000_001); XCTFail("超出优先级上限应校验失败") }
        catch CPASettingsValidationError.invalidPriority {}
        XCTAssertEqual(state.requestCount, count)
    }

    func testResetCredentialCooldownPostsAuthIndex() async throws {
        let (client, state) = fixture { _, _ in .reply(#"{"status":"ok"}"#) }
        try await client.resetCredentialCooldown(authIndex: "fixture-auth-123")
        XCTAssertEqual(state.requests.count, 1)
        let record = try XCTUnwrap(state.requests.first)
        XCTAssertEqual(record.method, "POST")
        XCTAssertEqual(record.url.path, "/v8/management/routing/cooldown/reset")
        let body = try XCTUnwrap(try json(record) as? [String: String])
        XCTAssertEqual(body["auth_index"], "fixture-auth-123")

        // 空 authIndex 必须失败且不发送网络请求
        do { try await client.resetCredentialCooldown(authIndex: "   "); XCTFail("空 authIndex 应拒绝") }
        catch APIError.invalidResponse {}
        XCTAssertEqual(state.requestCount, 1)
    }

    @MainActor
    func testAuthFileCooldownDecodingAndSummary() throws {
        let jsonStr = """
        {
            "id": "c1",
            "name": "cool.json",
            "provider": "claude",
            "auth_index": "idx-1",
            "weight": 2,
            "priority": 10,
            "cooldowns": [
                {
                    "scope": "model",
                    "model_key": "claude-3-5-sonnet",
                    "reason": "rate_limit",
                    "remaining_seconds": 125
                },
                {
                    "scope": "credential",
                    "reason": "quota_exhausted",
                    "remaining_seconds": 0
                }
            ]
        }
        """
        let file = try JSONDecoder().decode(AuthFile.self, from: Data(jsonStr.utf8))
        XCTAssertEqual(file.weight, 2)
        XCTAssertEqual(file.priority, 10)
        XCTAssertEqual(file.cooldowns?.count, 2)
        XCTAssertTrue(file.hasActiveCooldown)
        XCTAssertEqual(file.activeCooldowns.count, 1)
        XCTAssertEqual(file.cooldownSummary, "claude-3-5-sonnet (2m5s)")
        XCTAssertTrue(file.cooldownTooltip?.contains("claude-3-5-sonnet: 125s (rate_limit)") == true)

        let row = AccountRowData.from(authFile: file, provider: .claude)
        XCTAssertEqual(row.weight, 2)
        XCTAssertEqual(row.priority, 10)
        XCTAssertTrue(row.hasActiveCooldown)
        XCTAssertTrue(row.canResetCooldown)
        XCTAssertEqual(row.cooldownSummary, "claude-3-5-sonnet (2m5s)")
    }
}

/// 沿用共用夹具的请求记录与延迟门，仅在本契约测试补充受控 ETag 响应；不修改共享夹具或启动监听端口。
private final class VersionedConfigFixtureProtocol: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var fixtures: [String: (state: LifecycleHTTPState, tag: String?, nextTag: String?)] = [:]
    static func register(_ state: LifecycleHTTPState, tag: String?, nextTag: String?, host: String) {
        lock.withLock { fixtures[host] = (state, tag, nextTag) }
    }
    static func remove(host: String) { lock.withLock { _ = fixtures.removeValue(forKey: host) } }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard let host = request.url?.host, let fixture = Self.lock.withLock({ Self.fixtures[host] }) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let response = fixture.state.next(request)
        let patched = fixture.state.requests.contains { $0.method == "PATCH" }
        respond(response, tag: patched ? (fixture.nextTag ?? fixture.tag) : fixture.tag)
    }

    private func respond(_ response: LifecycleHTTPState.Response, tag: String?) {
        switch response {
        case .reply(let body): reply(body, status: 200, tag: tag)
        case .replyStatus(let body, let status): reply(body, status: status, tag: tag)
        case .fail(let code): client?.urlProtocol(self, didFailWithError: URLError(code))
        case .deferred(let gate): gate.receive { [weak self] in self?.respond($0, tag: tag) }
        default: client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
        }
    }

    private func reply(_ body: String, status: Int, tag: String?) {
        let headers = tag.map { ["ETag": $0] }
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

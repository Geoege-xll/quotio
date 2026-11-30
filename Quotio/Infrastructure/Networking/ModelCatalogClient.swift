import Foundation

/// 模型目录和连接探测实际共用的只读传输能力，输入为明确端点与客户端密钥。
/// 仅构造并发送原 /models 请求，保留 Bearer、十秒超时和现有代理配置；不读配置页、不写文件。
/// CPA 的 v8 是 /v8/management 管理协议版本；这里的 /v1/models 属于客户端兼容协议，
/// 与 Codex／OpenCode 的 /v1 基址一致，不能机械改成 /v8/models，也不能发送管理密钥。
/// 返回原始响应，不在底层解析、筛选、缓存、补模型或按状态码重试，业务语义由调用方决定。
nonisolated enum ModelCatalogClient {
    static func modelsURL(baseURL: String) -> URL? {
        // 路径级拼接兼容末尾斜杠，避免 /v1//models 导致首次读取与每次重试都失败；
        // 只修改 path，保留服务主机、部署前缀和查询参数，不把 /models 拼到 query／fragment 内。
        guard var endpoint = URLComponents(string: baseURL) else { return nil }
        var path = endpoint.path
        while path.hasSuffix("/") { path.removeLast() }
        endpoint.path = path + "/models"
        endpoint.fragment = nil
        return endpoint.url
    }

    /// 测试可传入离线 URLSession；正常调用仍使用原代理工厂逐次构造会话。
    /// 会话不保存为全局或服务状态，外部传入的会话也不会被此方法取消或关闭。
    @concurrent
    static func fetch(url: URL, apiKey: String, session: URLSession? = nil,
                      verifiesCredential: Bool = false) async throws -> (Data, URLResponse) {
        try await request(url: url, apiKey: apiKey, session: session, directOnly: verifiesCredential)
    }

    /// Claude 的 Messages 基址不带 API 版本；同时兼容表单内部保存的历史 `/v1` 基址。
    /// 只允许明确的 HTTP(S) 目标，拒绝 URL 内凭据和查询，避免读取与最终写入的连接含义不同。
    static func claudeModelsURL(baseURL: String) -> URL? {
        guard var endpoint = URLComponents(string: baseURL),
              let scheme = endpoint.scheme?.lowercased(), ["http", "https"].contains(scheme),
              let host = endpoint.host, !host.isEmpty, endpoint.user == nil, endpoint.password == nil,
              endpoint.query == nil, endpoint.fragment == nil else { return nil }
        var path = endpoint.percentEncodedPath
        while path.hasSuffix("/") { path.removeLast() }
        if !path.hasSuffix("/v1") { path += "/v1" }
        endpoint.percentEncodedPath = path + "/models"
        endpoint.queryItems = [URLQueryItem(name: "limit", value: "1000")]
        return endpoint.url
    }

    /// 仅用将写给 Claude 的凭据读取目录。不调用推理，不启动 CLI，不读取登录凭据或调用密钥助手。
    @concurrent
    static func fetchClaudeGateway(baseURL: String, token: String? = nil, apiKey: String? = nil,
                                   session: URLSession? = nil) async throws -> (Data, URLResponse) {
        guard let url = claudeModelsURL(baseURL: baseURL) else { throw URLError(.badURL) }
        let token = token.flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
        let apiKey = apiKey.flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
        guard token != nil || apiKey != nil else { throw URLError(.userAuthenticationRequired) }
        guard [token, apiKey].compactMap({ $0 }).allSatisfy({ $0.rangeOfCharacter(from: .controlCharacters) == nil }) else {
            throw URLError(.userAuthenticationRequired)
        }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 3)
        request.httpMethod = "GET"
        request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        if let token { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        if let apiKey { request.setValue(apiKey, forHTTPHeaderField: "x-api-key") }
        let activeSession: URLSession
        if let session {
            activeSession = session
        } else {
            let configuration = ProxyConfigurationService.createProxiedConfigurationStatic(timeout: 3)
            configuration.urlCredentialStorage = nil
            configuration.httpCookieStorage = nil
            configuration.httpShouldSetCookies = false
            configuration.urlCache = nil
            activeSession = URLSession(configuration: configuration)
        }
        defer { if session == nil { activeSession.finishTasksAndInvalidate() } }
        return try await activeSession.data(for: request, delegate: NoRedirect())
    }

    /// 调用方先确认当前本机 CPA 会话的客户端密钥列表为空；传输层仍拒绝非本机地址和重定向。
    @concurrent
    static func fetchConfirmedKeylessLocalCPA(url: URL, session: URLSession? = nil) async throws -> (Data, URLResponse) {
        guard url.scheme == "http", ["127.0.0.1", "localhost", "[::1]"].contains(url.host ?? ""),
              url.path == "/v1/models", url.user == nil, url.password == nil, url.query == nil else {
            throw URLError(.badURL)
        }
        if let session { return try await request(url: url, apiKey: nil, session: session, directOnly: true) }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.connectionProxyDictionary = [:]
        let direct = URLSession(configuration: configuration)
        defer { direct.finishTasksAndInvalidate() }
        return try await request(url: url, apiKey: nil, session: direct, directOnly: true)
    }

    @concurrent
    private static func request(url: URL, apiKey: String?, session: URLSession?,
                                directOnly: Bool) async throws -> (Data, URLResponse) {
        var request = URLRequest(url: url)
        if let apiKey { request.addValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization") }
        request.timeoutInterval = 10
        if directOnly {
            // 当前认证或无认证证明只用于这一次明确的端点，不采用缓存或转发到其它来源。
            request.cachePolicy = .reloadIgnoringLocalCacheData
        }
        let activeSession = session ?? URLSession(configuration:
            ProxyConfigurationService.createProxiedConfigurationStatic(timeout: 10))
        return try await activeSession.data(for: request, delegate: directOnly ? NoRedirect() : nil)
    }

    private final class NoRedirect: NSObject, URLSessionTaskDelegate, Sendable {
        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                        completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }
}

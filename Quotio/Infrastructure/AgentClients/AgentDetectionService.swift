//
//  AgentDetectionService.swift
//  Quotio - Detect installed CLI agents
//

import Foundation
import Darwin

/// 只供安装探测使用。版本命令可能由包管理器包装，需要限制运行时间和输出，
/// 也不能在检测 actor 或 Swift 并发执行器上同步等待外部程序。
nonisolated enum AgentDetectionProbe {
    static func version(binaryPath: String) async -> String? {
        // 部分 CLI 把版本写到标准错误，保留原先取首行的规则，但不能把失败信息显示成版本。
        let output = await run(binaryPath, arguments: ["--version"], includeStandardError: true)
        guard let value = output?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else { return nil }
        return value.components(separatedBy: .newlines).first
    }

    static func run(_ path: String, arguments: [String], environment: [String: String]? = nil,
                    includeStandardError: Bool = false) async -> String? {
        guard !Task.isCancelled else { return nil }
        return await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                let process = Process()
                let pipe = Pipe()
                process.executableURL = URL(fileURLWithPath: path)
                process.arguments = arguments
                if let environment { process.environment = environment }
                process.standardInput = FileHandle.nullDevice
                process.standardOutput = pipe
                if includeStandardError { process.standardError = pipe }
                else { process.standardError = FileHandle.nullDevice }

                // 退出通知与管道 EOF 分开处理。即使包装器的后代继承了写端，也无需等待其退出。
                let exited = DispatchSemaphore(value: 0)
                process.terminationHandler = { _ in exited.signal() }
                do { try process.run() } catch {
                    continuation.resume(returning: nil)
                    return
                }
                guard exited.wait(timeout: .now() + 3) == .success else {
                    // 包括异常输出塞满管道的情形。只结束本次探测，绝不按名称结束已有客户端。
                    if process.isRunning { kill(process.processIdentifier, SIGKILL) }
                    continuation.resume(returning: nil)
                    return
                }
                let reader = pipe.fileHandleForReading
                // 多读一个字节用于拒绝被截断的输出，沿用 Pi 原来的 1 KiB 上限。
                guard process.terminationStatus == 0,
                      fcntl(reader.fileDescriptor, F_SETFL, O_NONBLOCK) != -1,
                      let data = try? reader.read(upToCount: 1025), data.count <= 1024 else {
                    continuation.resume(returning: nil)
                    return
                }
                continuation.resume(returning: String(data: data, encoding: .utf8))
            }
        }
    }
}

actor AgentDetectionService {
    private var cachedStatuses: [AgentStatus]?
    /// 缓存只在本进程有效，使用连续时钟，系统时间回拨不会延长有效期。
    private var cacheTimestamp: ContinuousClock.Instant?
    private var activeScanID: UUID?
    /// 配置探测与生成服务共用位置契约，隧道／反代地址不能被 localhost 文本搜索漏掉。
    /// 仅注入只读位置；缓存和检测任务仍由原 actor 持有。
    private let claudeLocation: ClaudeConfigurationLocation

    init(homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
         environment: [String: String]? = nil) {
        let inherited = environment ?? (homeDirectory == FileManager.default.homeDirectoryForCurrentUser
            ? ProcessInfo.processInfo.environment : [:])
        claudeLocation = ClaudeConfigurationLocation(homeDirectory: homeDirectory, environment: inherited)
    }
    
    // MARK: - Common Binary Paths
    
    /// Common CLI binary paths to search
    /// NOTE: Only checks file existence (metadata), does NOT read file content
    /// This is different from IDE scanning which reads auth/config data
    private static let commonBinaryPaths: [String] = [
        // System paths
        "/usr/local/bin",
        "/opt/homebrew/bin",
        "/usr/bin",
        // User local
        "~/.local/bin",
        // Package managers
        "~/.cargo/bin",          // Rust/Cargo
        "~/.bun/bin",            // Bun
        "~/.deno/bin",           // Deno
        "~/.npm-global/bin",     // npm global
        // Tool-specific
        "~/.opencode/bin",       // OpenCode
        "~/.warp/bin",           // Warp (if any)
        // Version managers (static shim paths)
        "~/.volta/bin",          // Volta
        "~/.asdf/shims",         // asdf
        "~/.local/share/mise/shims", // mise
    ]
    
    func detectAllAgents(forceRefresh: Bool = false) async -> [AgentStatus] {
        if forceRefresh { invalidateCache() }
        if let cached = cachedStatuses,
           let timestamp = cacheTimestamp,
           timestamp.duration(to: .now) < .seconds(60) {
            return cached
        }

        let scanID = UUID()
        activeScanID = scanID
        let results = await withTaskGroup(of: AgentStatus.self) { group in
            for agent in CLIAgent.allCases {
                group.addTask {
                    await self.detectAgent(agent)
                }
            }
            
            var statuses: [AgentStatus] = []
            for await status in group {
                statuses.append(status)
            }
            return statuses.sorted { $0.agent.displayName < $1.agent.displayName }
        }
        
        // 探测期间 actor 可以重入。强制刷新或清除缓存后，旧扫描不得将旧安装状态写回缓存。
        if activeScanID == scanID {
            activeScanID = nil
            if !Task.isCancelled {
                cachedStatuses = results
                cacheTimestamp = .now
            }
        }
        return results
    }
    
    func invalidateCache() {
        activeScanID = nil
        cachedStatuses = nil
        cacheTimestamp = nil
    }
    
    func detectAgent(_ agent: CLIAgent) async -> AgentStatus {
        // Pi 可通过官方脚本、多个 JS 包管理器或 Homebrew 安装；统一发现路径和启动环境。
        // 会话目录只代表使用历史，不能作为当前已安装的依据。
        if agent == .pi {
            let home = FileManager.default.homeDirectoryForCurrentUser
            let installation = PiAgentInstallation(homeDirectory: home.path, environment: ProcessInfo.processInfo.environment)
            let path = installation.findBinary()
            let version = if let path { await installation.version(binaryPath: path) } else { nil as String? }
            let configured = path != nil && PiAgentSupport.isConfigured(homeDirectory: home)
            let installMethod = AgentInstallMethod.detect(for: agent, binaryPath: path)
            return AgentStatus(
                agent: agent,
                installed: path != nil,
                configured: configured,
                binaryPath: path,
                version: version,
                lastConfigured: configured ? getLastConfiguredDate(agent: agent) : nil,
                installMethod: installMethod
            )
        }
        let binaryPath = await findBinary(names: agent.binaryNames)
        let installed = binaryPath != nil
        let version: String? = if let binaryPath { await AgentDetectionProbe.version(binaryPath: binaryPath) } else { nil }
        let configured = installed ? await checkConfiguration(agent: agent) : false
        let installMethod = AgentInstallMethod.detect(for: agent, binaryPath: binaryPath)

        return AgentStatus(
            agent: agent,
            installed: installed,
            configured: configured,
            binaryPath: binaryPath,
            version: version,
            lastConfigured: configured ? getLastConfiguredDate(agent: agent) : nil,
            installMethod: installMethod
        )
    }
    
    /// Find binary using 'which' command + fallback to common paths
    private func findBinary(names: [String]) async -> String? {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        
        for name in names {
            // 1. Try which command first (works if PATH is set correctly)
            // Note: May not work in GUI apps due to limited PATH inheritance
            if let path = await whichCommand(name) {
                return path
            }
            
            // 2. Check static common paths
            // NOTE: Only checks file existence (metadata), does NOT read file content
            for basePath in Self.commonBinaryPaths {
                let expandedBase = basePath.replacingOccurrences(of: "~", with: home)
                let fullPath = "\(expandedBase)/\(name)"
                if FileManager.default.isExecutableFile(atPath: fullPath) {
                    return fullPath
                }
            }
            
            // 3. Check version manager paths (nvm, fnm - versioned directories)
            for path in getVersionManagerPaths(name: name, home: home) {
                if FileManager.default.isExecutableFile(atPath: path) {
                    return path
                }
            }
        }
        return nil
    }
    
    /// Get paths from version managers that use versioned subdirectories
    /// Sorted descending to prefer newer versions
    private func getVersionManagerPaths(name: String, home: String) -> [String] {
        var paths: [String] = []
        let fileManager = FileManager.default
        
        // nvm: ~/.nvm/versions/node/v*/bin/
        let nvmBase = "\(home)/.nvm/versions/node"
        if let versions = try? fileManager.contentsOfDirectory(atPath: nvmBase) {
            for version in versions.sorted().reversed() {
                paths.append("\(nvmBase)/\(version)/bin/\(name)")
            }
        }
        
        // fnm: $XDG_DATA_HOME/fnm (defaults to ~/.local/share/fnm), then legacy ~/.fnm
        let xdgDataHome: String
        if let envValue = ProcessInfo.processInfo.environment["XDG_DATA_HOME"], !envValue.isEmpty {
            xdgDataHome = envValue
        } else {
            xdgDataHome = "\(home)/.local/share"
        }
        let fnmPaths = [
            "\(xdgDataHome)/fnm/node-versions",
            "\(home)/.fnm/node-versions"  // legacy path
        ]

        for fnmBase in fnmPaths {
            if let versions = try? fileManager.contentsOfDirectory(atPath: fnmBase), !versions.isEmpty {
                for version in versions.sorted().reversed() {
                    paths.append("\(fnmBase)/\(version)/installation/bin/\(name)")
                }
                break  // found fnm installation, skip legacy path
            }
        }
        
        return paths
    }
    
    private func whichCommand(_ name: String) async -> String? {
        let output = await AgentDetectionProbe.run("/usr/bin/which", arguments: [name])
        guard let path = output?.trimmingCharacters(in: .whitespacesAndNewlines), !path.isEmpty else { return nil }
        return path
    }

    private func checkConfiguration(agent: CLIAgent) async -> Bool {
        switch agent.configType {
        case .file, .both:
            return checkConfigFiles(agent: agent)
        case .environment:
            return UserDefaults.standard.bool(forKey: "agent.\(agent.rawValue).configured")
        }
    }
    
    private func checkConfigFiles(agent: CLIAgent) -> Bool {
        // Pi 的接入状态同时依赖插件注册、连接参数和默认模型，不能只搜索 localhost。
        if agent == .pi {
            return PiAgentSupport.isConfigured(homeDirectory: FileManager.default.homeDirectoryForCurrentUser)
        }
        if agent == .claudeCode {
            guard let data = try? Data(contentsOf: claudeLocation.settings),
                  let settings = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let env = settings["env"] as? [String: Any] else { return false }
            return ClaudeConfigurationSource.isProxyEndpoint(env["ANTHROPIC_BASE_URL"] as? String)
        }
        let fileManager = FileManager.default
        let home = fileManager.homeDirectoryForCurrentUser.path

        for configPath in agent.configPaths {
            let expandedPath = configPath.replacingOccurrences(of: "~", with: home)
            
            if fileManager.fileExists(atPath: expandedPath) {
                if let content = try? String(contentsOfFile: expandedPath, encoding: .utf8) {
                    if content.contains("127.0.0.1") || content.contains("localhost") || content.contains("cliproxyapi") {
                        return true
                    }
                }
            }
        }
        return false
    }
    
    private func getLastConfiguredDate(agent: CLIAgent) -> Date? {
        UserDefaults.standard.object(forKey: "agent.\(agent.rawValue).lastConfigured") as? Date
    }
    
    func markAsConfigured(_ agent: CLIAgent) {
        UserDefaults.standard.set(true, forKey: "agent.\(agent.rawValue).configured")
        UserDefaults.standard.set(Date(), forKey: "agent.\(agent.rawValue).lastConfigured")
    }
    
    func clearConfiguredStatus(_ agent: CLIAgent) {
        UserDefaults.standard.removeObject(forKey: "agent.\(agent.rawValue).configured")
        UserDefaults.standard.removeObject(forKey: "agent.\(agent.rawValue).lastConfigured")
    }
}

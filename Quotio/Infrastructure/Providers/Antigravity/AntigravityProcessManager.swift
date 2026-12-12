//
//  AntigravityProcessManager.swift
//  Quotio
//
//  Manages Antigravity IDE process lifecycle for account switching.
//  Handles detection, graceful termination, and restart.
//

import Foundation
import AppKit

/// Manages Antigravity IDE process lifecycle
@MainActor
final class AntigravityProcessManager {
    
    // MARK: - Constants
    
    /// Bundle identifiers for Antigravity IDE (multiple possible values)
    private static let bundleIdentifiers = [
        "com.google.antigravity",           // Official Google release
        "com.todesktop.230313mzl4w4u92"     // ToDesktop wrapped version
    ]
    private static let terminationTimeout: Duration = .seconds(20)
    private static let forceKillTimeout: Duration = .seconds(3)
    
    // MARK: - Singleton
    
    static let shared = AntigravityProcessManager()
    private init() {}
    
    // MARK: - Process Detection
    
    /// Check if Antigravity IDE is currently running
    func isRunning() -> Bool {
        !runningInstances().isEmpty
    }
    
    /// Get running Antigravity application instances
    private func runningInstances() -> [NSRunningApplication] {
        var instances: [NSRunningApplication] = []
        for bundleId in Self.bundleIdentifiers {
            instances.append(contentsOf: NSRunningApplication.runningApplications(withBundleIdentifier: bundleId))
        }
        return instances
    }
    
    // MARK: - Process Control
    
    /// 只关闭本轮通过 Bundle ID 找到的 IDE 及其应用包中已确认的辅助实例。
    /// 没有主进程时无法证明辅助进程的归属，交给 SQLite 自己检测锁并限时重试。
    @discardableResult
    func terminateAllProcesses() async -> Bool {
        guard !Task.isCancelled else { return false }
        let apps = runningInstances()
        guard !apps.isEmpty else { return true }
        let roots = apps.compactMap(\.bundleURL)
        let helpers = NSWorkspace.shared.runningApplications.filter { helper in
            guard let executable = helper.executableURL else { return false }
            return roots.contains { Self.isBundledHelper(executable, inside: $0) }
        }

        for app in apps where !Task.isCancelled { app.terminate() }
        let graceful = await waitForTermination(timeout: Self.terminationTimeout)
        if !graceful {
            guard !Task.isCancelled else { return false }
            for app in apps where !app.isTerminated && !Task.isCancelled { app.forceTerminate() }
            guard await waitForTermination(timeout: Self.forceKillTimeout) else { return false }
        }

        // 仅向退出前记录的实例发送正常退出请求。不能按进程名或命令行匹配其他安装、
        // 新启动的 IDE 或用户恰好正在编辑同名文件的终端。
        guard !Task.isCancelled, !isRunning() else { return false }
        for helper in helpers where !helper.isTerminated && !Task.isCancelled { helper.terminate() }
        return graceful && !Task.isCancelled
    }

    nonisolated static func isBundledHelper(_ executable: URL, inside app: URL) -> Bool {
        let name = executable.lastPathComponent
        guard ["Antigravity Helper", "Antigravity Helper (GPU)", "Antigravity Helper (Plugin)",
               "Antigravity Helper (Renderer)"].contains(name) else { return false }
        let expected = app.resolvingSymlinksInPath().standardizedFileURL
            .appendingPathComponent("Contents/Frameworks/\(name).app/Contents/MacOS/\(name)")
        // 仅解析实际路径，预期路径不跟随包内跳到外部的符号链接。
        return executable.resolvingSymlinksInPath().standardizedFileURL.path == expected.path
    }

    /// Wait for all instances to terminate
    /// - Parameter timeout: Maximum time to wait
    /// - Returns: true if terminated, false if timeout or cancelled
    private func waitForTermination(timeout: Duration) async -> Bool {
        // 只测量经过的时长，用户校时不应缩短正常退出的宽限时间。
        let deadline = ContinuousClock.now.advanced(by: timeout)

        while ContinuousClock.now < deadline {
            if Task.isCancelled {
                return false
            }
            if runningInstances().isEmpty {
                return true
            }
            try? await Task.sleep(nanoseconds: 100_000_000) // 100ms
        }

        return runningInstances().isEmpty
    }
    
    /// Launch Antigravity IDE
    func launch() async throws {
        // Try to find Antigravity in Applications folder first
        let applicationsPath = "/Applications/Antigravity.app"
        let userApplicationsPath = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Applications/Antigravity.app")
        
        var appURL: URL?
        
        if FileManager.default.fileExists(atPath: applicationsPath) {
            appURL = URL(fileURLWithPath: applicationsPath)
        } else if FileManager.default.fileExists(atPath: userApplicationsPath.path) {
            appURL = userApplicationsPath
        } else {
            // Try to find using bundle identifiers
            for bundleId in Self.bundleIdentifiers {
                if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleId) {
                    appURL = url
                    break
                }
            }
        }
        
        guard let url = appURL else {
            throw ProcessError.applicationNotFound
        }
        
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        
        let workspace = NSWorkspace.shared
        try await workspace.openApplication(at: url, configuration: configuration)
    }
    
    // MARK: - Errors
    
    enum ProcessError: LocalizedError {
        case applicationNotFound
        case terminationFailed
        case launchFailed(Error)
        
        var errorDescription: String? {
            switch self {
            case .applicationNotFound:
                return "Antigravity IDE not found. Please ensure it is installed."
            case .terminationFailed:
                return "Failed to terminate Antigravity IDE"
            case .launchFailed(let error):
                return "Failed to launch Antigravity IDE: \(error.localizedDescription)"
            }
        }
    }
}

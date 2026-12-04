//
//  TunnelManager.swift
//  Quotio - Cloudflare Tunnel UI State Manager
//

import Foundation
import AppKit

@MainActor
@Observable
final class TunnelManager {
    static let shared = TunnelManager()
    
    // MARK: - State
    
    private(set) var tunnelState = CloudflareTunnelState()
    private(set) var installation: CloudflaredInstallation = .notInstalled
    
    // MARK: - Private Properties
    
    private let service = CloudflaredService()
    private var monitorTask: Task<Void, Never>?
    private var isShuttingDown = false
    private var tunnelRequestId: UInt64 = 0
    // 启停可能在 CPA 回执前交错。关闭流程等待同一请求，并只撤销隧道自己启用的设置。
    @ObservationIgnored private var remoteManagement: Task<ManagementAPIClient?, Error>?
    @ObservationIgnored private var remoteRestoration: Task<String?, Never>?
    private var startTimeoutTask: Task<Void, Never>?
    private let startTimeoutSeconds: TimeInterval = 30
    private var lastPort: UInt16 = 0
    private var autoRestartTask: Task<Void, Never>?
    private let autoRestartDelaySeconds: TimeInterval = 5
    private var autoRestartAttempts: Int = 0
    private let maxAutoRestartAttempts: Int = 3
    
    // MARK: - Init
    
    private init() {
        guard ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil else { return }
        Task {
            await refreshInstallation()
        }
    }
    
    // MARK: - Public API
    
    func refreshInstallation() async {
        // 安装检查会等待 cloudflared --version，离开 MainActor 以便 AppKit 仍能处理退出。
        let service = service
        installation = await Task.detached(priority: .utility) {
            service.detectInstallation()
        }.value
    }
    
    func startTunnel(port: UInt16) async {
        guard !isShuttingDown else { return }
        guard tunnelState.status == .idle || tunnelState.status == .error else {
            NSLog("[TunnelManager] Cannot start tunnel: status is %@", tunnelState.status.rawValue)
            return
        }
        
        guard installation.isInstalled, let binaryPath = installation.path else {
            tunnelState.status = .error
            tunnelState.errorMessage = "tunnel.error.notInstalled".localized()
            return
        }
        
        tunnelRequestId &+= 1
        let currentRequestId = tunnelRequestId
        
        tunnelState.status = .starting
        tunnelState.errorMessage = nil
        tunnelState.publicURL = nil
        cancelStartTimeout()
        
        do {
            if let failure = await restoreRemoteManagement() { throw TunnelError.startFailed(failure) }
            guard tunnelRequestId == currentRequestId, !isShuttingDown else { return }
            let proxy = CLIProxyManager.shared
            guard proxy.proxyStatus.running, proxy.port == port else {
                throw TunnelError.startFailed("settings.proxy.startToConfigureAdvanced".localized())
            }
            let session = proxy.runtimeSessionID
            // 停止 CPA 或退出时必须在进程终止前还原；本机管理请求不走外部代理或长时间退避。
            let configuration = URLSessionConfiguration.ephemeral
            configuration.connectionProxyDictionary = [:]
            let client = ManagementAPIClient(baseURL: proxy.managementURL, authKey: proxy.managementKey,
                configuration: configuration, timeoutConfig: .init(requestTimeout: 2, resourceTimeout: 3, maxRetries: 0))
            let preparation = Task<ManagementAPIClient?, Error> {
                do {
                    if try await client.setManagementAllowRemote(true) { return client }
                    await client.invalidate()
                    return nil
                } catch {
                    await client.invalidate()
                    throw error
                }
            }
            remoteManagement = preparation
            _ = try await preparation.value
            guard tunnelRequestId == currentRequestId, !isShuttingDown else { return }
            guard proxy.proxyStatus.running, proxy.runtimeSessionID == session else { throw CancellationError() }

            try await service.start(port: port, binaryPath: binaryPath) { [weak self] url in
                Task { @MainActor in
                    guard let self = self else { return }
                    guard self.tunnelRequestId == currentRequestId, self.tunnelState.status == .starting else {
                        NSLog("[TunnelManager] Ignoring stale callback for request %llu (current: %llu)", currentRequestId, self.tunnelRequestId)
                        return
                    }
                    self.tunnelState.publicURL = url
                    self.tunnelState.status = .active
                    self.tunnelState.startTime = Date()
                    self.lastPort = port
                    self.cancelStartTimeout()
                    self.cancelAutoRestart()
                    self.resetAutoRestartAttempts()
                    NSLog("[TunnelManager] Tunnel active: %@", url)
                }
            }

            // 启动挂起期间可能已收到停止或退出请求，旧任务不重新注册监测或计时器。
            guard tunnelRequestId == currentRequestId else { return }
            scheduleStartTimeout(requestId: currentRequestId)
            startMonitoring()
            
        } catch {
            guard tunnelRequestId == currentRequestId else { return }
            cancelStartTimeout()
            let restorationError = await restoreRemoteManagement()
            guard tunnelRequestId == currentRequestId else { return }
            tunnelState.status = .error
            let startError = (error as? TunnelError)?.localizedMessage ?? error.localizedDescription
            tunnelState.errorMessage = restorationError ?? startError
            NSLog("[TunnelManager] Failed to start tunnel: %@", startError)
        }
    }
    
    func stopTunnel() async {
        if isShuttingDown || tunnelState.status == .stopping {
            await service.stop()
            _ = await restoreRemoteManagement()
            return
        }
        guard tunnelState.status == .active || tunnelState.status == .starting || remoteManagement != nil else { return }

        tunnelRequestId &+= 1
        let currentRequestId = tunnelRequestId
        cancelStartTimeout()
        cancelAutoRestart()
        
        tunnelState.status = .stopping
        stopMonitoring()
        
        await service.stop()
        let restorationError = await restoreRemoteManagement()
        guard tunnelRequestId == currentRequestId else { return }
        tunnelState.reset()
        if let restorationError {
            tunnelState.status = .error
            tunnelState.errorMessage = restorationError
        }
        NSLog("[TunnelManager] Tunnel stopped")
    }
    
    func toggle(port: UInt16) async {
        if tunnelState.isActive || tunnelState.status == .starting {
            await stopTunnel()
        } else {
            await startTunnel(port: port)
        }
    }
    
    func copyURLToClipboard() {
        guard let url = tunnelState.publicURL else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(url, forType: .string)
    }
    
    /// 退出同时关闭两层启动入口，主动取消排期，仅等待本实例的 Cloudflared Process。
    func shutdownForApplicationExit() async {
        isShuttingDown = true
        tunnelRequestId &+= 1
        cancelStartTimeout()
        cancelAutoRestart()
        stopMonitoring()

        await service.shutdownForApplicationExit()
        if let failure = await restoreRemoteManagement() {
            NSLog("[TunnelManager] CPA remote management could not be restored: %@", failure)
        }
        tunnelState.reset()
    }

    // MARK: - Process Monitoring

    /// 停止、超时和退出可同时要求还原。共用当前回执，失败时保留本次变更以便后续重试。
    private func restoreRemoteManagement() async -> String? {
        if let remoteRestoration { return await remoteRestoration.value }
        guard let remoteManagement else { return nil }
        let restoration = Task<String?, Never> {
            guard let client = try? await remoteManagement.value else { return nil }
            do {
                _ = try await client.setManagementAllowRemote(false)
                await client.invalidate()
                return nil
            } catch {
                return error.localizedDescription
            }
        }
        remoteRestoration = restoration
        let failure = await restoration.value
        if failure == nil { self.remoteManagement = nil }
        remoteRestoration = nil
        return failure
    }
    
    private func startMonitoring() {
        stopMonitoring()
        
        monitorTask = Task { [weak self] in
            while !Task.isCancelled {
                do {
                    try await Task.sleep(nanoseconds: 2_000_000_000)
                } catch {
                    break
                }
                
                guard let self = self else { break }
                
                let isRunning = await self.service.isRunning
                guard !Task.isCancelled, !self.isShuttingDown else { return }
                let currentStatus = self.tunnelState.status
                
                if !isRunning && (currentStatus == .active || currentStatus == .starting) {
                    let requestId = self.tunnelRequestId
                    self.tunnelState.status = .stopping
                    NSLog("[TunnelManager] Tunnel process exited unexpectedly")
                    await self.service.stop()
                    let failure = await self.restoreRemoteManagement()
                    guard requestId == self.tunnelRequestId else { return }
                    self.tunnelState.status = .error
                    self.tunnelState.errorMessage = failure ?? "tunnel.error.unexpectedExit".localized()
                    self.scheduleAutoRestart()
                    break
                }
            }
        }
    }
    
    private func stopMonitoring() {
        monitorTask?.cancel()
        monitorTask = nil
    }

    private func scheduleStartTimeout(requestId: UInt64) {
        cancelStartTimeout()
        startTimeoutTask = Task { [weak self] in
            guard let self = self else { return }
            do {
                try await Task.sleep(nanoseconds: UInt64(self.startTimeoutSeconds * 1_000_000_000))
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            guard self.tunnelRequestId == requestId else { return }
            guard self.tunnelState.status == .starting else { return }
            self.tunnelState.status = .stopping
            NSLog("[TunnelManager] Tunnel start timed out after %.0f seconds", self.startTimeoutSeconds)
            await self.service.stop()
            let failure = await self.restoreRemoteManagement()
            guard self.tunnelRequestId == requestId else { return }
            self.tunnelState.status = .error
            self.tunnelState.errorMessage = failure ?? "tunnel.error.startTimeout".localized()
        }
    }

    private func cancelStartTimeout() {
        startTimeoutTask?.cancel()
        startTimeoutTask = nil
    }
    
    private func scheduleAutoRestart() {
        cancelAutoRestart()
        guard !isShuttingDown else { return }
        
        let autoRestartEnabled = UserDefaults.standard.bool(forKey: "autoRestartTunnel")
        guard autoRestartEnabled, lastPort > 0 else { return }
        
        guard autoRestartAttempts < maxAutoRestartAttempts else {
            NSLog("[TunnelManager] Max auto-restart attempts reached (%d), stopping", autoRestartAttempts)
            return
        }
        
        let delay = autoRestartDelaySeconds
        let port = lastPort
        
        NSLog("[TunnelManager] Scheduling auto-restart in %.0f seconds (attempt %d/%d)", delay, autoRestartAttempts + 1, maxAutoRestartAttempts)
        
        autoRestartTask = Task { [weak self] in
            do {
                try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            guard let self = self else { return }
            
            guard self.tunnelState.status == .error || self.tunnelState.status == .idle else {
                NSLog("[TunnelManager] Skipping auto-restart: status is %@", self.tunnelState.status.rawValue)
                return
            }
            
            self.autoRestartAttempts += 1
            NSLog("[TunnelManager] Auto-restarting tunnel on port %d (attempt %d)", port, self.autoRestartAttempts)
            await self.startTunnel(port: port)
        }
    }
    
    private func cancelAutoRestart() {
        autoRestartTask?.cancel()
        autoRestartTask = nil
    }
    
    private func resetAutoRestartAttempts() {
        autoRestartAttempts = 0
    }
}

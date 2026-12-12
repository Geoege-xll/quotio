//
//  AntigravityAccountSwitcher.swift
//  Quotio
//
//  Orchestrates the account switching flow for Antigravity IDE.
//  Coordinates database backup, token injection, and IDE restart.
//

import Foundation

/// Orchestrates Antigravity account switching with proper error handling and rollback
@MainActor
@Observable
final class AntigravityAccountSwitcher {
    
    // MARK: - Singleton
    
    static let shared = AntigravityAccountSwitcher()
    private init() {}
    
    // MARK: - Dependencies
    // Lazy-load database service only when needed (saves memory if Antigravity not installed)
    private var _databaseService: AntigravityDatabaseService?
    private var databaseService: AntigravityDatabaseService {
        if let service = _databaseService {
            return service
        }
        let service = AntigravityDatabaseService()
        _databaseService = service
        return service
    }
    private let processManager = AntigravityProcessManager.shared
    private let quotaFetcher = AntigravityQuotaFetcher()
    private let deviceManager = AntigravityDeviceManager()
    
    // MARK: - State
    
    var switchState: AccountSwitchState = .idle
    var currentActiveAccount: AntigravityActiveAccount?
    /// 菜单和账号页共享同一个备份位置，跨异步等待期间不允许另一轮切换覆盖快照。
    @ObservationIgnored private var isExecutingSwitch = false
    
    // MARK: - Errors
    
    
    // MARK: - Public API
    
    /// Check if Antigravity IDE database exists
    func isDatabaseAvailable() async -> Bool {
        await databaseService.databaseExists()
    }
    
    /// Check if Antigravity IDE is currently running
    func isIDERunning() -> Bool {
        processManager.isRunning()
    }
    
    /// Detect the currently active account in Antigravity IDE
    /// Reads email directly from antigravityAuthStatus in the database
    func detectActiveAccount() async {
        do {
            guard let activeEmail = try await databaseService.getActiveEmail(),
                  !activeEmail.isEmpty else {
                currentActiveAccount = nil
                return
            }
            
            currentActiveAccount = AntigravityActiveAccount(
                email: activeEmail,
                detectedAt: Date()
            )
        } catch {
            currentActiveAccount = nil
        }
    }
    
    /// Check if a given email matches the currently active account
    func isActiveAccount(email: String) -> Bool {
        guard let active = currentActiveAccount else { return false }
        return active.matches(email: email)
    }
    
    /// Begin the account switch confirmation flow
    func beginSwitch(accountId: String, accountEmail: String) {
        switchState = .confirming(accountId: accountId, accountEmail: accountEmail)
    }
    
    /// Cancel the current switch operation
    func cancelSwitch() {
        switchState = .idle
    }
    
    /// Execute the account switch
    /// - Parameters:
    ///   - authFilePath: Path to the Antigravity auth file (e.g., ~/.cli-proxy-api/antigravity-user@gmail.com.json)
    ///   - shouldRestartIDE: Whether to restart the IDE after injection (only if it was running)
    func executeSwitch(authFilePath: String, shouldRestartIDE: Bool = true) async {
        guard !isExecutingSwitch, !Task.isCancelled else { return }
        isExecutingSwitch = true
        defer { isExecutingSwitch = false }
        let url = URL(fileURLWithPath: (authFilePath as NSString).expandingTildeInPath)
        guard let data = try? Data(contentsOf: url),
              var authFile = try? JSONDecoder().decode(AntigravityAuthFile.self, from: data) else {
            switchState = .failed(message: "Failed to read auth file")
            return
        }

        let wasIDERunning = processManager.isRunning()

        do {
            // Step 0: Ensure token is fresh
            if authFile.isExpired, let refreshToken = authFile.refreshToken {
                do {
                    let freshToken = try await quotaFetcher.refreshAccessToken(refreshToken: refreshToken)
                    authFile.accessToken = freshToken
                    authFile.expired = ISO8601DateFormatter().string(from: Date().addingTimeInterval(3600))

                    // Use read-modify-write to preserve all existing fields (including `disabled`)
                    if let originalData = try? Data(contentsOf: url),
                       var json = try? JSONSerialization.jsonObject(with: originalData) as? [String: Any] {
                        json["access_token"] = freshToken
                        json["expired"] = authFile.expired
                        if let updatedData = try? JSONSerialization.data(withJSONObject: json, options: [.prettyPrinted, .sortedKeys]) {
                            try? updatedData.write(to: url)
                        }
                    }
                } catch {
                    switchState = .failed(message: "Token refresh failed: \(error.localizedDescription)")
                    return
                }
            }

            // Check cancellation before proceeding
            guard !Task.isCancelled else {
                switchState = .idle
                return
            }

            // Step 1: Detect version format before closing IDE
            let versionFormat = AntigravityVersionDetector.detectFormat()

            // Step 2: Close IDE if running
            if wasIDERunning {
                switchState = .switching(progress: .closingIDE)
            }
            _ = await processManager.terminateAllProcesses()

            // IDE 强退后，最新提交可能只存在于 WAL 中。等待退出并由 SQLite 读取完整视图。
            let settleDelay: UInt64 = wasIDERunning ? 500_000_000 : 200_000_000
            try await Task.sleep(nanoseconds: settleDelay)
            guard !processManager.isRunning() else {
                throw AntigravityProcessManager.ProcessError.terminationFailed
            }

            // Step 3: Create backup
            switchState = .switching(progress: .creatingBackup)
            let backup = try await databaseService.createBackup()
            if Task.isCancelled {
                await databaseService.removeBackup(backup)
                switchState = .idle
                return
            }

            // Step 4: Inject device profile into storage.json
            switchState = .switching(progress: .injectingToken)

            let deviceProfile = await deviceManager.loadOrCreateProfile(forEmail: authFile.email)
            guard !Task.isCancelled else {
                // 尚未修改数据库，取消时无须回滚，也不遗留新的账号数据副本。
                await databaseService.removeBackup(backup)
                switchState = .idle
                return
            }
            try await Self.applySwitch(
                database: databaseService, backup: backup, devices: deviceManager,
                profile: deviceProfile, auth: authFile, format: versionFormat
            ) {
                if wasIDERunning && shouldRestartIDE {
                    switchState = .switching(progress: .restartingIDE)
                    try await processManager.launch()
                }
            }

            currentActiveAccount = AntigravityActiveAccount(
                email: authFile.email,
                detectedAt: Date()
            )

            let accountId = url.lastPathComponent
                .replacingOccurrences(of: "antigravity-", with: "")
                .replacingOccurrences(of: ".json", with: "")

            switchState = .success(accountId: accountId)
            
        } catch {
            switchState = error is CancellationError ? .idle : .failed(message: error.localizedDescription)
        }
    }
    
    /// 由持有切换互斥的入口传入本轮快照。重启成功即交还 IDE 文件所有权，
    /// 之后即使上层取消也不能再回写已经由 IDE 接管的状态。
    static func applySwitch(
        database: AntigravityDatabaseService, backup: AntigravityDatabaseService.Backup,
        devices: AntigravityDeviceManager, profile: AntigravityDeviceManager.DeviceProfile,
        auth: AntigravityAuthFile, format: AntigravityVersionDetector.VersionFormat,
        restart: () async throws -> Void
    ) async throws {
        var storageChange: AntigravityDeviceManager.StorageChange?
        var databaseCommitted = false
        do {
            try Task.checkCancellation()
            storageChange = try await devices.writeProfileToStorage(profile, at: backup.storageFile)
            let expiry = auth.expiryDate ?? Date().addingTimeInterval(3600)
            try await database.injectToken(
                into: backup, machineId: profile.devDeviceId,
                accessToken: auth.accessToken, refreshToken: auth.refreshToken ?? "",
                expiry: Int64(expiry.timeIntervalSince1970), email: auth.email, versionFormat: format
            )
            databaseCommitted = true
            try Task.checkCancellation()
            try await restart()
        } catch {
            // SQLite 提交前的异常已由其内部事务撤销。提交后若重启失败，两边必须独立
            // 尝试恢复，不能因其中一步失败而跳过另一边，恢复失败时保留本轮数据库备份。
            var restoreFailure: Error?
            if databaseCommitted {
                do { try await database.restoreFromBackup(backup) }
                catch { restoreFailure = error }
            }
            if let storageChange {
                do { try await devices.restoreStorage(storageChange) }
                catch { restoreFailure = restoreFailure ?? AntigravityDatabaseService.DatabaseError.restoreFailed(error) }
            }
            if let restoreFailure { throw restoreFailure }
            await database.removeBackup(backup)
            throw error
        }
        await database.removeBackup(backup)
    }

    /// Execute switch using account email to find the auth file
    func executeSwitchForEmail(_ email: String, authDir: String = "~/.cli-proxy-api") async {
        let expandedPath = NSString(string: authDir).expandingTildeInPath
        
        // Build expected filename: antigravity-user@gmail.com.json
        let sanitizedEmail = email
            .replacingOccurrences(of: "@", with: ".")
            .replacingOccurrences(of: ".", with: "_")
        
        // Try different filename patterns
        let possibleFilenames = [
            "antigravity-\(email).json",
            "antigravity-\(sanitizedEmail).json",
            "antigravity-\(email.replacingOccurrences(of: "@gmail.com", with: ".gmail.com").replacingOccurrences(of: ".", with: "_")).json"
        ]
        
        var foundPath: String?
        for filename in possibleFilenames {
            let path = (expandedPath as NSString).appendingPathComponent(filename)
            if FileManager.default.fileExists(atPath: path) {
                foundPath = path
                break
            }
        }
        
        // If not found by email, scan directory
        if foundPath == nil {
            if let files = try? FileManager.default.contentsOfDirectory(atPath: expandedPath) {
                for file in files where file.hasPrefix("antigravity-") && file.hasSuffix(".json") {
                    let filePath = (expandedPath as NSString).appendingPathComponent(file)
                    if let data = try? Data(contentsOf: URL(fileURLWithPath: filePath)),
                       let authFile = try? JSONDecoder().decode(AntigravityAuthFile.self, from: data),
                       authFile.email == email {
                        foundPath = filePath
                        break
                    }
                }
            }
        }
        
        guard let authFilePath = foundPath else {
            switchState = .failed(message: "Auth file not found for \(email)")
            return
        }
        
        await executeSwitch(authFilePath: authFilePath)
    }
    
    /// Retry the last failed switch
    func retrySwitch() async {
        guard case .failed = switchState else { return }
        // Reset and let UI trigger a new switch
        switchState = .idle
    }
    
    /// Dismiss success/failure state
    func dismissResult() {
        switchState = .idle
    }
}

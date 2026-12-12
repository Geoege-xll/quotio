//
//  AntigravityDatabaseService.swift
//  Quotio
//
//  Handles reading/writing to Antigravity IDE's SQLite database
//  for token injection and active account detection.
//

import Foundation
import Darwin
import SQLite3

/// Service for interacting with Antigravity IDE's state database
actor AntigravityDatabaseService {
    
    // MARK: - Constants
    
    private static var resolvedGlobalStorageDirectory: URL {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let candidateIDE = home.appendingPathComponent("Library/Application Support/Antigravity IDE/User/globalStorage")
        let candidateStandard = home.appendingPathComponent("Library/Application Support/Antigravity/User/globalStorage")
        if FileManager.default.fileExists(atPath: candidateIDE.appendingPathComponent("state.vscdb").path) {
            return candidateIDE
        }
        if FileManager.default.fileExists(atPath: candidateStandard.appendingPathComponent("state.vscdb").path) {
            return candidateStandard
        }
        if FileManager.default.fileExists(atPath: candidateIDE.path) {
            return candidateIDE
        }
        return candidateStandard
    }

    /// 生产仍在每次操作时解析当前 IDE 目录。测试只注入临时 SQLite 文件。
    private let databaseOverride: URL?
    init(databaseURL: URL? = nil) {
        self.databaseOverride = databaseURL
    }

    private var databasePath: URL {
        databaseOverride ?? Self.resolvedGlobalStorageDirectory.appendingPathComponent("state.vscdb")
    }

    private static let oldFormatKey = "jetskiStateSync.agentManagerInitState"
    private static let newFormatKey = "antigravityUnifiedStateSync.oauthToken"
    private static let serviceMachineIdKey = "storage.serviceMachineId"
    
    // MARK: - Errors
    
    enum DatabaseError: LocalizedError {
        case databaseNotFound
        case stateNotFound
        case backupFailed(Error)
        case restoreFailed(Error)
        case writeFailed(Error)
        case invalidData
        case timeout
        
        var errorDescription: String? {
            switch self {
            case .databaseNotFound:
                return "Antigravity IDE database not found. Please ensure Antigravity is installed."
            case .stateNotFound:
                return "State data not found in database. Please log in to Antigravity IDE first."
            case .backupFailed(let error):
                return "Failed to create backup: \(error.localizedDescription)"
            case .restoreFailed(let error):
                return "Failed to restore backup: \(error.localizedDescription)"
            case .writeFailed(let error):
                return "Failed to write to database: \(error.localizedDescription)"
            case .invalidData:
                return "Invalid data format in database"
            case .timeout:
                return "Database operation timed out. The database may be locked by another process."
            }
        }
    }
    
    // MARK: - Database Operations
    
    /// Check if Antigravity database exists
    func databaseExists() -> Bool {
        FileManager.default.fileExists(atPath: databasePath.path)
    }
    
    // MARK: - SQLite Helpers
    
    private static let sqliteTimeout: TimeInterval = 10.0
    private static let sqliteBusyTimeoutMs: Int32 = Int32(sqliteTimeout * 1000)
    private static let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    
    private func withDatabase<T>(at file: URL? = nil, readOnly: Bool, _ body: (OpaquePointer) throws -> T) throws -> T {
        var db: OpaquePointer?
        let flags = readOnly ? SQLITE_OPEN_READONLY : SQLITE_OPEN_READWRITE
        let openResult = sqlite3_open_v2((file ?? databasePath).path, &db, flags, nil)
        
        if openResult == SQLITE_BUSY || openResult == SQLITE_LOCKED {
            if let db { sqlite3_close(db) }
            throw DatabaseError.timeout
        }
        guard openResult == SQLITE_OK, let db else {
            let errorMessage = db.map { String(cString: sqlite3_errmsg($0)) } ?? "Unknown error"
            if db != nil {
                sqlite3_close(db)
            }
            throw DatabaseError.writeFailed(
                NSError(domain: "SQLite", code: Int(openResult), userInfo: [NSLocalizedDescriptionKey: errorMessage])
            )
        }
        
        sqlite3_busy_timeout(db, Self.sqliteBusyTimeoutMs)
        defer { sqlite3_close(db) }
        
        return try body(db)
    }
    
    private func sqliteError(_ db: OpaquePointer?, code: Int32) -> NSError {
        let message = db.map { String(cString: sqlite3_errmsg($0)) } ?? "Unknown error"
        return NSError(domain: "SQLite", code: Int(code), userInfo: [NSLocalizedDescriptionKey: message])
    }
    
    private func handleSQLiteResult(_ result: Int32, db: OpaquePointer?) throws {
        if result == SQLITE_BUSY || result == SQLITE_LOCKED {
            throw DatabaseError.timeout
        }
        guard result == SQLITE_OK else {
            throw DatabaseError.writeFailed(sqliteError(db, code: result))
        }
    }
    
    private func executeSimpleStatement(_ sql: String, db: OpaquePointer) throws {
        let result = sqlite3_exec(db, sql, nil, nil, nil)
        try handleSQLiteResult(result, db: db)
    }
    
    private func readValue(forKey key: String, db: OpaquePointer) throws -> String? {
        let sql = "SELECT value FROM ItemTable WHERE key = ?;"
        var statement: OpaquePointer?
        
        let prepareResult = sqlite3_prepare_v2(db, sql, -1, &statement, nil)
        try handleSQLiteResult(prepareResult, db: db)
        defer { sqlite3_finalize(statement) }
        
        let bindResult = key.withCString { sqlite3_bind_text(statement, 1, $0, -1, Self.sqliteTransient) }
        guard bindResult == SQLITE_OK else {
            throw DatabaseError.writeFailed(sqliteError(db, code: bindResult))
        }
        
        let stepResult = sqlite3_step(statement)
        switch stepResult {
        case SQLITE_ROW:
            guard let valuePtr = sqlite3_column_text(statement, 0) else {
                return nil
            }
            return String(cString: valuePtr)
        case SQLITE_DONE:
            return nil
        case SQLITE_BUSY, SQLITE_LOCKED:
            throw DatabaseError.timeout
        default:
            throw DatabaseError.writeFailed(sqliteError(db, code: stepResult))
        }
    }
    
    private func writeValue(_ value: String, forKey key: String, db: OpaquePointer) throws {
        let sql = "INSERT OR REPLACE INTO ItemTable (key, value) VALUES (?, ?);"
        var statement: OpaquePointer?
        
        let prepareResult = sqlite3_prepare_v2(db, sql, -1, &statement, nil)
        try handleSQLiteResult(prepareResult, db: db)
        defer { sqlite3_finalize(statement) }
        
        let bindKeyResult = key.withCString { sqlite3_bind_text(statement, 1, $0, -1, Self.sqliteTransient) }
        guard bindKeyResult == SQLITE_OK else {
            throw DatabaseError.writeFailed(sqliteError(db, code: bindKeyResult))
        }
        
        let bindValueResult = value.withCString { sqlite3_bind_text(statement, 2, $0, -1, Self.sqliteTransient) }
        guard bindValueResult == SQLITE_OK else {
            throw DatabaseError.writeFailed(sqliteError(db, code: bindValueResult))
        }
        
        let stepResult = sqlite3_step(statement)
        switch stepResult {
        case SQLITE_DONE:
            return
        case SQLITE_BUSY, SQLITE_LOCKED:
            throw DatabaseError.timeout
        default:
            throw DatabaseError.writeFailed(sqliteError(db, code: stepResult))
        }
    }
    
    /// Read current state value from database (returns base64 string)
    func readStateValue() async throws -> String {
        guard databaseExists() else {
            throw DatabaseError.databaseNotFound
        }

        let result = try withDatabase(readOnly: true) { db in
            try readValue(forKey: Self.oldFormatKey, db: db)
        }
        
        guard let value = result, !value.isEmpty else {
            throw DatabaseError.stateNotFound
        }
        
        return value
    }
    
    /// Write new state value to database (base64 string)
    func writeStateValue(_ value: String) async throws {
        guard databaseExists() else {
            throw DatabaseError.databaseNotFound
        }
        try withDatabase(readOnly: false) { db in
            try writeValue(value, forKey: Self.oldFormatKey, db: db)
        }
    }
    
    // MARK: - Backup/Restore
    
    /// 只有本次成功生成快照才能获得回滚凭据。两个 IDE 目录的优先级变化时，
    /// 仍然还原原来的数据库，绝不从另一目录取旧备份覆盖当前库。
    nonisolated struct Backup: Sendable {
        fileprivate let database: URL
        fileprivate var file: URL { database.appendingPathExtension("quotio.backup") }
        /// 两个版本的 IDE 可同时存在，只能修改本次快照所属目录中的设备配置。
        var storageFile: URL { database.deletingLastPathComponent().appendingPathComponent("storage.json") }
    }

    /// 让 SQLite 读取包含已提交 WAL 页的一致视图。目标库的写入事务也由 SQLite 管理，
    /// 遇到锁或损坏时回滚，不能通过手动删除 -wal、-shm 或原库来解除占用。
    private func copyDatabase(from source: URL, to destination: URL, creatingBackup: Bool) throws {
        // 已退出的 IDE 可能只留下 WAL 模式的主文件，SQLite 首次打开时需要建立共享内存。
        // 对主库仍禁止 CREATE，且只执行读取。恢复时从单文件快照读取，严格只读。
        try withDatabase(at: source, readOnly: !creatingBackup) { reader in
            // 空文件也能被 SQLite 打开，必须先证实源库具有 IDE 的基本表结构。
            try executeSimpleStatement("SELECT key, value FROM ItemTable LIMIT 1", db: reader)
            try withDatabase(at: destination, readOnly: false) { writer in
                guard let copy = sqlite3_backup_init(writer, "main", reader, "main") else {
                    throw sqliteError(writer, code: sqlite3_errcode(writer))
                }
                let step = sqlite3_backup_step(copy, -1)
                let finish = sqlite3_backup_finish(copy)
                guard step == SQLITE_DONE else { throw sqliteError(writer, code: step) }
                try handleSQLiteResult(finish, db: writer)
            }
        }
    }

    func createBackup() throws -> Backup {
        let backup = Backup(database: databasePath)
        guard FileManager.default.fileExists(atPath: backup.database.path) else {
            throw DatabaseError.databaseNotFound
        }
        let temporary = backup.file.appendingPathExtension(UUID().uuidString)
        do {
            try Task.checkCancellation()
            // 备份可能含账号信息，空文件先限制为仅当前用户可读写。完整写入并关闭后，
            // 再在同一目录原子替换旧备份，任何前置失败都不破坏原有副本。
            try Data().write(to: temporary, options: .withoutOverwriting)
            defer { try? FileManager.default.removeItem(at: temporary) }
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: temporary.path)
            try copyDatabase(from: backup.database, to: temporary, creatingBackup: true)
            // SQLite 备份会复制源文件头中的 WAL 模式。仅对新副本切换回单文件模式，
            // 保证改名后可独立只读打开，也不会把备份的日志残留在临时路径。
            try withDatabase(at: temporary, readOnly: false) { db in
                try executeSimpleStatement("PRAGMA journal_mode=DELETE", db: db)
            }
            try withDatabase(at: temporary, readOnly: true) { db in
                try executeSimpleStatement("SELECT key, value FROM ItemTable LIMIT 1", db: db)
            }
            try Task.checkCancellation()
            guard rename(temporary.path, backup.file.path) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            return backup
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw DatabaseError.backupFailed(error)
        }
    }

    func restoreFromBackup(_ backup: Backup) throws {
        do {
            try copyDatabase(from: backup.file, to: backup.database, creatingBackup: false)
        } catch {
            throw DatabaseError.restoreFailed(error)
        }
    }

    func removeBackup(_ backup: Backup) {
        try? FileManager.default.removeItem(at: backup.file)
    }

    // MARK: - Auth Status Operations
    
    private static let authStatusKey = "antigravityAuthStatus"
    
    /// Auth status structure from antigravityAuthStatus key
    private struct AuthStatus: Codable {
        let email: String?
        let name: String?
        let apiKey: String?  // This is actually the access_token
    }
    
    /// Get the email of currently active account in IDE
    /// Reads from antigravityAuthStatus which contains {email, name, apiKey}
    func getActiveEmail() async throws -> String? {
        guard databaseExists() else {
            return nil
        }

        let result = try withDatabase(readOnly: true) { db in
            try readValue(forKey: Self.authStatusKey, db: db)
        }
        
        guard let value = result, !value.isEmpty, let jsonData = value.data(using: .utf8) else {
            return nil
        }
        
        let authStatus = try? JSONDecoder().decode(AuthStatus.self, from: jsonData)
        return authStatus?.email
    }
    
    // MARK: - Token Operations
    
    // ════════════════════════════════════════════════════════════════════════
    // Constants for retry policy
    // ════════════════════════════════════════════════════════════════════════
    
    private static let defaultMaxRetries = 3
    private static let baseRetryDelayNs: UInt64 = 1_000_000_000  // 1 second
    
    /// Inject token into database with automatic retry on database lock.
    /// - Parameters:
    ///   - accessToken: OAuth access token
    ///   - refreshToken: OAuth refresh token
    ///   - expiry: Token expiry timestamp (Unix seconds)
    ///   - maxRetries: Maximum retry attempts (default: 3)
    /// - Throws: Last encountered error after all retries exhausted
    func injectToken(
        into backup: Backup,
        machineId: String,
        accessToken: String,
        refreshToken: String,
        expiry: Int64,
        email: String,
        versionFormat: AntigravityVersionDetector.VersionFormat = .unknown,
        maxRetries: Int = defaultMaxRetries
    ) async throws {
        var lastError: Error?
        
        guard maxRetries > 0 else { throw DatabaseError.timeout }
        for attempt in 1...maxRetries {
            // 切换被取消后不再重试写入，把控制权交回持有本次快照的切换器。
            try Task.checkCancellation()
            do {
                try injectTokenOnce(
                    database: backup.database,
                    machineId: machineId,
                    accessToken: accessToken,
                    refreshToken: refreshToken,
                    expiry: expiry,
                    email: email,
                    versionFormat: versionFormat
                )
                return
            } catch {
                lastError = error
                
                guard case DatabaseError.timeout = error, attempt < maxRetries else {
                    if attempt >= maxRetries { break }
                    throw error
                }
                
                let delayNs = Self.baseRetryDelayNs * UInt64(attempt)
                try await Task.sleep(nanoseconds: delayNs)
            }
        }
        
        throw lastError ?? DatabaseError.timeout
    }
    
    private func injectTokenOnce(
        database: URL,
        machineId: String,
        accessToken: String,
        refreshToken: String,
        expiry: Int64,
        email: String,
        versionFormat: AntigravityVersionDetector.VersionFormat
    ) throws {
        try withDatabase(at: database, readOnly: false) { db in
            try executeSimpleStatement("BEGIN IMMEDIATE TRANSACTION;", db: db)
            var shouldRollback = true
            defer {
                if shouldRollback {
                    try? executeSimpleStatement("ROLLBACK;", db: db)
                }
            }
            
            switch versionFormat {
            case .newFormat:
                try injectNewFormat(
                    accessToken: accessToken,
                    refreshToken: refreshToken,
                    expiry: expiry,
                    db: db
                )
                
            case .oldFormat:
                try injectOldFormat(
                    accessToken: accessToken,
                    refreshToken: refreshToken,
                    expiry: expiry,
                    email: email,
                    db: db
                )
                
            case .unknown:
                // Dual fallback: try both formats
                let newFormatResult = Result {
                    try injectNewFormat(
                        accessToken: accessToken,
                        refreshToken: refreshToken,
                        expiry: expiry,
                        db: db
                    )
                }
                let oldFormatResult = Result {
                    try injectOldFormat(
                        accessToken: accessToken,
                        refreshToken: refreshToken,
                        expiry: expiry,
                        email: email,
                        db: db
                    )
                }
                
                if case .failure = newFormatResult, case .failure(let oldErr) = oldFormatResult {
                    throw oldErr
                }
            }
            
            // 账号、设备标识和引导状态必须同时提交。任一写入失败或此时被取消，
            // 交由同一连接的 ROLLBACK 撤销，避免在重试间隙暴露不匹配的设备。
            try writeValue(machineId, forKey: Self.serviceMachineIdKey, db: db)
            try writeValue("true", forKey: "antigravityOnboarding", db: db)
            try Task.checkCancellation()
            try executeSimpleStatement("COMMIT;", db: db)
            shouldRollback = false
        }
    }
    
    // MARK: - Format-Specific Injection
    
    /// New format (>= 1.16.5): write to antigravityUnifiedStateSync.oauthToken
    private func injectNewFormat(
        accessToken: String,
        refreshToken: String,
        expiry: Int64,
        db: OpaquePointer
    ) throws {
        let payload = AntigravityProtobufHandler.createNewFormatPayload(
            accessToken: accessToken,
            refreshToken: refreshToken,
            expiry: expiry
        )
        try writeValue(payload, forKey: Self.newFormatKey, db: db)
    }
    
    /// Old format (< 1.16.5): modify existing jetskiStateSync.agentManagerInitState
    private func injectOldFormat(
        accessToken: String,
        refreshToken: String,
        expiry: Int64,
        email: String,
        db: OpaquePointer
    ) throws {
        guard let currentState = try readValue(forKey: Self.oldFormatKey, db: db),
              !currentState.isEmpty else {
            // Old key doesn't exist — likely new-version Antigravity, skip silently
            Log.debug("Old format key not found, skipping old format injection")
            return
        }
        
        let newState = try AntigravityProtobufHandler.injectTokenOldFormat(
            existingBase64: currentState,
            accessToken: accessToken,
            refreshToken: refreshToken,
            expiry: expiry,
            email: email
        )
        
        try writeValue(newState, forKey: Self.oldFormatKey, db: db)
    }
    
    /// Get current token info from database (for detecting active account)
    func getCurrentTokenInfo() async throws -> (accessToken: String?, refreshToken: String?, expiry: Int64?) {
        let currentState = try await readStateValue()
        return try AntigravityProtobufHandler.extractOAuthInfo(base64Data: currentState)
    }
}

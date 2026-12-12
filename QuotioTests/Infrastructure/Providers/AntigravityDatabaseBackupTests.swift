import SQLite3
import XCTest
@testable import QuotioPlus

/// 测试只操作独立目录里的示例表，不启动或停止 IDE，也不访问本机账号与状态数据库。
final class AntigravityDatabaseBackupTests: XCTestCase {
    private func fixture() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: directory) }
        return directory.appendingPathComponent("state.vscdb")
    }

    private func open(_ file: URL) throws -> OpaquePointer {
        var handle: OpaquePointer?
        let result = sqlite3_open(file.path, &handle)
        guard result == SQLITE_OK, let handle else {
            sqlite3_close(handle)
            throw NSError(domain: "SQLite", code: Int(result))
        }
        return handle
    }

    private func execute(_ db: OpaquePointer, _ sql: String) throws {
        let result = sqlite3_exec(db, sql, nil, nil, nil)
        if result != SQLITE_OK { throw NSError(domain: "SQLite", code: Int(result)) }
    }

    private func value(_ db: OpaquePointer) throws -> Int {
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        XCTAssertEqual(sqlite3_prepare_v2(db, "SELECT value FROM ItemTable WHERE key='example'", -1, &statement, nil), SQLITE_OK)
        let query = try XCTUnwrap(statement)
        XCTAssertEqual(sqlite3_step(query), SQLITE_ROW)
        return Int(sqlite3_column_int(query, 0))
    }

    private func rowCount(_ db: OpaquePointer) throws -> Int {
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        XCTAssertEqual(sqlite3_prepare_v2(db, "SELECT count(*) FROM ItemTable", -1, &statement, nil), SQLITE_OK)
        let query = try XCTUnwrap(statement)
        XCTAssertEqual(sqlite3_step(query), SQLITE_ROW)
        return Int(sqlite3_column_int(query, 0))
    }

    @MainActor
    private func performSwitch(_ path: URL, restart: () async throws -> Void) async throws {
        let database = AntigravityDatabaseService(databaseURL: path)
        let backup = try await database.createBackup()
        let auth = try JSONDecoder().decode(AntigravityAuthFile.self, from: Data(
            #"{"access_token":"fixture","email":"fixture@example.invalid"}"#.utf8
        ))
        try await AntigravityAccountSwitcher.applySwitch(
            database: database, backup: backup, devices: AntigravityDeviceManager(),
            profile: .init(machineId: "a", macMachineId: "b", devDeviceId: "test-device", sqmId: "d"),
            auth: auth, format: .newFormat, restart: restart
        )
    }

    @MainActor
    func testSwitchRollsBackBothFilesAndPreservesPermissionsOnRestartFailure() async throws {
        let path = try fixture()
        let db = try open(path)
        defer { sqlite3_close(db) }
        try execute(db, "CREATE TABLE ItemTable(key TEXT PRIMARY KEY, value TEXT)")
        let storage = path.deletingLastPathComponent().appendingPathComponent("storage.json")
        let original = Data(#"{"telemetry":{"existing":true},"custom":"keep"}"#.utf8)
        try original.write(to: storage)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: storage.path)
        do {
            try await performSwitch(path) {
                XCTAssertEqual(try self.rowCount(db), 3)
                let file = try JSONSerialization.jsonObject(with: Data(contentsOf: storage)) as? [String: Any]
                XCTAssertEqual(file?["storage.serviceMachineId"] as? String, "test-device")
                XCTAssertEqual(file?["custom"] as? String, "keep")
                throw CancellationError()
            }
            XCTFail("重启失败不应提交本轮切换")
        } catch is CancellationError {}
        XCTAssertEqual(try rowCount(db), 0)
        XCTAssertEqual(try Data(contentsOf: storage), original)
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: storage.path)[.posixPermissions] as? Int, 0o600)
        XCTAssertFalse(FileManager.default.fileExists(atPath: path.appendingPathExtension("quotio.backup").path))
    }

    @MainActor
    func testDeviceWriteFailureRollsBackTokenAndStorage() async throws {
        let path = try fixture()
        let db = try open(path)
        defer { sqlite3_close(db) }
        // 在令牌已写入但设备标识尚未提交时故障，验证实际事务回滚。
        try execute(db, "CREATE TABLE ItemTable(key TEXT PRIMARY KEY CHECK(key != 'storage.serviceMachineId'), value TEXT)")
        let storage = path.deletingLastPathComponent().appendingPathComponent("storage.json")
        let original = Data("{}".utf8)
        try original.write(to: storage)
        do {
            try await performSwitch(path) { XCTFail("写入失败后不能重启") }
            XCTFail("不应忽略设备标识写入失败")
        } catch AntigravityDatabaseService.DatabaseError.writeFailed {}
        XCTAssertEqual(try rowCount(db), 0)
        XCTAssertEqual(try Data(contentsOf: storage), original)
    }

    @MainActor
    func testRollbackKeepsConcurrentEditAndStillRestoresDatabase() async throws {
        let path = try fixture()
        let db = try open(path)
        defer { sqlite3_close(db) }
        try execute(db, "CREATE TABLE ItemTable(key TEXT PRIMARY KEY, value TEXT)")
        let storage = path.deletingLastPathComponent().appendingPathComponent("storage.json")
        try Data("{}".utf8).write(to: storage)
        let other = Data(#"{"changed":true}"#.utf8)
        do {
            try await performSwitch(path) {
                try other.write(to: storage)
                throw CancellationError()
            }
            XCTFail("冲突不能当成成功")
        } catch AntigravityDatabaseService.DatabaseError.restoreFailed {}
        XCTAssertEqual(try Data(contentsOf: storage), other)
        XCTAssertEqual(try rowCount(db), 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: path.appendingPathExtension("quotio.backup").path))
    }

    @MainActor
    func testDatabaseRestoreFailureDoesNotSkipStorageRollback() async throws {
        let path = try fixture()
        let db = try open(path)
        defer { sqlite3_close(db) }
        try execute(db, "CREATE TABLE ItemTable(key TEXT PRIMARY KEY, value TEXT)")
        let storage = path.deletingLastPathComponent().appendingPathComponent("storage.json")
        let original = Data(#"{"storage.serviceMachineId":"original"}"#.utf8)
        try original.write(to: storage)
        do {
            try await performSwitch(path) {
                // 模拟备份在事务提交后不可读，恢复路径仍应尝试处理另一份文件。
                try Data("invalid".utf8).write(to: path.appendingPathExtension("quotio.backup"))
                throw CancellationError()
            }
            XCTFail("部分恢复失败不能报告切换成功")
        } catch AntigravityDatabaseService.DatabaseError.restoreFailed {}
        XCTAssertEqual(try Data(contentsOf: storage), original)
        XCTAssertEqual(try rowCount(db), 3, "无效备份不能覆盖当前可读的数据库")
    }

    @MainActor
    func testMalformedStorageStopsSwitchButMissingStorageAllowsNewInstall() async throws {
        let path = try fixture()
        let db = try open(path)
        defer { sqlite3_close(db) }
        try execute(db, "CREATE TABLE ItemTable(key TEXT PRIMARY KEY, value TEXT)")
        let storage = path.deletingLastPathComponent().appendingPathComponent("storage.json")
        let malformed = Data("[]".utf8)
        try malformed.write(to: storage)
        do {
            try await performSwitch(path) { XCTFail("不应继续切换") }
            XCTFail("不应覆盖损坏的配置")
        } catch CocoaError.fileReadCorruptFile {}
        XCTAssertEqual(try Data(contentsOf: storage), malformed)
        XCTAssertEqual(try rowCount(db), 0)
        try FileManager.default.removeItem(at: storage)
        try await performSwitch(path) {}
        XCTAssertEqual(try rowCount(db), 3)
        XCTAssertFalse(FileManager.default.fileExists(atPath: storage.path))
    }

    func testHelperRequiresActualExecutableInOriginalBundle() throws {
        let root = try fixture().deletingLastPathComponent()
        let app = root.appendingPathComponent("Antigravity.app")
        let helper = "Antigravity Helper (GPU)"
        let relative = "Contents/Frameworks/\(helper).app/Contents/MacOS/\(helper)"
        let expected = app.appendingPathComponent(relative)
        XCTAssertTrue(AntigravityProcessManager.isBundledHelper(expected, inside: app))
        XCTAssertFalse(AntigravityProcessManager.isBundledHelper(root.appendingPathComponent(relative), inside: app))
        XCTAssertFalse(AntigravityProcessManager.isBundledHelper(app.appendingPathComponent(helper), inside: app))
        let other = root.appendingPathComponent(helper)
        try Data().write(to: other)
        try FileManager.default.createDirectory(at: expected.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: expected, withDestinationURL: other)
        XCTAssertFalse(AntigravityProcessManager.isBundledHelper(expected, inside: app))
    }

    func testBackupIncludesCommittedWALAndRestoresInPlace() async throws {
        let path = try fixture()
        let db = try open(path)
        defer { sqlite3_close(db) }
        try execute(db, """
            PRAGMA journal_mode=WAL;
            PRAGMA wal_autocheckpoint=0;
            CREATE TABLE ItemTable(key TEXT PRIMARY KEY, value INTEGER);
            PRAGMA wal_checkpoint(TRUNCATE);
            INSERT INTO ItemTable VALUES('example', 42);
            """)
        // 保持写连接打开，确认最新提交尚在 WAL，避免测试实际只覆盖普通主文件复制。
        let wal = try FileManager.default.attributesOfItem(atPath: path.path + "-wal")
        XCTAssertGreaterThan(try XCTUnwrap(wal[.size] as? Int), 0)
        let service = AntigravityDatabaseService(databaseURL: path)
        let backup = try await service.createBackup()
        let copy = path.appendingPathExtension("quotio.backup")
        let attributes = try FileManager.default.attributesOfItem(atPath: copy.path)
        XCTAssertEqual(attributes[.posixPermissions] as? Int, 0o600)
        try execute(db, "UPDATE ItemTable SET value=99")
        try await service.restoreFromBackup(backup)
        // 原连接也应看到恢复结果，不能通过删除原库并换一个文件来通过断言。
        XCTAssertEqual(try value(db), 42)
        await service.removeBackup(backup)
        XCTAssertFalse(FileManager.default.fileExists(atPath: copy.path))
        XCTAssertEqual(try value(db), 42)
    }

    func testFailedSnapshotKeepsPriorBackupAndFailedRestoreKeepsCurrentData() async throws {
        let path = try fixture()
        let db = try open(path)
        defer { sqlite3_close(db) }
        let service = AntigravityDatabaseService(databaseURL: path)
        try execute(db, "CREATE TABLE ItemTable(key TEXT, value INTEGER); INSERT INTO ItemTable VALUES('example', 5)")
        let backup = try await service.createBackup()
        try execute(db, "ALTER TABLE ItemTable RENAME TO OtherTable")
        do {
            _ = try await service.createBackup()
            XCTFail("缺少预期表时不能覆盖旧备份")
        } catch AntigravityDatabaseService.DatabaseError.backupFailed {}

        try execute(db, "ALTER TABLE OtherTable RENAME TO ItemTable; UPDATE ItemTable SET value=9")
        try await service.restoreFromBackup(backup)
        XCTAssertEqual(try value(db), 5)
        try execute(db, "UPDATE ItemTable SET value=11")
        try Data("invalid".utf8).write(to: path.appendingPathExtension("quotio.backup"))
        do {
            try await service.restoreFromBackup(backup)
            XCTFail("无效备份必须被拒绝")
        } catch AntigravityDatabaseService.DatabaseError.restoreFailed {}
        XCTAssertEqual(try value(db), 11)
    }

    func testClosedWALDatabaseKeepsItsJournalModeAndSnapshotIsStandalone() async throws {
        let path = try fixture()
        let db = try open(path)
        try execute(db, "PRAGMA journal_mode=WAL; CREATE TABLE ItemTable(key TEXT, value INTEGER); INSERT INTO ItemTable VALUES('example', 7)")
        XCTAssertEqual(sqlite3_close(db), SQLITE_OK)
        let service = AntigravityDatabaseService(databaseURL: path)
        let backup = try await service.createBackup()
        // WAL 文件头的读写版本为 2，单文件备份为 1。只允许临时副本改变模式。
        let copy = path.appendingPathExtension("quotio.backup")
        XCTAssertEqual(try Data(contentsOf: path).dropFirst(18).first, 2)
        XCTAssertEqual(try Data(contentsOf: copy).dropFirst(18).first, 1)
        try await service.restoreFromBackup(backup)
        let restored = try open(path)
        defer { sqlite3_close(restored) }
        XCTAssertEqual(try value(restored), 7)
        XCTAssertEqual(try Data(contentsOf: path).dropFirst(18).first, 2)
    }
}

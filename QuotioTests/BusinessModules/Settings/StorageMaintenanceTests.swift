import XCTest
@testable import QuotioPlus

/// 所有清理测试只使用临时数据库；不启动真实客户端扫描、不清理用户缓存或生产统计。
@MainActor
final class StorageMaintenanceTests: XCTestCase {
    private enum TestError: Error { case preparation, invalidation }

    private func location() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("storage-maintenance-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root.appendingPathComponent("analytics.sqlite")
    }

    /// 最小列集合与生产统计表对应，额外汇总表用于验证未来 client_usage_ 表仍被同模块清理覆盖。
    private func seededDatabase(_ url: URL) throws -> AnalyticsDatabase {
        let database = AnalyticsDatabase(url: url)
        for table in ["cpa_events", "cpa_daily_buckets", "cpa_historical_buckets", "cpa_legacy_dedup_ids", "cpa_metadata",
                      "cpa_model_prices", "call_daily", "call_agent_daily", "call_inventory", "call_source_status", "call_scan_checkpoint",
                      "client_usage_checkpoints", "client_usage_status", "client_usage_metadata", "client_usage_line_files",
                      "client_usage_codex_files", "client_usage_opencode_state", "client_usage_opencode_revisions", "client_usage_future_summary",
                      "unrelated_configuration"] {
            try database.execute("CREATE TABLE \(table)(id INTEGER PRIMARY KEY)")
            try database.execute("INSERT INTO \(table) VALUES(1)")
        }
        try database.execute("CREATE TABLE client_usage_records(scope TEXT, id INTEGER)")
        try database.execute("INSERT INTO client_usage_records VALUES('ledger',1),('scan:missing-source',1)")
        try database.execute("CREATE TABLE call_meta(id INTEGER PRIMARY KEY, generated_at REAL, schema_version INTEGER, aggregation_timezone TEXT)")
        try database.execute("INSERT INTO call_meta VALUES(1,100,7,'Asia/Shanghai')")
        return database
    }

    func testInspectWithoutDatabaseDoesNotCreateStorage() async throws {
        let url = try location()
        let snapshot = try await StorageMaintenanceStore(databaseURL: url).inspect()
        XCTAssertEqual(snapshot.totalBytes, 0)
        XCTAssertTrue(snapshot.recordCounts.isEmpty)
        XCTAssertTrue(snapshot.canClear(.callAnalytics), "首次采集前也可设定工具调用起点")
        XCTAssertTrue(snapshot.canClear(.dashboard), "本地无用量也可清除 CPA 队列中的积压记录")
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }

    func testInspectCountsLedgerWithoutDoubleCountingScanInputs() async throws {
        let url = try location()
        let database = try seededDatabase(url)
        let snapshot = try await StorageMaintenanceStore(databaseURL: url).inspect()
        XCTAssertEqual(snapshot.recordCounts[.dashboard], 2)
        XCTAssertEqual(snapshot.recordCounts[.clientUsage], 1)
        XCTAssertEqual(snapshot.recordCounts[.callAnalytics], 2)
        XCTAssertGreaterThan(snapshot.totalBytes, 0)
        XCTAssertEqual(try database.scalarInt("SELECT COUNT(*) FROM client_usage_records"), 2)
    }

    func testScanOnlyClientUsageCanBeClearedWithZeroDisplayedRecords() async throws {
        let url = try location()
        let database = try seededDatabase(url)
        let store = StorageMaintenanceStore(databaseURL: url)
        try database.execute("DELETE FROM client_usage_records WHERE scope='ledger'")
        let before = try await store.inspect()
        XCTAssertEqual(before.recordCounts[.clientUsage], 0)
        XCTAssertTrue(before.canClear(.clientUsage))

        _ = try await store.clearStatistics([.clientUsage])
        let after = try await store.inspect()
        XCTAssertEqual(after.recordCounts[.clientUsage], 0)
        XCTAssertFalse(after.canClear(.clientUsage), "扫描输入和检查点已清除")
        XCTAssertEqual(after.recordCounts[.dashboard], before.recordCounts[.dashboard])
    }

    func testClearClientModuleIncludesScanFactsButPreservesOtherModulesAndConfiguration() async throws {
        let url = try location()
        let database = try seededDatabase(url)
        let result = try await StorageMaintenanceStore(databaseURL: url).clearStatistics([.clientUsage])
        XCTAssertGreaterThan(result.deletedCounts[.clientUsage] ?? 0, 2)
        XCTAssertNil(result.deletedCounts[.dashboard])
        for table in ["client_usage_records", "client_usage_checkpoints", "client_usage_codex_files", "client_usage_future_summary"] {
            XCTAssertEqual(try database.scalarInt("SELECT COUNT(*) FROM \(table)"), 0)
        }
        for table in ["cpa_events", "call_daily", "cpa_model_prices", "unrelated_configuration"] {
            XCTAssertEqual(try database.scalarInt("SELECT COUNT(*) FROM \(table)"), 1)
        }
        for migration in ["client-usage-ledger-v1", "client-usage-line-cache-v2-claude", "client-usage-line-cache-v2-pi",
                          "client-usage-codex-cache-v2", "client-usage-opencode-cache-v1"] {
            XCTAssertTrue(try database.hasMigration(migration))
        }
        XCTAssertFalse(try database.hasMigration("cpa-unified-storage-v1"))
        XCTAssertNil(try database.scalarInt("SELECT 1 FROM sqlite_master WHERE name='call_analytics_reset'"))
    }

    func testClearDashboardPreservesPricesAndExistingMigrationMarkers() async throws {
        let url = try location()
        let database = try seededDatabase(url)
        try database.markMigration("unrelated-migration")
        let result = try await StorageMaintenanceStore(databaseURL: url).clearStatistics([.dashboard])
        XCTAssertEqual(result.deletedCounts[.dashboard], 5)
        XCTAssertEqual(try database.scalarInt("SELECT COUNT(*) FROM cpa_model_prices"), 1)
        XCTAssertEqual(try database.scalarInt("SELECT COUNT(*) FROM cpa_events"), 0)
        XCTAssertTrue(try database.hasMigration("cpa-unified-storage-v1"))
        XCTAssertTrue(try database.hasMigration("unrelated-migration"))
    }

    func testClearCallsKeepsArchiveTimeZoneAndResetsCollectionDate() async throws {
        let url = try location()
        let database = try seededDatabase(url)
        _ = try await StorageMaintenanceStore(databaseURL: url).clearStatistics([.callAnalytics])
        XCTAssertEqual(try database.scalarInt("SELECT COUNT(*) FROM call_daily"), 0)
        XCTAssertEqual(try database.scalarText("SELECT aggregation_timezone FROM call_meta"), "Asia/Shanghai")
        XCTAssertEqual(try database.scalarInt("SELECT schema_version FROM call_meta"), 7)
        XCTAssertLessThan(try XCTUnwrap(database.scalarInt("SELECT CAST(generated_at AS INTEGER) FROM call_meta")), 0)
        XCTAssertTrue(try database.hasMigration("call_analytics_json_v1"))
    }

    /// 后续模块失败必须恢复已删调用、指纹、时间与代次，而非只恢复发起这个错误的模块。
    func testBackwardClockPreservesAllSelectedModulesAndExplainsRetry() async throws {
        let url = try location()
        let database = try seededDatabase(url)
        let initial = StorageMaintenanceStore(databaseURL: url, callResetClock: { Date(timeIntervalSince1970: 200) })
        _ = try await initial.clearStatistics([.callAnalytics])
        try database.execute("INSERT INTO call_daily VALUES(2)")
        try database.execute("INSERT INTO call_scan_checkpoint VALUES(2)")
        let earlier = StorageMaintenanceStore(databaseURL: url, callResetClock: { Date(timeIntervalSince1970: 150) })
        var resumes = 0
        let service = StorageMaintenanceService(store: earlier, prepare: {}, invalidate: { _ in
            XCTFail("时钟回拨时不能发布未提交的空快照")
        }, resume: { resumes += 1 }, clearCaches: {})
        await service.inspect()
        await service.clearStatistics(Set(AnalyticsStorageModule.allCases))
        XCTAssertEqual(resumes, 1)
        XCTAssertFalse(service.isBusy)
        XCTAssertEqual(service.errorKey, "storage.data.clockMovedBackward")
        XCTAssertNil(service.lastClearResult)
        XCTAssertNil(service.messageKey)
        // 仪表盘概况同时包含一条 CPA 事件和一个旧版本历史桶。
        XCTAssertEqual(service.snapshot?.recordCounts[.dashboard], 2)
        for table in ["cpa_events", "cpa_historical_buckets", "call_daily", "call_scan_checkpoint", "client_usage_checkpoints"] {
            XCTAssertEqual(try database.scalarInt("SELECT COUNT(*) FROM \(table)"), 1)
        }
        XCTAssertEqual(try database.scalarInt("SELECT generation FROM call_analytics_reset"), 1)
        XCTAssertEqual(try database.scalarInt("SELECT CAST(cleared_at AS INTEGER) FROM call_analytics_reset"), 200)

        // 其他模块仍能单独清理；校时后原入口可以重试，代次只推进一次。
        _ = try await earlier.clearStatistics([.dashboard])
        XCTAssertEqual(try database.scalarInt("SELECT COUNT(*) FROM cpa_events"), 0)
        _ = try await initial.clearStatistics([.callAnalytics])
        XCTAssertEqual(try database.scalarInt("SELECT generation FROM call_analytics_reset"), 2)
        XCTAssertEqual(try database.scalarInt("SELECT COUNT(*) FROM call_daily"), 0)
    }

    func testLaterModuleFailureRollsBackCallResetAndCheckpoints() async throws {
        let url = try location()
        let database = try seededDatabase(url)
        _ = try await StorageMaintenanceStore(databaseURL: url, callResetClock: { Date(timeIntervalSince1970: 100) })
            .clearStatistics([.callAnalytics])
        let generation = try XCTUnwrap(database.scalarInt("SELECT generation FROM call_analytics_reset WHERE id=1"))
        let store = StorageMaintenanceStore(databaseURL: url, callResetClock: { Date(timeIntervalSince1970: 200) })
        // 删除夹具墓碑以覆盖失败时本事务新增的调用迁移标记，而不接触真实归档。
        try database.execute("DELETE FROM analytics_migrations WHERE id='call_analytics_json_v1'")
        try database.execute("INSERT INTO call_daily VALUES(1)")
        try database.execute("INSERT INTO call_scan_checkpoint VALUES(1)")
        try database.execute("UPDATE call_meta SET generated_at=200")
        try database.execute("CREATE TABLE quota_history_samples(id INTEGER PRIMARY KEY, observed_at REAL)")
        try database.execute("INSERT INTO quota_history_samples VALUES(1,101)")
        try database.execute("""
            CREATE TRIGGER reject_quota_clear BEFORE DELETE ON quota_history_samples
            BEGIN SELECT RAISE(ABORT, 'fixture quota failure'); END
            """)
        do {
            _ = try await store.clearStatistics(Set(AnalyticsStorageModule.allCases))
            XCTFail("限额删除故障应使整个维护事务失败")
        } catch let AnalyticsDatabase.DatabaseError.sqlite(_, message) {
            XCTAssertEqual(message, "fixture quota failure")
        }
        XCTAssertEqual(try database.scalarInt("SELECT COUNT(*) FROM call_daily"), 1)
        XCTAssertEqual(try database.scalarInt("SELECT COUNT(*) FROM call_scan_checkpoint"), 1)
        XCTAssertEqual(try database.scalarInt("SELECT CAST(generated_at AS INTEGER) FROM call_meta"), 200)
        XCTAssertEqual(try database.scalarInt("SELECT CAST(cleared_at AS INTEGER) FROM call_analytics_reset WHERE id=1"), 100)
        XCTAssertEqual(try database.scalarInt("SELECT generation FROM call_analytics_reset WHERE id=1"), generation)
        XCTAssertEqual(try database.scalarInt("SELECT COUNT(*) FROM quota_history_samples"), 1)
        XCTAssertFalse(try database.hasMigration("cpa-unified-storage-v1"))
        XCTAssertFalse(try database.hasMigration("call_analytics_json_v1"))

        // 单选其他模块不动已有边界；下一次成功清理调用才更新同一行并补回墓碑。
        _ = try await store.clearStatistics([.dashboard])
        XCTAssertEqual(try database.scalarInt("SELECT CAST(cleared_at AS INTEGER) FROM call_analytics_reset"), 100)
        XCTAssertEqual(try database.scalarInt("SELECT generation FROM call_analytics_reset"), generation)
        _ = try await store.clearStatistics([.callAnalytics])
        XCTAssertEqual(try database.scalarInt("SELECT COUNT(*) FROM call_analytics_reset"), 1)
        XCTAssertEqual(try database.scalarInt("SELECT CAST(cleared_at AS INTEGER) FROM call_analytics_reset"), 200)
        XCTAssertGreaterThan(try XCTUnwrap(database.scalarInt("SELECT generation FROM call_analytics_reset")), generation)
        XCTAssertTrue(try database.hasMigration("call_analytics_json_v1"))
    }

    func testClearUninitializedModuleCreatesMigrationTombstonesWithoutOldImport() async throws {
        let url = try location()
        let before = Date().addingTimeInterval(-1)
        let result = try await StorageMaintenanceStore(databaseURL: url).clearStatistics(Set(AnalyticsStorageModule.allCases))
        let database = AnalyticsDatabase(url: url)
        XCTAssertEqual(result.totalDeletedCount, 0)
        XCTAssertTrue(try database.hasMigration("client-usage-ledger-v1"))
        XCTAssertTrue(try database.hasMigration("cpa-unified-storage-v1"))
        XCTAssertTrue(try database.hasMigration("call_analytics_json_v1"))

        // 首次启动的新账本从磁盘读取清除边界，即使此前还没有 CPA 表、事件或缓存。
        let after = Date().addingTimeInterval(1)
        let reopened = UsageLedger(databaseURL: url)
        let snapshot = try await reopened.ingest([
            UsageRecord(timestamp: before, provider: "fixture", model: "queued", tokens: .init(input: 23)),
            UsageRecord(timestamp: after, provider: "fixture", model: "new", tokens: .init(input: 7)),
        ], collectedAt: after)
        XCTAssertEqual(snapshot.buckets.map(\.model), ["new"])
        XCTAssertEqual(snapshot.totals.totalTokens, 7)
    }

    func testFailedBoundaryWriteRollsBackCPAClear() async throws {
        let url = try location()
        let database = try seededDatabase(url)
        try CPAUsageEventStore.recordClear(in: database, at: (100, 42))
        try database.execute("""
            CREATE TRIGGER reject_boundary BEFORE UPDATE ON cpa_usage_reset
            BEGIN SELECT RAISE(ABORT, 'fixture boundary failure'); END
            """)
        do {
            _ = try await StorageMaintenanceStore(databaseURL: url).clearStatistics([.dashboard])
            XCTFail("清除边界写入失败后必须回滚 CPA 用量删除")
        } catch let AnalyticsDatabase.DatabaseError.sqlite(_, message) {
            XCTAssertEqual(message, "fixture boundary failure")
        }
        XCTAssertEqual(try database.scalarInt("SELECT COUNT(*) FROM cpa_events"), 1)
        XCTAssertEqual(try database.scalarInt("SELECT COUNT(*) FROM cpa_daily_buckets"), 1)
        XCTAssertEqual(try database.scalarInt("SELECT cleared_seconds FROM cpa_usage_reset"), 100)
        XCTAssertEqual(try database.scalarInt("SELECT cleared_nanoseconds FROM cpa_usage_reset"), 42)
        XCTAssertFalse(try database.hasMigration("cpa-unified-storage-v1"))
    }

    func testCPAExecutionTimesOnBothSidesOfClearInSameMillisecond() async throws {
        let url = try location()
        let cutoff: UsageRecord.ExecutionStart = (1_796_007_600, 123_500_000)
        let database = AnalyticsDatabase(url: url)
        try database.transaction { try CPAUsageEventStore.recordClear(in: database, at: cutoff) }
        let batch = try JSONDecoder().decode(UsageQueueBatch.self, from: Data("""
            [
              {"timestamp":"2026-11-30T03:00:00.123499999Z","model":"before","tokens":{"total_tokens":3}},
              {"timestamp":"2026-11-30T03:00:00.123500000Z","model":"equal","tokens":{"total_tokens":5}},
              {"timestamp":"2026-11-30T11:00:00.123500001+08:00","model":"after","request_id":"new","tokens":{"total_tokens":7}},
              {"timestamp":"2026-11-30T23:59:59.999999999Z","model":"midnight","tokens":{"total_tokens":11}}
            ]
            """.utf8))
        XCTAssertEqual(batch.records.count, 4)
        let newest = try XCTUnwrap(batch.records.first(where: { $0.model == "after" }))
        XCTAssertEqual(newest.deduplicationID, "6cbb49eac7e9a09b365b1a63af2072f875d1435cf56564fe72467cac2baa6cb5",
                       "使用旧毫秒时间生成的固定去重身份")
        let roundTrip = try JSONDecoder().decode(UsageRecord.self, from: JSONEncoder().encode(newest))
        XCTAssertEqual(roundTrip.deduplicationID, newest.deduplicationID)
        XCTAssertEqual(roundTrip.executionStart?.nanoseconds, 123_500_001)

        // 以 1 纳秒区分边界，且午夜前最后一纳秒仍进原日桶。
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = try XCTUnwrap(TimeZone(secondsFromGMT: 0))
        let now = Date(timeIntervalSince1970: TimeInterval(cutoff.seconds))
        let snapshot = try await UsageLedger(databaseURL: url, calendar: utc).ingest(batch.records, collectedAt: now)
        XCTAssertEqual(snapshot.buckets.map(\.model).sorted(), ["after", "midnight"])
        XCTAssertEqual(snapshot.buckets.map(\.day), [utc.startOfDay(for: now), utc.startOfDay(for: now)])
        XCTAssertEqual(snapshot.totals.totalTokens, 18)
    }

    func testFailureRollsBackEverySelectedModuleAndMigrationMarker() async throws {
        let url = try location()
        let database = try seededDatabase(url)
        try database.execute("CREATE TRIGGER reject_cleanup BEFORE DELETE ON client_usage_records BEGIN SELECT RAISE(ABORT,'fixture failure'); END")
        do {
            _ = try await StorageMaintenanceStore(databaseURL: url).clearStatistics([.dashboard, .clientUsage])
            XCTFail("被拒绝的删除应抛出错误")
        } catch { }
        XCTAssertEqual(try database.scalarInt("SELECT COUNT(*) FROM cpa_events"), 1)
        XCTAssertEqual(try database.scalarInt("SELECT COUNT(*) FROM client_usage_records"), 2)
        XCTAssertEqual(try database.scalarInt("SELECT COUNT(*) FROM client_usage_checkpoints"), 1)
        XCTAssertFalse(try database.hasMigration("cpa-unified-storage-v1"))
        XCTAssertFalse(try database.hasMigration("client-usage-ledger-v1"))
    }

    func testClientPrefixCannotTurnDatabaseIdentifierIntoSQL() async throws {
        let url = try location()
        let database = try seededDatabase(url)
        try database.execute("CREATE TABLE \"client_usage_x; DROP TABLE cpa_events\"(id INTEGER)")
        try database.execute("INSERT INTO \"client_usage_x; DROP TABLE cpa_events\" VALUES(1)")
        _ = try await StorageMaintenanceStore(databaseURL: url).clearStatistics([.clientUsage])
        XCTAssertEqual(try database.scalarInt("SELECT COUNT(*) FROM cpa_events"), 1)
        XCTAssertEqual(try database.scalarInt("SELECT COUNT(*) FROM \"client_usage_x; DROP TABLE cpa_events\""), 1)
    }

    func testCompactionReclaimsFreePagesAndPreservesStatistics() async throws {
        let url = try location()
        let database = try seededDatabase(url)
        try database.execute("CREATE TABLE temporary_payload(id INTEGER PRIMARY KEY, payload BLOB)")
        try database.transaction {
            for index in 0..<64 {
                try database.execute("INSERT INTO temporary_payload VALUES(?,?)", [.integer(Int64(index)), .blob(Data(repeating: 1, count: 16_384))])
            }
        }
        let before = try XCTUnwrap(database.scalarInt("PRAGMA page_count"))
        try database.execute("DELETE FROM temporary_payload")
        let snapshot = try await StorageMaintenanceStore(databaseURL: url).compact()
        XCTAssertLessThan(try XCTUnwrap(database.scalarInt("PRAGMA page_count")), before)
        XCTAssertEqual(snapshot.recordCounts[.clientUsage], 1)
        XCTAssertEqual(try database.scalarInt("SELECT COUNT(*) FROM cpa_model_prices"), 1)
    }

    func testServiceWaitsForPrepareThenInvalidatesAfterCommitAndResumes() async throws {
        let url = try location()
        let database = try seededDatabase(url)
        var events: [String] = []
        let service = StorageMaintenanceService(store: StorageMaintenanceStore(databaseURL: url), prepare: {
            events.append("prepare")
            // 模拟维护屏障等待最后一笔在途写入完成；该行必须包含在本次清理中。
            try database.execute("INSERT INTO cpa_events VALUES(2)")
        }, invalidate: { modules in
            XCTAssertEqual(modules, [.dashboard])
            XCTAssertEqual(try database.scalarInt("SELECT COUNT(*) FROM cpa_events"), 0)
            events.append("invalidate")
        }, resume: { events.append("resume") }, clearCaches: { XCTFail("清统计不能调用缓存路径") })
        await service.clearStatistics([.dashboard])
        XCTAssertEqual(events, ["prepare", "invalidate", "resume"])
        XCTAssertEqual(service.messageKey, "storage.data.cleared")
        XCTAssertNil(service.errorKey)
        XCTAssertFalse(service.isBusy)
        XCTAssertEqual(service.lastClearResult?.deletedCounts[.dashboard], 6)
        XCTAssertEqual(service.snapshot?.recordCounts[.dashboard], 0)
        XCTAssertEqual(service.snapshot?.recordCounts[.clientUsage], 1)
    }

    func testPreparationFailureResumesWithoutDeletingAnything() async throws {
        let url = try location()
        let database = try seededDatabase(url)
        var resumed = false
        let service = StorageMaintenanceService(store: StorageMaintenanceStore(databaseURL: url), prepare: {
            throw TestError.preparation
        }, invalidate: { _ in XCTFail("准备失败不能失效数据") }, resume: { resumed = true }, clearCaches: { })
        await service.clearStatistics([.dashboard])
        XCTAssertTrue(resumed)
        XCTAssertEqual(service.errorKey, "storage.data.failed")
        XCTAssertEqual(try database.scalarInt("SELECT COUNT(*) FROM cpa_events"), 1)
        XCTAssertFalse(service.isBusy)
    }

    func testPostCommitInvalidationFailureClearlyReportsThatDataWasCleared() async throws {
        let url = try location()
        let database = try seededDatabase(url)
        var resumed = false
        let service = StorageMaintenanceService(store: StorageMaintenanceStore(databaseURL: url), prepare: { },
            invalidate: { _ in throw TestError.invalidation }, resume: { resumed = true }, clearCaches: { })
        await service.clearStatistics([.dashboard])
        XCTAssertTrue(resumed)
        XCTAssertEqual(service.errorKey, "storage.data.clearedRefreshFailed")
        XCTAssertNil(service.messageKey)
        XCTAssertEqual(try database.scalarInt("SELECT COUNT(*) FROM cpa_events"), 0)
        XCTAssertNotNil(service.lastClearResult)
        XCTAssertEqual(service.snapshot?.recordCounts[.dashboard], 0)
        XCTAssertEqual(service.snapshot?.recordCounts[.clientUsage], 1)
    }

    func testCacheCleanupRetainsScanOnlyHistoryAndPreventsOverlappingDataDeletion() async throws {
        let url = try location()
        let database = try seededDatabase(url)
        var continuation: CheckedContinuation<Void, Never>?
        var cacheCleared = false
        var resumed = 0
        let service = StorageMaintenanceService(store: StorageMaintenanceStore(databaseURL: url), prepare: {
            await withCheckedContinuation { continuation = $0 }
        }, invalidate: { _ in XCTFail("缓存路径不清除统计") }, resume: { resumed += 1 }, clearCaches: { cacheCleared = true })
        let first = Task { await service.clearCaches() }
        while continuation == nil { await Task.yield() }
        XCTAssertTrue(service.isBusy)
        await service.clearStatistics([.clientUsage])
        continuation?.resume()
        await first.value
        XCTAssertTrue(cacheCleared)
        XCTAssertEqual(resumed, 1)
        XCTAssertEqual(try database.scalarInt("SELECT COUNT(*) FROM client_usage_records WHERE scope='scan:missing-source'"), 1)
        XCTAssertEqual(try database.scalarInt("SELECT COUNT(*) FROM client_usage_checkpoints"), 1)
        XCTAssertEqual(service.messageKey, "storage.cache.cleared")
    }
}

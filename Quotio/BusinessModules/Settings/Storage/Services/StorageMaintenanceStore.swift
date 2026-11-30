import Foundation
import SQLite3

/// 清理范围覆盖原统计页面和本地额度历史；账户凭据、模型价格、代理安装和源日志不属于统计清理。
/// 原始值同时用于界面的稳定身份，不能根据本地化标题推断数据库表名。
nonisolated enum AnalyticsStorageModule: String, CaseIterable, Sendable, Identifiable {
    case dashboard, clientUsage, callAnalytics, quotaHistory

    var id: String { rawValue }
    var titleKey: String { "storage.module." + rawValue }
}

/// 文件大小与记录行数由后台读取，不构造完整事件数组，也不把 WAL 当成可单独删除的缓存。
nonisolated struct AnalyticsStorageSnapshot: Equatable, Sendable {
    let databaseBytes: Int64
    let walBytes: Int64
    let recordCounts: [AnalyticsStorageModule: Int64]
    /// 展示行数可能为零，索引、待投影的事实和扫描进度仍可清理。
    let modulesWithClearableData: Set<AnalyticsStorageModule>

    var totalBytes: Int64 { databaseBytes + walBytes }

    /// 工具调用与 CPA 用量在本地尚无记录时也可设置起点，CPA 队列可能仍有未同步记录。
    func canClear(_ module: AnalyticsStorageModule) -> Bool {
        module == .callAnalytics || module == .dashboard || modulesWithClearableData.contains(module)
    }
}

/// 删除数量包含选定模块的事实、汇总、索引和水位行；它与用户实际调用次数是不同概念。
nonisolated struct AnalyticsStorageClearResult: Equatable, Sendable {
    let deletedCounts: [AnalyticsStorageModule: Int64]
    var totalDeletedCount: Int64 { deletedCounts.values.reduce(0, +) }
}

/// 仅在上层暂停并等待所有统计写入结束后执行维护事务。
/// 不删除数据库文件及其 WAL/SHM，也不通过重新建库破坏其他模块或遗失迁移标记。
actor StorageMaintenanceStore {
    private let database: AnalyticsDatabase
    private let callResetClock: @Sendable () -> Date

    init(databaseURL: URL = AnalyticsDatabase.defaultURL(), callResetClock: @escaping @Sendable () -> Date = { Date() }) {
        database = AnalyticsDatabase(url: databaseURL)
        self.callResetClock = callResetClock
    }

    /// 概况只执行标量查询；未建立数据库时返回空概况，不为了显示页面创建空库。
    func inspect() throws -> AnalyticsStorageSnapshot {
        guard FileManager.default.fileExists(atPath: database.url.path) else {
            return AnalyticsStorageSnapshot(databaseBytes: 0, walBytes: 0, recordCounts: [:], modulesWithClearableData: [])
        }
        let tables = try existingTables()
        var counts: [AnalyticsStorageModule: Int64] = [:]
        var modulesWithClearableData = Set<AnalyticsStorageModule>()
        for module in AnalyticsStorageModule.allCases {
            switch module {
            case .dashboard:
                counts[module] = try count("cpa_events", existing: tables)
                    + count("cpa_historical_buckets", existing: tables)
            case .clientUsage:
                // 扫描输入与展示账本可能保存同一个事件；概况只计账本，避免把双 scope 当成两次用量。
                counts[module] = tables.contains("client_usage_records")
                    ? try database.scalarInt("SELECT COUNT(*) FROM client_usage_records WHERE scope='ledger'") ?? 0 : 0
            case .quotaHistory:
                counts[module] = try count("quota_history_samples", existing: tables)
            case .callAnalytics:
                counts[module] = try count("call_daily", existing: tables)
                    + count("call_agent_daily", existing: tables)
            }
            // 复用删除白名单；只探测是否存在一行，无需再对扫描或索引表执行 COUNT。
            if try (counts[module] ?? 0) > 0 || Self.clearableTables(for: module, existing: tables).contains(where: {
                try database.scalarInt("SELECT 1 FROM \($0) LIMIT 1") != nil
            }) {
                modulesWithClearableData.insert(module)
            }
        }
        return AnalyticsStorageSnapshot(databaseBytes: try size(of: database.url),
            walBytes: try size(of: URL(fileURLWithPath: database.url.path + "-wal")), recordCounts: counts,
            modulesWithClearableData: modulesWithClearableData)
    }

    /// 所选模块在同一个事务中删除，任一 SQL 失败或任务取消均整体回滚。
    /// 保留并补齐旧版本迁移标记。工具调用和 CPA 用量按各自的清除边界过滤后续采集。
    func clearStatistics(_ modules: Set<AnalyticsStorageModule>) throws -> AnalyticsStorageClearResult {
        guard !modules.isEmpty else { return AnalyticsStorageClearResult(deletedCounts: [:]) }
        return try database.transaction {
            let tables = try existingTables()
            // 必须在 DELETE 前读取已保存的最大源时间；包含未来容差和时钟回拨时的旧样本。
            // 尚未采样时也保存全局清理水位，避免首次出现的旧缓存被误认为清理后的新历史。
            var historyWatermark = Date().timeIntervalSince1970
            if modules.contains(.quotaHistory), tables.contains("quota_history_samples") {
                let latest = try database.query("SELECT MAX(observed_at) FROM quota_history_samples") {
                    sqlite3_column_type($0, 0) == SQLITE_NULL ? historyWatermark : sqlite3_column_double($0, 0)
                }.first ?? historyWatermark
                historyWatermark = max(historyWatermark, latest)
            }
            var deletedCounts: [AnalyticsStorageModule: Int64] = [:]
            for module in AnalyticsStorageModule.allCases where modules.contains(module) {
                var deleted: Int64 = 0
                for table in Self.clearableTables(for: module, existing: tables) {
                    try Task.checkCancellation()
                    try database.execute("DELETE FROM \(table)")
                    deleted += Int64(database.changes)
                }
                if module == .quotaHistory {
                    // 与事实删除同事务保存水位，旧菜单快照不会因下一次通知重新恢复已清历史。
                    try database.execute("CREATE TABLE IF NOT EXISTS quota_history_meta(key TEXT PRIMARY KEY,value REAL NOT NULL)")
                    try database.execute("INSERT INTO quota_history_meta(key,value) VALUES('cleared.all',?) ON CONFLICT(key) DO UPDATE SET value=MAX(value,excluded.value)",
                                         [.real(historyWatermark)])
                }
                if module == .callAnalytics {
                    if tables.contains("call_meta") {
                        // 快照时间只描述采集的新鲜度；保留时区和 schema，不把它当作重置水位。
                        try database.execute("UPDATE call_meta SET generated_at=?", [.real(Date.distantPast.timeIntervalSince1970)])
                    }
                    // 冷库也必须发布代次：边界、汇总、指纹和旧导入墓碑随同一个事务提交或回滚。
                    try advanceCallReset(tableExists: tables.contains("call_analytics_reset"))
                }
                for migration in Self.legacyMigrations(for: module) {
                    try database.markMigration(migration)
                }
                deletedCounts[module] = deleted
            }
            if modules.contains(.dashboard) {
                // 单项清除和全部清除共享此事务。尽量靠近提交时间建立 CPA 起点，丢弃此前发起的执行。
                try CPAUsageEventStore.recordClear(in: database)
            }
            return AnalyticsStorageClearResult(deletedCounts: deletedCounts)
        }
    }

    /// 只在清理事务持有写锁时调用。旧表临时以 0 补列，再递增到 1；迁移失败不会留下半升级的表。
    private func advanceCallReset(tableExists: Bool) throws {
        // SQLite 整数加法溢出会转为 REAL；约束迫使事务失败，而不是提交重复代次。
        let generationColumn = "generation INTEGER NOT NULL DEFAULT 0 CHECK(typeof(generation)='integer' AND generation>=0)"
        if !tableExists {
            try database.execute("""
                CREATE TABLE call_analytics_reset (
                    id INTEGER PRIMARY KEY CHECK(id=1), cleared_at REAL NOT NULL, \(generationColumn))
                """)
        } else if try database.scalarInt("SELECT 1 FROM pragma_table_info('call_analytics_reset') WHERE name='generation'") == nil {
            try database.execute("ALTER TABLE call_analytics_reset ADD COLUMN \(generationColumn)")
        }
        // 代次从已提交的单行递增，而非取墙钟或进程内计数，独立连接和重启也不会重用代次。
        try database.execute("""
            INSERT INTO call_analytics_reset(id,cleared_at,generation) VALUES(1,?,1)
            ON CONFLICT(id) DO UPDATE SET cleared_at=excluded.cleared_at, generation=call_analytics_reset.generation+1
            """, [.real(callResetClock().timeIntervalSince1970)])
    }

    /// DELETE 后的空闲页可供后续写入复用；用户显式执行此动作才重排数据库并尝试归还磁盘空间。
    /// VACUUM 不能位于写事务内。上层持有维护屏障，失败只报告整理失败，不再删除任何统计。
    func compact() throws -> AnalyticsStorageSnapshot {
        guard FileManager.default.fileExists(atPath: database.url.path) else { return try inspect() }
        try Task.checkCancellation()
        try database.execute("VACUUM")
        let busy = try database.query("PRAGMA wal_checkpoint(TRUNCATE)") { sqlite3_column_int($0, 0) }.first ?? 0
        guard busy == 0 else { throw AnalyticsDatabase.DatabaseError.sqlite(SQLITE_BUSY, "统计数据库仍有正在使用的读取连接") }
        return try inspect()
    }

    private func existingTables() throws -> Set<String> {
        Set(try database.query("SELECT name FROM sqlite_master WHERE type='table'") { statement in
            sqlite3_column_text(statement, 0).map { String(cString: $0) } ?? ""
        })
    }

    private func count(_ table: String, existing: Set<String>) throws -> Int64 {
        guard existing.contains(table) else { return 0 }
        return try database.scalarInt("SELECT COUNT(*) FROM \(table)") ?? 0
    }

    private func size(of url: URL) throws -> Int64 {
        guard FileManager.default.fileExists(atPath: url.path) else { return 0 }
        try AnalyticsDatabase.validate(url)
        return (try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value ?? 0
    }

    /// 所有表名由应用维护白名单决定。client_usage_ 前缀覆盖同模块新增的可重建汇总表，
    /// 同时拒绝标点、引号等标识符，绝不把数据库内任意字符串直接拼入清除语句。
    private static func clearableTables(for module: AnalyticsStorageModule, existing: Set<String>) -> [String] {
        let allowed: Set<String>
        switch module {
        case .quotaHistory:
            allowed = ["quota_history_samples"]
        case .dashboard:
            allowed = ["cpa_events", "cpa_daily_buckets", "cpa_historical_buckets", "cpa_legacy_dedup_ids", "cpa_metadata"]
        case .clientUsage:
            allowed = existing.filter {
                $0.hasPrefix("client_usage_") && $0.range(of: "^[a-z0-9_]+$", options: .regularExpression) != nil
            }
        case .callAnalytics:
            allowed = ["call_daily", "call_agent_daily", "call_inventory", "call_source_status", "call_scan_checkpoint"]
        }
        return existing.intersection(allowed).sorted()
    }

    private static func legacyMigrations(for module: AnalyticsStorageModule) -> [String] {
        switch module {
        case .quotaHistory: []
        case .dashboard: ["cpa-unified-storage-v1"]
        case .clientUsage:
            ["client-usage-ledger-v1", "client-usage-line-cache-v2-claude", "client-usage-line-cache-v2-pi",
             "client-usage-codex-cache-v2", "client-usage-opencode-cache-v1"]
        case .callAnalytics: ["call_analytics_json_v1"]
        }
    }
}

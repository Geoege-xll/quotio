import Foundation
import SQLite3

/// 设置维护和调用归档使用各自的 SQLite 连接，但必须以同一规则读取和升级清零记录。
/// 时间仅判断来源中的调用何时发起，代次专门拦截跨清零提交的旧扫描。
nonisolated struct CallAnalyticsResetBoundary: Equatable {
    enum Failure: Error { case invalidRecord, clockMovedBackward }

    let clearedAt: Date
    let generation: Int64

    static func read(from database: AnalyticsDatabase) throws -> Self? {
        let columns = try database.query("SELECT name FROM pragma_table_info('call_analytics_reset')") {
            sqlite3_column_text($0, 0).map { String(cString: $0) } ?? ""
        }
        // 旧库没有表时仍可扫描全部历史。有表但记录损坏时不能当成从未清除。
        guard !columns.isEmpty else { return nil }
        let hasGeneration = columns.contains("generation")
        let sql = hasGeneration ? "SELECT cleared_at, generation FROM call_analytics_reset WHERE id=1"
            : "SELECT cleared_at, 0 FROM call_analytics_reset WHERE id=1"
        guard let boundary = try database.query(sql, [], map: { statement in
            let type = sqlite3_column_type(statement, 0)
            let time = sqlite3_column_double(statement, 0)
            let generation = sqlite3_column_int64(statement, 1)
            guard type == SQLITE_FLOAT || type == SQLITE_INTEGER, time.isFinite,
                  sqlite3_column_type(statement, 1) == SQLITE_INTEGER, !hasGeneration || generation > 0 else {
                throw Failure.invalidRecord
            }
            return Self(clearedAt: Date(timeIntervalSince1970: time), generation: generation)
        }).first else { throw Failure.invalidRecord }
        return boundary
    }

    /// 仅在维护事务的写锁中调用。回拨时降低时间会重新纳入旧调用，沿用最大时间
    /// 又可能排除真实新调用，所以中止整次操作，不能提交一个声称成功的清零结果。
    static func advance(in database: AnalyticsDatabase, at date: Date) throws {
        guard date.timeIntervalSince1970.isFinite else { throw Failure.invalidRecord }
        let previous = try read(from: database)
        let column = "generation INTEGER NOT NULL DEFAULT 0 CHECK(typeof(generation)='integer' AND generation>=0)"
        if let previous {
            guard date >= previous.clearedAt else { throw Failure.clockMovedBackward }
            guard previous.generation < Int64.max else { throw Failure.invalidRecord }
            // 仅含时间的旧表读作第 0 代，迁移与清零在同一事务内完成。
            if previous.generation == 0 {
                try database.execute("ALTER TABLE call_analytics_reset ADD COLUMN \(column)")
            }
        } else {
            try database.execute("""
                CREATE TABLE call_analytics_reset (
                    id INTEGER PRIMARY KEY CHECK(id=1), cleared_at REAL NOT NULL, \(column))
                """)
        }
        // 允许连续两次清除落在同一时刻，仍要推进代次，防止第一次的扫描写回。
        try database.execute("""
            INSERT INTO call_analytics_reset(id,cleared_at,generation) VALUES(1,?,1)
            ON CONFLICT(id) DO UPDATE SET cleared_at=excluded.cleared_at, generation=call_analytics_reset.generation+1
            """, [.real(date.timeIntervalSince1970)])
    }
}

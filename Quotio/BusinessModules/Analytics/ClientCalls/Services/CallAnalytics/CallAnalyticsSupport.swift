// Copyright 2026 AIUsage contributors
// SPDX-License-Identifier: Apache-2.0
// 改编自 sylearn/AIUsage（bdb83bbe）；Quotio 修改：隔离扫描、可取消、私有统计归档与原生展示。
// 只保留调用分类与聚合元数据，不归档原始对话、工具参数或凭据。

import Foundation
#if canImport(Darwin)
import Darwin
#endif

// MARK: - Call Analytics Support
// 调用分析共用有界的流式读取、日期键和计数聚合器。事件结构及字段解析由各客户端读取器负责。

/// 本地时区时钟：把 ISO8601 / 毫秒时间戳转成 yyyy-MM-dd 日期键。
/// 每个 source 各持一份实例（内部 DateFormatter 非线程安全），避免跨任务共享。
nonisolated struct CallAnalyticsClock {
    let calendar: Calendar
    private let isoWithFraction: ISO8601DateFormatter
    private let isoPlain: ISO8601DateFormatter

    init(timeZone: TimeZone) {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = timeZone
        self.calendar = cal

        let withFraction = ISO8601DateFormatter()
        withFraction.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        self.isoWithFraction = withFraction

        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        self.isoPlain = plain
    }

    func date(fromISO text: String) -> Date? {
        isoWithFraction.date(from: text) ?? isoPlain.date(from: text)
    }

    /// ISO8601DateFormatter 会把小数截到毫秒；清理边界需要保留客户端声明的亚毫秒发起时间。
    /// 不清理时沿用历史解析；旧格式仍可由原解析器读取，不借用文件或结果时间。
    func invocationDate(fromISO text: String, cutoff: Date?) -> Date? {
        if cutoff != nil,
           let exact = try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(text) { return exact }
        return date(fromISO: text)
    }

    /// 未重置时保留旧兼容规则；重置后只有可证实且严格晚于水位的发起时间才有资格计数。
    static func includesInvocation(at date: Date?, after cutoff: Date?) -> Bool {
        guard let cutoff else { return true }
        return date.map { $0 > cutoff } ?? false
    }

    func dayKey(_ date: Date) -> String {
        let comps = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", comps.year ?? 1970, comps.month ?? 1, comps.day ?? 1)
    }

    func dayKey(fromMillis millis: Int64) -> String {
        dayKey(Date(timeIntervalSince1970: Double(millis) / 1000))
    }
}

// MARK: - Streaming line reader

nonisolated enum CallAnalyticsLineReader {
    /// 逐行回调 `path` 中匹配任一 needle 的行（其余行跳过）。
    /// 每行最多缓冲 `maxLineBytes` 字节（足以覆盖目标字段在行首部的情况），避免巨行撑爆内存。
    static func forEachLine(
        path: String,
        needles: [Data],
        maxLineBytes: Int,
        onLine: (Data) -> Void
    ) throws {
        let cap = max(1, maxLineBytes)
        var lineBuffer = Data()
        var encounteredOversizedLine = false
        lineBuffer.reserveCapacity(min(cap, 64 * 1024))

        func flush() {
            defer { lineBuffer.removeAll(keepingCapacity: true) }
            guard !lineBuffer.isEmpty else { return }
            if !needles.isEmpty {
                let matched = needles.contains { lineBuffer.range(of: $0) != nil }
                guard matched else { return }
            }
            let line = lineBuffer
            autoreleasepool {
                onLine(line)
            }
        }

        #if canImport(Darwin)
        let fd = open(path, O_RDONLY | O_NOFOLLOW)
        guard fd >= 0 else { throw CallAnalyticsReadError.unreadable }
        defer { close(fd) }

        let chunkSize = 128 * 1024
        var readBuffer = [UInt8](repeating: 0, count: chunkSize)

        func appendCapped(_ pointer: UnsafePointer<UInt8>, count: Int) {
            if count > cap - lineBuffer.count { encounteredOversizedLine = true }
            guard count > 0, lineBuffer.count < cap else { return }
            let toAppend = min(count, cap - lineBuffer.count)
            lineBuffer.append(pointer, count: toAppend)
        }

        while true {
            try Task.checkCancellation()
            let bytesRead = readBuffer.withUnsafeMutableBytes { raw -> Int in
                guard let base = raw.baseAddress else { return -1 }
                return Darwin.read(fd, base, chunkSize)
            }
            if bytesRead < 0 { throw CallAnalyticsReadError.unreadable }
            if bytesRead == 0 { break }

            readBuffer.withUnsafeBufferPointer { buffer in
                guard let base = buffer.baseAddress else { return }
                var offset = 0
                while offset < bytesRead {
                    let remaining = bytesRead - offset
                    if let found = memchr(base.advanced(by: offset), 0x0A, remaining) {
                        let newline = base.distance(to: found.assumingMemoryBound(to: UInt8.self))
                        appendCapped(base.advanced(by: offset), count: newline - offset)
                        flush()
                        offset = newline + 1
                    } else {
                        appendCapped(base.advanced(by: offset), count: remaining)
                        offset = bytesRead
                    }
                }
            }
        }
        flush()
        #else
        guard let handle = FileHandle(forReadingAtPath: path) else { return }
        defer { handle.closeFile() }
        let newline = Data([0x0A])
        while true {
            let chunk = handle.readData(ofLength: 256 * 1024)
            if chunk.isEmpty { break }
            var start = chunk.startIndex
            while start < chunk.endIndex,
                  let nl = chunk.range(of: newline, options: [], in: start..<chunk.endIndex) {
                let segment = chunk[start..<nl.lowerBound]
                if lineBuffer.count < cap {
                    lineBuffer.append(segment.prefix(cap - lineBuffer.count))
                }
                flush()
                start = nl.upperBound
            }
            if start < chunk.endIndex, lineBuffer.count < cap {
                lineBuffer.append(chunk[start..<chunk.endIndex].prefix(cap - lineBuffer.count))
            }
        }
        flush()
        #endif
        // 超长行不静默丢弃：整来源报告失败，保留上次已验证的摘要。
        if encounteredOversizedLine { throw CallAnalyticsReadError.unreadable }
    }
}

// MARK: - Aggregator

/// 把单条调用累加为「日 × 来源 × 类别 × 名称(× server)」计数。
/// Phase 2：可选 `success` / `durationMs` 按「有信号才计入分母」累加，缺失则只加 `count`。
nonisolated struct CallEventAccumulator {
    private struct Key: Hashable {
        let source: CallSourceKind
        let kind: CallKind
        let name: String
        let server: String?
        let agent: String?
        let dayKey: String
    }

    private struct Agg {
        var count = 0
        var outcomeKnown = 0
        var success = 0
        var durationSamples = 0
        var durationMsTotal = 0.0
    }

    private var counts: [Key: Agg] = [:]
    private(set) var eventCount = 0

    mutating func add(
        source: CallSourceKind,
        kind: CallKind,
        name: String,
        server: String?,
        dayKey: String,
        agent: String? = nil,
        success: Bool? = nil,
        durationMs: Double? = nil
    ) {
        let key = Key(source: source, kind: kind, name: name, server: server, agent: agent, dayKey: dayKey)
        var agg = counts[key] ?? Agg()
        agg.count += 1
        if let success {
            agg.outcomeKnown += 1
            if success { agg.success += 1 }
        }
        if let durationMs, durationMs.isFinite, durationMs >= 0 {
            agg.durationSamples += 1
            agg.durationMsTotal += durationMs
        }
        counts[key] = agg
        eventCount += 1
    }

    func entries() -> [CallAnalyticsEntry] {
        counts.map { key, agg in
            CallAnalyticsEntry(
                source: key.source,
                kind: key.kind,
                name: key.name,
                server: key.server,
                agent: key.agent,
                dayKey: key.dayKey,
                count: agg.count,
                outcomeKnownCount: agg.outcomeKnown,
                successCount: agg.success,
                durationSampleCount: agg.durationSamples,
                durationMsTotal: agg.durationMsTotal
            )
        }
    }
}

// MARK: - MCP name normalization

nonisolated enum CallAnalyticsNaming {
    /// 把 Claude 的 `mcp__<server>__<tool>` 拆成 (server, tool)。tool 可能再含下划线，保留其余段。
    static func parseClaudeMCP(_ raw: String) -> (server: String, tool: String)? {
        guard raw.hasPrefix("mcp__") else { return nil }
        let body = String(raw.dropFirst("mcp__".count))
        guard let sep = body.range(of: "__") else { return (server: body, tool: body) }
        let server = String(body[body.startIndex..<sep.lowerBound])
        let tool = String(body[sep.upperBound...])
        return (server: server, tool: tool.isEmpty ? server : tool)
    }

    /// MCP 展示名统一为 `server/tool`。
    static func mcpDisplayName(server: String, tool: String) -> String {
        "\(server)/\(tool)"
    }
}

/// 只暴露固定错误类别，避免文件路径或原始会话内容进入界面和日志。
nonisolated enum CallAnalyticsReadError: Error {
    case unreadable
    case database
    case archive
    case resetDuringScan
}

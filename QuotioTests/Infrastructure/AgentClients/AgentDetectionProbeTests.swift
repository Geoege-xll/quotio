import XCTest
@testable import QuotioPlus

/// 只运行测试生成的短脚本，避免探测用户的实际安装、会话或凭据。
final class AgentDetectionProbeTests: XCTestCase {
    private func version(_ script: String) async throws -> String? {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        try ("#!/bin/sh\n" + script).write(to: file, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: file.path)
        return await AgentDetectionProbe.version(binaryPath: file.path)
    }

    func testReadsFirstVersionLineFromEitherStreamAndRejectsFailures() async throws {
        let stdout = try await version("test \"$1\" = --version || exit 1\nprintf '  v1.2.3\\nmore\\n'")
        let stderr = try await version("printf 'client 2.0\\n' >&2")
        let failure = try await version("printf 'node unavailable\\n' >&2\nexit 1")
        let blank = try await version("printf '  \\n'")
        XCTAssertEqual(stdout, "v1.2.3")
        XCTAssertEqual(stderr, "client 2.0")
        XCTAssertNil(failure)
        XCTAssertNil(blank)
    }

    func testRejectsTruncationAndStopsWhenThePipeFills() async throws {
        let atLimit = try await version("printf '%01024d' 1")
        let truncated = try await version("printf '%01025d' 1")
        XCTAssertEqual(atLimit?.utf8.count, 1024)
        XCTAssertNil(truncated)
        // 单个 shell 内建命令输出超过管道容量，避免留下独立的子进程。
        let start = ContinuousClock.now
        let tooLarge = try await version("printf '%0524288d' 1")
        XCTAssertNil(tooLarge)
        XCTAssertLessThan(start.duration(to: .now), .seconds(10))
    }
}

// build_and_run.sh 专用。只通过 NSRunningApplication 对已确认身份的实例发送正常退出请求。
import AppKit
import Foundation

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("error: \(message)\n".utf8))
    exit(1)
}

let args = CommandLine.arguments
guard args.count == 4, ["stop", "verify"].contains(args[1]), !args[2].isEmpty else {
    fail("Expected stop or verify, a bundle identifier and a Debug executable.")
}
let repository = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
    .deletingLastPathComponent().resolvingSymlinksInPath()
let expected = repository.appendingPathComponent(
    "build/DebugDerivedData/Build/Products/Debug/QuotioPlus.app/Contents/MacOS/QuotioPlus"
)
// 不能把指向正式安装包的链接当成当前仓库的调试产物。
guard URL(fileURLWithPath: args[3]).resolvingSymlinksInPath().path == expected.path,
      FileManager.default.isExecutableFile(atPath: expected.path) else {
    fail("The executable is not this checkout’s Debug build.")
}

func instances() -> [NSRunningApplication] {
    let apps = NSRunningApplication.runningApplications(withBundleIdentifier: args[2]).filter { !$0.isTerminated }
    // 执行任何退出动作前先核对全部实例。无法确认身份时保留用户正在运行的应用。
    guard apps.allSatisfy({ $0.executableURL?.resolvingSymlinksInPath().path == expected.path }) else {
        fail("Another installation is running or could not be identified. Quit it manually before launching Debug.")
    }
    return apps
}

let stopping = args[1] == "stop"
if stopping {
    for app in instances() {
        if !app.terminate() && !app.isTerminated {
            fail("Debug did not accept the quit request.")
        }
    }
}

// 给正常的服务关闭和应用注册留出时间。轮询期间不重复发送退出请求，也不升级为强杀。
let deadline = ContinuousClock.now.advanced(by: .seconds(10))
repeat {
    let running = !instances().isEmpty
    if stopping ? !running : running { exit(0) }
    RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.1))
} while ContinuousClock.now < deadline
fail(stopping ? "Debug did not quit in time." : "The new Debug build did not start.")

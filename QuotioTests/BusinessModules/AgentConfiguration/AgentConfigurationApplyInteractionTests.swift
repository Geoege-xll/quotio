import AppKit
import SwiftUI
import Vision
import XCTest
@testable import QuotioPlus

/// 从生产列表点击真实“配置／应用”按钮，覆盖首次弹窗与关闭重开时的身份传递。
/// 配置和 Shell 均写入临时目录，目录与客户端检测离线注入；不启动 CPA、不改用户配置。
@MainActor
final class AgentConfigurationApplyInteractionTests: XCTestCase {
    private actor PreviewRecorder {
        private(set) var configuration: AgentConfiguration?
        func record(_ configuration: AgentConfiguration) { self.configuration = configuration }
    }
    /// 在初读、预览与提交之间推进同一离线目录；失败不能伪装成合法的空目录。
    private actor DirectoryFixture {
        private var ids = ["live-one", "live-two"]
        private var unavailable = false
        private var platforms: [String: String] = [:]

        func replace(with ids: [String], unavailable: Bool = false, platforms: [String: String] = [:]) {
            self.ids = ids
            self.unavailable = unavailable
            self.platforms = platforms
        }

        func models() throws -> [AvailableModel] {
            if unavailable { throw URLError(.notConnectedToInternet) }
            return ids.map { AvailableModel(id: $0, name: $0, provider: "fixture", isDefault: false,
                                            displayPlatform: platforms[$0]) }
        }
    }

    private struct Fixture {
        let directory: DirectoryFixture
        let root: QuotaViewModel
        let setup: AgentSetupViewModel
        let service: AgentConfigurationService
        let path: URL
        let original: Data
    }

    private func fixture() throws -> Fixture {
        let suite = "claude-apply-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        let path = home.appendingPathComponent(".claude/settings.json")
        try FileManager.default.createDirectory(at: path.deletingLastPathComponent(), withIntermediateDirectories: true)
        // 刻意没有受管菜单版本：验证旧配置首次应用也只有一个普通保存入口，备份自动生成。
        let original = Data(#"{"model":"opus","unknown-root":{"keep":true},"env":{"ANTHROPIC_BASE_URL":"http://127.0.0.1:8317","ANTHROPIC_AUTH_TOKEN":"fixture-client-key","ANTHROPIC_DEFAULT_OPUS_MODEL":"live-one","ANTHROPIC_DEFAULT_SONNET_MODEL":"live-one","ANTHROPIC_DEFAULT_HAIKU_MODEL":"live-one"}}"#.utf8)
        try original.write(to: path)
        let root = QuotaViewModel(directAuthService: DirectAuthFileService(authDirectory: home.appendingPathComponent("auth")),
            startsBackgroundServices: false, modeManager: OperatingModeManager(defaults: defaults),
            menuBarSettings: MenuBarSettingsManager(defaults: defaults), refreshSettings: RefreshSettingsManager(defaults: defaults),
            warmupSettings: WarmupSettingsManager(defaults: defaults),
            notificationManager: NotificationManager(testDefaults: defaults, notificationSink: { _ in }),
            proxyManager: CLIProxyManager(testingDirectory: home.appendingPathComponent("proxy")))
        root.apiKeys = ["fixture-client-key"]
        let manager = root.proxyManager, previousStatus = manager.proxyStatus, previousSession = manager.runtimeSessionID
        manager.setRuntimeStateForTesting(running: false, sessionID: UUID())
        let service = AgentConfigurationService(homeDirectory: home)
        let directory = DirectoryFixture()
        let setup = AgentSetupViewModel(configurationService: service,
            shellManager: ShellProfileManager(profilePath: { _ in home.appendingPathComponent("profile").path }),
            fetchModels: { _, _ in try await directory.models() },
            configurationEndpoint: { "http://127.0.0.1:8317" }, detectAgentStatuses: { _ in
                [AgentStatus(agent: .claudeCode, installed: true, configured: true, binaryPath: "/fixture/claude",
                    version: "2.1.292 (Claude Code)", installMethod: .homebrewCask(name: "claude-code"))]
            })
        root.setAgentSetupViewModelForTesting(setup)
        let detectionKeys = ["configured", "lastConfigured"].map { "agent.\(CLIAgent.claudeCode.rawValue)." + $0 }
        let detectionValues = detectionKeys.map { UserDefaults.standard.object(forKey: $0) }
        addTeardownBlock { @MainActor in
            setup.dismissConfiguration(sessionID: setup.configurationSessionID)
            manager.setRuntimeStateForTesting(running: previousStatus.running, sessionID: previousSession)
            for (key, value) in zip(detectionKeys, detectionValues) {
                if let value { UserDefaults.standard.set(value, forKey: key) }
                else { UserDefaults.standard.removeObject(forKey: key) }
            }
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: home)
        }
        return Fixture(directory: directory, root: root, setup: setup, service: service, path: path, original: original)
    }

    private func waitUntil(_ message: String, _ condition: () -> Bool) async throws {
        for _ in 0..<150 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTFail(message)
    }

    private func observations(_ view: NSView, modelWords: [String] = []) throws -> [VNRecognizedTextObservation] {
        view.layoutSubtreeIfNeeded()
        view.displayIfNeeded()
        let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil,
            pixelsWide: Int(view.bounds.width * 2), pixelsHigh: Int(view.bounds.height * 2),
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        bitmap.size = view.bounds.size
        view.cacheDisplay(in: view.bounds, to: bitmap)
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.recognitionLanguages = ["zh-Hans", "en-US"]
        request.customWords = ["agents.configure".localized(), "agents.apply".localized(), "action.done".localized()]
            + modelWords
        if !modelWords.isEmpty { request.usesLanguageCorrection = false }
        try VNImageRequestHandler(cgImage: XCTUnwrap(bitmap.cgImage), options: [:]).perform([request])
        return request.results ?? []
    }

    private func click(_ title: String, in view: NSView, trailingButton: Bool = true,
                       allowsTitleSuffix: Bool = false) throws {
        // 只发送本测试窗口内的鼠标事件，不移动系统指针；按实际绘制子矩形命中按钮。
        // 严格排除 Configured／已配置，防止状态标签被误当成 Configure／配置按钮。
        let texts = try observations(view)
        for observation in texts {
            guard let candidate = observation.topCandidates(1).first,
                  let range = candidate.string.range(of: title, options: .caseInsensitive) else { continue }
            if !allowsTitleSuffix && range.lowerBound != candidate.string.startIndex {
                let before = candidate.string[candidate.string.index(before: range.lowerBound)]
                if before.isLetter || before.isNumber {
                    // 若目标为纯中文词汇（如“配置”），前置的 ASCII 字符（如 C/O）系 OCR 误识紧随的图标，不排除真实配置按钮。
                    if before.isASCII && title.allSatisfy({ $0.unicodeScalars.first?.properties.isIdeographic == true }) {
                        // 允许命中带图标字形的按钮文本
                    } else {
                        continue
                    }
                }
            }
            if range.upperBound != candidate.string.endIndex {
                let after = candidate.string[range.upperBound]
                if after.isLetter || after.isNumber { continue }
            }
            let rect = try candidate.boundingBox(for: range)?.boundingBox ?? observation.boundingBox
            // 本回归的配置、应用和完成按钮都在右侧；排除页面左上方 Configure CLI agents 的介绍文字。
            guard !trailingButton || rect.midX > 0.5 else { continue }
            let y = view.isFlipped ? view.bounds.maxY - rect.midY * view.bounds.height : view.bounds.minY + rect.midY * view.bounds.height
            let point = view.convert(NSPoint(x: rect.midX * view.bounds.width, y: y), to: nil)
            let window = try XCTUnwrap(view.window)
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                window.sendEvent(try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                    timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1)))
            }
            return
        }
        XCTFail("未找到按钮 \(title)，实际：\(texts.compactMap { $0.topCandidates(1).first?.string }.joined(separator: " | "))")
    }

    func testFirstPresentationAndReopenApplyEditsWithoutExtraMigrationAction() async throws {
        let f = try fixture()
        let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 1000, height: 920),
            styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: AgentSetupScreen().environment(f.root))
        window.makeKeyAndOrderFront(nil)
        defer { window.close() }
        try await waitUntil("必须加载离线客户端卡片") { !f.setup.isLoading && !f.setup.agentStatuses.isEmpty }
        try await Task.sleep(for: .milliseconds(150))
        let list = try XCTUnwrap(window.contentView)
        var previousSession: UUID?
        for model in ["live-two", "live-one"] {
            try click("agents.configure".localized(), in: list)
            XCTAssertEqual(f.setup.selectedAgent, .claudeCode, "必须命中卡片真实配置动作")
            try await waitUntil("实际列表必须打开原生配置弹窗") { window.attachedSheet != nil }
            try await waitUntil("已有配置和当前模型目录必须回填完成") { !f.setup.isLoadingConfiguration && !f.setup.isFetchingModels }
            try await Task.sleep(for: .milliseconds(150))
            let sheet = try XCTUnwrap(window.attachedSheet)
            let content = try XCTUnwrap(sheet.contentView)
            let session = f.setup.configurationSessionID
            if let previousSession { XCTAssertNotEqual(session, previousSession) }
            previousSession = session
            f.setup.updateModelSlot(.opus, model: model)
            XCTAssertNil(f.setup.configurationValidationMessage)
            try await Task.sleep(for: .milliseconds(80))
            // 新旧文件均直接点击同一个“应用”，不允许恢复“备份并迁移”的独立操作。
            try click("agents.apply".localized(), in: content)
            try await waitUntil("第一次点击应用就应进入保存结果，不能静默拒绝或要求取消重开") {
                f.setup.configResult != nil || f.setup.errorMessage != nil
            }
            XCTAssertNil(f.setup.errorMessage)
            guard let result = f.setup.configResult else { return XCTFail("应用没有返回结果，需检查弹窗和 VM 的会话 ID 是否一致") }
            XCTAssertTrue(result.success, result.error ?? "保存失败")
            let saved = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: f.path)) as? [String: Any])
            XCTAssertEqual((saved["env"] as? [String: Any])?["ANTHROPIC_DEFAULT_OPUS_MODEL"] as? String, model)
            XCTAssertEqual((saved["unknown-root"] as? [String: Bool])?["keep"], true)
            let backups = await f.service.listBackups(agent: .claudeCode)
            XCTAssertFalse(backups.isEmpty, "普通应用自动备份，不需要额外迁移操作")
            if model == "live-two" {
                XCTAssertTrue(try backups.contains { try Data(contentsOf: URL(fileURLWithPath: $0.path)) == f.original })
            }
            try await Task.sleep(for: .milliseconds(100))
            try click("action.done".localized(), in: content)
            try await waitUntil("完成后应关闭本轮弹窗") { window.attachedSheet == nil }
            try await Task.sleep(for: .milliseconds(100))
        }
    }

    /// 迟到的 CPA 客户端 key 只允许补入同源草稿，不能因外部配置缺少凭据就跨服务共享认证。
    func testExternalSourceWithoutKeyNeverBorrowsCurrentCPAKeyOnRetry() async throws {
        let f = try fixture()
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: f.path)) as? [String: Any])
        var env = try XCTUnwrap(object["env"] as? [String: String])
        env["ANTHROPIC_BASE_URL"] = "https://external.invalid/gateway"
        env.removeValue(forKey: "ANTHROPIC_AUTH_TOKEN")
        object["env"] = env
        try JSONSerialization.data(withJSONObject: object).write(to: f.path)
        f.setup.quotaViewModel = f.root
        let session = f.setup.startConfiguration(for: .claudeCode, apiKey: "current-cpa-key")
        try await waitUntil("外部配置回填必须结束") { !f.setup.isLoadingConfiguration && !f.setup.isFetchingModels }
        XCTAssertEqual(f.setup.currentConfiguration?.proxyURL, "https://external.invalid/gateway/v1")
        XCTAssertEqual(f.setup.currentConfiguration?.apiKey, "")
        XCTAssertFalse(f.setup.usesCPAModelService)
        let externalRetry = await f.setup.loadModels(forceRefresh: true, sessionID: session)
        XCTAssertFalse(externalRetry)
        XCTAssertEqual(f.setup.currentConfiguration?.apiKey, "")
        // 地址与凭据属于同一个明确的连接意图；即使切回本机，也不因刷新悄悄填入另外的凭据。
        f.setup.updateClaudeGatewayURL("http://127.0.0.1:8317/v1")
        let keylessRetry = await f.setup.loadModels(forceRefresh: true, sessionID: session)
        XCTAssertFalse(keylessRetry, "夹具的 CPA 未运行，不能把缺密钥误报为已验证")
        XCTAssertEqual(f.setup.currentConfiguration?.apiKey, "")
        f.setup.updateClaudeGatewayAPIKey("explicit-gateway-key")
        let authenticated = await f.setup.loadModels(forceRefresh: true, sessionID: session)
        XCTAssertTrue(authenticated)
        XCTAssertTrue(f.setup.hasVerifiedClaudeGateway)
        f.setup.updateClaudeGatewayAPIKey("changed-gateway-key")
        XCTAssertFalse(f.setup.hasVerifiedClaudeGateway, "改变 x-api-key 必须撤销旧目录证据")
    }

    /// 打开生产选择器后，直接向其窗口输入字符；验证焦点确实给到搜索栏，而非凭修饰器推断。
    func testNativeDefaultModelPopoverAutofocusesSearchField() async throws {
        let model = AvailableModel(id: "fixture-active", name: "fixture-active", provider: "fixture", isDefault: false)
        let window = NSWindow(contentRect: NSRect(x: 180, y: 160, width: 620, height: 440),
            styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let host = NSHostingView(rootView: AgentDefaultModelPicker(agent: .claudeCode,
            selectedModel: .constant(model.id), availableModels: [model], isFetchingModels: false, onRefresh: {},
            showsHeader: false, isCompact: true).frame(width: 500).frame(maxWidth: .infinity, maxHeight: .infinity))
        window.contentView = host
        window.makeKeyAndOrderFront(nil)
        try await Task.sleep(for: .milliseconds(100))
        let point = host.convert(NSPoint(x: host.bounds.midX, y: host.bounds.midY), to: nil)
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            window.sendEvent(try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                timestamp: 1, windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1)))
        }
        var editor: NSTextView?
        for _ in 0..<50 {
            editor = ([window] + (window.childWindows ?? [])).compactMap { $0.firstResponder as? NSTextView }
                .first { $0.isFieldEditor }
            if editor != nil { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        let fieldEditor = try XCTUnwrap(editor, "目录弹出后应已聚焦搜索框")
        let popup = try XCTUnwrap(fieldEditor.window)
        popup.sendEvent(try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: 1, windowNumber: popup.windowNumber, context: nil,
            characters: "z", charactersIgnoringModifiers: "z", isARepeat: false, keyCode: 6)))
        XCTAssertEqual(fieldEditor.string, "z")
    }

    /// 默认保留，明确追加才审阅；目录改变输出时暂停，再确认后只写菜单并保留原始扩展。
    func testScopedMenuRetainsDraftAndRawRowsWhenDirectoryChanges() async throws {
        let f = try fixture()
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: f.original) as? [String: Any])
        let originalRow: [String: Any] = ["model": "historic", "label": "Kept", "future": ["enabled": true]]
        object["modelPicker"] = ["options": [originalRow], "replaceBuiltInOptions": true, "future": ["order": 2]]
        let before = try JSONSerialization.data(withJSONObject: object)
        try before.write(to: f.path)
        let session = f.setup.startConfiguration(for: .claudeCode, apiKey: "fixture-client-key")
        try await waitUntil("离线回填应完成") { !f.setup.isLoadingConfiguration && !f.setup.isFetchingModels }
        XCTAssertEqual(f.setup.currentConfiguration?.claudeWrites, [])
        f.setup.updateClaudePickerMode(.append)
        let preview = await f.setup.generatePreviewConfig(sessionID: session)
        XCTAssertTrue(try XCTUnwrap(preview?.rawConfigs.first?.content).contains("live-two"))
        XCTAssertEqual(try Data(contentsOf: f.path), before)

        await f.directory.replace(with: ["live-one", "live-three"])
        await f.setup.applyConfiguration(sessionID: session)
        XCTAssertEqual(f.setup.errorMessage, "agents.claude.scoped.menuChanged".localized())
        XCTAssertEqual(f.setup.currentConfiguration?.claudeWrites, [.menu])
        XCTAssertEqual(try Data(contentsOf: f.path), before)
        f.setup.updateClaudePickerMode(.append)
        await f.setup.applyConfiguration(sessionID: session)
        XCTAssertTrue(f.setup.configResult?.success == true)
        let saved = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: f.path)) as? [String: Any])
        let menu = try XCTUnwrap(saved["modelPicker"] as? [String: Any])
        let rows = try XCTUnwrap(menu["options"] as? [[String: Any]])
        XCTAssertEqual(rows.compactMap { $0["model"] as? String }, ["historic", "live-one", "live-three"])
        XCTAssertEqual(rows.first.map { $0 as NSDictionary }, originalRow as NSDictionary)
        XCTAssertEqual(menu["future"] as? [String: Int], ["order": 2])
        XCTAssertEqual(menu["replaceBuiltInOptions"] as? Bool, true, "追加不改变现有内置项可见性")
        XCTAssertEqual(saved["model"] as? String, object["model"] as? String)
    }

    func testFirstCPAConnectionAppliesOnceAndKeepsExistingAppendMenu() async throws {
        let f = try fixture()
        let before = Data(#"{"model":"opus","unknown-root":true,"modelPicker":{"options":[{"model":"manual-id","future":true}],"replaceBuiltInOptions":false}}"#.utf8)
        try before.write(to: f.path)
        let session = f.setup.startConfiguration(for: .claudeCode, apiKey: "fixture-client-key")
        try await waitUntil("初始读取不得写入目录") { !f.setup.isLoadingConfiguration && !f.setup.isFetchingModels }
        XCTAssertEqual(f.setup.currentConfiguration?.claudeModelPicker.mode, .append)
        XCTAssertEqual(try Data(contentsOf: f.path), before)
        f.setup.updateConfigurationSetup(.proxy)

        await f.directory.replace(with: ["live-one", "gemini-new"])
        let loaded = await f.setup.loadModels(forceRefresh: true, sessionID: session)
        XCTAssertTrue(loaded)
        XCTAssertTrue(f.setup.currentModelCandidates.contains { $0.id == "gemini-new" })
        XCTAssertEqual(try Data(contentsOf: f.path), before)

        // 目录变化后首次点击应用仍直接保存连接，已有追加条目和原生菜单开关保持原值。
        await f.setup.applyConfiguration(sessionID: session)
        XCTAssertTrue(f.setup.configResult?.success == true, f.setup.configResult?.error ?? "应直接保存连接")
        let disk = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: f.path)) as? [String: Any])
        let original = try XCTUnwrap(JSONSerialization.jsonObject(with: before) as? [String: Any])
        XCTAssertEqual(disk["modelPicker"] as? NSDictionary, original["modelPicker"] as? NSDictionary)
        XCTAssertEqual(disk["model"] as? String, "opus")
        XCTAssertEqual(disk["unknown-root"] as? Bool, true)
        XCTAssertEqual((disk["env"] as? [String: Any])?["ANTHROPIC_AUTH_TOKEN"] as? String, "fixture-client-key")
    }

    func testApplyButtonSynchronizesLegacyCuratedMenuWithoutSlotEdits() async throws {
        let f = try fixture()
        var settings = try XCTUnwrap(JSONSerialization.jsonObject(with: f.original) as? [String: Any])
        let role = ["model": "opus", "label": "原角色", "description": "原映射"]
        let retained: [String: Any] = ["model": "live-one[1m]", "label": "我的长窗口",
                                      "description": "自定义说明", "capabilities": ["future": true]]
        settings["modelPicker"] = ["replaceBuiltInOptions": true, "future": ["keep": true],
            "options": [role, ["model": "glm-5.3[1m]", "label": "旧长窗口"], retained,
                        ["model": "glm/glm-5.3", "label": "旧路由"]]]
        settings = ClaudeCatalogOwnership.recording(in: settings,
            source: ClaudeConfigurationPlan.sourceID(url: "http://127.0.0.1:8317/v1", key: "fixture-client-key"))
        let before = try JSONSerialization.data(withJSONObject: settings)
        try before.write(to: f.path)

        let session = f.setup.startConfiguration(for: .claudeCode, apiKey: "unrelated-draft-key")
        let host = NSHostingView(rootView: AgentConfigSheet(viewModel: f.setup, agent: .claudeCode,
            configurationSessionID: session))
        let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 720, height: 780),
            styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.makeKeyAndOrderFront(nil)
        defer { window.close() }
        try await waitUntil("旧菜单与目录应完成只读回填") {
            !f.setup.isLoadingConfiguration && f.setup.hasVerifiedClaudeGateway
        }
        XCTAssertEqual(f.setup.currentConfiguration?.claudeWrites, [])
        XCTAssertEqual(try Data(contentsOf: f.path), before)
        await f.directory.replace(with: ["live-one", "newly-enabled"])
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(80))
        try click("agents.apply".localized(), in: host)
        try await waitUntil("无卡槽编辑也应完成菜单同步") { f.setup.configResult != nil || f.setup.errorMessage != nil }
        XCTAssertTrue(f.setup.configResult?.success == true, f.setup.errorMessage ?? "应用未完成")

        let syncBytes = try Data(contentsOf: f.path)
        let disk = try XCTUnwrap(JSONSerialization.jsonObject(with: syncBytes) as? [String: Any])
        let menu = try XCTUnwrap(disk["modelPicker"] as? [String: Any])
        let rows = try XCTUnwrap(menu["options"] as? [[String: Any]])
        XCTAssertEqual(rows.compactMap { $0["model"] as? String }, ["opus", "live-one[1m]", "newly-enabled"])
        let repairedRole = ["model": "opus", "label": "原角色", "description": "live-one"]
        XCTAssertEqual(rows.first as NSDictionary?, repairedRole as NSDictionary)
        XCTAssertEqual(rows.dropFirst().first as NSDictionary?, retained as NSDictionary)
        XCTAssertEqual(menu["future"] as? [String: Bool], ["keep": true])
        XCTAssertEqual(disk["env"] as? NSDictionary, settings["env"] as? NSDictionary)
        XCTAssertEqual(disk["model"] as? String, "opus")
        XCTAssertEqual(disk["unknown-root"] as? [String: Bool], ["keep": true])
        let source = try XCTUnwrap(ClaudePublishedMenu.source(in: disk))
        let generated = ["model": "newly-enabled", "label": "Newly Enabled",
                         "description": "agents.claudeMenu.sourceUnknown".localizedStatic()]
        XCTAssertEqual(rows.last as NSDictionary?, generated as NSDictionary)
        XCTAssertEqual(ClaudePublishedMenu.records(in: disk, source: source),
                       ["opus": try ClaudePublishedMenu.fingerprint(repairedRole),
                        "live-one[1m]": try ClaudePublishedMenu.fingerprint(retained),
                        "newly-enabled": try ClaudePublishedMenu.fingerprint(generated)])
        try attachMenu(menu, named: "legacy-menu-first-apply")
        let firstBackups = await f.service.listBackups(agent: .claudeCode)

        f.setup.retryConfiguration(sessionID: session)
        await f.setup.applyConfiguration(sessionID: session)
        XCTAssertEqual(f.setup.configResult?.success, true)
        let repeatBytes = try Data(contentsOf: f.path)
        XCTAssertEqual(repeatBytes, syncBytes)
        let repeatDisk = try XCTUnwrap(JSONSerialization.jsonObject(with: repeatBytes) as? [String: Any])
        try attachMenu(XCTUnwrap(repeatDisk["modelPicker"] as? [String: Any]), named: "legacy-menu-repeat-apply")
        let secondBackups = await f.service.listBackups(agent: .claudeCode)
        XCTAssertEqual(secondBackups.count, firstBackups.count)

        // 恢复目录注册后重新出现裸 ID；从目录添加的行不推导用户的长窗口声明。
        await f.directory.replace(with: ["live-one", "glm-5.3"])
        f.setup.retryConfiguration(sessionID: session)
        await f.setup.applyConfiguration(sessionID: session)
        XCTAssertEqual(f.setup.configResult?.success, true)
        let restored = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: f.path)) as? [String: Any])
        let restoredMenu = try XCTUnwrap(restored["modelPicker"] as? [String: Any])
        let restoredRows = try XCTUnwrap(restoredMenu["options"] as? [[String: Any]])
        XCTAssertEqual(restoredRows.compactMap { $0["model"] as? String }, ["opus", "live-one[1m]", "glm-5.3"])
    }

    func testApplyUsesTheSavedRoleMappingsForPreviewCompletionAndOwnedMenuRows() async throws {
        let f = try fixture()
        let gpt = "gpt-6.1-sol", deepseek = "deepseek-flash"
        let published = "fixture-codex-oauth"
        await f.directory.replace(with: [gpt, deepseek, published], platforms: [published: "Codex OAuth"])
        var settings = try XCTUnwrap(JSONSerialization.jsonObject(with: f.original) as? [String: Any])
        var env = try XCTUnwrap(settings["env"] as? [String: String])
        let mappings: [ModelSlot: String] = [.opus: gpt, .fable: deepseek, .sonnet: deepseek, .haiku: deepseek]
        for (slot, model) in mappings {
            let key = ClaudeModelPresentation.roleModelKey(slot)
            env[key] = model
            env[key + "_DESCRIPTION"] = (slot == .opus ? "openai/" : "deepseek/") + model
        }
        settings["env"] = env
        let oldNotes = ["deepseek/deepseek-flash", "openai/gpt-6.1-terra", "openai/gpt-6.2-sol", "deepseek/deepseek-flash"]
        let slots: [ModelSlot] = [.opus, .fable, .sonnet, .haiku]
        let manual = ["model": "manual-custom", "label": "我的模型", "description": "手工说明"]
        let roles: [[String: Any]] = zip(slots, oldNotes).map { slot, note in
            ["model": slot.rawValue, "label": "已存 " + slot.rawValue, "description": note, "futureRole": ["keep": true]]
        }
        settings["modelPicker"] = ["replaceBuiltInOptions": true, "options": roles + [manual], "futureMenu": true]
        settings = ClaudeCatalogOwnership.recording(in: settings,
            source: ClaudeConfigurationPlan.sourceID(url: "http://127.0.0.1:8317/v1", key: "fixture-client-key"))
        let source = try XCTUnwrap(ClaudePublishedMenu.source(in: settings))
        settings = ClaudePublishedMenu.recording(in: settings, source: source, rows: [:])
        try JSONSerialization.data(withJSONObject: settings).write(to: f.path)
        let session = f.setup.startConfiguration(for: .claudeCode, apiKey: "unrelated-draft-key")
        try await waitUntil("等待回填角色和验证目录") { !f.setup.isLoadingConfiguration && f.setup.hasVerifiedClaudeGateway }

        func preview() throws -> [ClaudeModelPanelPreview.PreviewRow] {
            let config = try XCTUnwrap(f.setup.currentConfiguration)
            return ClaudeModelPanelPreview(configuration: config, configurationPlan: f.setup.claudeCompatibilityPlan)
                .previewRows(showsCompletion: false)
        }
        func saved() throws -> (env: [String: String], menu: [String: Any], roles: [[String: Any]]) {
            let disk = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: f.path)) as? [String: Any])
            let menu = try XCTUnwrap(disk["modelPicker"] as? [String: Any])
            return (try XCTUnwrap(disk["env"] as? [String: String]), menu, try XCTUnwrap(menu["options"] as? [[String: Any]]))
        }
        func attachRoleSettings(named name: String) throws {
            // 取实际隔离写盘结果，仅输出模型相关白名单，供同一份 CLI 终端探针对照渲染。
            let disk = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: f.path)) as? [String: Any])
            let saved = try saved()
            let keys = Set(slots.flatMap { slot in
                let key = ClaudeModelPresentation.roleModelKey(slot)
                return [key, key + "_NAME", key + "_DESCRIPTION"]
            })
            try attachMenu(["model": try XCTUnwrap(disk["model"] as? String),
                            "env": saved.env.filter { keys.contains($0.key) },
                            "modelPicker": saved.menu], named: name)
        }
        XCTAssertEqual(f.setup.currentConfiguration?.claudeWrites, [])
        try attachRoleSettings(named: "role-settings-before-apply")
        let initialPreview = try preview()
        await f.setup.applyConfiguration(sessionID: session)
        XCTAssertTrue(f.setup.configResult?.success == true, f.setup.configResult?.error ?? "")
        let repaired = try saved()
        XCTAssertEqual(repaired.env, env)
        let configuredDefault = try XCTUnwrap(initialPreview.first { $0.id == nil })
        XCTAssertEqual(configuredDefault.title, "Default")
        XCTAssertEqual(configuredDefault.description, ["openai/gpt-6.1-sol", "agents.claudeMenu.context".localized(),
                                                        "agents.claude.scoped.contextCLI".localized()].joined(separator: " · "))
        for (index, slot) in slots.enumerated() {
            var expected = roles[index]
            expected["description"] = env[ClaudeModelPresentation.roleModelKey(slot) + "_DESCRIPTION"]
            XCTAssertEqual(repaired.roles[index] as NSDictionary, expected as NSDictionary)
            XCTAssertEqual(initialPreview.first { $0.id == slot }?.description, expected["description"] as? String)
        }
        XCTAssertEqual(repaired.roles.first { $0["model"] as? String == "manual-custom" } as NSDictionary?, manual as NSDictionary)
        XCTAssertEqual(repaired.roles.first { $0["model"] as? String == published }?["description"] as? String, "OpenAI")
        XCTAssertEqual(repaired.menu["futureMenu"] as? Bool, true)
        try attachRoleSettings(named: "role-settings-after-no-edit-apply")

        // 改写一个槽位，终端右栏必须跟随这个槽的上下文，保留同型号的其他槽和已有标题。
        f.setup.updateModelSlot(.opus, model: deepseek + "[1m]")
        let editedPreview = try preview()
        await f.setup.applyConfiguration(sessionID: session)
        XCTAssertTrue(f.setup.configResult?.success == true, f.setup.configResult?.error ?? "")
        let edited = try saved()
        var editedEnv = env
        editedEnv["ANTHROPIC_DEFAULT_OPUS_MODEL"] = deepseek + "[1m]"
        editedEnv["ANTHROPIC_DEFAULT_OPUS_MODEL_NAME"] = "Opus"
        editedEnv["ANTHROPIC_DEFAULT_OPUS_MODEL_DESCRIPTION"] = "deepseek/deepseek-flash[1m]"
        XCTAssertEqual(edited.env, editedEnv)
        XCTAssertEqual(editedPreview.first { $0.id == .opus }?.description, "deepseek/deepseek-flash[1m]")
        XCTAssertEqual(editedPreview.first { $0.id == nil }?.description, "deepseek/deepseek-flash[1m]")
        XCTAssertEqual(edited.roles.first?["description"] as? String, "deepseek/deepseek-flash[1m]")
        XCTAssertEqual(edited.roles.first?["label"] as? String, "已存 opus")
        XCTAssertEqual(edited.roles.dropFirst().prefix(3).map { $0 as NSDictionary },
                       repaired.roles.dropFirst().prefix(3).map { $0 as NSDictionary })
        try attachRoleSettings(named: "role-settings-after-edited-apply")
    }

    func testApplyUsesCompleteCPACatalogForAliasWithEquivalentClaudeCredentials() async throws {
        let f = try fixture()
        let alias = "https://fixture-cpa-alias.invalid/tenant"
        let token = "fixture-saved-client-key"
        let stillRegistered: [String: Any] = ["model": "non-claude-live", "label": "原有名称", "future": true]
        let canary = ["model": "claude-canary", "label": "保留行"]
        let input = ClaudePublishedMenu.recording(in: [
            "env": ["ANTHROPIC_BASE_URL": alias, "ANTHROPIC_AUTH_TOKEN": token, "ANTHROPIC_API_KEY": token],
            "modelPicker": ["replaceBuiltInOptions": true, "options": [stillRegistered, canary]]
        ], source: try XCTUnwrap(ClaudePublishedMenu.source(url: alias, token: token, apiKey: token)),
           rows: ["non-claude-live": try ClaudePublishedMenu.fingerprint(stillRegistered),
                  "claude-canary": try ClaudePublishedMenu.fingerprint(canary)])
        let before = try JSONSerialization.data(withJSONObject: input, options: [.sortedKeys])
        try before.write(to: f.path)
        let directory = f.directory
        await directory.replace(with: ["non-claude-live", "claude-canary"])
        let setup = AgentSetupViewModel(configurationService: f.service,
            fetchModels: { url, key in
                XCTAssertEqual(url, alias + "/v1")
                XCTAssertEqual(key, token, "使用 CLI 保存的凭据，不借用窗口传入的其他 key")
                return try await directory.models()
            }, fetchClaudeModelSelection: { url, bearer, apiKey in
                XCTAssertEqual(url, alias + "/v1")
                XCTAssertEqual(bearer, token)
                XCTAssertEqual(apiKey, token)
                // Claude 协议返回完整的兼容子集，依旧不能证明普通 CPA 目录里的 A 已下架。
                let subset = AvailableModel(id: "claude-canary", name: "Canary", provider: "fixture", isDefault: false)
                return .init(catalog: [subset], candidates: [subset])
            }, configurationEndpoint: { alias }, detectAgentStatuses: { _ in [] })
        let session = setup.startConfiguration(for: .claudeCode, apiKey: "unrelated-fixture-key")
        try await waitUntil("已绑定别名应按完整目录完成回填") { setup.hasVerifiedClaudeGateway }
        XCTAssertEqual(Set(setup.currentModelCandidates.map(\.id)), ["non-claude-live", "claude-canary"])

        await setup.applyConfiguration(sessionID: session)
        XCTAssertEqual(setup.configResult?.success, true, setup.errorMessage ?? "")
        XCTAssertEqual(try Data(contentsOf: f.path), before, "Claude 子集缺少 A 时不得删盘或重写文件")
        let first = try savedMenu(at: f.path)
        XCTAssertEqual(first.rows.map { $0["model"] as? String }, ["non-claude-live", "claude-canary"])
        try attachMenu(first.menu, named: "alias-menu-while-registered")

        await directory.replace(with: ["claude-canary"])
        setup.retryConfiguration(sessionID: session)
        await setup.applyConfiguration(sessionID: session)
        XCTAssertEqual(setup.configResult?.success, true, setup.errorMessage ?? "")
        let second = try savedMenu(at: f.path)
        XCTAssertEqual(second.rows.map { $0["model"] as? String }, ["claude-canary"])
        XCTAssertEqual(second.rows.first as NSDictionary?, canary as NSDictionary)
        try attachMenu(second.menu, named: "alias-menu-after-withdrawal")
    }

    func testApplyPreservesLegacyCuratedDuplicatesUntilCompleteCatalogWithdrawsGroup() async throws {
        let f = try fixture()
        var input = try XCTUnwrap(JSONSerialization.jsonObject(with: f.original) as? [String: Any])
        let role = ["model": "opus", "label": "保留角色", "description": "live-one"]
        let live1: [String: Any] = ["model": "shared[1m]", "label": "账号甲", "extra": ["keep": true]]
        let live2: [String: Any] = ["model": "shared[1m]", "label": "账号乙", "description": "自定义说明"]
        let old1 = ["model": "withdrawn", "label": "旧账号甲"]
        let old2 = ["model": "withdrawn", "label": "旧账号乙"]
        input["modelPicker"] = ["replaceBuiltInOptions": true, "options": [live1, old1, role, live2, old2]]
        input = ClaudeCatalogOwnership.recording(in: input,
            source: ClaudeConfigurationPlan.sourceID(url: "http://127.0.0.1:8317/v1", key: "fixture-client-key"))
        try JSONSerialization.data(withJSONObject: input).write(to: f.path)
        await f.directory.replace(with: ["live-one", "shared"])

        let session = f.setup.startConfiguration(for: .claudeCode, apiKey: "unrelated-fixture-key")
        try await waitUntil("旧菜单与当前目录应完成回填") { f.setup.hasVerifiedClaudeGateway }
        await f.setup.applyConfiguration(sessionID: session)
        XCTAssertEqual(f.setup.configResult?.success, true, f.setup.errorMessage ?? "")
        let first = try savedMenu(at: f.path)
        XCTAssertEqual(first.rows as NSArray, [live1, role, live2] as NSArray)
        try attachMenu(first.menu, named: "legacy-duplicate-menu-while-registered")
        let firstBytes = try Data(contentsOf: f.path)

        f.setup.retryConfiguration(sessionID: session)
        await f.setup.applyConfiguration(sessionID: session)
        XCTAssertEqual(f.setup.configResult?.success, true)
        XCTAssertEqual(try Data(contentsOf: f.path), firstBytes, "相同目录重复应用应保留字段、顺序和原字节")

        await f.directory.replace(with: ["live-one"])
        f.setup.retryConfiguration(sessionID: session)
        await f.setup.applyConfiguration(sessionID: session)
        XCTAssertEqual(f.setup.configResult?.success, true)
        let withdrawn = try savedMenu(at: f.path)
        XCTAssertEqual(withdrawn.rows as NSArray, [role] as NSArray, "迁移后仍应整组撤下已停用的重复选择器")
        try attachMenu(withdrawn.menu, named: "legacy-duplicate-menu-after-withdrawal")
    }

    private func savedMenu(at file: URL) throws -> (menu: [String: Any], rows: [[String: Any]]) {
        let settings = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        let menu = try XCTUnwrap(settings["modelPicker"] as? [String: Any])
        return (menu, try XCTUnwrap(menu["options"] as? [[String: Any]]))
    }

    private func attachMenu(_ menu: [String: Any], named name: String) throws {
        // 保留实际写后回读的合成菜单投影，附件不含 env 或认证。
        let data = try JSONSerialization.data(withJSONObject: menu, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        let attachment = XCTAttachment(data: data, uniformTypeIdentifier: "public.json")
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    func testApplyPublishedAppendUsesSavedClaudeAuthenticationAndRejectsUnverifiedDirectory() async throws {
        let f = try fixture()
        var input = try XCTUnwrap(JSONSerialization.jsonObject(with: f.original) as? [String: Any])
        var env = try XCTUnwrap(input["env"] as? [String: String])
        let token = try XCTUnwrap(env["ANTHROPIC_AUTH_TOKEN"])
        env["ANTHROPIC_API_KEY"] = token
        input["env"] = env
        let retired = ["model": "removed-provider-model", "label": "旧受管行"]
        let manual: [String: Any] = ["model": "manual-model", "label": "手选", "future": ["keep": 1]]
        let duplicate = ["model": "manual-model", "label": "另一条手选"]
        input["modelPicker"] = ["replaceBuiltInOptions": false, "options": [manual, retired, duplicate]]
        input = ClaudePublishedMenu.recording(in: input, source: try XCTUnwrap(ClaudePublishedMenu.source(in: input)),
            rows: ["removed-provider-model": try ClaudePublishedMenu.fingerprint(retired)])
        let before = try JSONSerialization.data(withJSONObject: input)
        try before.write(to: f.path)
        let directory = f.directory
        let setup = AgentSetupViewModel(configurationService: f.service,
            fetchModels: { _, key in
                XCTAssertEqual(key, token)
                return try await directory.models()
            }, configurationEndpoint: { "http://127.0.0.1:8317" }, detectAgentStatuses: { _ in [] })
        let session = setup.startConfiguration(for: .claudeCode, apiKey: "unrelated-client-key")
        try await waitUntil("应只用磁盘里实际的 Claude 凭据回填") { setup.hasVerifiedClaudeGateway }
        setup.updateModelSlot(.opus, model: "live-two")

        for unavailable in [true, false] {
            await directory.replace(with: [], unavailable: unavailable)
            await setup.applyConfiguration(sessionID: session)
            XCTAssertNotNil(setup.errorMessage)
            XCTAssertNil(setup.configResult)
            XCTAssertEqual(try Data(contentsOf: f.path), before)
        }
        await directory.replace(with: ["live-two"])
        // 客户端目录已能读取但辅助来源未完整返回时，菜单与本轮卡槽仍然共用原提交屏障。
        let host = UUID().uuidString.lowercased() + ".invalid"
        let metadata = LifecycleHTTPState { request, index in
            XCTAssertEqual(request.url?.path, "/v8/management/credentials")
            return index == 1 ? .replyStatus(#"{"error":"fixture unauthorized"}"#, 401)
                : .reply(#"{"files":[]}"#)
        }
        LifecycleHTTPProtocol.register(metadata, host: host)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [LifecycleHTTPProtocol.self]
        let client = ManagementAPIClient(baseURL: "https://" + host + ManagementAPIClient.managementPath,
            authKey: "fixture-management-key", configuration: configuration)
        addTeardownBlock {
            await client.invalidate()
            LifecycleHTTPProtocol.remove(host: host)
        }
        f.root.customProvidersForTesting = []
        f.root.setAuthImportClientForTesting(client)
        setup.quotaViewModel = f.root
        await setup.applyConfiguration(sessionID: session)
        XCTAssertNotNil(setup.errorMessage)
        XCTAssertNil(setup.configResult)
        XCTAssertEqual(try Data(contentsOf: f.path), before)

        await setup.applyConfiguration(sessionID: session)
        XCTAssertEqual(setup.configResult?.success, true, setup.errorMessage ?? "")
        XCTAssertEqual(metadata.requestCount, 2)
        let disk = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: f.path)) as? [String: Any])
        let menu = try XCTUnwrap(disk["modelPicker"] as? [String: Any])
        let rows = try XCTUnwrap(menu["options"] as? [[String: Any]])
        XCTAssertEqual(rows.compactMap { $0["model"] as? String }, ["manual-model", "manual-model", "live-two"])
        XCTAssertEqual(rows.first as NSDictionary?, manual as NSDictionary)
        XCTAssertEqual(rows.dropFirst().first as NSDictionary?, duplicate as NSDictionary)
        XCTAssertEqual(menu["replaceBuiltInOptions"] as? Bool, false)
        XCTAssertEqual((disk["env"] as? [String: String])?["ANTHROPIC_DEFAULT_OPUS_MODEL"], "live-two")
        XCTAssertEqual((disk["env"] as? [String: String])?["ANTHROPIC_API_KEY"], env["ANTHROPIC_API_KEY"])
        XCTAssertEqual((disk["env"] as? [String: String])?["ANTHROPIC_AUTH_TOKEN"], token)
        try await f.service.rollbackClaudeConfiguration(XCTUnwrap(setup.configResult?.claudeRollback))
        XCTAssertEqual(try Data(contentsOf: f.path), before, "卡槽与菜单使用同一回滚回执")
    }

    func testApplyRejectsUnequalOrAPIKeyOnlyClaudeCredentialsWithoutCatalogFallback() async throws {
        for bearer in ["", "fixture-distinct-bearer"] {
            let f = try fixture()
            let url = "http://127.0.0.1:8317"
            let apiKey = "fixture-distinct-x-api-key"
            var env = ["ANTHROPIC_BASE_URL": url, "ANTHROPIC_API_KEY": apiKey]
            if !bearer.isEmpty { env["ANTHROPIC_AUTH_TOKEN"] = bearer }
            let protected = ["model": "only-in-complete-catalog", "label": "保留受管行"]
            let input = ClaudePublishedMenu.recording(in: [
                "env": env, "modelPicker": ["replaceBuiltInOptions": false, "options": [protected]]
            ], source: try XCTUnwrap(ClaudePublishedMenu.source(url: url, token: bearer, apiKey: apiKey)),
               rows: ["only-in-complete-catalog": try ClaudePublishedMenu.fingerprint(protected)])
            let before = try JSONSerialization.data(withJSONObject: input)
            try before.write(to: f.path)

            let setup = AgentSetupViewModel(configurationService: f.service,
                fetchModels: { _, _ in
                    XCTFail("认证不等价时，不能切换到普通目录或借用其他凭据")
                    throw URLError(.userAuthenticationRequired)
                }, fetchClaudeModelSelection: { _, token, key in
                    XCTAssertEqual(token, bearer)
                    XCTAssertEqual(key, apiKey)
                    let canary = AvailableModel(id: "claude-canary", name: "Canary", provider: "fixture", isDefault: false)
                    return .init(catalog: [canary], candidates: [canary])
                }, configurationEndpoint: { url }, detectAgentStatuses: { _ in [] })
            let session = setup.startConfiguration(for: .claudeCode, apiKey: "unrelated-fixture-key")
            try await waitUntil("合法 Claude 子集仍可用于配置页浏览") { setup.hasVerifiedClaudeGateway }
            XCTAssertEqual(setup.currentModelCandidates.map(\.id), ["claude-canary"])
            await setup.applyConfiguration(sessionID: session)
            XCTAssertNotNil(setup.errorMessage)
            XCTAssertNil(setup.configResult)
            XCTAssertEqual(try Data(contentsOf: f.path), before)
            let backups = await f.service.listBackups(agent: .claudeCode)
            XCTAssertTrue(backups.isEmpty)
        }
    }

    func testModelMenuPreviewTracksSlotDraftAndKeepsSavedAppendMenu() {
        // 只用值类型重现已载入的旧菜单；无需初始化代理单例或读写本机 Claude 文件。
        var draft = AgentConfiguration(agent: .claudeCode, proxyURL: "https://preview.invalid/v1", apiKey: "")
        draft.claudeDefaultModel = "opus"
        draft.modelSlots = [.opus: "live-one"]
        draft.claudeWrites = []
        draft.claudeModelPicker = .read([
            "replaceBuiltInOptions": false,
            "options": [["model": "glm-4.7", "future": true], ["model": "glm-5"]]
        ] as [String: Any])
        let savedMenu = draft.claudeModelPicker
        func rows(completion: Bool = false) -> [ClaudeModelPanelPreview.PreviewRow] {
            let plan = ClaudeConfigurationPlan(configuration: draft, availableModels: [])
            return ClaudeModelPanelPreview(configuration: draft, configurationPlan: plan).previewRows(showsCompletion: completion)
        }

        let initial = rows()
        XCTAssertEqual(initial.map(\.id), [nil] + ModelSlot.allCases.map(Optional.some))
        XCTAssertFalse(initial.contains { ($0.title + $0.description).contains("glm-") })
        XCTAssertEqual(initial.first { $0.id == .fable }?.description, "agents.claude.fable.nativeDefault".localized())
        XCTAssertEqual(savedMenu.mode, .append)

        draft.modelSlots[.opus] = "glm-5"
        let edited = rows()
        XCTAssertTrue(edited.first { $0.id == .opus }?.description.contains("glm-5") == true)
        XCTAssertTrue(edited.first { $0.id == nil }?.description.contains("glm-5") == true)
        XCTAssertFalse(edited.contains { ($0.title + $0.description).contains("glm-4.7") })
        XCTAssertTrue(rows(completion: true).first { $0.title == "/model opus" }?.description.contains("glm-5") == true)
        XCTAssertEqual(draft.claudeModelPicker, savedMenu)
    }

    func testCPARefreshOffersNewModelAndOnlyEnrichesExactRegisteredIDs() async throws {
        let f = try fixture()
        let standard = f.directory
        let setup = AgentSetupViewModel(configurationService: f.service,
            fetchModels: { _, _ in try await standard.models() },
            fetchClaudeModelSelection: { _, _, _ in
                let shared = AvailableModel(id: "live-one", name: "Other label", provider: "fixture", isDefault: false,
                                            contextWindow: 400_000)
                let unlisted = AvailableModel(id: "claude-only", name: "Claude only", provider: "fixture", isDefault: false,
                                              contextWindow: 1_000_000)
                return .init(catalog: [shared, unlisted], candidates: [shared, unlisted])
            }, configurationEndpoint: { "http://127.0.0.1:8317" })
        let session = setup.startConfiguration(for: .claudeCode, apiKey: "fixture-client-key")
        try await waitUntil("应使用 CPA 普通目录回填配置页") { setup.currentModelCatalogRevision != nil }
        XCTAssertEqual(Set(setup.currentModelCandidates.map(\.id)), ["live-one", "live-two"])
        XCTAssertEqual(setup.currentModelCandidates.first { $0.id == "live-one" }?.contextWindow, 400_000)
        XCTAssertEqual(setup.currentModelCandidates.first { $0.id == "live-one" }?.name, "live-one")
        let draft = setup.currentConfiguration

        await standard.replace(with: ["live-one", "gpt-official"])
        let reload = try XCTUnwrap(setup.invalidateModelsForAccountChange(serviceBaseURLs: ["http://127.0.0.1:8317"]))
        await setup.reloadModelsAfterAccountChange(reload)
        XCTAssertEqual(Set(setup.currentModelCandidates.map(\.id)), ["live-one", "gpt-official"])
        XCTAssertNil(setup.currentModelCandidates.first { $0.id == "gpt-official" }?.contextWindow)
        XCTAssertEqual(setup.currentConfiguration, draft, "同步只更新候选，不能更新角色或终端 Picker")
        XCTAssertEqual(try Data(contentsOf: f.path), f.original)
        setup.dismissConfiguration(sessionID: session)
    }

    /// 同一个已验证选择：目录失败不能判为缺失，确认缺失不写入，其他 ID 的变化不影响保存。
    func testScopedStartupDistinguishesUnavailableRemovedAndUnrelatedChanges() async throws {
        let f = try fixture()
        let session = f.setup.startConfiguration(for: .claudeCode, apiKey: "fixture-client-key")
        try await waitUntil("离线回填应完成") { !f.setup.isLoadingConfiguration && !f.setup.isFetchingModels }
        f.setup.updateDefaultModel("live-two")
        await f.directory.replace(with: [], unavailable: true)
        await f.setup.applyConfiguration(sessionID: session)
        XCTAssertEqual(f.setup.errorMessage, "agents.claude.scoped.gatewayUnverified".localized())
        XCTAssertEqual(try Data(contentsOf: f.path), f.original)
        await f.directory.replace(with: ["live-one"])
        await f.setup.applyConfiguration(sessionID: session)
        XCTAssertEqual(f.setup.errorMessage, "agents.claude.scoped.selectionMissing".localized())
        XCTAssertEqual(f.setup.currentConfiguration?.claudeDefaultModelSelector, "live-two")
        XCTAssertEqual(try Data(contentsOf: f.path), f.original)
        await f.directory.replace(with: ["live-three", "live-two"])
        await f.setup.applyConfiguration(sessionID: session)
        XCTAssertTrue(f.setup.configResult?.success == true)
        let saved = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: f.path)) as? [String: Any])
        let original = try XCTUnwrap(JSONSerialization.jsonObject(with: f.original) as? [String: Any])
        XCTAssertEqual(saved["model"] as? String, "live-two")
        XCTAssertEqual(saved["env"] as? NSDictionary, original["env"] as? NSDictionary)
    }

    func testFreshCPASetupWritesOnlyAfterClickingApply() async throws {
        let f = try fixture()
        try FileManager.default.removeItem(at: f.path)
        let session = f.setup.startConfiguration(for: .claudeCode, apiKey: "fixture-client-key")
        let host = NSHostingView(rootView: AgentConfigSheet(viewModel: f.setup, agent: .claudeCode,
            configurationSessionID: session))
        let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 720, height: 780),
            styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.makeKeyAndOrderFront(nil)
        defer { window.close() }
        try await waitUntil("应先加载并验证新配置的 CPA 目录") { !f.setup.isLoadingConfiguration && f.setup.hasVerifiedClaudeGateway }
        XCTAssertEqual(f.setup.selectedSetupMode, .proxy)
        XCTAssertTrue(f.setup.currentConfiguration?.claudeWrites?.isEmpty == true)
        XCTAssertNil(f.setup.configurationValidationMessage)
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.path.path), "打开与目录读取都不能创建文件")
        try click("agents.apply".localized(), in: host)
        try await waitUntil("首次应用应直接保存连接") { f.setup.configResult != nil || f.setup.errorMessage != nil }
        XCTAssertTrue(f.setup.configResult?.success == true, f.setup.configResult?.error ?? "应用未完成")
        let disk = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: f.path)) as? [String: Any])
        XCTAssertNotNil(disk["env"])
        XCTAssertNil(disk["modelPicker"], "浏览目录不能替用户创建终端 Picker")
    }

    func testNativeSheetOmitsGatewayCardAndModelRefreshDoesNotApplyDraft() async throws {
        let f = try fixture()
        let externalURL = "https://external.invalid/gateway"
        let external = Data(String(decoding: f.original, as: UTF8.self)
            .replacingOccurrences(of: "http://127.0.0.1:8317", with: externalURL)
            .replacingOccurrences(of: #""ANTHROPIC_AUTH_TOKEN":"fixture-client-key""#,
                                  with: #""ANTHROPIC_AUTH_TOKEN":"external-token","ANTHROPIC_API_KEY":"external-api-key""#).utf8)
        try external.write(to: f.path)
        let session = f.setup.startConfiguration(for: .claudeCode, apiKey: "fixture-client-key")
        let host = NSHostingView(rootView: AgentConfigSheet(viewModel: f.setup, agent: .claudeCode,
            configurationSessionID: session))
        let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 720, height: 780),
            styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.makeKeyAndOrderFront(nil)
        defer { window.close() }
        try await waitUntil("初次目录探测必须完成") { f.setup.hasVerifiedClaudeGateway && !f.setup.isFetchingModels }
        XCTAssertEqual(f.setup.currentConfiguration?.proxyURL, externalURL + "/v1")
        XCTAssertEqual(f.setup.currentConfiguration?.apiKey, "external-token")
        XCTAssertEqual(f.setup.currentConfiguration?.claudeGatewayAPIKey, "external-api-key")
        f.setup.updateDefaultModel("custom-draft")
        XCTAssertNil(f.setup.configurationValidationMessage, "须存在可保存草稿才能确认刷新没有触发应用")

        // 正常页沿用原布局。模拟已有的加载失败后，从原状态行重试目录，而不提交当前草稿。
        await f.directory.replace(with: [], unavailable: true)
        let loaded = await f.setup.loadModels(forceRefresh: true, sessionID: session)
        XCTAssertFalse(loaded)
        try await Task.sleep(for: .milliseconds(80))
        let refreshTitle = "agents.models.refresh".localized()
        let removedLabels = ["connection", "gatewayToken", "gatewayAPIKey", "verifyDirectory", "includeConnection"]
            .map { ("agents.claude.scoped." + $0).localized() }
        let rendered = try observations(host, modelWords: [refreshTitle] + removedLabels)
            .compactMap { $0.topCandidates(1).first?.string }
        XCTAssertTrue(rendered.contains { $0.localizedCaseInsensitiveContains(refreshTitle) })
        for label in removedLabels {
            XCTAssertFalse(rendered.contains { $0.localizedCaseInsensitiveContains(label) }, "不应绘制已移除的控件：\(label)")
        }
        func textFields(_ view: NSView) -> [NSTextField] {
            ((view as? NSTextField).map { [$0] } ?? []) + view.subviews.flatMap(textFields)
        }
        XCTAssertFalse(textFields(host).contains { $0.isEditable && ($0 is NSSecureTextField || $0.stringValue.contains(externalURL)) })
        await f.directory.replace(with: ["refreshed-model"])
        try click(refreshTitle, in: host)
        try await waitUntil("模型区按钮应刷新只读目录") { f.setup.currentModelCandidates.map(\.id) == ["refreshed-model"] }
        XCTAssertEqual(f.setup.currentConfiguration?.claudeDefaultModelSelector, "custom-draft")
        XCTAssertNil(f.setup.configResult)
        XCTAssertEqual(try Data(contentsOf: f.path), external, "只读刷新不能提交草稿或改写独立地址和任一凭据")
    }

    func testScopedDirectoryContextIsReadOnlyAndOneMillionCanBeEnteredExplicitly() {
        var config = AgentConfiguration(agent: .claudeCode, proxyURL: "https://fixture.invalid", apiKey: "fixture")
        config.modelSlots = [.sonnet: "wire-id"]
        config.claudeWrites = [.role(.sonnet)]
        var report = AvailableModel(id: "wire-id", name: "Friendly title", provider: "fixture", isDefault: false)
        report.contextWindow = 200_000
        var otherID = AvailableModel(id: "WIRE-ID", name: "wire-id", provider: "fixture", isDefault: false)
        otherID.contextWindow = 1_000_000
        let suffixed = AvailableModel(id: "wire-id[1m]", name: "long alias", provider: "fixture", isDefault: false)
        let catalog = [report, otherID, suffixed]
        let policy = AgentModelCandidatePolicy(agent: .claudeCode, models: catalog, aliases: [], selectedModel: "wire-id",
            allowsRoleSelection: false, usesExplicitClaudeContextEntry: true)
        XCTAssertFalse(policy.modelIDs.contains("wire-id[1m]"))
        XCTAssertTrue(policy.canAddCustomModel("wire-id[1m]"))
        XCTAssertFalse(policy.canAddCustomModel("sonnet[1m]"))
        XCTAssertEqual(ClaudeConfigurationPlan.gatewayContextReport(for: "sonnet", configuration: config, catalog: catalog),
            .reported(200_000))
        XCTAssertEqual(ClaudeConfigurationPlan.gatewayContextReport(for: "missing", configuration: config, catalog: catalog),
            .notListed)
        var conflict = report
        conflict.contextWindow = nil
        XCTAssertEqual(ClaudeConfigurationPlan.gatewayContextReport(for: "sonnet", configuration: config, catalog: catalog + [conflict]),
            .unknown)
        report.contextWindow = 1_000_000
        XCTAssertEqual(ClaudeConfigurationPlan(configuration: config, availableModels: [report]).configuration.claudeRequestModel(for: .sonnet),
            "wire-id", "目录声明 1M 也不能替用户选择 [1m]")
    }

    /// 整份草稿是原弹窗预览任务的唯一输入；此前漏掉的 FORCE、上下文、压缩和逐槽 1M 均须刷新。
    /// 通过真实 SwiftUI 宿主观察生成调用，不测试另造的字段数组或改变用户配置。
    func testManualPreviewObservesCompleteDraftWithoutFieldSpecificCallbacks() async throws {
        let f = try fixture()
        let recorder = PreviewRecorder()
        let setup = AgentSetupViewModel(configurationService: f.service,
            generateConfiguration: { _, configuration, mode, storage, _ in
                XCTAssertEqual(mode, .manual)
                XCTAssertEqual(storage, .jsonOnly)
                await recorder.record(configuration)
                return .success(type: .both, mode: .manual, instructions: "preview-fixture")
            })
        setup.selectedAgent = .claudeCode
        setup.currentConfiguration = AgentConfiguration(agent: .claudeCode,
            proxyURL: "https://fixture.invalid/v1", apiKey: "fixture-only-key")
        let host = NSHostingView(rootView: AgentConfigSheet(viewModel: setup, agent: .claudeCode))
        let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 720, height: 780),
            styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = host; window.makeKeyAndOrderFront(nil)
        defer { window.close() }
        try await Task.sleep(for: .milliseconds(100))
        setup.configStorageOption = .shellOnly
        setup.configurationMode = .manual

        func expectLatestDraft() async throws {
            let expected = try XCTUnwrap(setup.currentConfiguration)
            for _ in 0..<100 {
                if await recorder.configuration == expected { return }
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTFail("手动预览未跟随最新完整草稿")
        }
        try await expectLatestDraft()
        setup.updateClaudeSubagentForce(true)
        try await expectLatestDraft()
        setup.currentConfiguration?.claudeDefaultModel1M = true
        try await expectLatestDraft()
        setup.currentConfiguration?.claudeModel1M[.haiku] = true
        try await expectLatestDraft()
        setup.currentConfiguration?.claudeMaxContextTokens = 300_001
        try await expectLatestDraft()
        setup.currentConfiguration?.claudeAutoCompactPercentage = 61
        try await expectLatestDraft()
        setup.currentConfiguration?.claudeDisableAutoCompact = true
        try await expectLatestDraft()
        setup.currentConfiguration?.claudeGatewayModelDiscovery = true
        try await expectLatestDraft()
        setup.currentConfiguration?.setupMode = .defaultSetup
        try await expectLatestDraft()
        XCTAssertEqual(try Data(contentsOf: f.path), f.original, "纯预览不得写入配置")
    }

    /// 真实 FORCE-only 页面：默认收起但显示覆盖摘要，展开后可直接关闭，模型缺省不会隐藏控件。
    func testForceOnlySubagentShowsCollapsedStatusAndCanBeDisabledInAdvanced() async throws {
        let f = try fixture()
        f.setup.selectedAgent = .claudeCode
        f.setup.currentConfiguration = AgentConfiguration(agent: .claudeCode,
            proxyURL: "https://fixture.invalid/v1", apiKey: "fixture-only-key")
        f.setup.currentConfiguration?.claudeSubagentModelForce = "1"
        let before = f.setup.currentConfiguration
        var changes = 0
        let host = NSHostingView(rootView: ClaudeSubagentModelSection(viewModel: f.setup, onChange: { changes += 1 })
            .padding(20).frame(width: 680, height: 330, alignment: .topLeading)
            .background(Color(nsColor: .windowBackgroundColor)))
        let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 680, height: 330),
            styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = host; window.makeKeyAndOrderFront(nil)
        defer { window.close() }
        try await Task.sleep(for: .milliseconds(100))
        let forceTitle = "agents.claudeSubagent.force.title".localized()
        func forceObservations() throws -> [VNRecognizedTextObservation] {
            try observations(host, modelWords: [forceTitle, "agents.claude.advanced".localized()])
        }
        // 只用于核对屏幕文案的 i/l 字形归一；开关命中使用真正 NSSwitch 的 frame。
        func normalizedOCR(_ text: String) -> String {
            text.folding(options: [.caseInsensitive, .widthInsensitive], locale: Locale(identifier: "en_US_POSIX"))
                .replacingOccurrences(of: "l", with: "i").filter { !$0.isWhitespace }
        }
        func forceRows() throws -> [VNRecognizedTextObservation] {
            try forceObservations().filter {
                $0.topCandidates(1).first.map { normalizedOCR($0.string).contains(normalizedOCR(forceTitle)) } == true
            }
        }
        XCTAssertEqual(try forceRows().count, 1, "默认收起时应只有覆盖摘要，不能常驻显示强制开关")
        XCTAssertEqual(f.setup.currentConfiguration, before, "显示强制状态不应规范化历史原值")
        XCTAssertEqual(changes, 0)
        try click("agents.claude.advanced".localized(), in: host, trailingButton: false)
        try await Task.sleep(for: .milliseconds(250))
        let rows = try forceRows()
        XCTAssertEqual(rows.count, 2, "展开后必须同时显示覆盖摘要和实际开关")
        func views(_ root: NSView) -> [NSView] { [root] + root.subviews.flatMap(views) }
        let nativeViews = views(host)
        let viewFrames = nativeViews.map { "\(type(of: $0)): \($0.convert($0.bounds, to: host))" }.joined(separator: " | ")
        // 原生 small switch 紧跟文字，宽度不占满整行。必须找到其真正子控件，
        // 不把 AX 缺失或自绘实现悄悄回退为猜测文字左右坐标；失败时返回布局 frame，不落盘截图。
        let targetView = nativeViews.first { $0 is NSSwitch }
            ?? nativeViews.first { ($0 as? NSButton)?.title == forceTitle }
        let nativeToggle = try XCTUnwrap(targetView, "缺少真实开关，视图：\(viewFrames)")
        let target = nativeToggle.convert(NSPoint(x: nativeToggle.bounds.midX, y: nativeToggle.bounds.midY), to: host)
        let point = host.convert(target, to: nil)
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            window.sendEvent(try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1)))
        }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(f.setup.currentConfiguration?.claudeSubagentModelForce, "",
            "实际点击 \(target)，视图：\(viewFrames)")
        XCTAssertNil(f.setup.currentConfiguration?.claudeSubagentModel)
        XCTAssertEqual(changes, 1)
    }

    /// 显式角色覆盖与角色自身开关独立；实际目标说明必须包含覆盖，不只在标题中显示“1M”。
    func testExplicitRoleOneMillionSelectionShowsFullRequestInPicker() async throws {
        let host = NSHostingView(rootView: AgentDefaultModelPicker(agent: .claudeCode,
                selectedModel: .constant("sonnet[1m]"),
                availableModels: [.init(id: "live-one", name: "live-one", provider: "fixture", isDefault: false)],
                isFetchingModels: false, onRefresh: {}, slotModels: [.sonnet: "live-one"], showsHeader: false)
            .padding(16).frame(width: 620, height: 200, alignment: .topLeading)
            // 独立宿主补上真实窗口背景，避免透明位图被 Vision 当作黑底，漏掉黑色正文。
            .background(Color(nsColor: .windowBackgroundColor)))
        let window = NSWindow(contentRect: NSRect(x: 120, y: 100, width: 620, height: 200),
            styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = host; window.makeKeyAndOrderFront(nil)
        defer { window.close() }
        try await Task.sleep(for: .milliseconds(120))
        let text = try observations(host, modelWords: ["live-one[1m]", "Sonnet"])
            .compactMap { $0.topCandidates(1).first?.string }.joined(separator: " ")
            .folding(options: .widthInsensitive, locale: Locale(identifier: "en_US_POSIX"))
        XCTAssertTrue(text.lowercased().contains("[1m]"), text)
    }

    /// 从临时磁盘回填“同型号、不同 1M”的真实配置，验证只读上下文和原保存入口。
    /// 核对实际绘制的行与无开关状态，防止只读展示漏掉历史后缀或意外修改原草稿。
    func testSameModelRoleSuffixesAndOneMillionControlsRoundTripIndependently() async throws {
        let f = try fixture()
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: f.original) as? [String: Any])
        var env = try XCTUnwrap(object["env"] as? [String: String])
        env["ANTHROPIC_DEFAULT_HAIKU_MODEL"] = "live-one[1m]"
        object["env"] = env; object["model"] = "sonnet"
        try JSONSerialization.data(withJSONObject: object).write(to: f.path)
        let diskBefore = try Data(contentsOf: f.path)
        let session = f.setup.startConfiguration(for: .claudeCode, apiKey: "fixture-client-key")
        try await waitUntil("已有独立 1M 设置必须回填完成") { !f.setup.isLoadingConfiguration && !f.setup.isFetchingModels }
        XCTAssertEqual(f.setup.currentConfiguration?.claudeRequestModel(for: .sonnet), "live-one")
        XCTAssertEqual(f.setup.currentConfiguration?.claudeRequestModel(for: .haiku), "live-one[1m]")
        var changes = 0
        let host = NSHostingView(rootView: ClaudeModelMappingView(viewModel: f.setup, configurationSessionID: session,
            onOneMillionChange: { changes += 1 }).padding(16).frame(width: 680, height: 540, alignment: .top))
        let window = NSWindow(contentRect: NSRect(x: 120, y: 100, width: 680, height: 540),
            styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = host; window.makeKeyAndOrderFront(nil)
        defer { window.close() }
        try await Task.sleep(for: .milliseconds(120))

        func entries() throws -> [VNRecognizedTextObservation] {
            try observations(host, modelWords: ["Opus", "Fable", "Sonnet", "Haiku", "live-one", "live-one[1m]", "1M"])
        }
        func labelRect(_ label: String, in entries: [VNRecognizedTextObservation]) throws -> CGRect {
            // Vision 可能把同一行的角色和模型合成一项；按实际文字子矩形定位，不能要求独立 observation。
            for entry in entries {
                guard let text = entry.topCandidates(1).first,
                      let range = text.string.range(of: label, options: .caseInsensitive) else { continue }
                let rect = try text.boundingBox(for: range)?.boundingBox ?? entry.boundingBox
                // “跟随 Sonnet”也包含角色词；角色所在的固定左列才是目标行，不能误点默认行。
                guard rect.minX < 0.2 else { continue }
                return rect
            }
            return try XCTUnwrap(nil, "未找到 \(label)：\(entries.compactMap { $0.topCandidates(1).first?.string })")
        }
        func rowText(_ role: ModelSlot) throws -> String {
            let entries = try entries()
            let label = try labelRect(role.rawValue.capitalized, in: entries)
            return entries.filter { abs($0.boundingBox.midY - label.midY) < 0.018 }
                .compactMap { $0.topCandidates(1).first?.string }.joined(separator: " ")
                .folding(options: .widthInsensitive, locale: Locale(identifier: "en_US_POSIX"))
        }
        let ordinary = try rowText(.sonnet), long = try rowText(.haiku)
        XCTAssertFalse(ordinary.lowercased().contains("[1m]"), ordinary)
        XCTAssertTrue(long.lowercased().contains("[1m]"), long)
        XCTAssertEqual(changes, 0, "只读自动标识不能改写存量上下文声明")
        XCTAssertEqual(try Data(contentsOf: f.path), diskBefore)
        // 子代理 FORCE 高级区默认收起，映射表本身已没有任何 NSSwitch，不能留下可操作的 1M 开关。
        func switches(_ view: NSView) -> [NSSwitch] {
            (view as? NSSwitch).map { [$0] } ?? view.subviews.flatMap { switches($0) }
        }
        XCTAssertTrue(switches(host).isEmpty)
        XCTAssertFalse(try XCTUnwrap(f.setup.currentConfiguration).usesClaude1MContext(for: .sonnet))
        XCTAssertTrue(try XCTUnwrap(f.setup.currentConfiguration).usesClaude1MContext(for: .haiku))
        XCTAssertFalse(try XCTUnwrap(f.setup.currentConfiguration).claudeDefaultUses1MContext)

        await f.setup.applyConfiguration(sessionID: session)
        XCTAssertTrue(f.setup.configResult?.success == true, f.setup.errorMessage ?? f.setup.configResult?.error ?? "保存未返回")
        let saved = await f.service.readConfiguration(agent: .claudeCode)
        let loaded = try XCTUnwrap(saved)
        XCTAssertEqual(loaded.modelSlots[.sonnet], "live-one")
        XCTAssertEqual(loaded.modelSlots[.haiku], "live-one")
        XCTAssertNotEqual(loaded.claudeModel1M[.sonnet], true)
        XCTAssertEqual(loaded.claudeModel1M[.haiku], true)
    }
}

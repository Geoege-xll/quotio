import Foundation

/// Claude 的一次配置操作使用同一份有效输出规则，供页面校验、纯预览和配置服务共同消费。
/// 手动模式生成可复制的 JSON 方案，不沿用自动模式中已经隐藏的“仅 Shell”选择。
/// 本值没有状态、任务或磁盘副作用；原 ViewModel 与两个配置 actor 的所有权保持不变。
nonisolated struct ClaudeConfigurationOperation: Sendable {
    let mode: ConfigurationMode
    let storage: ConfigStorageOption

    init(mode: ConfigurationMode, storage: ConfigStorageOption) {
        self.mode = mode
        self.storage = mode == .manual ? .jsonOnly : storage
    }

    var writesJSON: Bool { mode == .automatic && storage != .shellOnly }
    var writesShell: Bool { mode == .automatic && storage != .jsonOnly }

    /// 现有 Shell writer 只能整段替换，不能为按字段操作安全合并 export。
    /// `.both` 只在全部修改都属于 JSON 时可用，并且不更新 Shell；手动操作只生成 JSON 逐项说明。
    func scopedStorageErrorKey(for writes: Set<ClaudeConfigurationWrite>) -> String? {
        guard writesShell else { return nil }
        if writes.contains(where: { !$0.environmentKeys.isEmpty }) {
            return "agents.claude.scoped.shellPreservation"
        }
        if storage == .shellOnly {
            return "agents.claudeCompatibility.requiresJSON"
        }
        return nil
    }
}

/// 交互表单仅授权改动本次显式编辑的配置项。没有意图的历史服务入口仍沿用原迁移语义；
/// 空集合和没有意图不同：前者不能因目录刷新或表单回填而取得磁盘字段的写权限。
nonisolated enum ClaudeConfigurationWrite: Hashable, Sendable {
    case connection, startupDefault, role(ModelSlot), roleName(ModelSlot), menu, discovery
    case subagent, subagentForce, contextWindow, autoCompactPercentage, disableAutoCompact

    /// 启动默认和 `/model` 菜单没有等价的 Shell 写入；它们只修改 JSON 根字段。
    var environmentKeys: [String] {
        switch self {
        case .connection: ["ANTHROPIC_BASE_URL", "ANTHROPIC_AUTH_TOKEN", "ANTHROPIC_API_KEY"]
        case .role(let slot):
            ["", "_NAME", "_DESCRIPTION"].map { "ANTHROPIC_DEFAULT_\(slot.envSuffix)_MODEL" + $0 }
        case .roleName(let slot): ["ANTHROPIC_DEFAULT_\(slot.envSuffix)_MODEL_NAME"]
        case .discovery: ["CLAUDE_CODE_ENABLE_GATEWAY_MODEL_DISCOVERY"]
        case .subagent: ["CLAUDE_CODE_SUBAGENT_MODEL"]
        case .subagentForce: ["CLAUDE_CODE_SUBAGENT_MODEL_FORCE"]
        case .contextWindow: ["CLAUDE_CODE_MAX_CONTEXT_TOKENS"]
        case .autoCompactPercentage: ["CLAUDE_AUTOCOMPACT_PCT_OVERRIDE"]
        case .disableAutoCompact: ["DISABLE_AUTO_COMPACT"]
        case .startupDefault, .menu: []
        }
    }
}

/// 配置服务明确返回后续 Shell 动作，原 ViewModel 只执行，不再自行推断恢复／保存的清理条件。
/// JSON 写入回执仍交给原服务回滚；管理段外的用户命令仍由 ShellProfileManager 完整保留。
nonisolated enum ClaudeShellProfileAction: Sendable {
    case preserve
    case replace(String)
    case remove
}

/// 实际由本配置服务写入的环境键集中登记，保存、恢复及 Shell 撤销共用。
/// 不把未知 env、独立压缩窗口或用户的其他提供商凭据扩大为本应用管理范围。
nonisolated enum ClaudeManagedEnvironment {
    static let keys: [String] = [
        "ANTHROPIC_BASE_URL", "ANTHROPIC_AUTH_TOKEN", "ANTHROPIC_MODEL", "ANTHROPIC_DEFAULT_MODEL",
        "CLAUDE_CODE_MAX_CONTEXT_TOKENS", "CLAUDE_AUTOCOMPACT_PCT_OVERRIDE", "DISABLE_AUTO_COMPACT",
        "CLAUDE_CODE_ENABLE_GATEWAY_MODEL_DISCOVERY", "CLAUDE_CODE_SUBAGENT_MODEL",
        "CLAUDE_CODE_SUBAGENT_MODEL_FORCE", "ANTHROPIC_SMALL_FAST_MODEL", "CLAUDE_CODE_MODEL_CAPABILITIES"
    ] + ModelSlot.allCases.flatMap { role in
        let prefix = "ANTHROPIC_DEFAULT_" + role.envSuffix + "_MODEL"
        return [prefix, prefix + "_NAME", prefix + "_DESCRIPTION"]
    }
}

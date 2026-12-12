# Changelog

本文件记录 QuotioPlus 的发行变更；1.0.0 之前的条目保留自上游 Quotio。

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

## [1.1.6] - 2026-12-12

### build 117

- 按账号展示 CPA 已注册的模型，联动更新 Claude Code 和 Codex 的候选项。
- 刷新完整目录后同步已由 QuotioPlus 管理的 Claude Code 菜单，保留手工选项、说明与角色映射。
- 改善工具调用清除、账号切换、额度统计和多语言显示。详见 [1.1.6 发行说明](docs/releases/1.1.6.md)。

## [1.1.5] - 2026-12-04

### build 116

- 对齐 CPA v8 管理接口，将最低兼容版本设为 8.0.31。
- 从当前 OAuth 凭据的模型注册确认别名候选，防止旧配置覆盖 CPA 运行中的客户端密钥。
- 调整 CPA 与隧道的停止顺序，统一用量统计的 v8 路径并保留历史账本。详见 [1.1.5 发行说明](docs/releases/1.1.5.md)。

## [1.1.4] - 2026-11-30

### build 115

- 改善自定义服务商与 CPA 的同步，让 Claude Code 配置页读取 CPA 已生效的模型，并识别模型的上下文容量。
- 路由中心显示账号管理中的服务商名称及对应的执行账号，按本机时区显示执行时间和统计今日执行。
- 改善 CPA 用量的清理和历史账本兼容，并让调用分析在清理后立即显示零。详见 [1.1.4 发行说明](docs/releases/1.1.4.md)。

## [1.1.3] - 2026-11-20

### build 114

- 移除「仅监控」模式，统一使用本地代理并保留旧额度历史查询。
- 合入账号额度与菜单栏缓存、代理进程管理、用量统计和工作区改进。详见 [1.1.3 发行说明](docs/releases/1.1.3.md)。

### build 113

- 以尚未公开发布的 1.1.2 源码为基线，包含调用统计概览、后台钥匙串读取、Responses 路由和热力图改进。
- 发行构建号改为纯数字，兼容现有打包校验。详见 [1.1.3 发行说明](docs/releases/1.1.3.md)。

## [1.1.2] - 2026-11-14

### build 1.1.2.1 - 2026-11-14

- **客户端调用统计优化与去 Token 化**：彻底移除“未调用技能”标签与本地 Token 消耗统计，客户端调用概览聚焦总调用数、MCP 调用、技能调用与活跃 MCP 四项核心工具调用指标；窄屏自动自适应网格排列。
- **Swift 6 并发安全与钥匙串隔离修复**：修复 `KeychainHelper` 中非 MainActor 上下文访问 MainActor 隔离属性的编译错误，强化密钥存取与监控凭据持久化的线程安全性。
- **OpenAI 官方 Responses 协议与路由适配**：完善 OpenAI 官方 responses 协议路由分发，支持多源模型协议智能转换与上游路由拓扑实时追踪。
- **分析看板热力图与日趋势对齐**：校准 CPA 用量热力图展示边界与客户端调用日趋势统计，强化数据模型聚合与跨时区渲染鲁棒性。
- **CPA 账号管理与上游官方客户端基线核对**：对齐 v8.0.69 核心功能与认证文件流转，保持各项元数据与调度状态一致。

## [1.1.02] - 2026-10-20

### build 1.1.02.2 - 2026-10-20

- **上游服务商与执行记录品牌校准**：提取并统一定义 `ProviderDisplayName` 规范服务商命名，支持将通过 Anthropic 协议接入的 GLM、OpenAI 兼容协议接入的 DeepSeek/Kimi 等第三方模型校准为真实品牌名称与色彩体系；可用模型和路由页面中的英文未知服务商标识自动规范首字母大写。
- **技能管理导航栏刷新按钮合并**：优化智能体管理中的技能管理页顶部导航栏，合并原本重复的“刷新技能”（本地）与“检测更新”（远端）为单一无冗余刷新入口，自动连续执行本地重载与版本更新比对。

### build 1.1.02.1 - 2026-10-20

- **主流服务商拓展与额度查询**：支持添加智谱 GLM、月之暗面 Kimi、DeepSeek 供应商；新增 DeepSeek 与 Kimi 账户余额实时拉取与展示；优化添加供应商弹窗布局与权重设置。
- **跨协议可用模型智能归属**：针对通过 Anthropic 协议接入的 GLM 或 OpenAI 兼容接入的 DeepSeek/Kimi 等模型，智能校准真实品牌归属，补齐 GLM、Moonshot、MiniMax 专属品牌微标。
- **Claude Code 配置页面重构**：移除 1M 手动开关改为模型智能识别；引入 Magpie 风格双列模型选择器；平铺子代理高级配置项并居中对齐；增强连接测试反馈。
- **工作区会话历史体验修复**：解决会话记录显示“暂无历史消息文本记录”的问题；Codex 会话支持从 SQLite 降级还原多轮对话与思维链；Claude Code 会话支持大文件异步流式解析。
- **账号管理与路由拓扑优化**：账号额度横条自适应为双列网格（单指标满宽，多指标一行两个）；路由拓扑连线粒子按 Agent 客户端颜色映射；清理冗余 UI 与悬浮残留。
- **测试套件精炼治理**：移除全部纯 UI 窗口渲染与截图像素比对测试，全面保留核心领域模型、数据库事务与契约逻辑。

## [1.1.01] - 2026-10-15

### build 1.1.01.5 - 2026-10-18

- 修复 CPA 自动刷新被定时周期与最近刷新时间双重节流、延后一轮的问题；按原设置周期触发，账号页与菜单栏共用额度快照同步更新。
- 修复迟到的本地初始化覆盖 CPA 刷新任务、导致代理运行期间始终不取数的问题；API Key 读取失败或编辑中不再阻断独立额度查询。
- 保留启动首轮、手动刷新、原配置和任务所有权；内部重启后拒绝旧响应，下一周期继续读取新会话。

### build 1.1.01.3 - 2026-10-16

- 修复 Antigravity Gemini 五小时额度一直显示满额、重置时间随刷新向后推移的问题；用同一凭据和项目的实际运行环境额度校准，保留正式汇总中的周额度。
- 五小时补查失败时显示未知，避免误报满额；保留独立额度池、精确账号映射、取消和旧配置兼容，并兼容耗尽时的零值省略。
- 保持版本号 1.1.01，提升 build 并替换发行包；沿用临时签名和发布页手动更新。

### build 1.1.01.2 - 2026-10-16

- 修复动态模型目录在客户端切换、关闭重开及连续刷新时的旧响应回写；保存、连接测试、预览与备份恢复沿用所属会话，Pi 自动保存与恢复防止事务交错。
- 完善动态目录首次配置、失败重试、旧模型及未知配置字段保留，不再注入静态型号候选；保留 Claude 原生角色与原有配置兼容。
- 修复 Antigravity Gemini 额度读取兼容问题，完善菜单栏额度明细及 Codex 分析的级联布局与刷新交互。
- 保持版本号 1.1.01，替换原发行包；使用临时签名和发布页手动更新。

### 首次发行

- **路由中心（Routing Center）与拓扑链路**：新增服务拓扑监控，详细追踪客户端智能体、本地 CPA 代理与上游模型提供商的分发链路；最近一次请求失败详情直接在下方渲染，无需手动折叠展开。
- **统计分析看板与多源用量**：全面整合 Claude Code、Codex CLI、OpenCode、Pi 等客户端的用量统计，实时汇总 Token 消耗与平均延迟，提供细粒度趋势图与热力图。
- **智能体工作区与存储维护**：透明化呈现各 CLI 客户端的磁盘占用与会话存储，支持过期缓存与历史数据的一键安全维护。
- **账号管理与配额池**：全面融合账号管理与配额池呈现；卡片横条使用量优化为自适应双列网格（单限额整行满宽，多限额一行两个），增加圆角内衬与单行防折行排版。
- **模型管理与动态拉取**：清理全部静态过期硬编码模型列表，全面转向代理端 `/v1/models` 运行时动态拉取，默认模型统一采用原生角色槽位映射。
- **导航栏与交互体验优化**：修复侧边栏本地代理启停按钮在加载时宽度抖动收缩的问题，保持工具栏整体尺寸稳定；确立 `QuotioInlineApplyField` 微胶囊行内应用控件与外方内圆设计规范。
- **架构治理与分层标准化**：全面推行 5 层架构标准（App / BusinessModules / Shared / Infrastructure / Resources），实现模块解耦与定向测试覆盖。

详细说明：[QuotioPlus 1.1.01](docs/releases/1.1.01.md)。

## [1.0.04] - 2026-09-29

- 全面转向 CLIProxyAPI 8.x：安装、激活、运行与更新检查仅接受 8 系列；旧配置由官方 v8 管理接口迁移并保留首次迁移备份。
- 将客户端密钥、上游凭据、模型别名和请求设置写入 v8 对应结构；服务商与别名改用局部管理接口，保留未触及的配置、注释和手工条目。
- 修复状态栏菜单服务开关不随实际运行状态更新的问题，启停中显示进度并禁用重复点击；菜单高度随隧道行出现或隐藏同步调整。
- 修复状态栏停止服务时，后台请求或重试复用已失效网络会话导致应用闪退的问题。
- 修复服务初始化期间停止后无法立即重新开启的问题；取消旧启动流程并阻止过期账号、额度和错误写回。
- 完善快速启停和自动故障恢复的取消处理，防止已停止的启动流程重新拉起进程。
- 修复账号管理头像字母偏移与 active 状态颜色，并修正账号额度顶部账号数翻倍的问题。
- 修复 Antigravity 模型额度耗尽时只显示 Error 的问题；显示受影响模型和上游原因，切换模式或停止代理后不再展示旧代理状态。
- 修复文件日志关闭时进入运行日志页面出现 HTTP 400 的问题。
- 调整 Claude Code 配置弹窗的开关和输入布局，并补充相关配置回归验证。

- 优化仪表盘、用量统计与智能体管理导航栏刷新按钮：运行时切换为菊花，避免图标并列及重复点击。
- 技能管理改为先检测更新，在有更新的技能地址旁提示；显示技能自身更新时间，移除重复标签。
- 修复 CPA 8 服务商配置中的 URL 斜杠被 JSON 转义后遭上游拒绝的问题；同步失败时保留已启动服务并显示具体原因。
- 保留外部 CLI 凭据的无弹窗读取行为，同时将旧登录钥匙串兼容调用隔离，消除 Swift 弃用警告。
- 拆分大型代理管理器与智能体管理视图，保留现有运行和界面行为。

详细说明：[QuotioPlus 1.0.04](docs/releases/1.0.04.md)。

## [1.0.03] - 2026-09-17

- 修复刷新期间删除或禁用账号后，旧额度、订阅和账号列表重新出现的问题；连续操作多个账号均可正确保存。
- 修复 Codex 禁用账号仍发起请求的问题，统一多来源账号识别，并避免同邮箱不同账号的额度混淆。
- 加强 Claude 外部凭据保护，避免刷新或覆盖 CLI、钥匙串和 Desktop 管理的令牌；认证失效时保留上次成功额度。
- 修复菜单栏提供商筛选时菜单重建导致的交互问题，切换筛选保持菜单项稳定。
- 兼容 Amp 新版金额与订阅额度格式，改进 Kiro 区域校验和 Antigravity 令牌过期时间解析。
- 修复预热错误过早消失、取消 IDE 刷新后仍写回结果，以及代理版本回退失败时原版本文件过早清理的问题。
- 选择性移植上游 v0.32.0 及其后的适用修复，保留 QuotioPlus 当前架构、工作区管理和统计功能。

详细说明：[QuotioPlus 1.0.03](docs/releases/1.0.03.md)。

## [1.0.02] - 2026-09-16

- **会话管理与删除进度**：新增会话与子任务删除进度弹窗（`WorkspaceSessionDeletionProgressSheet`），提供实时操作状态、耗时统计与任务计数，避免重复操作与状态竞争。
- **技能管理与仓库源分组**：已纳管技能列表按 GitHub 来源仓库分组折叠展示，并提供来源仓库地址快捷跳转入口。
- **窗口与界面尺寸微调**：调整主窗口默认与最小尺寸为 960x600，进一步优化紧凑型屏幕与高分屏下的适配呈现。
- **国际化文案与模型完善**：完善多语言本地化文案（`Localizable.xcstrings`）及智能体会话关系拓扑模型。

## [1.0.01] - 2026-09-11

- **智能体与技能管理**：在“技能管理”页面标题区加入胶囊分段组件（Segmented Control），实现“已纳管技能”与“从 GitHub 发现”的无缝切换。
- **技能更新时间修复**：修复已纳管技能在某些情况下错误显示“更新于 1年1月1日”的缺陷，改为获取文件系统的实际修改时间，若无有效时间则隐藏。
- **仪表盘体验重构**：将“性能与吞吐”独立置顶（形态 B），脱离 Cap 统计联动；移除不适用的用量折线图，精简与统一用量分布筛选器联动。
- **客户端与模型配置**：优化 Claude Code / Codex 模型映射与默认模型显示，修复会话内 `/model` 面板标题显示，增强 SQLite 用量状态与安全检查。
- **更新体验优化**：更新机制优化为直接跳转至 GitHub Releases 发布页手动下载，彻底停用 Sparkle 原生弹窗与错位界面。

## [1.0.0] - 2026-09-08

QuotioPlus 首次独立发布，基于 Trong Nguyen 的 Quotio 二次开发，感谢原作者及开源社区贡献者。

- 采用符合界面配色的午夜蓝猫咪图标，提供中英文项目首页与当前版本截图。
- 优化仪表盘、筛选、请求明细与价格统计，修复统计口径和空数据问题。
- 构建 74 覆盖重打包：最低 macOS 15.0，仅发布 Apple Silicon（arm64），更新通道隔离旧 Intel 客户端。
- 请求、历史汇总、价格列表整页滚动并固定每页 20 条；默认窗口显示主要列，宽窗口补充次要指标。
- 默认窗口仪表盘指标一行四等分，窄窗口继续两列；优化图表悬停与大数据绘制开销。
- 完善客户端 Token 用量与工具调用分析，兼容 Pi 的多种安装方式。
- 统一 SQLite 存储、持久化汇总和增量处理，降低重复扫描与大历史内存占用。
- 新增存储维护入口，区分缓存清理、统计删除和数据库空间回收。
- 完善账号、配额、提供商和模型配置体验，统一设置导航与原生界面。
- 使用 QuotioPlus 独立应用身份和自有发布地址，分离上游更新检查。

详细说明：[QuotioPlus 1.0.0](docs/releases/1.0.0.md)。原作者版权和第三方许可证均保留。

## [0.31.0] - 2026-09-02

## [0.30.0] - 2026-08-25

## [0.29.1] - 2026-08-23

## [0.29.0] - 2026-08-22

## [0.28.0] - 2026-08-20

## [0.27.0] - 2026-08-17

## [0.26.0] - 2026-08-13

## [0.25.0] - 2026-07-30

## [0.24.0] - 2026-07-18

## [0.23.0] - 2026-07-14

## [0.22.0] - 2026-07-06

## [0.21.0] - 2026-07-05

## [0.20.0] - 2026-07-04

## [0.19.0] - 2026-07-04

## [0.18.0] - 2026-06-03

## [0.17.1] - 2026-05-11

## [0.17.0] - 2026-05-05

## [0.16.2] - 2026-05-04

## [0.16.1] - 2026-04-24

## [0.16.0] - 2026-04-23

## [0.15.0] - 2026-04-06

## [0.14.0] - 2026-02-22

### Fixed

- **agent-config**: Preserve Codex config when applying proxy setup (#334)
  - Fix configuration loss when Codex is already configured
  - Use TOML-aware merging to preserve custom Codex settings
- **oauth**: Don't auto-open browser during OAuth flow (#330)
  - User clicks 'Open Link' button instead of browser opening automatically

## [0.13.0] - 2026-02-15

### Added

- **oauth**: Add copy URL option for OAuth login flow (#325)
  - Copy authorization URL to clipboard for manual browser entry
  - Useful when default browser doesn't open automatically
- **tunnel**: Add auto-restart tunnel on disconnect option (#323)
  - Automatically restart Cloudflare tunnel when connection drops
  - Configurable in Settings with on/off toggle

### Fixed

- **menubar**: Hide CLI-based providers from menu bar when CLI not installed (#320)
  - Cleaner menu bar display by hiding inactive providers
- **tunnel**: Use HTTP/2 protocol for Cloudflare tunnels (#319)
  - Improved tunnel stability with HTTP/2 transport
- **codex**: Unify Codex quota account identity (#315)
  - Fix duplicate account display when using both Codex CLI and OpenAI fetcher
  - Consistent account identification across different auth methods
- **auth**: Use local timezone for expired field to match existing auth files (#314)
  - Fix timezone mismatch causing auth validation issues

## [0.12.0] - 2026-02-12

### Added

- **custom-provider**: Add optional model prefix parameter for custom providers (#310) - thanks @darkedge 🎉
  - New `prefix` field in CustomProvider for model name prefixing
  - Propagated through all YAML generation methods (OpenAI/Claude/Gemini/Codex/GLM)
  - UI input field in CustomProviderSheet with "Optional" label

### Fixed

- **fallback**: Fix provider icons, context menu scope, and add model refresh (#308) - thanks @ming 🎉
  - Prioritize `owned_by` field over model ID prefix matching for aggregator providers (Copilot, Antigravity, Kiro)
  - Scope context menu to virtual model title row only, preventing accidental deletion of entire virtual model groups
  - Add refresh button in Add Fallback Entry sheet to reload model list without dismissing
- **auth**: Preserve disabled field when token refresh rewrites auth files (#312) - thanks @apiggy 🎉
  - Replace `JSONEncoder` with read-modify-write pattern to preserve all existing fields
  - Prevents disabled accounts from re-enabling after token refresh cycle
  - Update `expired`/`expires_in`/`timestamp` correctly on Antigravity and OpenAI token refresh
- **proxy**: Persist upstream proxy URL across restarts (#307) - thanks @ming 🎉
  - Sync proxy URL to CLIProxyAPI config on startup and settings change
- **keychain**: Rebrand bundle identifier to `dev.quotio.desktop` with multi-layer keychain migration (#306, #313)
- **i18n**: Troubleshooting section missing localization (#311) - thanks @darkedge 🎉
  - Replace 4 hardcoded English strings with localization keys
  - Add translations for EN/FR/VI/ZH-Hans

## [0.11.0] - 2026-02-10

### Fixed

- **antigravity**: Add cancellation support to prevent IDE close freeze (#303)
  - Add `Task.isCancelled` checks and cancellation checkpoints throughout account switch flow
  - Add timeout to `killall` commands (2s) and reduce settle delays for faster operations
  - Extract AntigravityDeviceManager and AntigravityVersionDetector services
- **crash**: Prevent proxy-start UI reentrancy crash (#301)
  - Guard against concurrent proxy start calls that caused UI reentrancy crash
  - Remove dead `populateMenu()` method from StatusBarManager

## [0.10.1] - 2026-02-10

### Fixed

- **proxy**: Prevent spurious proxy restart when navigating to Settings (#299)
  - Add same-value guards to CLIProxyManager port and allowNetworkAccess setters
  - Add `isLoadingConfig` flag to suppress `onChange` during initial `onAppear` load

## [0.10.0] - 2026-02-10

### Added

- **tunnel**: Enable remote access automatically when Cloudflare tunnel is active (#296) - thanks @benzntech 🎉
  - Auto-toggle `allow-remote` in CLIProxyAPI config based on tunnel lifecycle
  - Use tunnel URL for agent configuration when tunnel is active
  - Skip local filesystem quota fetching in remote proxy mode
  - Parse JSON error blobs for human-readable status messages in QuotaCard
- **models**: Add gpt-5.3-codex model (#285) - thanks @DIYgod 🎉

### Fixed

- **auth**: Auto-refresh expired Claude OAuth tokens (#294) - thanks @jakozloski 🎉
  - Automatically refresh access tokens using refresh tokens before quota fetch
  - Check token expiration with buffer to prevent failed requests
  - Persist refreshed tokens to auth files on disk
  - Redesign menu bar to show all accounts grouped by provider
  - Fix duplicate Codex accounts when OpenAI fetcher already populates quotas
- **crash**: Prevent app crash when navigating to Settings or clicking mode badge (#290) - thanks @benzntech 🎉
  - Use `@State` for `OperatingModeManager.shared` in SwiftUI views for correct observation
  - Use `@ObservationIgnored` in view models that don't react to mode changes
  - Add PID check in `killProcessOnPort` to prevent app from killing itself during cleanup

## [0.9.0] - 2026-02-06

### Added

- **models**: Add Claude Opus 4.6 Thinking model (#281) - thanks @kvokka 🎉

### Fixed

- **proxy**: Add exponential backoff retry logic for proxy restart scenarios (#279) - thanks @benzntech 🎉
- **quota**: Show warning icon for forbidden accounts instead of --% (#277) - thanks @1saifj 🎉
- **upgrade**: Fix post-upgrade notification showing after successful CLI proxy update (#262) - thanks @benzntech 🎉
- **concurrency**: Resolve Swift 6 strict concurrency errors (#280) - thanks @hoducha 🎉
- **build**: Resolve Swift compiler warnings

## [0.8.0] - 2026-02-04

### Added

- **accounts**: Add disable/enable toggle for provider accounts (#261)
  - Toggle button in account row with visual feedback (dimmed when disabled)
  - Persist disabled state locally using UserDefaults
  - Sync disabled state to backend on proxy startup
- **proxy**: Auto-restart proxy when settings change (#263)
  - Automatically restart proxy when routing strategy or other settings change
- **proxy**: Add workaround to force primary API URL (#264)

### Fixed

- **quota**: Clamp quota percentages to 0-100 range in all fetchers (#274, #275)
  - Prevents >100% or <0% values from displaying in the UI
  - Affects: Antigravity, Cursor, Copilot, Warp, Trae, Kiro quota fetchers
  - Add defensive clamp in StatusBarManager formatPercentage display
- **opencode**: Add attachment and modalities fields for image support (#273)
  - Vision-capable models (Claude, Gemini, GPT, Qwen VL) now include required fields
  - Fixes image attachments not working in OpenCode (Issue #272)
- **providers**: Use sheet(item:) for custom provider editing (#258)
  - Fix closure capture issue where editingCustomProvider was nil
- **build**: Remove duplicate restartProxyIfRunning() declaration

## [0.7.10] - 2026-01-30

### Added

- **i18n**: Localize "Hide accounts" menu bar label (#250)
  - Add translations for zh-Hans, vi, fr
- **proxy**: Parse detailed error messages from proxy responses (#251)
  - Extract and display actionable error messages from CLIProxyAPI
- **logging**: Add unified Logger with privacy controls and DEBUG guards
  - Nonisolated enum callable from any actor context
  - Category-based logging: API, Quota, Proxy, Auth, Keychain, Warmup, Update
  - Privacy helpers: `Log.mask()` and `Log.maskEmail()`

### Fixed

- **compatibility**: Wrap macOS 15+ symbolEffect API for macOS 14 compatibility
  - Add `@available` check for `.contentTransition(.symbolEffect)` usage
  - Fixes crash on macOS 14 due to missing API (Issue #45)
- **kiro**: Use case-insensitive authMethod comparison for token refresh (#252)
  - Fix token refresh failures when importing from Kiro IDE
  - CLIProxyAPI uses "idc" (lowercase) vs Kiro IDE uses "IdC" (mixed case)
- **proxy**: Use effectiveBinaryPath for auth commands and Finder reveal (#254)
  - Fix "CLIProxyAPI does not exist" error when using versioned storage
  - Auth commands and Finder reveal now use correct binary path
- **models**: Remove model list caching to always fetch fresh data (#255)
  - Fix stale model lists after CLIProxyAPI configuration changes
- **security**: Replace print() statements with Logger to prevent data leakage
  - All debug logging disabled in Release builds via `#if DEBUG`
  - Replaced 19 print() calls across 9 files with category-specific Log methods
- **security**: Migrate sensitive keys from UserDefaults to Keychain
  - Local management key now stored in Keychain with auto-migration
  - Warp tokens now stored in Keychain with auto-migration
  - Legacy UserDefaults data automatically migrated on first access
- **safety**: Fix force unwraps to prevent potential crashes
  - AtomFeedUpdateService: Safe version comparison with if-let
  - QuotaFetchers: Guard-based URL construction with proper error handling
  - FileManager paths: Guard with fatalError for critical system directories
  - Add `invalidURL` cases to CodexQuotaError and CodexCLIQuotaError

## [0.7.9] - 2026-01-29

### Fixed

- **compatibility**: Lower MACOSX_DEPLOYMENT_TARGET from 14.6 to 14.0
  - Fixes build compatibility for macOS 14.0-14.5 users

## [0.7.8] - 2026-01-29

### Added

- **proxy**: Efficient Atom feed polling for CLIProxyAPI updates (#226)
  - Poll every 5 minutes using conditional requests (ETag caching, 304 Not Modified)
  - Show "Last checked" time in Settings/About screens
  - Start polling on app launch, stop on terminate
- **kiro**: Dynamic region support for Enterprise/IdC authentication (#241)
  - Make OIDC endpoint region dynamic based on token data
  - Support both Social (Google) and IdC (AWS Builder ID/Enterprise) auth methods
  - Sync refreshed tokens to Kiro IDE auth file (~/.aws/sso/cache/kiro-auth-token.json)

### Fixed

- **compatibility**: Lower minimum macOS version to 14.0 Sonoma
  - App now runs on macOS 14.0+ instead of requiring macOS 15.0
- **menubar**: Refresh quota data in background without main window (#248)
  - Add NotificationCenter-based notification for quota data changes
  - Menu bar now updates correctly when app runs in background
- **shell**: Support XDG Base Directory for zsh config path (#247)
  - Add ZDOTDIR environment variable support for custom zsh config location
  - Add XDG_CONFIG_HOME fallback to ~/.config/zsh/.zshrc
- **settings**: Prevent infinite loading when checking updates without network (#244)
  - Add defer block to ensure loading state is always reset on timeout
- **agent**: Remove `fd` from Factory Droid binary detection (#245)
  - Prevent false positive detection when fd-find (sharkdp/fd) is installed
- **menubar**: Prevent auto-adding providers after user modification (#232)
  - Set flag to prevent autoSelectNewAccounts when user manually modifies selection

## [0.7.7] - 2026-01-27

### Added

- **logs**: Display fallback trace details in request log (#200)

### Fixed

- **proxy**: Handle thinking block signature errors on provider switch (#218)
  - Detect provider-bound cryptographic signatures that cause 400 errors
  - Add response-driven sanitization with automatic retry
  - Strip thinking/redacted_thinking blocks when forwarding between Claude providers
- **quota**: Handle ISO8601 dates with and without fractional seconds (#233)
  - Fix reset time not displaying for some providers (e.g., Codex)
- **settings**: Initialize app services on launch for auto-start at login (#225)
  - Fix proxy not auto-starting when app launches at login with dock hidden
  - Move initialization to AppDelegate for immediate service startup
- **agent**: Update Factory Droid URL to new documentation site (#224)
- **auth**: Preserve prefix, project_id, and proxy_url fields when refreshing auth tokens (#210)
- **menubar**: Add configurable max items with improved UX (#209)
  - Add truncation confirmation dialog when reducing max items
  - Fix warning threshold relative to maxItems

## [0.7.6] - 2026-01-17

### Added

- **warp**: Add support for Warp AI quota tracking (#197)
  - Dedicated Warp provider with OAuth-based authentication
  - Display bonus credits with expiration and tooltip
  - Fetch bonus grants from workspaces and user level

### Fixed

- **quota**: Scope subscriptions by provider and show plan badges in menubar (#199)
  - Store subscriptionInfos per provider to avoid cross-provider overrides
  - Fall back to planDisplayName for menubar tier badge
  - Improve Codex accountId extraction for ChatGPT-Account-Id header

## [0.7.5] - 2026-01-15

### Added

- **agent-config**: Agent configuration persistence, proxy switching & backups (#178)
  - Load existing agent settings from disk and environment variables
  - Toggle between routing through Quotio proxy or direct to providers
  - Automatic configuration backups before applying new settings
  - UI to view and restore from previous backups

### Changed

- **fallback**: Simplify fallback logic by removing format conversion (#186)

## [0.7.4] - 2026-01-13

### Added

- **settings**: Customizable usage calculation and aggregation modes (#160)
  - Total usage calculation: session-only vs combined
  - Model aggregation: lowest vs average
  - New Usage Display section in Settings

### Fixed

- **routing**: Fetch routing strategy from dedicated API endpoint (#174)
  - Fix setting reset to 'round-robin' when navigating away from Settings
  - Handle both legacy and new response formats
- **routing**: Prevent routing strategy reset when leaving settings view (#173)
- **i18n**: Add missing translations for zh-Hans, vi, and fr (#171)

## [0.7.3] - 2026-01-13

### Added

- **fallback**: Cross-provider format conversion with FallbackFormatConverter (#169)
  - APIFormat detection (openai, anthropic, google) for automatic conversion
  - Message and tool_use/tool_calls conversion between Anthropic and OpenAI formats
  - System message and parameter conversion across providers
  - Thinking block cleanup for non-Claude models
- **kiro**: Proactive token refresh with 5-min buffer before expiry (#169)
  - Reactive refresh on 401/403 responses with automatic retry
  - Display token expiry time in quota UI
- **fallback**: Dynamic provider parameter adaptation for virtual models (#169)
  - Fix maxOutputTokens error by adapting API parameters based on actual provider
  - ModelCache with stale-while-revalidate pattern
  - Cache by entry ID (not index) for correct reordering handling
- **logs**: Display fallback route info (virtual → resolved model/provider) in request logs (#169)
- **agent-setup**: Decoupled cache invalidation when provider accounts change (#169)

### Fixed

- **copilot**: Treat educational quota as Pro for GitHub Copilot (#164)
  - Educational accounts (free_educational_quota) now display as 'Pro' with unlimited chat/completions
- **fallback**: Model picker now falls back to default when saved model unavailable (#169)

## [0.7.2] - 2026-01-12

### Fixed

- **copilot**: Add missing plan types to planDisplayName (#162)
  - Add 8 additional plan types: guest, go, free_workspace, business, education, quorum, k12, edu
- **crash**: Prevent crash in String.index(after:) at boundary (#161)
  - Add bounds checking to prevent EXC_BREAKPOINT at string boundaries (Fixes #103)

## [0.7.1] - 2026-01-12

### Added

- **tunnel**: Share Proxy via Cloudflare Tunnel (#137)
  - Expose local proxy to internet with temporary public URL
  - TunnelManager for lifecycle management with orphan cleanup
  - Dashboard integration with status badge and public URL display
  - Menu bar tunnel section with start/stop controls
  - Auto-start tunnel option in Settings
- **menu-bar**: Quota display styles with ring progress indicator (#146)
  - QuotaDisplayStyle enum (card, lowestBar, ring)
  - RingProgressView circular progress component
  - Display style picker in Settings
- **network**: Allow network access - bind to 0.0.0.0 (#147) - thanks @Benson 🎉
- **proxy**: Upstream proxy support for all quota fetchers and managers (#145) - thanks @Tsingv 🎉
  - ProxyConfigurationService for centralized proxy configuration
  - All quota fetchers now route through user-configurable proxy

### Fixed

- **settings**: Launch at login setting not working (#130, #139)
  - Add LaunchAtLoginManager with robust error handling
  - App location validation (/Applications requirement)
  - Handle .requiresApproval status from System Settings
- **tunnel**: Clean build warnings and tunnel handling (ccbf9ff)

## [0.7.0] - 2026-01-09

### Added

- **fallback**: Model Fallback Strategy System (Experimental) (#136)
  - Create virtual models with automatic provider fallback based on quota availability
  - Dynamic fallback resolution at request time in ProxyBridge
  - Auto-retry with next fallback entry on quota exhaustion (429)
  - Bridge Mode routing when Fallback is enabled
  - New Fallback screen for managing virtual models and entries
- **ui**: Add ExperimentalBadge component for marking experimental features (a345698)
- **onboarding**: Complete redesign with step-based flow (#136)
  - Welcome, Mode Selection, Provider, Remote Setup, and Completion steps
- **remote**: Remote connection support for connecting to remote proxy servers (#136)
- **ui**: CurrentModeBadge component for displaying current operating mode (#136)
- **docs**: Add Contributor Covenant Code of Conduct (6c2915b)

### Changed

- **mode**: Refactor operating mode system with enhanced OperatingMode struct (#136)
- **agent**: Route through ProxyBridge when Fallback is enabled for virtual model detection (#136)

### Fixed

- **dock**: Fix dock icon management and ghost icon issues (#133)
- **fallback**: Fix fallback route caching for better performance (#133)
- **proxy**: CLIProxyAPIPlus v6.6.92+ compatibility (#133)
- **quality**: Code quality improvements and cleanup (#135)

## [0.6.1] - 2026-01-08

### Fixed

- **proxy**: Always route traffic through Quotio proxy endpoint (#131)
  - Remove incorrect fallback-based endpoint logic that bypassed ProxyBridge when Fallback was disabled
  - All external clients now connect through clientEndpoint for proper connection management and request logging

## [0.6.0] - 2026-01-06

### Added

- **kiro**: Complete Kiro provider integration with quota monitoring and OAuth improvements (#118)
  - Rewrite KiroQuotaFetcher to parse actual AWS CodeWhisperer API response
  - Support trial accounts (500 bonus credits) and paid accounts (50 base credits)
  - Display correct percentage remaining with expiry/reset dates
  - Show plan type from subscription info (e.g., "KIRO FREE")
- **models**: Dynamic model fetching from proxy `/models` endpoint (#118)
  - Cache models in UserDefaults for faster subsequent loads
  - Add refresh button with loading indicator in Agent Config sheet
  - Group models by provider (Anthropic, OpenAI, Google) in picker dropdown
- **antigravity**: Auto-warmup scheduling for token counter reset (#104)
  - Flexible scheduling: "Every X minutes", "Every X hours", or "Daily at [Time]"
  - Immediate trigger for interval-based schedules
  - Cost-efficient single model selection to minimize resource consumption
- **quota**: Improve Claude Code quota handling and multi-account UX (#109)
  - Authentication error detection for expired OAuth tokens (~1 hour TTL)
  - Show re-authenticate button when token expires
  - Account count badge in AddProviderPopover
  - Hint text for adding multiple accounts
  - Show "quota not available" message for providers without quota API

### Changed

- Replace curl with URLSession for Claude Code network requests (#109)

### Fixed

- **settings**: Fix menu bar icon toggle and dock visibility (#107)
  - Fix bug where toggling "Show Menu Bar Icon" OFF caused window and dock to disappear
  - Fix bug where toggling menu bar icon back ON didn't restore the icon
  - Apply "Show in Dock" toggle immediately on app launch
- **kiro**: Fix menu bar ghost icon issue for Kiro accounts (#118)
- **kiro**: Show auth provider name (e.g., "Google") when email is empty (#118)
- **agent-config**: Adjust footer height in AgentConfigSheet for better layout (#119)
- **quota**: Fix RequestTracker ISO8601 date decoding mismatch (#109)

## [0.5.1] - 2026-01-04

### Added

- **glm**: add GLM provider support with API key-based quota tracking (#77) - thanks @prnake 🎉

### Fixed

- **detection**: check XDG_DATA_HOME for fnm path detection (#102)
- **glm**: resolve Swift 6 concurrency warnings in GLMQuotaFetcher (#106)

## [0.5.0] - 2026-01-04

### Added

- unified operating mode system with remote management support (#86)
- **settings**: add management API key display and regenerate (#97)

### Changed

- **changelog**: clean up duplicates and add auto-squash for prereleases (fa1a273)
- Memory optimization - reduce RAM from 150-250MB to <100MB (#100)

### Fixed

- **proxy**: add buffer to reduce stop/start race condition window (#93)
- **settings**: add restart notice for routing strategy changes (#94)
- **proxy**: prevent hang after extended runtime (#96)

## [0.4.4] - 2026-01-03

### Fixed

- **antigravity**: Fix account switch DB lock handling with SQLite3 busy timeout and immediate transactions (#88)

## [0.4.3] - 2026-01-03

### Added

- migrate to Swift 6 with strict concurrency (#83)

### Fixed

- **ci**: resolve bash regex parsing issue and add manual workflow trigger (651fd46)
- **ci**: merge appcast entries to make beta releases visible to updater (33e28a8)
- **antigravity**: fix Use in IDE hanging on macOS 15.5+ (#81)

## [0.4.2] - 2026-01-02

### Added

- **Configurable Refresh Cadence**: Add setting to configure auto-refresh interval with 10-minute default (#76)
- **GitHub Actions CI/CD**: Automated release workflow with tag-based and manual triggers (#74)
  - Add `update-changelog.sh` script for automated changelog updates
  - Add `generate-appcast-ci.sh` for CI-compatible Sparkle appcast generation
  - Add `quick-release.sh` helper for local tag creation

### Changed

- **String Catalogs Localization**: Migrate from in-code dictionary to `Localizable.xcstrings` with 600+ keys across 4 languages (#74)
  - Dynamic language switching without app restart
  - Modernize `LanguageManager` with `@Observable` pattern
  - Migrate legacy "zh" language code to "zh-Hans"

### Fixed

- **Swift 6 Concurrency**: Resolve build errors and concurrency warnings for Xcode 16.2
  - Add `localizedStatic()` nonisolated variant for enum computed properties
  - Fix sendability issues in `AntigravityDatabaseService`, `AntigravityProcessManager`, `CLIExecutor`, `CLIProxyManager`
- **CI Compatibility**: Update Xcode version to 16.2 for macos-14 runner compatibility
- **Build Scripts**: Improve reliability and error handling
- **Localization Crash**: Fix duplicate dictionary key causing compiler error and app launch crash

## [0.4.1] - 2026-01-02

### Added

- **French Localization**: Full French translation for all UI strings and README documentation
- **Antigravity 4-Group Display**: Replace 3-group display with 4 model groups: Gemini 3 Pro, Gemini 3 Flash, Gemini 3 Image, Claude 4.5 (#66)
  - Add expandable group rows in QuotaScreen with individual model details
  - Show model count badge and individual progress bars when expanded
- **Native Menu Bar Submenus**: Implement `NSMenuItem.submenu` for Antigravity accounts with automatic hover cascade (#66)
  - Reactive provider picker - accounts update immediately when switching providers (no menu close needed)
  - Add `rebuildMenuInPlace()` for proper menu refresh across macOS Desktops

### Fixed

- **Menu Bar Submenu Hover**: Fix submenu not working after switching macOS Desktops (#66)
- **Menu Bar Dynamic Height**: Fix incorrect height when switching between providers (#66)
- **Menu Bar Loading Animation**: Use Timer with `.common` RunLoop mode for animation while menu is open (#66)
- **Model Display Names**: Consistent naming across QuotaScreen and menu bar (#66)

## [0.4.0] - 2026-01-01

### Added

- **Custom AI Providers**: Add and configure your own AI providers with custom API endpoints, headers, and model mappings (#62)
- **Upstream Proxy Support**: Configure upstream proxy URL in Settings for corporate networks or VPN environments (#63)

### Fixed

- **Proxy Idle Hang**: Prevent proxy process from hanging after extended idle periods (Issue #37, #53)

## [0.3.3] - 2025-12-31

### Added

- **Beta Channel Support**: Opt-in to beta updates via Settings with separate Sparkle appcast feed (#56)
- **Dynamic App Icon**: App icon automatically switches between production and beta based on update channel (#56)
- **Privacy Mode**: Option to hide sensitive information (emails, account names) with asterisks across the app (#46)

### Fixed

- **ProgressView Crash**: Fixed Auto Layout constraint conflicts by replacing ProgressView with custom SmallProgressView component (#56)
- **Version Parsing**: Fixed version check parsing in CLIProxyManager (#56)
- **About Screen Icon**: Use observable for real-time icon updates when switching update channels (#56)
- **Menu Bar Spacing**: Adjusted horizontal padding to match native macOS spacing (#50)

## [0.3.2] - 2025-12-30

### Added

- **Chinese Localization**: Full Simplified Chinese translation for all UI strings (#39)

### Fixed

- **Sparkle Update Loop**: Sync build number to match released version, preventing false update notifications

## [0.3.1] - 2025-12-30

### Added

- **Claude Code 2.0+ Support**: Read OAuth credentials from macOS Keychain instead of credentials.json (#27)
- **Managed Proxy Upgrade**: Version manager for proxy binary updates (#30)
  - Versioned binary storage with symlink-based switching
  - SHA256 checksum verification for secure downloads
  - Compatibility check (dry-run) before activation
  - Rollback capability for failed upgrades
  - Auto-check for proxy updates on app launch
  - Upgrade available notifications
- **IDE Scan Dialog**: New consent-based IDE scanning with privacy notice (#33)
- **IDE Quota Persistence**: Cursor and Trae quota data now persists across app restarts
- **Localization**: Vietnamese translations for IDE scan UI
- **Chinese README**: Documentation in Simplified Chinese (#35)
- **MIT License**: Project now licensed under MIT (#24)

### Changed

- **About Screen Redesign**: Move update settings into About screen with modern card-based UI

### Fixed

- **Privacy**: Reduce file system access to address macOS privacy warnings (#33)
  - Remove Cursor and Trae from auto-refresh - require explicit user scan
  - Add "Scan for IDEs" button with consent dialog on Providers screen
  - No persistent storage of scan consent - cleared on app restart
- **Agent Detection**: Restore CLI binary paths for proper detection
  - GUI apps don't inherit user's shell PATH, causing `which` to fail
  - Re-add common paths: ~/.local/bin, ~/.bun/bin, ~/.cargo/bin, ~/.deno/bin
  - Add tool-specific: ~/.opencode/bin
  - Add version manager support: nvm, fnm, Volta, asdf, mise
- **ForEach ID Collision**: Fix duplicate ID issue when Cursor and Trae share same email (#33)

## [0.3.0] - 2025-12-29

### Added

- **Standalone Quota Mode**: View quota and accounts without running the proxy server - perfect for quick checks
- **Mode Switcher**: Responsive toggle in sidebar to switch between Full and Quota-Only modes
- **Trae Provider**: Support for Trae AI coding agent with quota tracking

### Changed

- **Menu Bar Redesign**: Provider-first layout with improved Liquid Glass compatibility
- **Menu Bar Animation**: Use Timer-based rotation for reliable refresh animation

### Fixed

- **Cursor SQLite**: Use immutable mode to avoid WAL file lock errors

## [0.2.3] - 2025-12-28

### Fixed

- **Menu Bar Full-Screen Support**: Replace NSPopover with custom NSPanel to enable visibility in full-screen applications (#13)
- **Menu Bar Auto-Focus**: Prevent auto-focus on buttons when panel opens (#13)

## [0.2.2] - 2025-12-27

### Added

- **Refresh Button**: Manual refresh button for auto-detected providers section to detect logout changes (#11)

### Changed

- Increase auto-refresh interval from 5s to 15s to reduce connection pressure (#11)

### Fixed

- **Proxy Connection Leak**: Fix URLSession connection leak in ManagementAPIClient with proper lifecycle management (#11)
- **Menu Bar Sync**: Fix menu bar not updating when accounts are removed or logged out (#11)
- **Quota Calculation**: Filter out unknown percentages when calculating lowest quota for menu bar display (#8)
- **ForEach Duplicate ID**: Add uniqueId field combining provider+email to prevent duplicate ID warnings (#11)
- **Race Condition**: Avoid race condition in stopProxy by capturing client reference before invalidation (#11)

## [0.2.1] - 2025-12-27

### Added

- **Appearance Settings**: New theme settings with System, Light, and Dark mode options

### Changed

- Updated and optimized app screenshots

### Fixed

- **Claude Code Reconfigure**: Preserve existing settings.json configuration when reconfiguring Claude Code (#3)
- **Dashboard UI**: Hide +Cursor button for non-manual-auth providers (#5)

## [0.2.0] - 2025-12-27

### Added

- **Quota-Only Mode**: New app mode for tracking quotas without running proxy server
- **Cursor Quota Tracking**: Monitor Cursor IDE usage and quota directly
- **Quota Display Mode**: Choose between showing used or remaining percentage
- **Direct Provider Authentication**: Read quota from provider auth files (Claude Code, Gemini CLI, Codex CLI)
- Mode picker onboarding for first-time setup

### Changed

- **Redesigned Quota UI**: New segmented provider control with improved layout
- **Improved Menu Bar Settings**: Direct toggle with better UX
- **Better Status Section**: Improved sidebar layout and port display formatting
- **Improved Mode Picker**: Fixed UI freeze when switching app modes

### Fixed

- UI freeze when switching between Proxy and Quota-Only modes
- Cursor excluded from manual add options (quota tracking only)
- Appcast generation with DMG files

## [0.1.3] - 2025-12-27

### Added

- Loading indicator in sidebar during proxy startup
- Force termination with timeout and SIGKILL fallback for reliable proxy shutdown
- Kill-by-port cleanup to handle orphan processes
- Claude Code configuration storage option (global vs project-local)
- Dev build distinction with separate app icon

### Changed

- Menu bar now persists when main window is closed (app runs in background)
- Improved build configuration with xcconfig support for dev/prod separation

### Fixed

- Proxy process not terminating after running for a while
- Orphan proxy processes remaining after app quit
- Proxy still running when quitting app from menu bar

## [0.1.0] - 2025-12-26

### Added

- **Multi-Provider Support**: Connect accounts from Gemini, Claude, OpenAI Codex, Qwen, Vertex AI, iFlow, Antigravity, Kiro, and GitHub Copilot
- **Real-time Dashboard**: Monitor request traffic, token usage, and success rates live
- **Smart Quota Management**: Visual quota tracking per account with automatic failover strategies
- **Menu Bar Integration**: Quick access to server status, quota overview, and controls from menu bar
  - Custom provider icons display in menu bar
  - Combined provider status indicators
- **Quota Display Improvements**:
  - GitHub Copilot quota display (Chat, Completions, Premium)
  - Antigravity models grouped into Claude, Gemini Pro, and Gemini Flash categories
  - Collapsible model groups with detailed breakdown
  - High precision percentage display
- **Agent Configuration**: Auto-detect and configure AI coding tools (Claude Code, OpenCode, Gemini CLI, Amp CLI, Codex CLI, Factory Droid)
- **API Key Management**: Generate and manage API keys for local proxy
- **System Notifications**: Alerts for low quotas, account cooling periods, and proxy status
- **Settings**:
  - Logging to file toggle with dynamic sidebar visibility
  - Routing strategy configuration (Round Robin / Fill First)
  - Auto-start proxy option
- **About Screen**: App info with donation options (Momo, Bank QR codes)
- **Sparkle Auto-Update**: Automatic update checking and installation
- **Bilingual Support**: English and Vietnamese localization

### Fixed

- Sheet state not resetting when reopening
- Agent configurations persisting correctly on navigation
- CLI agent configurations matching CLIProxyAPI documentation

## [0.0.1] - 2025-12-20

### Added

- Initial release
- Basic proxy management
- Provider authentication via OAuth
- Simple quota display

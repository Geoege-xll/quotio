# Project — Quotio

## Current project

Quotio 是原生 macOS 菜单栏与窗口应用，用于管理本机 CLIProxyAPI、提供商账号、配额和 CLI 代理配置。使用 Swift 6、SwiftUI，最低支持 macOS 15，仅维护 Apple Silicon（arm64）；通过 Xcode 的 `QuotioPlus` scheme 构建。源码按业务聚合，跨业务能力和外部系统接入分别放入 `Shared` 与 `Infrastructure`；完整入口见[源码目录与归属规范](SOURCE_LAYOUT.md)。

已安装 CPA 8.0.31 或更新的 8.x 版本时，Quotio 启动即启动本地服务。关闭窗口继续运行，通过应用菜单正常退出时等待本次启动的进程停止。路由中心与菜单栏提供「重启服务」，缺少内核时从路由中心安装。旧运行偏好统一迁移到本地代理，首次引导完成标志、现有凭据仍可读取。菜单栏「旧额度历史」按原提供商和账号展示保留期内的历史。实现入口见[本地代理生命周期](SOURCE_LAYOUT.md#本地代理生命周期)。

账号管理和菜单栏以 CPA 认证目录及用户显式添加的连接为准。额度通过 CPA 优先读取，精确补查沿用同一账号凭据。CPA 停机后展示上次成功额度和更新时间。详见[账号与额度维护入口](SOURCE_LAYOUT.md#cpa-账号目录与额度来源)。

## 统计页面与历史记录

「用量统计」读取 CPA 账本，趋势区域展示 52 周热力图。「调用分析」展示工具、MCP、技能和代理调用，不再启动本地客户端 Token 扫描。旧账本由「存储与数据」的全部清除操作兼容处理。

下表的历史实施记录链接固定到 1.1.5 发布快照。离线查阅可在含该标签的仓库中运行 `git show v1.1.5:docs/features/usage-statistics-and-call-analytics.md`。当前页面入口见[统计页面装配](../Quotio/BusinessModules/Analytics/Views/StatisticsAnalyticsScreen.swift)。

## 功能与历史实施记录

| Feature | Current summary | Detail |
|---|---|---|
| usage-statistics-and-call-analytics | CPA 用量、请求明细、价格统计及独立的工具调用分析 | [早期实现说明](https://github.com/Geoege-xll/quotio/blob/78dbedd44757c07a8cb6b79dd956444aa3a7cc33/docs/features/usage-statistics-and-call-analytics.md) |
| cpa-detail-layout | 请求明细与价格统计整页滚动、固定每页 20 条，保持窗口尺寸并统一表格卡片 | [明细页面布局](https://github.com/Geoege-xll/quotio/blob/78dbedd44757c07a8cb6b79dd956444aa3a7cc33/docs/features/cpa-detail-layout-2026-09-08.md) |
| client-usage-chart-responsiveness | 旧客户端 Token 图表已下线。工具调用的每日趋势继续隔离悬停状态 | [历史图表优化记录](https://github.com/Geoege-xll/quotio/blob/78dbedd44757c07a8cb6b79dd956444aa3a7cc33/docs/features/client-usage-chart-hang-2026-09-08.md) |
| antigravity-models-sheet | 全模型弹窗显式注入展示偏好，保持空列表和加载期间的呈现，验证不同窗口尺寸及滚动关闭 | [PR #558 适配与布局回归](https://github.com/Geoege-xll/quotio/blob/78dbedd44757c07a8cb6b79dd956444aa3a7cc33/docs/features/antigravity-models-sheet-layout-2026-10-15.md) |
| upstream-followup-audit | AppKit 重入取证、Copilot 与 CLI 兼容收尾、菜单历史来源和期限修复 | [近期同步改动专项复审](https://github.com/Geoege-xll/quotio/blob/78dbedd44757c07a8cb6b79dd956444aa3a7cc33/docs/features/appkit-layout-reentry-and-followup-audit-2026-10-15.md) |
| menubar-native-cascade | 真实三级菜单刷新与模式隔离、Codex 悬停及库存滚动、Antigravity Gemini 汇总主机修复 | [级联审计与额度修复](https://github.com/Geoege-xll/quotio/blob/78dbedd44757c07a8cb6b79dd956444aa3a7cc33/docs/features/menubar-native-cascade-and-antigravity-quota-2026-10-16.md) |
| antigravity-hub-quota | 本地与 CPA 共用 Hub 周期汇总契约，保留精确账号与原任务边界，取消跨环境周期拼接 | [周额度根因与取数重构](https://github.com/Geoege-xll/quotio/blob/78dbedd44757c07a8cb6b79dd956444aa3a7cc33/docs/features/antigravity-hub-quota-contract-2026-10-17.md) |
| cpa-auto-refresh-cadence | 取消定时重复节流，防止迟到初始化覆盖 CPA 轮询，密钥失败不阻断账号与菜单额度更新 | [周期调度与同步修复](https://github.com/Geoege-xll/quotio/blob/78dbedd44757c07a8cb6b79dd956444aa3a7cc33/docs/features/cpa-auto-refresh-cadence-2026-10-17.md) |
| built-in-model-candidates | 历史静态候选清理记录；默认行为已由下方动态目录方案替代 | [候选与默认值清理](https://github.com/Geoege-xll/quotio/blob/78dbedd44757c07a8cb6b79dd956444aa3a7cc33/docs/features/built-in-model-candidates-2026-10-16.md) |
| dynamic-model-defaults | 动态目录、首次配置与失败重试、旧配置合并、认证与会话隔离、并发提交 | [实施记录](https://github.com/Geoege-xll/quotio/blob/78dbedd44757c07a8cb6b79dd956444aa3a7cc33/docs/features/dynamic-model-defaults-2026-10-16.md) |
| model-candidate-catalog-validation | 当前服务 ID 与别名公开核对、旧值未确认标记、账号启停及 v8 连接同步后刷新目录 | [候选与联动记录](https://github.com/Geoege-xll/quotio/blob/78dbedd44757c07a8cb6b79dd956444aa3a7cc33/docs/features/model-candidate-catalog-validation-2026-10-19.md) |
| claude-configuration-compatibility | 按当前后端 ID 统一角色与追加菜单、保留合法前缀和旧字段、真实 CLI 假网关请求验证 | [兼容性重构记录](https://github.com/Geoege-xll/quotio/blob/78dbedd44757c07a8cb6b79dd956444aa3a7cc33/docs/features/claude-configuration-compatibility-2026-10-19.md) |
| claude-catalog-migration | Claude 当前目录菜单接管、旧引用归档、普通“应用”内自动备份迁移及首次弹窗会话修复 | [统一迁移记录](https://github.com/Geoege-xll/quotio/blob/78dbedd44757c07a8cb6b79dd956444aa3a7cc33/docs/features/claude-catalog-migration-2026-10-19.md) |
| claude-configuration-system-refactor | 管理凭证持久化、官方恢复联合事务、来源及位置统一、模型语义、真实 CLI 保存与账号同步 | [四组系统重构](https://github.com/Geoege-xll/quotio/blob/78dbedd44757c07a8cb6b79dd956444aa3a7cc33/docs/features/claude-configuration-system-refactor-2026-10-19.md) |
| claude-context-window-policy | 默认跟随 Claude Code、显式窗口兼容、JSON／Shell 覆盖清理及高级分段交互 | [上下文配置记录](https://github.com/Geoege-xll/quotio/blob/78dbedd44757c07a8cb6b79dd956444aa3a7cc33/docs/features/claude-context-window-policy-2026-10-19.md) |
| claude-role-menu-synchronization | 固定角色说明随实际目标同步、同型号各槽独立上下文回显、独立菜单预览；逐槽开关已由下方只读自动投影替代 | [角色与菜单同步修复](https://github.com/Geoege-xll/quotio/blob/78dbedd44757c07a8cb6b79dd956444aa3a7cc33/docs/features/claude-role-menu-synchronization-2026-10-19.md) |
| claude-menu-source-and-auto-context | 追加菜单统一名称与账号／账号池来源、清理明确 Magpie 旧行、上下文改为只读自动投影；保留历史声明与备份策略 | [来源与自动上下文记录](https://github.com/Geoege-xll/quotio/blob/78dbedd44757c07a8cb6b79dd956444aa3a7cc33/docs/features/claude-menu-source-and-auto-context-2026-10-20.md) |
| claude-menu-lifecycle-audit | 生成值来源跨 CLI 保存持久化、同名凭据准确读取、账号新增／恢复可用联动、生命周期撤销排队提交；兼容显式声明与未知字段 | [生命周期复审与修复](https://github.com/Geoege-xll/quotio/blob/78dbedd44757c07a8cb6b79dd956444aa3a7cc33/docs/features/claude-menu-lifecycle-audit-2026-10-20.md) |
| cross-agent-compatibility-fixes | 1M 语义、角色链、账号目录提交隔离、提供商模型注册、连接测试、币种与冷却到期 | [八项交叉修复](https://github.com/Geoege-xll/quotio/blob/78dbedd44757c07a8cb6b79dd956444aa3a7cc33/docs/features/cross-agent-compatibility-fixes-2026-10-19.md) |
| claude-subagent-settings | 子代理默认规则与强制覆盖回显、JSON/Shell 冲突屏障及真实子请求验证 | [子代理配置修复](https://github.com/Geoege-xll/quotio/blob/78dbedd44757c07a8cb6b79dd956444aa3a7cc33/docs/features/claude-subagent-settings-2026-10-19.md) |
| client-card-layout | 客户端卡片两行信息、下排平铺操作与安装详情、窄窗口自适应及兼容提示本地化 | [布局与交互记录](https://github.com/Geoege-xll/quotio/blob/78dbedd44757c07a8cb6b79dd956444aa3a7cc33/docs/features/client-card-layout-2026-10-19.md) |
| openai-official-responses-routing | 官方 Key 默认 Responses、跨族别名策略与权重保护、三协议参数及第三方兼容回归；输出预算等待 CPA 内核修复 | [协议与定向验证记录](https://github.com/Geoege-xll/quotio/blob/78dbedd44757c07a8cb6b79dd956444aa3a7cc33/docs/features/openai-official-responses-routing-2026-10-30.md) |
| analytics-calls-and-cpa-heatmap | 客户端调用概览精简与去 Token 化、四项核心工具指标自适应网格、CPA 用量热力图展示边界校准与模型聚合 | [用量热力与调用分析](https://github.com/Geoege-xll/quotio/blob/78dbedd44757c07a8cb6b79dd956444aa3a7cc33/docs/features/analytics-calls-and-cpa-heatmap-2026-11-13.md) |

## Controlled documents

- 代码架构标准体系：[ARCHITECTURE_STANDARDS](ARCHITECTURE_STANDARDS.md)
- 源码目录、业务归属与测试镜像：[SOURCE_LAYOUT](SOURCE_LAYOUT.md)
- 二次开发与上游合并：[维护指南](SECONDARY_DEVELOPMENT.md)
- 首轮目录规整：[实施记录](https://github.com/Geoege-xll/quotio/blob/78dbedd44757c07a8cb6b79dd956444aa3a7cc33/docs/features/source-directory-organization-2026-10-15.md)
- 第二轮第一批公共模型与纯规则拆分：[实施记录](https://github.com/Geoege-xll/quotio/blob/78dbedd44757c07a8cb6b79dd956444aa3a7cc33/docs/features/public-model-split-2026-10-15.md)
- 第二轮第二批设置、额度与菜单栏独立视图拆分：[实施记录](https://github.com/Geoege-xll/quotio/blob/78dbedd44757c07a8cb6b79dd956444aa3a7cc33/docs/features/independent-view-split-2026-10-15.md)
- 第二轮第三批 QuotaViewModel 模型、菜单投影、凭据传输及 OAuth 分文件维护：[实施记录](https://github.com/Geoege-xll/quotio/blob/78dbedd44757c07a8cb6b79dd956444aa3a7cc33/docs/features/quota-viewmodel-split-2026-10-15.md)
- 第二轮第四批 IDE 额度与账号变更分文件维护：[实施记录](https://github.com/Geoege-xll/quotio/blob/78dbedd44757c07a8cb6b79dd956444aa3a7cc33/docs/features/quota-viewmodel-ide-account-split-2026-10-15.md)
- 第二轮第五批本地、CPA 与监控提供商取数分文件维护：[实施记录](https://github.com/Geoege-xll/quotio/blob/78dbedd44757c07a8cb6b79dd956444aa3a7cc33/docs/features/quota-viewmodel-provider-fetching-split-2026-10-15.md)
- 第二轮第六批刷新协调、目录读取及各粒度刷新分文件维护：[实施记录](https://github.com/Geoege-xll/quotio/blob/78dbedd44757c07a8cb6b79dd956444aa3a7cc33/docs/features/quota-viewmodel-refresh-coordination-split-2026-10-15.md)
- 第二轮第七批代理启动及附属生命周期流程分文件维护：[实施记录](https://github.com/Geoege-xll/quotio/blob/78dbedd44757c07a8cb6b79dd956444aa3a7cc33/docs/features/quota-viewmodel-proxy-lifecycle-split-2026-10-15.md)
- 第二轮第八批预热设置、选择与执行分文件维护：[实施记录](https://github.com/Geoege-xll/quotio/blob/78dbedd44757c07a8cb6b79dd956444aa3a7cc33/docs/features/quota-viewmodel-warmup-split-2026-10-15.md)
- 第二轮第九批只读展示、Antigravity 切换归位及仪表盘、API Key、通知收尾审计：[实施与审计记录](https://github.com/Geoege-xll/quotio/blob/78dbedd44757c07a8cb6b79dd956444aa3a7cc33/docs/features/quota-viewmodel-presentation-final-audit-2026-10-15.md)
- 第九批后 API Key 会话与读写隔离、通知去重、仪表盘完成时间修复：[专项修复记录](https://github.com/Geoege-xll/quotio/blob/78dbedd44757c07a8cb6b79dd956444aa3a7cc33/docs/features/quota-viewmodel-finalization-fixes-2026-10-15.md)
- 第三轮第一批 Monitor 现有模型、保险库、世代、存储、发现及协调器按完整类型归位：[实施记录](https://github.com/Geoege-xll/quotio/blob/78dbedd44757c07a8cb6b79dd956444aa3a7cc33/docs/features/monitor-runtime-type-split-2026-10-15.md)
- 第三轮第二批 Workspace 会话协议、IO 辅助和五个客户端 Provider 按完整类型归位：[实施记录](https://github.com/Geoege-xll/quotio/blob/78dbedd44757c07a8cb6b79dd956444aa3a7cc33/docs/features/workspace-session-provider-split-2026-10-15.md)
- 第三轮第三批 CPA 路由策略、账号权重、公共查询契约和复用输入组件的业务归属纠正：[实施记录](https://github.com/Geoege-xll/quotio/blob/78dbedd44757c07a8cb6b79dd956444aa3a7cc33/docs/features/cpa-business-boundary-2026-10-15.md)
- 第三轮第四批账号身份、IDE 扫描契约、OAuth 协调及共享弹窗、运行模式与导航归属纠正：[实施记录](https://github.com/Geoege-xll/quotio/blob/78dbedd44757c07a8cb6b79dd956444aa3a7cc33/docs/features/account-business-boundary-2026-10-15.md)
- 第三轮第五批模型目录读取与客户端配置写入解耦、Pi 本地路径契约归位：[实施记录](https://github.com/Geoege-xll/quotio/blob/78dbedd44757c07a8cb6b79dd956444aa3a7cc33/docs/features/model-catalog-business-boundary-2026-10-15.md)
- 第三轮第六批存储维护协调器与目的地的应用装配归属纠正：[实施记录](https://github.com/Geoege-xll/quotio/blob/78dbedd44757c07a8cb6b79dd956444aa3a7cc33/docs/features/storage-maintenance-composition-2026-10-15.md)
- 整理后监控模式 Claude 手动授权取消、迟到响应及新旧会话隔离：[专项修复](https://github.com/Geoege-xll/quotio/blob/78dbedd44757c07a8cb6b79dd956444aa3a7cc33/docs/features/monitor-claude-oauth-session-isolation-2026-10-15.md)
- 第三轮后续业务边界审计、历史拆分纠偏及实施顺序：[审计与方案](https://github.com/Geoege-xll/quotio/blob/78dbedd44757c07a8cb6b79dd956444aa3a7cc33/docs/features/business-boundary-audit-third-round-plan-2026-10-15.md)（六批已完成，后置候选未自动实施）

- 当前目录与架构说明见[源码目录](SOURCE_LAYOUT.md)和[架构规范](ARCHITECTURE_STANDARDS.md)。
- 本地工作计划位于 `docs/plans/`，该路径由 Git 忽略，不能作为其他检出环境的文档依赖。
- 工程与设计规范索引：[STANDARDS](STANDARDS.md)
- 现有原型：`docs/standards/prototype/`
- 第三方代码来源：[AIUsage](licenses/AIUsage-attribution.md)

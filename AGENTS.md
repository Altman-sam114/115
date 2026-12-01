# AGENTS.md

Claw 的稳定入口：项目事实、安全边界、目标驱动迭代和云端验证规则。当前计划写入 `work.md`，历史与证据写入 `update_log.md`，不在入口累积逐轮记录。

## 1. 一句话总览

Claw 是一个 SwiftUI iPhone 控制台原型：手机端生成可审批的电脑接管任务，桌面 Claw Gateway 负责观察屏幕、控制浏览器、操作桌面 App、管理文件、运行受控 Shell、提取数据并回传事件和 artifact。

## 2. 必读文件

1. 读取 `AGENTS.md`、`work.md`，检查 `git status --short --branch` 和最近提交。上下文压缩、中断或恢复后也从这里开始。
2. 按目标阅读相关源码、`md/flow/flow.md`、`md/flow/flowchart.md` 和协议；实现或选择验证前读取 `md/test/test.md`。
3. 按需查看 `update_log.md` 的当前状态及相关历史，不通读全部旧日志、提示词或无关模块。
4. 先在 `work.md` 写明目标、范围、计划与验收标准，再开始修改。已有未完成任务时先核对真实 diff，不覆盖遗留计划或把旧结果当成当前进度。

## 3. 项目基本规则

- 项目方向是 OpenClaw 式电脑智能体，不做法律、法务、合同、诉讼等垂直产品。
- iOS 端只负责输入、计划、风险展示、审批、envelope 发送和事件查看。
- 真实电脑操作只发生在用户授权的桌面/自托管 Gateway。
- 不把自然语言直接交给 Shell、AppleScript 或桌面自动化；必须使用结构化 `toolArguments`。
- token 不写入 envelope，只保存短 SHA-256 指纹；运行时 token 走 header 或本地配置。
- 新增 action/artifact 必须同步模型、planner、bridge、simulator、fixture、Gateway、smoke 和文档。
- 不回滚用户或其他会话的改动，不做无关重构；按本轮编辑记录确定提交范围。
- 删除文件或目录默认使用 `trash <path>`；只有用户确认清理临时文件或构建产物时才使用 `rm`。

## 4. 核心架构边界

- `Claw/Core/ClawModels.swift`：schema、状态对象、事件、artifact、模型 manifest。
- `Claw/Services/ClawStore.swift`：App 状态、规划器、envelope、Gateway simulator、live client、event reducer。
- `Claw/Services/ClawShortcuts.swift`：Shortcuts/App Intents 入口。
- `Claw/Views/ContentView.swift`：SwiftUI 展示和交互。
- `Tools/claw-gateway-server.mjs`：桌面 Gateway 原型和受控执行器。
- `Tools/*smoke.mjs`、`Tools/LogicSmoke.swift`、`ClawTests/ClawTests.swift`：测试和回归入口。
- `Docs/claw-mobile-gateway-protocol.md`、`md/flow/*`：协议和核心逻辑说明。

## 5. 目标驱动迭代

同一个模型根据用户目标自主规划、实现、自查和验收，不设角色召唤、身份前缀、提示词交接或人为的角色切换。默认不开子智能体；只有用户明确要求时才另行安排。

1. 明确目标、非目标、风险、验收标准和本轮改动文件；结合真实源码判断方案，历史提示词不能替代当前事实。
2. 在 `work.md` 拆成可完成的小步骤，记录当前步骤、已完成事项、下一步、阻塞和验证选择（`baseline + direct + optional`）。
3. 小步实现，补直接相关的测试，更新真正受影响的文档。完成步骤、改变方案、提交/推送、收到 CI 结果或准备中断时立即更新 `work.md`，不能只依赖对话记忆。
4. 本地仅做必要的非编译静态检查；需要编译或业务验证时，按 `md/test/test.md` 选择与改动及依赖直接相关的云端检查，不默认跑全量或无关 CI。
5. 自行复核 diff 和所需云端结果包。失败先定位根因，再追加相关修复并重验；用户目标和验收标准满足后才收口，不把自查冒充独立审查。
6. 将最终变更、验证和遗留事项简记到 `update_log.md`，再清空 `work.md` 的当前任务，保留空闲模板。未完成、待云端验收或阻塞时保留计划与恢复入口，不提前清空。

`work.md` 至少记录：目标/非目标、验收标准、步骤及勾选状态、本轮编辑记录、分支/基线、验证命令与结果、适用的 commit/run/attempt/artifact、阻塞和下一步。它不是历史日志；不得复制大段输出、保存凭据或累积已完成任务。

### Git 与云端闭环

- 默认只在 `main` 开发、提交和推送到 `origin/main`，不新建候选分支或 PR；不照搬参考项目的分支制度。
- 开始和 push 前检查分支、工作区、远端与最近提交；需要同步时先 fetch，再安全快进。已有用户改动不混入本轮，不自动 stash、覆盖、回滚或强推；归属不明的冲突先停下询问。
- 提交和推送依用户授权及本轮计划执行。需要云端验证的代码变更默认以本轮相关 commit push 到 `origin/main` 触发；纯文档任务不为制造业务 CI 而推送或手动 dispatch。
- 业务提交使用 `vX.Y: 简要概括本轮工作`；版本由用户指定或根据最近正式版本合理递增。文档/流程维护用维护任务名记录，不虚增业务版本，不再要求先生成版本化提示词。
- push、CI 查询和 artifact 下载只使用授权账号 `Altman-sam114`；先检查 `gh auth status`，未认证或账号不符时说明阻塞，必要时由用户完成登录。
- 云端验收核对本轮精确 SHA、`main`、run id、attempt 和未加密结果包中的 manifest、JUnit/摘要、实际日志及所选检查的关键结果文件。远端已前进时不得把旧 SHA 的结果称为最新 `origin/main` 验收。
- 下载只取所需结果包，缓存使用 `/private/tmp/claw-review-<run_id>/`，旧缓存保留原位，清理遵循用户要求。失败在 `main` 追加修复，不默认回滚。

### 停止与恢复

连续三轮同一阻塞、连续两轮无有效进展、连续同因 CI 失败，或遇到权限/密钥/付费服务/人工决策、归属不明冲突、用户要求停止时，不无限重试或扩大范围。在 `work.md` 保留证据、未完成项和恢复条件，并向用户说明。

## 6. 测试规则

- 每次实现前先读 `md/test/test.md`。
- 除非用户明确要求本地验证，默认禁止本地编译、build、`xcodebuild`、XCTest、Swift logic smoke、Gateway smoke、fixture 和 `node --check`；编译与业务测试交给 GitHub Actions，不得因云端慢或失败擅自改在本机运行。
- 本地只允许必要的非编译静态检查，例如 `git status`、`git diff --check`、YAML 解析、`plutil -lint`、文本搜索和 git diff 复核；这些不能替代云端 CI artifact 验收。
- 测试按本轮 diff 和真实依赖选择 `baseline + direct + optional`；扩大范围要说明关联风险，不因旧提示词、其他会话或累计改动默认重跑全套。
- 纯文档改动只做 diff、链接/路径和内容一致性检查，不触发 build、XCTest、Gateway smoke 或无关 CI。CI 配置变更先做相关 YAML/触发规则静态检查，需要运行验证时仅选择受影响检查。
- 用户明确要求本地 iOS 编译/运行时，必须且只能使用现有 UDID 以 `FAC4325D` 开头的唯一模拟器；不得创建或选择其他设备，无法唯一匹配时停止。云端模拟器不受此限制。
- 测试数据和 CI artifact 必须小而必要；禁止默认下载大体积测试数据、模型、历史 artifact、完整 build cache 或无关产物。
- 不得用“已验证”替代具体命令和结果。

## 7. 文档规则

- 职责、架构、上手方式或长期规则改变才更新 `AGENTS.md` / `README.md`；架构/数据流变化更新 flow/flowchart；协议变化更新协议文档；测试入口/策略变化更新 test。不为普通实现细节机械改全套文档。
- 正式版本、重要维护、关键决策和遗留问题写入 `update_log.md`。
- `AGENTS.md` 管稳定规则；`work.md` 管当前任务；`update_log.md` 管历史；flow 管当前逻辑；test 管选测制度。当前规则不堆单次 commit/run 或完整历史合同。
- `md/prompt/` 只保留历史参考，不再要求每轮新增提示词，旧角色分工和旧验证要求不作为当前指令；仅按需读取相关内容。
- 规则冲突优先遵循用户本轮要求和当前事实；代码行为以源码/工程配置为准，当前规范优先于历史日志和旧提示词。

## 8. 交付格式

最终回复使用中文，按任务简洁包含：

- 本轮版本或维护任务名；已提交时附 commit hash。
- 改了什么。
- 关键文件。
- 运行的验证命令和结果。
- 当前分支和远端影响；涉及云端验证时附 SHA、run id、attempt、artifact 名称及复核结果。未提交、未触发或不适用时如实说明原因，不虚构占位结果。
- 未运行的测试及原因。
- 已知风险或下一步建议。

## 9. 禁止项

- 禁止把项目方向改成法律/法务产品。
- 禁止让 iOS 端声称能静默控制电脑或读取其他 App 私有数据。
- 禁止自然语言直连 Shell、AppleScript 或真实桌面动作。
- 禁止绕过 allowlist、审批闸门、workspace 限制和 artifact 审计。
- 禁止删除测试断言来让测试通过。
- 禁止只改代码不改相关文档。
- 禁止在必需验证未通过时宣称目标完成或版本已验收。
- 禁止把无关改动混入版本提交。
- 禁止把旧 artifact、旧 output 或 checkout 自带报告冒充本轮云端结果。
- 禁止没有权限或未下载 artifact 时伪装已核对；说明权限阻塞，不用其他账号代替。
- 禁止使用非 `Altman-sam114` 的 GitHub 账号伪装完成 push、CI 或 artifact 验收。
- 禁止默认下载大体积测试数据、模型、历史 artifact 或无关产物，导致本机或 CI 容量被撑爆。
- 禁止以减少测试为由删除安全断言、把 skipped 当 success，或以“云端必须全量”为由运行与本任务无关的 CI。

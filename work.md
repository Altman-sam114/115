# 当前任务工作台

状态：**已按用户要求暂停**（2026-11-17）。子代理已停止；不再实现、提交或推送。已触发的云端运行保留，恢复时先查实际状态。

## 当前交接

- 总目标仍是 Mac/iPad 发布级电脑智能体，尚未完成。用户后来明确要求“持续多开子代理加速”，覆盖本会话最初不开子代理的偏好；本轮用了3个并行子代理。
- 分支 `main`，已推送 `cf048e2e8fe1e8170e3f42e5b66231c3cfb5e726`（v0.89）。
- 已实现：用户选中已读取的 Live 结果后明确请求 AI 规划；客户端仅传 task/artifact ID + SHA256，Gateway 从不可变内存快照取1..8192字节内容；固定模式区分目标文字与证据，保留参数复核/审批，处理取消、旧响应和请求归属。协议/flow/测试说明已同步。
- 已提交回归：新增11项 XCTest，预期每设备总186；Node 身份/摘要/容量/TTL/错误矩阵，以及真实 writer→生产 Swift preview/planning HTTP→模型 stub。只证明合同与 I/O，不等于真实模型质量、桌面 E2E 或实际 UI 点击验收。

## 云端与验证

- run `44098056351`，attempt `1`，SHA 为上述 `cf048e2...`。暂停交接时查询仍 `in_progress`，artifact 尚未生成；**v0.89 未验收**。
- 恢复时先确认 `gh auth status` 为 `Altman-sam114`，查询同一 run；不要因等待中断重启测试。产物生成后先看大小，仅下载必要结果包至 `/private/tmp/claw-review-44098056351/`，核对 SHA/main/run/attempt、manifest/JUnit/日志、两端186项及新增11项、xcresult/签名和实际截图。
- 本地已做 `git diff --check`、workflow YAML解析、文档路径和静态用例计数；未本地编译/运行任何业务测试。
- 已验收基线：v0.88 full `e85694d` / run `44077364459` attempt1（16项、两端各175）；其后纯展示 `818246d` / run `44082644085` attempt1（9项选中成功、7项明确skipped，两端各9）。历史详细artifact见 `update_log.md`。

## 未提交内容与恢复顺序

1. **本轮最后补丁尚未提交/验证**：`Claw/Services/ClawStore.swift` 新增 `cancelModelPlanning(using:)`，在派发时原子复核selection归属；`Claw/Views/ClawArtifactPreviewView.swift` 停止按钮调用此方法，查看计划按钮在action内再验planID/phase。合计7行新增、1行删除，不能冒充 cf048e2 云端已测内容。
2. Swift测试子代理的最后跟进被暂停，**scoped cancel 的回归尚未补入**。恢复后在已有普通规划隔离测试中调用scoped cancel，确认不能取消替代普通请求；补foreign-selection取消无效断言，静态复核后同v0.89追加提交并云端重验。
3. 既有用户改动仍保留：AGENTS/README/flow/test/protocol/release/log/prompt流程维护、workflow `paths-ignore`、工程 `DEVELOPMENT_TEAM`、xcuserdata和历史未跟踪文档。不要 `git add .`，只暂存本轮代码与文档hunks，不stash、覆盖、回滚或混入旧改动。
4. `work.md`、日志当前状态及发布清单还含本会话本地收尾记录，未为纯文档再推送/触发业务CI。参考 aitrans 始终只读。

## 后续优先项（尚未实现）

- **浏览器真实资料链路缺陷**：Swift标准参数为 `openURL/searchQuery`（ClawTaskArguments.swift），Gateway `resolveBrowserInput` 只读取旧 `html/url`，可能退回dry-run；`browserTraceRows`仍把dry-run文字作为提取来源，可能误报完整。v0.89收口后优先修 typed URL读取和演练来源排除，用生产Swift编码→allowlisted小型HTTP网页→trace/extraction/preview及权限/重定向/容量/UTF8负向验收，不盲目扩大文件权限。
- 当前没有 XCUITest target，只有hosted XCTest及启动截图。实际读取→选择规划→取消/成功→返回计划、iPad旋转和Mac交互仍缺。子代理已核对需独立UI target/测试专用bootstrap与签名，不能拿现有截图冒充点击证据。
- 真实模型质量、授权桌面E2E、生产签名分发未验收，不得宣布发布级完成。

## 恢复约束

先重读 AGENTS/work、真实diff、最近提交和 `md/test/test.md`。继续按直接依赖选测、只用云端；若用户明确要求本地iOS运行，只能用现有唯一FAC4325D前缀模拟器。删除默认trash。当前goal保持paused，等待用户恢复。

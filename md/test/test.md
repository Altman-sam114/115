# 测试规范

本文件只描述可复用的选测、执行与验收制度；当前任务与实际命令写入 [`work.md`](../../work.md)，历史结果写入 [`update_log.md`](../../update_log.md)。旧版详细场景按需查阅[历史回归细则](archive/2026-10-28-test-legacy.md)，不把旧版全量要求带入每个任务。

## 1. 执行边界

- 默认云端编译与业务测试，只有用户明确要求时才允许本地验证。不因云端慢、失败或排队改在本机执行。
- 本地仅做非编译静态检查：git 状态/diff、文本与链接核对，涉及配置时做 YAML 解析或 `plutil -lint`。这类检查不证明 App 或 Gateway 可运行。
- 默认不在本地运行 `swiftc`、`xcodebuild`、XCTest、Swift logic smoke、Gateway direct/WebSocket/model/artifact smoke、fixture、`node --check` 或模拟器。
- 本地 iOS 编译/运行获用户明确要求后，仍只能用现有 UDID 以 `FAC4325D` 开头的唯一模拟器；不得新建或选择其他设备。云端不受此设备限制。
- 云端默认分支为 `main`，执行入口为 `.github/workflows/ci-results.yml`；push、查询和下载使用 `Altman-sam114`，认证缺失时如实报告阻塞。

## 2. 先确定范围，再选测试

以本轮编辑记录、实际 diff 和直接依赖为依据，先在 `work.md` 记录：

1. `changed-files`：本轮改了哪些文件/行为；排除用户已有改动、其他会话和无关累计提交。
2. `baseline`：所有任务需要的最小静态检查。
3. `direct`：能够直接验证改动行为的用例、编译目标及真实依赖；写出选择原因。
4. `optional`：只有跨层合同、安全影响、失败扩散或用户明确要求时才增加；不选也写原因。
5. 未运行项、风险与所需证据；分清“未选”“待运行”“失败”和“通过”。

禁止默认跑全套 CI，禁止因为旧提示词列过某项、同一仓库有该测试、其他会话也在修改或历史版本做过全量就扩大范围。公共 schema、审批/allowlist、receipt 或序列化改动可能影响多层，此时关联回归是必要测试，应说明具体依赖，不能用“本轮无关”跳过。

| 本轮变化 | baseline | direct（云端，纯文档除外） | optional 的触发依据 |
| --- | --- | --- | --- |
| Markdown、流程、日志、历史提示词 | diff、改动文档的本地链接/路径与规则一致性 | 无业务测试，不触发 build/XCTest/smoke | 含机器实际消费的协议 fixture 或生成输入时，按真实依赖选测 |
| CI YAML / 触发过滤 | diff、YAML 解析、事件与路径过滤静态核对 | 需要运行证据时仅验证受影响 job/打包/触发行为 | 真正改变 build/test/signing 命令时才选相应平台验证 |
| Swift model / Store / reducer / planner | diff；工程变更时增加 plist lint | 对应 Swift logic smoke/XCTest 与受影响目标编译 | 改 wire/共享合同才联动 Gateway fixture 和相关 smoke |
| SwiftUI / presentation / 资源 | diff；涉及工程时做配置检查 | 受影响界面/布局的 XCTest、目标编译；改启动/UI 时取相关实际截图 | iPad/Catalyst 等受布局/平台条件影响时才加对应平台 |
| Gateway handler / transport / HTTP control plane | diff、结构化参数与权限代码复核 | 修改 JS 的云端语法检查和对应 direct/WebSocket/HTTP smoke | Swift fixture/client 编解码或模型/结果读取合同变化时才联动 |
| action / artifact / schema / 审批安全边界 | diff、受影响配置与安全路径复核 | 两端模型、planner、bridge、simulator、fixture、Gateway 的相关合同与负向测试 | 全量仅在确有跨模块影响或发布验收要求时选择并说明 |
| 仅测试实现或夹具 | diff、断言与脱敏复核 | 被修改用例、受影响 fixture/测试目标 | 共用 helper 的实际调用方回归，不顺带跑无关探针 |

若远端当前待验收范围还包含本轮之外的业务提交，分别记录其 SHA 和待验证范围；不能用本轮文档检查代替业务验收，也不为了文档任务无条件接管旧版全量验证。

## 3. 本地静态检查

所有任务至少执行：

```sh
git status --short --branch
git diff --check
```

文档修改检查被改文件中的 Markdown 本地链接、引用路径及活动规则是否一致；历史记录中的旧路径不作为当前入口。只有修改 workflow 时才解析对应 YAML，例如：

```sh
ruby -e 'require "yaml"; YAML.load_file(".github/workflows/ci-results.yml"); puts "yaml ok"'
```

只有修改 Xcode 工程/plist 时才执行对应 `plutil -lint <path>`。不扫描整个仓库或运行无关配置检查来凑验证数量，不把编译、smoke 或业务脚本包装成“静态检查”在本地运行。

## 4. 云端触发与实际能力

- 需要业务验证的改动按本轮计划提交到 `main`，确认远端和文件范围后 push `origin main`，再跟踪该精确 SHA 的 run。
- workflow 的 push 路径过滤忽略 `**/*.md`，纯 Markdown 提交不启动业务 CI；混合代码/文档提交正常触发。不要为日志、计划更新或清空 `work.md` 手动 dispatch 重跑业务测试。
- `workflow_dispatch` 保留显式入口，但不代表允许默认全量；触发前核对所选检查和本轮范围。
- workflow 已加入保守的自动 `full` / `workspace` 选择：按整个 push 的 before..HEAD 文件范围判断（必要时仅 fetch 指定基线）；手动、空范围、未知文件、Store/模型/协议/Gateway/工程/测试/CI 变更一律 full。
- workspace 只用于 显式列出的工作台布局/输入/导航/MainTab/WorkspaceLayout 展示文件；执行静态检查、iOS/Catalyst Release、工作台相关 9 项 XCTest（双设备）和实际启动截图，不运行 Gateway/模型/Swift fixture 或 LogicSmoke。实际 allowlist 和测试名见 `Tools/select-ci-scope.py`，不得把它称为任意模块选测或使用不存在的手动 profile 参数。
- 选择器每次在云端先自测，结果包保留 `ci-selection.json`、选择原因、整个改动列表和固定测试参数。manifest 标记 selected/skipReason，JUnit 使用 skipped；门槛要求选中检查 success、未选检查恰为 skipped。未选项不算通过，任何选中项 skipped/cancelled/failure 都失败。
- cloud xcresulttool 解码两份实际测试摘要并入包；workspace 必须恰有 9 passed、0 failed、0 skipped，full 必须实际执行正数测试且零失败/跳过，不能以空测试成功冒充通过。首次更改 CI 选择/打包代码时自动 full，后续展示提交用于实际复核 workspace 分支。
- 调整选测不能删除测试、减弱安全断言或把 skipped 计为 success。需要后续 profile 时，必须让选择、跳过原因和失败门槛可审计；本规范不把尚未实现的接口当成已可用。
- 触发过滤本身只改事件范围时，先用 YAML/路径语义静态复核，不为此运行 App 全量编译；改动构建/签名/测试脚本时，按其实际影响选云端验证。

## 5. 结果包验收

需要云端验证时由当前模型自行下载和核对，不再等待其他角色，也不能仅凭绿色状态或自己的文字说明宣布通过。

1. `gh auth status` 确认认证，并核对操作账号为 `Altman-sam114`；无权限时保留 `work.md` 的阻塞与恢复条件。
2. 核对本轮 branch、commit SHA、run id、attempt、workflow 和 artifact 名称；如果 `origin/main` 已前进，明确说明本轮 SHA 与最新远端的关系。
3. 只下载该 run 的必要未加密结果包，默认放在 `/private/tmp/claw-review-<run_id>/`；先看大小，不默认拉全量历史、大模型或完整 build cache。
4. 核对 `ci-artifact-manifest.json`、`ci-failure-summary.md`、`junit.xml` 或等价摘要、实际主日志与选中检查的关键结果文件；清楚区分底层 outcome 与 `continue-on-error` 后的表面状态。
5. Swift/XCTest/构建验证检查对应日志及 `.xcresult`；UI/启动验证实际打开所选平台 PNG，并检查就绪 JSON 和签名证据。只存在文件、静态合同、stub、模拟或 dry-run 不能代替实际交互、真实模型质量或桌面 E2E。
6. 失败时记录具体 step、错误证据、受影响文件/行为，追加相关修复再云端重验。成功仅涵盖实际运行并有证据的范围；未选、未跑或缺证据不得写成通过。

workflow 的结果包保留 manifest、failure summary、JUnit、构建/XCTest/Swift/fixture/Gateway/model/preview 日志和实际生成的 xcresult、签名与平台截图；选测不削弱业务断言，未选项明确 skipped，结果包保留所选项的关键证据和实际测试摘要。

## 6. 数据、收口与禁止项

- 测试数据尽量小，fixture 只覆盖必要边界；不默认下载权重、大数据、历史 artifact、视频或完整 DerivedData。
- 不删除断言制造通过，不放宽审批、allowlist、workspace、receipt 或脱敏规则换取绿色结果。
- 不把旧 run、旧 output、checkout 自带报告或本地静态检查冒充本轮云端业务证据。
- 最终列出实际命令/结果、所选范围、未运行项及原因；未触发 CI 的纯文档任务明确注明“不适用”，不捏造 run/artifact。
- 验收满足后把结论写进 `update_log.md`，清空 `work.md` 的任务内容；云端待验收、失败或阻塞时保留工作台，不提前清空。

## v0.89 证据规划回归

本轮共享 Store/Swift 请求和 Gateway 模型控制面/快照注册表相交，选择 full：保留旧模型规划、preview、Gateway direct/WebSocket、Swift fixture/LogicSmoke，以及 iOS/Catalyst 编译和双设备 XCTest/实际启动图，检查没有改变既有审批/执行副作用边界。

新增11项 XCTest，预计总186；覆盖独立已知 SHA256向量、UTF8/类型预算、未读/伪造/重复身份/dirty/模拟/超限零transport、成功不改任务/审批/checkpoint、旧响应不覆盖或冒领新计划。Node矩阵覆盖4种快照、身份/摘要/字节/TTL/淘汰、非法引用不推理、固定角色隔离；preview smoke使用真实writer→生产Swift preview/planning HTTP→内存快照→本机模型stub，并核对磁盘变更不被重新读取、模型入口总次数与两端日志脱敏、workspace字节不变。stub仅证明合同和真实I/O，不证明真实模型推理质量或授权桌面E2E。

# Wiki Change Log

## [2026-12-14] initialize | ecosystem-pilot

Created the active index, maintenance protocol and initial contract pages for the ecosystem wiki pilot. No historical docs were moved; this is an overlay pilot.

## [2026-12-14] verify | architecture.keep-repositories

Recorded the independent framework builds and combined seat counter results in the repository boundary ADR. Verified the combined working tree with `zig build test --cache-dir <temporary directory> --summary all`.

## [2026-10-10] verify | contracts.packaging

同步 Portico `e636806..3ea45f1` 的产物、清理和工具链合同。隔离工作树的五个目标通过 `zig-publish check`、`zig-publish verify` 和三种清理预览。临时 Portico Wiki 以该范围运行 `zig-wiki impact --diff e636806..3ea45f1 --format json`，命中打包与工具链两页。完整结果见 [R02 验收记录](../docs/archive/ecosystem/17-Zig应用生态统一实施任务列表.md)。

## [2026-12-14] verify | contracts.autocode-markdown

将 `b35f1fd..4c8bce4` 的 Markdown 解析、渲染和导航变更关联到产品任务 A04。`zig-wiki impact --diff b35f1fd..4c8bce4` 和五个相关 Zig 测试目标通过。详见 [R01 验收记录](../docs/archive/ecosystem/17-Zig应用生态统一实施任务列表.md#2026-12-14--r01--autocode-markdown-试运行验收)。

## [2026-12-14] review | architecture.keep-repositories

基于 R03 的独立消费与应用组合结果、R04 的冷构建与发布维护成本，维持 Zigui、Portico 独立仓库及独立发布。复评条件见 [仓库边界 ADR](active/decisions/architecture.keep-repositories.md#repository-review-r05)。

## [2026-12-14] migrate | zigui.plan

W04 已批准四组迁移。现行规划、概要、P0 详细设计和工程规范见[索引](index.md#zigui-现行设计与规范)。原版按工作树内容归档，保留历史表述，重定位相对链接。检查入口：`zig-wiki check --format json`。

## [2026-12-14] ingest | zigui.manifest.7ed288e

从 `7ed288ecf5f63a22a17945fb699347c9b2f8b854` 导入包清单原件。[来源摘要](summaries/zigui-7ed288e.md)区分最低版本声明和发布资格；兼容矩阵补充出处，未调整支持范围。原件用 `sha256sum -c -` 复核，链接用 `zig-wiki check --format json` 检查。

## [2026-12-14] review | wiki.health

在 `7ed288ecf5f63a22a17945fb699347c9b2f8b854` 基础上的本地工作树使用 `zig-wiki report --format json` 进行两轮全量巡检。第一轮为 W07 后的基线，第二轮纳入[巡检说明](schema/health-report.md)和导航。报告归档在 `docs/wiki-health/2026-12-14/`，不参与 Wiki 扫描。

## [2026-12-14] update | contracts.packaging

发布计划改用绑定代码和安装文件摘要的[构建凭证](active/contracts/packaging.md#发布计划与构建凭证)。在临时仓库使用 `python tests/release_flow.py` 验证三工具交接，普通 `verify` 不代替计划验收。

## [2026-12-14] update | wiki.index

以 `34f1a6cb14` 为基线，区分[现行设计与契约](index.md)、产品验收和已结项的生态试运行记录。兼容矩阵及打包契约改指回迁后的 Portico 主工作树。全量巡检：`zig-wiki report --format json --output docs/wiki-health/2026-12-14/03.json`。

## [2026-12-14] review | wiki.index

基于 `34f1a6cb14` 核对 8 个活动页的历史验证范围与实现入口。[系统现状](../docs/README.md)与[归档](../docs/archive/ecosystem/17-Zig应用生态统一实施任务列表.md)分开维护。全量复核使用 `zig-wiki check --format json` 和 `zig-wiki report --format json`，结果见 `docs/archive/wiki-health/2026-12-14/04.json`。

## [2026-12-14] update | contracts.packaging

基于 `749bf5c` 接入[审核式发布](active/contracts/packaging.md#发布计划与构建凭证)。首轮从旧协议分界 `7ed288e` 后检查，版本以计划为准。复核入口：`zig-wiki report --release-plan .zig-release/plan.json` 和 `zig-publish verify --release-plan .zig-release/plan.json`。

## [2026-12-14] review | contracts.runtime

`v0.0.1` 候选 `7ed288e..59cb691` 的 `zig-wiki report --release-plan .zig-release/candidate.json` 命中 11 页、56 个路径。82 条引用中 81 条确认（包括 10 个迁移前路径），1 条澄清[组合示例的退出顺序](active/contracts/runtime.md)：监听器不借用窗口，服务与 I/O 必须覆盖后台任务的生命周期。窗口析构顺序依据源码，不属于关闭测试的断言。

11 条 `Verification` 在各自提交的独立检出上复跑，均退出 0。`34f1a6c`：组合测试 4/4（Portico `c84a2de`）、布局、发布清单及 Wiki；`749bf5c`：Wiki 检查和全量报告；`f789417`：版本与更新检查 5/5（输入 `1.2.3`）、布局、发布清单及 Wiki；`59cb691`：布局及格式。复跑不是提交当时的执行记录。原始报告仍按固定范围提示，不能替代实窗验收或发版批准。

## [2026-12-14] update | contracts.packaging

基于 `a869eeb` 区分项目依赖与独立命令入口，保留审核计划路径和凭证要求。核对 `zig-wiki check` 及[工具链验收清单](../docs/archive/toolchain/19-Zig开发工具链实施任务列表.md)。

## [2026-12-14] review | contracts.packaging

基于 `a869eeb` 补充审核发布的暂存与版本约束；`zig-publish check` 检查项目清单，`zig-wiki check` 检查链接，跨工具回归见[验收清单](../docs/archive/toolchain/19-Zig开发工具链实施任务列表.md)。

## [2026-12-14] archive | contracts.packaging

三工具正式发布（`159713120e`、`6340f39371`、`99a646aa99`）后，[18 号设计](../docs/archive/toolchain/18-Zig开发工具链统一与CLI易用性设计.md)与[19 号验收记录](../docs/archive/toolchain/19-Zig开发工具链实施任务列表.md)转入历史归档。现行要求见[打包与审核式发布](active/contracts/packaging.md)，链接检查用 `zig-wiki check`。

## [2026-12-15] update | ecosystem.compatibility

基于 Zigui `cedb7de` 更新[审核发布工具版本](active/compatibility.md#zigui-审核发布工具)。复核入口为 `zig-wiki check`、`zig-publish check` 和 `zig build release -- --bump patch`。

## [2026-12-15] update | zigui.engineering

基于 `8ffed01`，将 SOLID 与配套设计原则纳入[工程评审](active/zigui/engineering.md#solid-与设计评审)，以 `TextSystem` 的替换契约和应用职责边界为例。文档校验入口为 `zig-wiki check`。

## [2026-12-15] update | zigui.architecture

基于 `8ffed01` 补充[模型服务与 Git 面板边界](active/zigui/architecture.md)，同步 [Markdown 导航与折行契约](active/contracts/autocode-markdown.md)。`zig build test-model-services test-autocode-agent-chat test-autocode-panels test-native test-ui check-layout --summary new` 通过，回归范围见[产品清单](../docs/tasks/04-实施任务列表.md)的 A04、A08、G01。

## [2026-12-15] review | zigui.architecture

复核 `v0.0.1..f243711` 的发布范围，将 Git 写后刷新、工作区切换及模型服务适配回归关联到[现行概要设计](active/zigui/architecture.md)。验证入口为 `zig-wiki check` 和 `zig-wiki report --planned`。

## [2026-12-15] fix | zigui.architecture

复现并修复托管 OMP 选择「最低」时引擎回读为 `low`、消息未发送的问题：模型服务的 `efforts` 现在写入临时 provider 配置，`off` 不作为 OMP thinking effort；模型／档位不一致仍拒绝发送并保留重试反馈。验证：`zig fmt --check` 五个改动文件；`zig build test-agent-backends test-autocode-agent-chat test-autocode-backend`，18/18 通过。

## [2026-12-15] update | zigui.architecture

基于 `v0.0.2` 修正[启动与日志浏览](active/zigui/architecture.md)和[下拉菜单身份](active/zigui/p0.md)。验证入口：`zig build test-autocode-agent-chat test-autocode-logging test-ui check-layout`，`zig-wiki check`。

## [2026-12-16] update | zigui.engineering

基于 `df55aa6` 同步[工具链与平台](active/zigui/engineering.md#工具链与平台)和 [Windows 发布前置条件](active/zigui/engineering.md#windows-发布前置条件)。Scoop 是 Windows 可选安装方式；显式 ZLS 路径优先，未指定才查 PATH。验证入口：`zig build test-integration -Dstrict-tests=true`、`zig-wiki check`。

## [2026-12-22] add | autocode.diagram

G3 本地组合：记录 [Mermaid 引擎选择](active/decisions/autocode.diagram.md)、[应用依赖边界](active/contracts/dependencies.md)与[源码回退](active/contracts/autocode-markdown.md)。验证入口：`zig build test-autocode-mermaid`、在 `examples/diagram` 内执行 `zig build test`、`zig-wiki check`。

## [2026-12-25] add | decisions.stateless

[状态机](active/decisions/stateless.md)以独立模块接入，不改变宿主依赖。工作树变更，未提交。验证入口：`zig build check-stateless test-stateless`。

## [2026-12-25] update | decisions.stateless

[状态机](active/decisions/stateless.md)增加异步回调链、生命周期、外部访问器、独立订阅及立即分派。工作树变更，未提交。差分验证入口：`zig build test-stateless-parity`。

## [2026-12-25] update | contracts.runtime

[宿主任务](active/contracts/runtime.md#后台任务回到宿主线程)基于现有线程池和邮箱提供类型化交付。工作树未提交；验证入口：`zig build test-base test-host-tasks`。

## [2026-12-25] update | decisions.stateless

[上游测试](active/decisions/stateless.md)按 5.21.0 固定版本移植，区分可比行为、平台差异与替代验证。工作树未提交；验证入口：`zig build test-stateless-upstream`。

## [2026-12-25] update | decisions.stateless

[状态机](active/decisions/stateless.md)对齐混合守卫及通知顺序，增加守卫诊断、配置视图、受管延迟完成、UML DOT 与 Mermaid。工作树未提交；验证入口：`zig build test-stateless test-stateless-parity`。

## [2026-12-25] update | contracts.runtime

[HostTasks 指南](../pkg/base/README.md)说明宿主交付与取消清理。`zigui_base` 按任务、日志和错误分目录，公开入口不变。工作树未提交；验证入口：`zig build check-layout test-base test-host-tasks`。

## [2026-12-25] update | zigui.architecture

[UI 包内职责](active/zigui/architecture.md#包内职责)按帧、渲染、文字、控件、编辑器及平台等划分，公开模块名与入口不变。工作树未提交；验证入口：`zig build check`、`zig-wiki check`。

## [2026-12-25] update | zigui.architecture

[Autocode 应用结构](active/zigui/architecture.md#8-autocode-应用结构)明确终端、Worker、Git、Markdown、设置与保存链的落点，区分调试宿主、DAP 协议和 Windows 适配。工作树未提交；验证入口：`zig build check test-workbench test-autocode-debugger`、`zig-wiki check`。

## [2026-12-25] update | zigui.architecture

按职责维护 [UI 与工作台](active/zigui/architecture.md)、[Base](active/zigui/p0.md) 和 [Stateless](active/decisions/stateless.md) 的源码引用，覆盖模块内迁移、示例和微基准。未提交工作树使用 zig-wiki 0.2.0：`zig-wiki check`、`zig-wiki impact --working-tree`。

## [2026-12-25] verify | decisions.stateless

状态机 `338e47c`、后台任务 `c31dd1d`：`zig build check test-stateless test-stateless-parity test-base test-host-tasks`。UI `b780146`、Autocode `f931b08` 基于远端流程图入口 `f80ada8`，复验 `zig build test-autocode-mermaid test-markdown test-workbench test-integration` 及隔离配置的隐藏窗口冒烟；未对同级 Zig Kit 组合构建或真实 GPU 窗口作本轮验收。

## [2026-12-25] update | zigui.architecture

[工作台 F–K](../docs/archive/tasks/Autocode目录与职责整理计划.md) 同步设置视图、LSP、模型服务、Agent、Windows 和聊天的职责与构建入口。从 `58c381c` 整理至 `ef50bb9`，见[应用指南](../app/autocode/README.md)。复验入口为 `zig build check`、`zig-wiki check` 和 `zig-wiki impact --working-tree`。

## [2026-12-15] fix | zigui.architecture

补充 `9e23111` 未覆盖的[欢迎页历史删除](active/zigui/architecture.md)：确认删除长对话后工作台保持打开，取消不会丢失记录。验证入口：`zig build test-autocode-agent-chat`。

## [2026-12-15] fix | zigui.architecture

[工作台现状](active/zigui/architecture.md)补充托管 Pi 的发送前模型核对和错误级别的失败阶段记录。验证入口：`zig build test-agent-backends test-autocode-agent-chat`。

## [2026-12-15] fix | zigui.architecture

[对话输入](active/zigui/architecture.md)的无匹配提示不拦截发送快捷键；[输入法](active/zigui/p0.md#12-imeu10)结束组合后，重新按 Enter 恢复快捷键。验证入口：`zig build test-autocode-agent-chat test-native test-ui`。

## [2026-12-15] update | zigui.architecture

[对话侧栏](active/zigui/architecture.md#8-autocode-应用结构)在历史为空时提供已启用的智能体快捷入口，保留搜索和「＋」菜单。验证入口：`zig build test-autocode-agent-chat`。

## [2026-12-15] update | zigui.architecture

[工作台](active/zigui/architecture.md#8-autocode-应用结构)默认优先选择系统 OMP，并区分等待首字与自动重试。验证入口：`zig build test-agent-backends test-autocode-agent-chat`。

## [2026-12-15] fix | zigui.architecture

[工作台对话](active/zigui/architecture.md#8-autocode-应用结构)区分未打开目录与项目受限，信任后保留草稿供手动发送。验证入口：`zig build test-autocode-integration`。

## [2026-12-15] update | zigui.architecture

[工作台对话](active/zigui/architecture.md#8-autocode-应用结构)增加 OMP 会话权限子页、可展开过程详情和用时显示。验证入口：`zig build test-agent-backends test-autocode-agent-chat` 与 `--capture-chat-model-picker`。

## [2026-12-15] fix | zigui.architecture

[工作台对话](active/zigui/architecture.md#8-autocode-应用结构)支持 OMP 新版单次授权请求，轮次按无进展而非总时长超时，人工授权单独计时。验证入口：`zig build test-agent-backends test-autocode-agent-chat`。

## [2026-12-15] fix | zigui.architecture

[工作台对话](active/zigui/architecture.md#8-autocode-应用结构)的 OMP 权限入口可展开四档；运行中可为后续轮次改档，受限或拒绝时可查看禁用原因。验证入口：`zig build test-autocode-agent-chat` 与 `--capture-chat-model-picker`。

## [2026-12-25] add | decisions.dataflow

[有界数据流](active/decisions/dataflow.md) `9526abf` 新增有界处理块、消息协商和设备示例；[状态机](active/decisions/stateless.md) `7f589ca` 改为 Zig 基线核对。验证入口：`zig build test-dataflow test-stateless test-dataflow-parity test-stateless-parity check-dataflow check-stateless check-layout dataflow-device --summary all -j4`。

## [2026-12-30] update | contracts.dependencies

工作树未提交，基线 `2c80c99b`。[公共引擎边界](active/contracts/dependencies.md) 新增 `zigui_math`，与已接入 AutoCode 的 `zigui_diagram` 分开装配。验证入口：根 `zig build test-math check-layout`，`examples/headless` 下 `zig build math diagram test`，`zig-wiki check`。

## [2026-12-30] update | contracts.dependencies

基线 `2c80c99b`，工作树未提交。[图文组合消费端](../examples/headless/scene.zig) 将公式度量用于流程图节点布局，公共包之间无新增依赖。验证入口：`examples/headless` 下 `zig build scene test diagram math`，根 `zig build check-layout` 与 `zig-wiki check`。

## [2026-12-30] update | contracts.runtime

工作树未提交，基线 `2c80c99b`。[写者锁和当前用户凭据](active/contracts/runtime.md) 只统一系统原语，业务层保留版本、编码和授权策略。验证入口：根 `zig build test-base test-secrets test-model-services test-autocode-backend test-agent-backends`，`examples/headless` 下 `zig build protection`。

## [2026-12-30] update | db.existing

工作树未提交，基线 `2c80c99b`。[打开已有应用库](active/decisions/db.existing.md) 区分只读检查与写入，保留日志模式并公开直接变更行数。验证入口：`zig build test-db check-layout`。

## [2026-12-30] update | model.provider

工作树未提交，基线 `2c80c99b`。[公共模型目录](active/decisions/model.provider.md)由根构建导出，工作台和无窗口消费者共享同一入口。检查：`zig build check`；包级入口：`zig build test-model-provider`。

## [2026-12-30] update | model.provider

工作树未提交，基线 `2c80c99b`。[服务商配置](active/decisions/model.provider.md)改为独立重配，不继承旧文件与密钥；目录选择区分未知能力与显式关闭。验证入口：`zig build test-model-provider test-autocode-backend test-agent-backends`。

## [2026-12-30] update | ai.chat

工作树未提交，基线 `2c80c99b`。[Chat 单次请求](active/decisions/ai.chat.md)由宿主显式指定目标、能力和资料，回调只交付暂存文本。验证入口：`zig build test-ai test-net`。

## [2026-12-30] update | ai.chat

工作树未提交，基线 `2c80c99b`。[三协议契约](active/decisions/ai.chat.md)区分三种流式终态、缓存统计与被动引用。传输由宿主选择。验证入口：`zig build test-ai test-net`。

## [2026-12-30] update | net.direct

工作树未提交，基线 `2c80c99b`。[直连传输](active/decisions/net.direct.md)统一模型发现、模型推理、更新和头像获取。Windows 使用系统证书，取消、超时或断流不重放。验证入口：`zig build test-net test-ai test-model-provider test-autocode-update test-autocode-version-control`。

## [2026-12-30] update | ai.chat

基线 `5a97859e`。宿主可按请求获取 HTTP 状态码，不暴露错误正文。验证入口：`zig build test-ai`。

## [2026-12-30] add | agent.dispatch

基线 `23e642ba`。[智能体运行时](active/decisions/agent.dispatch.md)提供单目标多轮工具调用、限次与审批复核。验证入口：根目录 `zig build test-agent`，`examples/headless` 下 `zig build agent`。

## [2026-12-30] update | agent.dispatch

基线 `1d47c1b`。[运行时恢复契约](active/decisions/agent.dispatch.md)增加会话互斥、费用与上下文限制、检查点、流式事件和作业核对。验证入口：`zig build test-agent` 和独立消费者 `zig build agent -Doptimize=ReleaseSafe`。

## [2026-12-30] update | agent.dispatch

基线 `bcef50a`。[逐轮请求](active/decisions/agent.dispatch.md)保留宿主模型参数、用量和引用，工具额度耗尽后停止声明。验证入口：`zig build test-agent test-ai`。

## [2026-12-30] add | autocode.embedded

基线 `75fb8bc`。[内嵌引擎](active/decisions/autocode.embedded.md)仅通过受管模型执行，新会话显式选择，项目读取和修改分别授权。验证入口：`zig build test-agent-backends test-autocode-agent-chat test-autocode-backend`。

## [2026-12-30] add | zigui_note

基线 `304059f`。[无界面笔记事务](active/contracts/dependencies.md)保留原文字节、选区和撤销历史。验证入口：根目录 `zig build test-note`、`examples/headless` 下 `zig build note`。

## [2026-12-30] update | agent.dispatch

基线 `ac48dce`。[作业恢复](active/decisions/agent.dispatch.md)改用有界状态及产物编号，恢复共享费用时整批预检。验证入口：`zig build test-agent`、`examples/headless` 下 `zig build agent -Doptimize=ReleaseSafe`。
# Zigui 文档索引

- **了解现状**：先读[系统概览](../docs/README.md)。运行与排障见[项目说明](../README.md)。
- **接手产品任务**：在 [04 产品清单](../docs/tasks/04-实施任务列表.md) 查任务 ID、状态和验收条件，需要回溯时再查[历史证据](../docs/archive/product/10-进度记录.md)。设计目标不代表已通过验收。
- **修改框架或应用**：从下方现行页面查职责和约束，再按需读专题。现行契约在 `wiki/active/` 维护。历史记录保留当时的结论。

## Zigui 现行设计与规范

| 原编号 | 现行页面 | 稳定 ID |
|---|---|---|
| 01 | [产品需求与验收边界](active/zigui/plan.md) | `zigui.plan` |
| 02 | [概要设计](active/zigui/architecture.md) | `zigui.architecture` |
| 03 | [P0 详细设计](active/zigui/p0.md) | `zigui.p0` |
| 05 | [工程规范](active/zigui/engineering.md) | `zigui.engineering` |

`docs/` 顶层是面向读者的现状摘要。变更现有行为时，先更新这里的详细契约，再同步涉及的读者说明。计划和目标图不能充当实现证明。

## 现行契约与决策

- AutoCode：[内嵌引擎、工作区与单次授权](active/decisions/autocode.embedded.md)

- 笔记：[选区、表格与公式的无窗口事务](../examples/headless/note.zig)
- 存储：[已有 SQLite 库与日志模式](active/decisions/db.existing.md)
- 网络：[直连 GET、POST 和流式响应](active/decisions/net.direct.md)
- 模型服务：[公共目录、重新配置与选路](active/decisions/model.provider.md) · [无窗口消费](../examples/headless/provider.zig)
- 模型调用：[三协议单次请求与 HTTP 诊断](active/decisions/ai.chat.md) · [无窗口回环](../examples/headless/chat.zig)
- 智能体：[逐轮请求、工具分派、审批与恢复](active/decisions/agent.dispatch.md) · [独立消费者](../examples/headless/agent.zig) · [断流、作业事实与整批费用恢复](../examples/headless/recovery.zig)

- 无窗口示例：[写锁与凭据保护](../examples/headless/protection.zig) · [图文组合](../examples/headless/scene.zig) · [公式排版](../examples/headless/formula.zig) · [流程图布局](../examples/headless/flowchart.zig) · [状态机结果去重](../examples/headless/main.zig)
- 框架边界：[仓库边界决策](active/decisions/architecture.keep-repositories.md) · [依赖图与禁止边](active/contracts/dependencies.md) · [可选组合](active/contracts/application-composition.md)
- 运行与交付：[运行时契约](active/contracts/runtime.md) · [HostTasks 使用指南](../pkg/base/README.md) · [兼容矩阵](active/compatibility.md) · [打包与审核式发布](active/contracts/packaging.md)
- 工作台：[Autocode 使用指南](../app/autocode/README.md) · [Markdown 渲染与导航](active/contracts/autocode-markdown.md) · [Mermaid 公共引擎与预览验证](active/decisions/autocode.diagram.md) · [工作台目录与验证入口](../docs/archive/tasks/Autocode目录与职责整理计划.md)
- 独立引擎：[状态机边界与使用入口](active/decisions/stateless.md) · [Autocode Stateless 适用性对照](../docs/topics/15-Stateless在Autocode中的适用性与对照.md) · [状态机上游测试](../docs/topics/stateless/04-上游测试与差异.md) · [数据流执行与所有权](active/decisions/dataflow.md) · [Dataflow 适用性与代码对照](../docs/topics/16-Dataflow在Autocode中的适用性与对照.md) · [数据流使用指南](../pkg/dataflow/README.md)

## 专题与评审资料

[工作台](../docs/topics/06-Autocode工作台设计与交接.md) · [扩展](../docs/topics/09-Autocode扩展设计.md) · [目标分层图](../docs/topics/11-App与Pkg分层图.md) · [Windows 通用打包规范](../docs/topics/13-Windows打包与清理规范.md)。专题含目标方案；实际依赖以构建声明为准。

## 来源与摘要（非现行合同）

- [摄取规则与摘要模板](schema/source-summary.md)：原件只读，事实与推断分开记录。
- [Zigui 最低版本声明](summaries/zigui-7ed288e.md) · [固定提交原件](sources/zigui/7ed288e/build.zig.zon)

## Wiki 维护

- [协作指引](../AGENTS.md) · [Wiki 维护协议](schema/AGENTS.md) · [页面元数据规范](schema/page-schema.md)
- [变更日志](log.md)只追加知识库变化；[健康巡检](schema/health-report.md)的逐轮报告单独保存在 `docs/archive/wiki-health/`。

## 历史记录（不作为待办）

- [产品验收记录](../docs/archive/product/10-进度记录.md) · [工具链评审](../docs/archive/product/07-Zig工具链升级与接口边界建议.md) · [复用评审](../docs/archive/product/08-Zigui与ZigDesk复用评审建议.md) · [日志项目](../docs/archive/product/12-Autocode日志系统改进.md)。
- 生态试运行已结项：[14 规划](../docs/archive/ecosystem/14-Zig应用生态统一规划设计.md) · [15 概要](../docs/archive/ecosystem/15-Zig应用生态统一概要设计.md) · [16 详细设计](../docs/archive/ecosystem/16-Zig应用生态统一详细设计.md) · [17 验收记录](../docs/archive/ecosystem/17-Zig应用生态统一实施任务列表.md)。编号和完成度独立于产品清单。
- 开发工具链已结项：[18 CLI 设计](../docs/archive/toolchain/18-Zig开发工具链统一与CLI易用性设计.md) · [19 实施与发布验收](../docs/archive/toolchain/19-Zig开发工具链实施任务列表.md)。

## 历史快照（非现行合同）

- [01-规划设计](archive/2026-12-14/01-规划设计.md) — `archive.zigui.01` (historical)
- [02-概要设计](archive/2026-12-14/02-概要设计.md) — `archive.zigui.02` (historical)
- [03-详细设计](archive/2026-12-14/03-详细设计.md) — `archive.zigui.03` (historical)
- [05-工程规范](archive/2026-12-14/05-工程规范.md) — `archive.zigui.05` (historical)

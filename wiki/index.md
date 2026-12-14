# Project Wiki Index

现行产品设计、工程规则和生态契约从这里进入。原版仅作历史依据。

## Zigui 现行设计与规范

| 原编号 | 现行页面 | 稳定 ID |
|---|---|---|
| 01 | [规划设计](active/zigui/plan.md) | `zigui.plan` |
| 02 | [概要设计](active/zigui/architecture.md) | `zigui.architecture` |
| 03 | [P0 详细设计](active/zigui/p0.md) | `zigui.p0` |
| 05 | [工程规范](active/zigui/engineering.md) | `zigui.engineering` |

[产品任务](../docs/04-实施任务列表.md)与[生态实施清单](../docs/17-Zig应用生态统一实施任务列表.md)分别记录验收，不以设计代替进度。

## Active

- [Ecosystem compatibility](active/compatibility.md) — framework repositories, tools and consumers.
- [Repository boundary ADR](active/decisions/architecture.keep-repositories.md) — why zigui and portico remain separate.
- [Runtime contracts](active/contracts/runtime.md) — shared expectations for Zig applications.
- [Application composition](active/contracts/application-composition.md) — optional framework composition without dependency cycles.

- [依赖图与禁止边](active/contracts/dependencies.md)
- [打包差异与保护范围](active/contracts/packaging.md)
- [Autocode Markdown 渲染与导航](active/contracts/autocode-markdown.md)

## 文档盘点

- 01、02、03、05 只在上方现行页维护。原 02/03 的“未实现”只代表当时目标，不能用作当前实现结论。
- `docs/04` 为产品任务；06、09、12 为工作台、扩展、日志专题合同，按任务核对。07、08 是评审建议；11 为层次图，实际依赖看构建声明。
- `docs/10` 及其基础阶段分卷为历史证据；旧日期、基准和截图不能推出当前版本通过。
- `docs/13` 为 Windows 通用规范；14–16 为生态决策和设计，17 为逐项实施账本。设计中的未来态不能代替验收。

## 来源与摘要（非现行合同）

- [摄取规则与摘要模板](schema/source-summary.md)：原件只读，事实与推断分开记录。
- [Zigui 最低版本声明](summaries/zigui-7ed288e.md) · [固定提交原件](sources/zigui/7ed288e/build.zig.zon)

## Operating protocol

- [页面 front matter 规范](schema/page-schema.md)
- [每轮与每周健康巡检](schema/health-report.md)
- [AI maintenance protocol](schema/AGENTS.md)
- [Change log](log.md)

## 历史快照（非现行合同）

- [01-规划设计](archive/2026-12-14/01-规划设计.md) — `archive.zigui.01` (historical)
- [02-概要设计](archive/2026-12-14/02-概要设计.md) — `archive.zigui.02` (historical)
- [03-详细设计](archive/2026-12-14/03-详细设计.md) — `archive.zigui.03` (historical)
- [05-工程规范](archive/2026-12-14/05-工程规范.md) — `archive.zigui.05` (historical)

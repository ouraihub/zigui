# Zigui Wiki 健康报告 · 2026-12-14

同日两轮全量巡检，非跨周趋势。输入为 Zigui `7ed288ecf5f63a22a17945fb699347c9b2f8b854` 上的本地工作树。两轮均使用同一个本地 `zig-wiki report --format json --output <新路径>`，不带 `--diff`。第一轮取 W07 后的基线，第二轮新增[巡检说明](../../../../wiki/schema/health-report.md)，索引和日志同步更新。

| 指标 | [01 基线](01.json) | [02 复查](02.json) |
|---|---:|---:|
| Markdown 文件 | 21 | 22 |
| 退出码 | 0 | 0 |
| 断链 / 无效元数据 / 失效路径 | 0 / 0 / 0 | 0 / 0 / 0 |
| 孤儿页 / 替代关系冲突 | 0 / 0 | 0 / 0 |
| 缺少提交验证证据 | 8 | 8 |
| 建议 | 1 | 1 |

按类别、路径、原因、严重性和置信度分组比较，新增、消失及数量变化均为 0。未指定代码范围，`affected_pages` 和 `missing_docs` 为空不能证明所有代码变化都有文档。

## 需复核的内容

- 两轮都缺 `verified_by` 的页面：组合合同、打包合同、运行时合同、仓库边界 ADR、Zigui 规划、概要、P0 详细设计、工程规范。唯一建议是按页收集实际提交与测试证据。不要用工作树 HEAD 代填。
- **交叉链接**：第二轮 11 个活动页都被索引。按其他活动页正文内的相对 Markdown 链接统计，9 页有同级入链，另 2 页只有索引入链，不是孤儿。建议从[组合合同](../../../../wiki/active/contracts/application-composition.md)的退出语义链接到[运行时合同](../../../../wiki/active/contracts/runtime.md)，从[依赖禁止边](../../../../wiki/active/contracts/dependencies.md)链接到[仓库边界 ADR](../../../../wiki/active/decisions/architecture.keep-repositories.md)。未自动补链。
- **正文抽查**：组合合同和 ADR 都要求应用可选组合、框架互不强制依赖。[兼容矩阵](../../../../wiki/active/compatibility.md)与[打包合同](../../../../wiki/active/contracts/packaging.md)对 Portico 两个桌面目标的 WebView2 依赖一致。ADR 原因段把合仓增加构建成本写成确定结果，R05 复评则明确尚无合仓实测。建议评审时将前者标为风险假设；不据此改变仓库决策。结构化冲突为零不表示全部正文已核实。

## 原始报告 SHA-256

```text
6408db7eb03bcbcae4975237f6167e65f7fba0eaf73f7ab32d001663061cd9fa  01.json
f80157b1e08fa6f5089d4c423cbae191d65e73f816a54ca7f6be9defa48c319b  02.json
```

---
id: architecture.keep-repositories
kind: decision
status: active
owner: ecosystem
updated: 2026-12-14
code_refs:
  - build.zig
  - build.zig.zon
  - examples/ecosystem/build.zig
  - examples/ecosystem/build.zig.zon
  - examples/ecosystem/src/seats.zig
contract_refs:
  - docs/archive/ecosystem/14-Zig应用生态统一规划设计.md
verified_by:
  - 34f1a6cb1448b0ae97846a6bf74d3146a103be7c
supersedes: []
---

# Keep zigui and portico as separate repositories

## Decision — approved (E05)

批准依据：[生态规划 §7](../../../docs/archive/ecosystem/14-Zig应用生态统一规划设计.md#7-已批准决策与下一步边界)和[实际模块边界](../contracts/dependencies.md)。不批准物理合仓、重命名或引入对方作为必需依赖。

Do not physically merge the zigui and portico repositories now. Build an ecosystem through explicit optional dependencies, application composition roots, shared tool contracts and independent consumers.

## Reasons

- zigui owns native UI, text, rendering and desktop infrastructure.
- portico owns HTTP, server, configuration, DI, SQL and WebView hosting.
- Their lifecycle, threading, platform and release boundaries differ.
- Existing consumers validate each framework independently.
- A physical merge could enlarge builds and encourage unnecessary shared code. This is a risk hypothesis, not a measured result.

## Composition pilot (R03)

The Zigui counter renderer produced a 320×160 PNG from the Zigui root. From the Portico root, `zig build` compiled `hello` and `users` and `zig build test-users --summary all` passed 27 tests. Each control uses its own framework's build graph.

The [combined seat counter](../../../examples/ecosystem/README.md) imports both public modules in its application build. With a fresh local cache, its test step passed all four cases: UI click and HTTP read, HTTP POST and UI refresh, listener shutdown, and capacity failure with recovery. The combined executable also compiled and installed to a temporary prefix. The comparison of release processes and maintenance costs is tracked separately in the [implementation list](../../../docs/archive/ecosystem/17-Zig应用生态统一实施任务列表.md#p4试运行与迁移决策).

## Repository review (R05)

**验证范围**：`34f1a6c` 收录[独立构建与组合测试](../../../docs/archive/ecosystem/17-Zig应用生态统一实施任务列表.md#2026-12-14--e10--e11--r03--独立构建与组合试运行验收)及[边界复评](../../../docs/archive/ecosystem/17-Zig应用生态统一实施任务列表.md#2026-12-14--r05--仓库边界复评)。核对两个框架的包清单及[组合示例清单](../../../examples/ecosystem/build.zig.zon)，证据支持独立消费，不是合仓性能对照。

**维持 Zigui、Portico 独立仓库和独立发布。** 两个框架通过公开模块供应用选用。三个发布与文档工具继续独立维护，通过清单和报告交接。

| 复评项 | 实测证据与影响 |
|---|---|
| 共享代码 | R03 的窗口与 HTTP 共用一个 `Seats` 服务，业务规则由组合应用持有。两个框架根清单各自声明依赖，组合示例单独声明两个本地包路径。跨仓协调集中在组合消费者的兼容版本。 |
| 构建 | R03 分别验证了 Zigui 独立快照、Portico 独立构建以及组合示例的 4 项测试。组合示例还使用独立本地缓存构建并安装。已有证据支持独立消费和组合构建，合仓后的构建成本尚无实测。 |
| 发布 | R04 六组冷构建对照覆盖不同目标的产物、验收和清理边界。桌面 Workbench 的私有 Zig 工具链、前端、双构建及旧产物迁移仍需要目标自己的编排。正式入口保持 BAT，CLI 预检可独立复用。 |
| 治理 | 两仓各自负责版本、回滚和消费者兼容性。组合验收需要协调版本，兼容矩阵和固定范围报告可以记录这项成本。源码合并还需要明确发布权、CI 责任与回滚边界，这些收益和成本尚未量化。 |

依据见 [组合契约](../contracts/application-composition.md)、[打包入口评估](../../../docs/archive/ecosystem/17-Zig应用生态统一实施任务列表.md#2026-12-14--r04--打包入口评估)和[兼容矩阵](../compatibility.md)。

## Revisit condition

出现反复跨仓同步的真实消费需求时，记录受影响的消费者、重复变更和版本协调成本。用相同工作负载对比候选结构的独立构建、组合构建、发布与回滚，检查公开模块、包版本及平台边界。只有证据表明综合维护、构建和发布成本下降，且独立消费仍可验证时，才提请单独决定是否合仓。

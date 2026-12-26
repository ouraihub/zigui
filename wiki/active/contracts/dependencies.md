---
id: contracts.dependencies
kind: contract
status: active
owner: ecosystem
updated: 2026-12-25
code_refs:
  - build.zig
  - tools/build_stateless.zig
  - tools/build_dataflow.zig
  - pkg/dataflow/src/root.zig
  - pkg/stateless/src/root.zig
  - tools/build_support.zig
  - pkg/ui/src/root.zig
  - tools/build_autocode.zig
  - tools/build_agent_tests.zig
  - examples/diagram/build.zig
  - examples/diagram/build.zig.zon
contract_refs:
  - docs/archive/ecosystem/15-Zig应用生态统一概要设计.md
  - wiki/active/decisions/autocode.diagram.md
verified_by:
  - 7f589cac6829ad3a03bce5f3c71a9450b44ab819
  - 9526abf0fb56a4a75b060f6ef66c84f8b279c567
  - 338e47c3174ef06d8f0e3ba0ffffc4a54b0c226f
  - f80ada894a442b8cff83dbd1dc6a251b6dcb26e8
  - 7ed288ecf5f63a22a17945fb699347c9b2f8b854
supersedes: []
---

# 框架模块依赖

箭头从导入者到被导入者。仅画公共模块关键直接边，不把产品内部模块或测试依赖算进运行时。版本见[矩阵](../compatibility.md)。

```mermaid
flowchart LR
  zigui_model_services_view --> zigui_ui
  zigui_package_install_view --> zigui_ui
  zigui_ui --> zigui_base
  zigui_ui --> zigui_svg
  zigui_net --> zigui_base
  zigui_package_install --> zigui_proc
  zigui_db --> sqlite_c
  zigui_markdown
  zigui_text
  zigui_toml
  zigui_stateless
  zigui_dataflow
  portico --> app
  app --> server
  app --> middleware
  app --> config
  server --> router
  server --> di
  di --> log
  middleware --> extract
  router --> extract
  router --> base
  extract --> response
  response --> core
  portico_sql --> myzql
  portico_sql --> log
  portico_sql --> core
  portico_desktop
```

[状态机](../decisions/stateless.md)与[数据流](../decisions/dataflow.md)是独立引擎，仅依赖 Zig 标准库。Autocode 的会话、调试、语言服务和嵌入式构建审批使用状态机；进程事件 A/B 后保留原生有界 FIFO，未将 Dataflow 强行用于性能不占优的热路径。`zigui_ui` 和 `zigui_base` 均不依赖它们。两种引擎由 Zig 消费端校验固定行为轨迹，无需另装参考运行时。

Portico `build.zig` 的 `portico` 门面还直接公开 base/router/di/middleware/extract/response/log/config/core/testing/server；`testing` 依赖 base。SQL 仅显式启用；SQLite 由调用方注入。desktop 按平台选 WebView2 / WebKitGTK，既不是 server 的依赖，也不是原生 UI 的依赖。

| 边界 | 禁止导入 | 替代方式 |
|---|---|---|
| Zigui 公共模块 | Portico、Autocode、发布工具 | 产品组合根注入服务 |
| Portico 公共模块 | Zigui、示例、发布工具 | 应用注册路由和协议 |
| UI、HTTP 处理器 | 对方可变状态、对方资源句柄 | 请求值、意图和带代次的结果 |
| 领域合同 | Win32、SQL 驱动、WebView | 适配器管理 I/O 与生命周期 |

[流程图联调](../decisions/autocode.diagram.md)只增加应用边 `autocode_shell → zig_kit_diagram`。组合根通过 Zig 包依赖关闭 `design`，不接入 NanoUI。根清单和 `zigui_ui`、`zigui_markdown` 的依赖不变。

调整任一 `addImport` 时同时核对[仓库边界决策](../decisions/architecture.keep-repositories.md)、[组合边界](application-composition.md)和独立消费者构建，不据同名类型抽公共包。

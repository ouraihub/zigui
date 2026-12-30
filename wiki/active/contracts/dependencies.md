---
id: contracts.dependencies
kind: contract
status: active
owner: ecosystem
updated: 2026-12-30
code_refs:
  - build.zig
  - tools/build_stateless.zig
  - tools/build_dataflow.zig
  - pkg/dataflow/src/root.zig
  - pkg/stateless/src/root.zig
  - pkg/diagram/src/root.zig
  - pkg/model_provider/src/root.zig
  - pkg/ai/src/root.zig
  - pkg/agent/src/root.zig
  - pkg/net/src/platform/windows/winhttp_api.zig
  - pkg/math/src/ # 公式子集的解析、度量契约与容量测试
  - pkg/note/src/ # 无界面文档、字节选区与 Markdown 编辑计划
  - examples/headless/ # 无窗口消费者清单、装配、完成通知与几何示例
  - tools/build_support.zig
  - pkg/ui/src/root.zig
  - tools/build_autocode.zig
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
  zigui_agent --> zigui_ai
  zigui_ai --> zigui_net
  zigui_ai --> zigui_base
  zigui_model_provider --> zigui_base
  zigui_model_provider --> zigui_net
  zigui_model_provider --> zigui_secrets
  zigui_net -->|Windows| winhttp
  zigui_secrets -->|Windows| crypt32
  zigui_package_install --> zigui_proc
  zigui_db --> sqlite_c
  zigui_markdown
  zigui_text
  zigui_toml
  zigui_stateless
  zigui_dataflow
  autocode_shell --> zigui_diagram
  zigui_math
  zigui_note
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

[状态机](../decisions/stateless.md)与[数据流](../decisions/dataflow.md)是独立引擎，仅依赖 Zig 标准库。构建注册不代表 UI、基础包或工作台链接了它们。两种引擎均由 Zig 消费端校验固定的行为轨迹，无需另装参考运行时。

Portico `build.zig` 的 `portico` 门面还直接公开 base/router/di/middleware/extract/response/log/config/core/testing/server；`testing` 依赖 base。SQL 仅显式启用；SQLite 由调用方注入。desktop 按平台选 WebView2 / WebKitGTK，既不是 server 的依赖，也不是原生 UI 的依赖。

| 边界 | 禁止导入 | 替代方式 |
|---|---|---|
| Zigui 公共模块 | Portico、Autocode、发布工具 | 产品组合根注入服务 |
| Portico 公共模块 | Zigui、示例、发布工具 | 应用注册路由和协议 |
| UI、HTTP 处理器 | 对方可变状态、对方资源句柄 | 请求值、意图和带代次的结果 |
| 领域合同 | Win32、SQL 驱动、WebView | 适配器管理 I/O 与生命周期 |

[独立流程图](../decisions/autocode.diagram.md) `zigui_diagram` 仅依赖标准库，返回借用的图结构和数值几何；不导入工作台、UI 或 Zig Kit。`examples/headless` 中 `zig build diagram math` 可分别运行两个独立程序。

[图文组合](../../../examples/headless/scene.zig)仅在消费端同时导入图表与公式，两个包不相互依赖。在 `examples/headless` 执行 `zig build scene test`：先按固定度量排版公式，再用结果调整处理节点并布线。解析 arena 离开函数即释放，宿主仅在成功后读取自持的几何、有效路径点和字形操作。测试检查重复布局、长公式重排、错误清理及状态机示例；不代表真实字体或视频渲染已验证。

`zigui_math` 仅依赖 Zig 标准库，提供公式子集排版而非通用数值运算。宿主传入同一调用内稳定的字形度量 `Measure`、上下文和输出 `Layout`；成功后 `operations()` 借用其字形与笔画，不保留输入指针。错误清空计数和几何；回退原文、字体、缓存和绘制归宿主。限制为 UTF-8 源 4096 字节、32 层和 1024 个操作（含笔画）。`zig build test-math` 与[包外示例](../../../examples/headless/formula.zig)验证边界及固定度量。本次只新增独立模块，未替换工作台或其他应用的公式入口。

`zigui_note` 仅依赖标准库。候选源自 Zig Kit `37c1dfe9` 的 `src/note`。`Document` 复制 UTF-8 原文，`text()` 借用到下一次内容变更或销毁；宿主重开同一 ID 时更新 generation。提交时核对文档身份、revision 和有方向的字节选区，不允许光标切开 UTF-8 或 CRLF。表格、公式等计划由宿主按捕获的 `Target` 一次性提交。文件、IME、保存状态和窗口都不属于此包。`zig build test-note` 验证事务；[包外测试](../../../examples/headless/note.zig)用 `zig build note`。本阶段不更换 Rope、Markdown 解析器或 Desk/Ink 的生产依赖。

工作台组合根直接把同一 `zigui_diagram` 模块传给 Shell；Shell 不是对外导出的模块。根清单和 `zigui_ui`、`zigui_markdown` 的依赖不变。

[凭据保护与写锁](runtime.md)按需装配：`zigui_secrets` 不依赖 UI、数据库或模型目录；使用 `zigui_base.file_lock` 不会引入凭据库。DPAPI 的编码、授权和业务错误映射留在消费端。

[智能体运行时](../decisions/agent.dispatch.md)只导入 `zigui_ai`。单次 SDK 不依赖运行时；工具注册、资源权限和持久化由宿主提供，不依赖工作台或模型目录。

调整任一 `addImport` 时同时核对[仓库边界决策](../decisions/architecture.keep-repositories.md)、[组合边界](application-composition.md)和独立消费者构建，不据同名类型抽公共包。

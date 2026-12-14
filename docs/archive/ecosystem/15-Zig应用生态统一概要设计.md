# Zig 应用生态统一概要设计

> **已结项 · 概要设计基线。** 本文记录试运行时的架构方案。现行边界见[组合契约](../../../wiki/active/contracts/application-composition.md)和[依赖图](../../../wiki/active/contracts/dependencies.md)。原设计：[规划](14-Zig应用生态统一规划设计.md) · [详细设计](16-Zig应用生态统一详细设计.md)。

## 1. 目标架构

保留两个独立框架仓库，通过可选依赖和应用组合根形成生态：

```text
zigui
├── zigui_base       基础类型、日志、任务、取消
├── zigui_ui         原生 UI、布局、渲染、文字、平台
├── zigui_text       rope、buffer、编辑历史
├── zigui_markdown   文档解析
├── zigui_proc       子进程、管道、PTY
├── zigui_net        HTTP/SSE 客户端
└── zigui_*          editor/syntax/lsp/term/vcs 等可选能力

portico
├── portico_core     基础请求/响应/错误/分页契约
├── portico_http     路由、提取、响应、服务器
├── portico_di       编译期 Bean 图
├── portico_config   ZON/环境/命令行配置
├── portico_log      结构化日志
├── portico_sql      SQLite/MySQL/MSSQL 适配
└── portico_desktop  WebView2/WebKit 宿主
```

命名是逻辑职责，不要求现在重命名已有模块。第一阶段使用现有模块名，只有公开 ABI 或依赖需要时才迁移名称。

## 2. 依赖图

```mermaid
flowchart TB
  zigui_base --> zigui_ui
  zigui_base --> zigui_proc
  zigui_base --> zigui_net
  zigui_base --> zigui_text
  zigui_text --> zigui_markdown
  zigui_proc --> zigui_lsp
  zigui_proc --> zigui_term
  zigui_proc --> zigui_vcs
  zigui_ui --> zigui_components
  portico_core --> portico_http
  portico_core --> portico_config
  portico_core --> portico_log
  portico_http --> portico_di
  portico_http --> portico_sql
  portico_http --> portico_desktop
  app_root --> zigui_components
  app_root --> portico_http
  app_root --> portico_desktop
```

约束：

- `zigui_*` 不导入 `portico_*`；`portico_*` 不导入 `zigui_*`。
- 需要同时使用时，由应用根导入两个框架，并在 `app/adapters` 或项目自身模块中连接。
- UI 事件不能直接成为 HTTP 请求；HTTP handler 不能直接持有 UI 状态。
- 文件、窗口、数据库、服务器和 WebView 的所有权分别由宿主组合根管理。

## 3. Spring 对应关系

| Spring 概念 | Zig 设计对应 | 差异 |
|---|---|---|
| Core/Beans | `zigui_base`、`portico_di` | 编译期类型图，无运行时反射 |
| Web MVC | `portico_http` | 编译期路由和提取器 |
| Data | `portico_sql`、应用 DAO | 数据库作为可选模块，不是核心必选依赖 |
| Config | `portico_config`、项目配置 | 类型和来源显式，失败返回错误 |
| UI | `zigui_ui`、`zigui_components` | 立即模式原生 UI，不是服务端模板 |
| Starter | `examples/` 或项目自己的 `app` 装配模块 | 不进入公共包依赖闭包 |
| Actuator | 应用自己的诊断/日志页面 | 不在框架核心隐式启用 |

## 4. 应用类型

### 4.1 原生桌面应用

```text
main.zig
  └── app/root.zig
      ├── zigui_ui / zigui_components
      ├── portico_http（可选）
      ├── portico_desktop（可选）
      ├── domain/
      ├── application/
      └── adapters/
```

UI 只产生 `Intent`；应用层执行保存、请求、启动进程；结果带请求代次返回 UI。

### 4.2 HTTP/SSR 应用

```text
main.zig
  └── app.zig
      ├── portico_http
      ├── portico_config
      ├── portico_log
      ├── domain/
      ├── service/
      └── dao/
```

不引入 `zigui`。前端资源是独立构建输入，嵌入资源归应用所有。

### 4.3 桌面 + HTTP 应用

`portico_desktop` 提供宿主能力；页面通过固定 Bridge 和本地路由通信。若需要原生 UI，额外导入 `zigui_ui`，两个运行时仍通过应用层契约连接。

## 5. 发布 CLI 位置

## 5.1 面向 AI 的提交与发布交接

`zig-release plan` 是代码变更事实的生产者，`zig-wiki report` 是文档影响分析器，`zig-publish` 是构建验收器。三者通过 `.zig-release/plan.json` 交接，不互相读取未声明的内部状态。

```text
zig-release plan
  -> .zig-release/plan.json
  -> zig-wiki report --release-plan .zig-release/plan.json
  -> AI 更新 active 文档并运行 zig-wiki check
  -> zig-publish build/verify
  -> zig-release finalize .zig-release/plan.json
```

`plan.json` 固定 `base_ref` 和 `code_head`，Wiki 只分析这段代码 diff；后续文档修改不会反过来触发同一次 release 的代码影响分析。plan 必须包含仓库、版本、tag、提交列表、变更路径、提交 trailers 和发布预览。

提交缺少 `Affected`、`Verification` 或 `Docs-Impact` 时，`zig-release plan` 标记为 `incomplete`；它可以输出预览，但 `finalize` 默认拒绝。AI 不能根据 subject 猜测 `contract` 或把未执行的验证补成事实。

新增独立仓库/包 `zig-publish`，不塞进 `zigui` 或 `portico` 核心。它提供：

```text
zig-publish
├── config.zig       解析 zig-publish.json
├── discover.zig     工具链和项目目标发现
├── build.zig        调用 Zig/Cargo/Node/Bun 等构建命令
├── verify.zig       产物、架构、hash、许可证和清单检查
├── clean.zig        none/light/full 清理及重解析点保护
├── install.zig      临时文件、原子替换和用户数据保护
├── git.zig          可选版本/提交信息读取；不默认 push
└── cli.zig          子命令解析
```

项目只保留：

```text
zig-publish.json
scripts/build-app.bat     # 薄包装：调用 zig-publish
scripts/clean.bat         # 薄包装：调用 zig-publish clean
```

`zig-release` 继续专注版本、CHANGELOG、tag 和 push；`zig-publish` 专注构建、打包、清理和验收。两者可被同一项目分别接入。

## 6. 文档同步架构

```text
wiki/
├── schema/
│   ├── AGENTS.md          AI 操作协议
│   ├── page-schema.md     页面元数据和状态
│   └── change-schema.md   代码-文档变更记录格式
├── active/
│   ├── index.md
│   ├── architecture.md
│   ├── packaging.md
│   ├── decisions/
│   └── contracts/
├── archive/
│   └── YYYY-MM/<slug>.md
├── sources/
│   └── immutable external/project inputs
├── log.md
└── index.md
```

`active` 只保存当前有效合同；`archive` 保存被替代页面；`sources` 不由同步流程改写。

同步入口不是“扫描所有文档”，而是根据 Git diff 计算影响面：

```text
git diff --name-status
  -> path ownership map
  -> changed package/symbol/build target
  -> docs code_refs / contract_refs
  -> stale report
  -> AI review/update/archive proposal
```

工具负责事实检查；AI 负责总结、交叉引用、冲突解释；人负责批准架构变更和归档。

## 7. 三类文档

| 类型 | 内容 | 更新规则 |
|---|---|---|
| 规划 | 目标、阶段、取舍、非目标 | 重大方向变化时更新，旧版本归档 |
| 概要/详细合同 | 模块、接口、命令、验收 | 代码契约变化前后同步，必须有 `code_refs` |
| 进度日志 | 日期、提交、命令、结果、阻塞 | 追加，不改写历史条目 |

## 8. 兼容矩阵

`wiki/active/compatibility.md` 维护：

| 组件 | Zig | Node | pnpm | Windows | Linux | 当前消费者 |
|---|---|---|---|---|---|---|
| zigui | 0.17.1 | 按应用 | 按应用 | x64 | 计划 | Autocode、zig-desk |
| portico | 0.17.1 | 24 | 12.29.0（前端示例） | x64/WebView2 | x64/WebKitGTK | Query、Workbench、examples |
| zig-release | 见自身 manifest | 无 | 无 |/Linux/macOS |/Linux/macOS | 发布流程 |
| zig-publish | 0.17.1 | 可选 | 可选 | x64 | 计划 | 所有 Zig 应用 |

## 9. 验收入口

- `zig-publish check`：配置、工具链、路径、清理清单。
- `zig-publish build`：构建、冒烟、安装、验证、清理。
- `zig-publish clean --mode light/full`：独立清理。
- `zig-wiki check`：文档引用、状态、代码路径和归档规则。
- `zig-wiki impact --diff <base>..<head>`：输出受影响文档和过时合同。
- `zig-wiki report --diff <base>..<head>`：汇总当前文档健康、代码变更影响、陈旧合同、冲突、孤儿页和待人工确认项，输出报告但不修改文档。

第一阶段这些命令可以由现有 BAT 和临时检查脚本模拟，不要求立即实现 CLI。

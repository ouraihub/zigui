# Zig 应用生态统一规划设计

> 状态：已批准规划，尚未实施。批准决策：保持 `zigui` 与 `portico` 独立仓库；先建立可选组合和统一工具契约；采用渐进式 LLM Wiki；`zig-release` 保持版本发布职责，新增独立 `zig-publish` / `zig-wiki` 方向。
> 本文先解决「是否合并、如何分层、怎样保持文档同步」三个决策问题；具体接口见[概要设计](15-Zig应用生态统一概要设计.md)，实现合同见[详细设计](16-Zig应用生态统一详细设计.md)，执行顺序见[任务列表](17-Zig应用生态统一实施任务列表.md)。

## 1. 背景与目标

当前维护三个相关但职责不同的项目：

| 项目 | 当前定位 | 主要能力 |
|---|---|---|
| `zigui` | 原生桌面 UI 与工作台基础设施 | UI、布局、渲染、文字、编辑器、Markdown、进程、终端、LSP、VCS |
| `portico` | HTTP、服务端与 WebView 桌面宿主框架 | 路由、提取、响应、DI、配置、日志、SQL、WebView2/WebKitGTK |
| `zig-release` | 发布元数据工具 | 版本、变更日志、Git tag、提交和推送 |

目标不是把所有代码塞进一个大仓库，而是形成可复用的 Zig 应用生态：

1. 业务无关能力可以独立依赖、独立测试、独立发布。
2. 组件和应用可以组合基础能力，但不能把业务状态反向带入基础包。
3. `zigui` 与 `portico` 的能力可以在同一应用中可选组合，不产生强制依赖环。
4. 每个项目的打包、清理、验收和发布规则由统一 CLI/规范复用，不再复制 BAT/PowerShell 逻辑。
5. 代码变化能够显式触发文档核对；过时设计进入 Git 可追溯的归档区，不继续堆在活动文档目录。

## 2. 核心判断

### 2.1 不建议现在直接物理合并两个仓库

建议先做**分层和契约统一**，再决定是否合并 Git 仓库。理由：

- `zigui` 的核心是原生 UI/文本/渲染，`portico` 的核心是 HTTP/服务端/配置/DI；两者当前没有共同的运行时必需依赖。
- 直接合并会扩大每次构建、缓存、测试和发布范围，破坏两个项目目前可独立消费的价值。
- UI 框架与 Web 框架的生命周期、线程模型、平台适配和错误边界不同。强行抽一个“大基础层”容易形成 `common` 包和隐式全局状态。
- 两个仓库已经有真实消费者：`zigui` 的 Autocode、zig-desk；`portico` 的 Query App、Workbench 和多个示例。先保持消费者不变，才能用迁移结果判断抽象是否真实。

**结论：先合并治理，不合并代码；先做可选组合，不做互相依赖。**

### 2.2 目标形态：一个生态、多个仓库/包

短期保留：

```text
zigui       # UI 与原生桌面能力
portico     # HTTP、服务端和 WebView 宿主
zig-release # 版本与 Git 发布
zig-publish  # 后续新增：构建、打包、清理、产物验收
```

中期可以建立一个轻量的 `zig-ecosystem` 组织或元仓库，只保存：

- 包目录和兼容矩阵。
- 示例应用与跨项目集成测试。
- 统一工具版本和发布规范。
- 文档索引与决策记录。

它不复制 `zigui` 或 `portico` 的源码，也不成为运行时大总包。

## 3. 参考 Spring 的正确方式

借鉴 Spring 的是**分层、约定、可选模块和应用组合**，不是复制 Spring 的运行时容器。

适合 Zig 的原则：

- 基础包不拥有应用状态。
- 依赖由 `build.zig` 显式声明，而不是运行时扫描。
- 配置是显式类型；组合根负责注入实现。
- 组件通过窄契约输出意图或服务接口，不直接访问数据库和窗口。
- Starter/示例只负责装配，不改变底层包的边界。
- 每个可选能力都可以单独编译；未启用的平台不进入依赖图。

不建议复制的部分：

- 全局 Bean 容器和运行时反射。
- 以注解隐藏路由、事务、线程和所有权。
- 一个核心包依赖所有数据库、WebView、UI 和云服务。
- 通过统一 `common` 类型解决所有项目差异。

## 3.1 面向大模型的提交协议

提交消息不是只给人看的历史摘要，也是 `zig-release plan` 和 `zig-wiki report` 的结构化输入。所有三个框架和后续工具仓库统一使用 Conventional Commits 形状：

```text
<type>(<scope>)<!>: <imperative subject>

why: <为什么改>
what: <用户/消费者观察到什么>
contract: <接口、配置、数据或发布合同变化；没有则写 none>

Change-Class: api|behavior|internal|build|docs|security|test
Docs-Impact: none|review|update
Release-Note: yes|no
Affected: <path-or-module>
Verification: <command-or-test>
```

规则：

- `type` 只用 `feat`、`fix`、`docs`、`refactor`、`perf`、`build`、`test`、`ci`、`chore`、`revert`；`scope` 使用稳定模块名，不用临时文件名。
- subject 使用英文机器可读前缀，正文可以中文；subject 不写实现流水账，不以句号结尾，尽量不超过 72 个字符。
- body 必须说明原因、可观察变化和合同影响；纯内部重排也写明 `Change-Class: internal`。
- `Docs-Impact` 不是 AI 猜测：`none` 只适用于确认没有当前合同影响，`review` 表示需要 `zig-wiki report` 判断，`update` 表示本提交包含对应文档变更。
- `Affected` 和 `Verification` 可重复出现；路径相对仓库根，命令写实际入口，不写未执行的命令。
- 破坏性变更同时使用 subject 的 `!` 和标准 trailer：`BREAKING CHANGE: <迁移要求>`。数据迁移、公开 API、配置、Bridge、发布产物和工具链变化默认按破坏性风险复核。
- 一个 commit 只表达一个变更目的。代码、测试、必要文档和构建注册属于同一目的时可同提交；无关格式化、缓存和发布产物不得混入。

示例：

```text
feat(router): reject duplicate route parameters

why: duplicate names made generated bindings ambiguous
what: invalid declarations fail at compile time with a stable diagnostic
contract: route declarations now reject repeated parameter names

Change-Class: api
Docs-Impact: update
Release-Note: yes
Affected: pkg/router/src/declaration.zig
Affected: tests/compile_errors/duplicate_route_param_rename.zig
Verification: zig build test-compile-errors
```

```text
build(release): unify Windows package cleanup

why: projects duplicated unsafe cache and artifact deletion
what: build-app.bat now supports none/light/full and preserves user data
contract: scripts/build-app.bat [none|light|full]

Change-Class: build
Docs-Impact: update
Release-Note: yes
Affected: scripts/build-app.bat
Affected: docs/13-Windows打包与清理规范.md
Verification: scripts\\build-app.bat
```

## 4. 两个诉求的总体路线

### A. 框架生态

```mermaid
flowchart LR
  foundation[可选基础契约] --> zigui[zigui 原生 UI 生态]
  foundation --> portico[portico HTTP/服务端生态]
  zigui --> desktop_apps[原生桌面应用]
  portico --> web_apps[HTTP/SSR 应用]
  zigui -. optional .-> portico_desktop[Portico WebView 宿主]
  portico -. optional .-> app_host[应用组合根]
  zigrelease[zig-release 版本工具] --> zigpublish[zig-publish 构建发布工具]
  zigpublish --> desktop_apps
  zigpublish --> web_apps
```

阶段：

1. **契约阶段**：固定工具链、错误、日志、Allocator/Io、平台能力和发布元数据约定。
2. **组合阶段**：建立一个同时消费 `zigui` 和 `portico` 的最小示例，但两者仍是可选依赖。
3. **工具阶段**：把现有脚本流程抽成 Zig CLI，项目只提供声明式配置。
4. **仓库阶段**：根据实际共享代码和构建耗时，再评估元仓库或物理合并。

### B. 代码与文档同步

采用 LLM Wiki 的三层模型，但把“代码”作为实现真相：

```text
sources/       # 原始资料与外部参考，只读，不由 AI 改写
active/        # 当前有效的规划、概要、详细设计、规范和决策
archive/       # 已替代文档，按日期/决策归档，不删除 Git 历史
schema/        # 给 AI 的目录、元数据、更新和验收规则
index.md       # 内容索引
log.md         # 变更流水
```

规则：

- 新需求先进入 `active` 的规划/决策，不直接修改旧历史叙述。
- 代码变化后，AI 先读取 `index.md`，再根据 `code_refs` 找受影响文档。
- 文档必须标明状态、适用范围、验证提交和代码引用。
- 被替代的文档移至 `archive/`，活动目录只保留当前合同。
- Git commit 是历史归档；`log.md` 只记录“发生了什么以及影响了哪些文档”，不复制代码 diff。
- 工具只检查链接、元数据、代码引用存在性、版本和状态；不让工具自动臆造架构结论。

## 5. 风险与控制

| 风险 | 证据/原因 | 控制措施 |
|---|---|---|
| 过早物理合并 | 两框架职责和消费者不同 | 先做可选组合示例和依赖闭包检查 |
| 形成大而全基础包 | “统一”容易落入 `common` | 每个公共能力必须有第二消费者和独立测试 |
| UI 与 HTTP 生命周期互相污染 | UI 帧、HTTP 连接、WebView 各自有线程/关闭语义 | 只通过应用组合根和明确适配器组合 |
| 发布 CLI 变成万能脚本 | 不同项目的产物/验收差异真实存在 | 通用引擎 + 声明式配置 + 项目自定义 hook |
| AI 文档覆盖最新实现 | 代码和文档同时被猜测性修改 | 代码优先、引用校验、人工确认矛盾、归档而非删除 |
| 历史文档堆积 | 当前文档与旧决策混杂 | `active/archive` 分区、索引、状态和 supersedes 字段 |
| 自动检查误报 | 生成代码、外部依赖、行号变化 | 只检查稳定路径/符号/版本，不绑定行号 |
| 工具升级破坏所有项目 | Zig/pnpm/WebView/Node 版本耦合 | 兼容矩阵、独立缓存、逐项目验收 |

## 6. 本阶段不做什么

- 不立即移动 `zigui`、`portico` 的源码。
- 不把 `portico_desktop` 改造成 `zigui_ui` 的包装层。
- 不把 `zig-release` 重命名为万能构建系统。
- 不让 AI 自动发布、自动推送或自动归档未经审阅的架构文档。
- 不承诺一次性实现完整 CommonMark、完整 Spring 能力或跨平台所有桌面功能。

## 7. 已批准决策与下一步边界

### 已批准

1. `zigui` 与 `portico` 暂不物理合并，保持独立仓库和独立发布。
2. 两个框架通过可选依赖和应用组合根复用；禁止互相导入和强制依赖环。
3. 统一打包能力独立为 `zig-publish` 方向；不把构建发布逻辑塞进 `zig-release`。
4. `zig-release` 继续负责版本、CHANGELOG、tag 和 push；不默认触发构建或推送。
5. 文档采用 `active/archive/schema/index/log` 的渐进式 LLM Wiki 结构，不立即移动全部历史文档。
6. 首版 CLI 先实现确定性检查、影响分析、清理和产物验证；不自动改架构、不自动删除历史、不自动 commit/push。

### 下一步实施边界

- 首先执行 `E01–E05` 事实盘点和 ADR，不改两个框架运行时 API。
- 然后执行 `E10–E13`，建立基础契约、兼容矩阵和最小组合示例。
- 再做 `P20–P24` 的 `zig-publish` 原型；先验证 `check`、`clean --dry-run`、产物和路径安全。
- 同步做 `W01–W03` 的文档协议、元数据、索引和追加日志；只迁移少量高价值活动文档作为试点。
- 只有 P25/P26 证明新 CLI 与现有 BAT 结果一致，才决定是否替换现有项目脚本。
- 只有 R05 证明物理合并能降低而不是增加维护、构建和发布成本，才重新评估仓库合并。

## 8. 成功标准

本规划阶段完成的可观察结果：

- 两个框架的能力地图、依赖边界和组合方式有可执行文档。
- 发布脚本的共同流程与项目差异被配置化描述。
- 文档有活动/归档边界，AI 有固定同步协议和检查入口。
- 下一阶段任务可以不依赖“先把两个仓库合并”才能开始。

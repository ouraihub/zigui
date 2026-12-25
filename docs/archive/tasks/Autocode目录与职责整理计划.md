# Autocode 目录与职责整理计划（已归档）

**状态：已完成。** A–K 已迁移并合入主干；本文保留迁移边界和当时的复验入口，现行目录与职责以 [Autocode 使用指南](../../../app/autocode/README.md) 和 [现行架构](../../../wiki/active/zigui/architecture.md#8-autocode-应用结构) 为准。

以下路径相对 `app/autocode/`。本文是历史实施记录，不是当前待办。新增代码遵循[工程规范](../../../wiki/active/zigui/engineering.md#autocode-文件归属含-ai-生成代码)。

[main.zig](../../../app/autocode/main.zig) 装配应用，[workbench.zig](../../../app/autocode/workbench.zig) 管理桌面生命周期。公开模块、配置格式及运行目录不因包内分层而改变。原有的项目线程仍负责串行扫描和监听，不把它替换成通用任务池。

## 迁移批次和验收入口

| 批次 | 状态归属与实现位置 | 复验命令（在 zigui 根目录） |
|---|---|---|
| A 终端 | [终端宿主](../../../app/autocode/host/terminal/terminal_host.zig) 协调窗口；[Windows 终端](../../../app/autocode/platform/windows/terminal/terminal.zig) 持有 ConPTY、VT 解析与启动环境。打包资源仍在平台根目录，崩溃日志见 J | `zig build test-autocode-terminal` |
| B1 项目任务 | [Worker](../../../app/autocode/project/worker/worker.zig) 调度扫描、搜索、预览及结果发布，文件监听留在 [Windows watcher](../../../app/autocode/project/platform/windows/watcher.zig) | `zig build test-autocode-search test-workbench` |
| B2 Git | [项目入口](../../../app/autocode/project/root.zig) 对外导出仓库能力；[状态](../../../app/autocode/project/git/panel.zig)、[历史](../../../app/autocode/project/git/history/history.zig)、[写事务](../../../app/autocode/project/git/write/transaction.zig) 分开维护。`worker/git_*` 仅协调任务 | `zig build test-autocode-version-control test-workbench` |
| C Markdown | 会话与文档共同使用 [Markdown 视图](../../../app/autocode/shell/editor/markdown/view.zig)，只提交交互意图。文件读取、图片和链接处理由[宿主](../../../app/autocode/host/editor/markdown_host.zig)执行 | `zig build test-autocode-shell test-autocode-agent-chat test-autocode-integration` |
| D1 设置 | [配置快照](../../../app/autocode/settings/root.zig) 组合 `config/`、`preferences/`、`registry/` 和 `persistence/`。以键位设置为例，页面发出请求，宿主接收，配置层按上下文合并，持久化层局部修改 JSONC | `zig build test-autocode-keymap test-autocode-logging` |
| D2 保存 | [编辑器](../../../app/autocode/host/editor/workspace_editor.zig) 继续持有草稿。[保存链](../../../app/autocode/host/editor/save/save.zig) 核对代次和版本，协调格式化与编码，不以旧结果替换新草稿 | `zig build test-autocode-integration test-autocode-startup-timing` |
| E 调试器 | [宿主](../../../app/autocode/host/debugger/host.zig) 持有会话槽，校验信任并投影显示；[协议](../../../app/autocode/features/debugger/protocol.zig) 解析 DAP；[Windows 工作线程](../../../app/autocode/platform/windows/debugger/session.zig) 运行本地适配器 | `zig build test-autocode-debugger test-autocode-integration` |
| F 设置视图 | [设置入口](../../../app/autocode/shell/settings/settings_page.zig) 持有草稿；导航、控件、页面和独立文档只提交变更意图 | `zig build test-autocode-shell test-autocode-keymap` |
| G 语言服务 | [控制器](../../../app/autocode/lsp/client/controller.zig) 在 UI 线程管理请求；[会话](../../../app/autocode/lsp/session/session.zig) 持有读写线程与队列 | `zig build test-workbench test-integration` |
| H 模型服务 | [持久化](../../../app/autocode/provider/storage/persistence.zig) 保留事务和版本检查；线路、模型修改与发现传输分开 | `zig build test-model-services test-autocode-backend` |
| I Agent | [轮次控制器](../../../app/autocode/host/agents/turn_controller.zig) 归宿主；事件、引擎、执行、协议适配和会话记录归 agents | `zig build test-agent-backends` |
| J Windows | [平台目录](../../../app/autocode/platform/windows/) 按构建、Git、图像、日志、窗口与系统服务拆分。资源脚本和图标位置不变 | `zig build test-autocode-embedded test-autocode-logging test-autocode-panic-log test-autocode-integration` |
| K 聊天 | [输入栏](../../../app/autocode/shell/chat/composer/bar.zig) 与[授权卡](../../../app/autocode/shell/chat/transcript/permission.zig) 只生成意图；历史、模型选择和消息渲染共享会话状态 | `zig build test-autocode-agent-chat test-autocode-shell` |

## 调试器执行边界

```mermaid
sequenceDiagram
    participant S as Shell
    participant H as 调试宿主
    participant W as Windows 工作线程
    participant D as DAP 协议
    S->>H: 启动意图
    H->>H: 验证工作区信任和选择
    H->>W: 准备启动计划
    W-->>H: 返回准备结果
    H->>H: 重新校验工作区和源文件
    H->>W: 允许启动或附加
    W->>D: 解析消息、更新协议状态
    D-->>W: 返回结果
    W-->>H: 发布快照、唤醒宿主
    H-->>S: 帧前投影状态和可显示数据
```

任一校验失败都不能继续启动。宿主和工作线程通过[会话值类型](../../../app/autocode/contracts/debugger_session.zig)共享状态、任务和适配器定义，界面负责本地化。停止时先请求取消并等待线程退出，再释放任务输入。附加模式断开不得终止用户已有的目标进程。

## 每批复验条件

- 一并迁移 `@import`、构建入口、测试注册和现行文档，不在旧路径保留转发文件。`zig build check` 检查布局和编译，`zig-wiki check` 检查现行引用。旧测试名称与覆盖场景应保留。
- 项目任务关注过期结果、监听刷新和草稿恢复；Git 写入只用临时仓库；设置检查取消与重新载入。会话和预览按 [Markdown 契约](../../../wiki/active/contracts/autocode-markdown.md) 复核代码块、锚点、公式、图表和链接权限。
- 调试器检查未信任项目拒绝准备、取消后不再启动任务、重复停止不延长断开期限。原生适配和协议不依赖 Shell、Workbench 或 UI。
- 窗口冒烟使用已创建的独立空目录：`zig build workbench -- --config-dir <已有目录> --hidden-smoke`。隐藏窗口使用终端夹具，不能代替 ConPTY、真实调试适配器、IME、UIA 或 GPU 实窗验收。

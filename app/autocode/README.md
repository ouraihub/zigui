# Autocode 工作台

Autocode 是基于 [zigui_ui](../../pkg/ui/README.md) 的 Windows 桌面应用。它把项目浏览、文本编辑、Git、终端、语言服务、调试和 Agent 会话放在同一个工作台中。这里是**应用源码**；想在自己的程序中使用按钮、编辑框或渲染能力，请从 `pkg/ui` 开始，不要导入 `Workbench`。

## 1. 从源码启动

使用 Zig **0.17.1**。以下命令在仓库根目录（含 `build.zig`）的 PowerShell 中执行，而不是在 `app/autocode/` 中执行。工具链要求见[工程规范](../../wiki/active/zigui/engineering.md)。

```powershell
zig version
zig build check
zig build workbench -- --new-window .
```

`zig build check` 只检查布局和编译，不运行产品测试。最后一条命令请求新窗口并打开当前项目。把 `.` 换成带引号的文件或目录路径即可打开其他目标。若希望交给已运行的同配置窗口，改用 `--reuse-window`；不要同时指定两种窗口策略。

**第一次改设置，建议先用单独的配置目录。** 下面的例子不需要交互窗口，适合检查应用能否完成启动和基本界面操作：

```powershell
$config = Join-Path $env:TEMP ("autocode-" + [guid]::NewGuid())
New-Item -ItemType Directory -Path $config | Out-Null
zig build workbench -- --config-dir $config --hidden-smoke
```

退出码为 `0` 表示冒烟通过。去掉 `--hidden-smoke`，换成 `--new-window .`，即可用同一份配置手动查看工作台。`--config-dir` 隔离的是应用配置，不是项目文件，也不是命令沙箱。**只在可信项目中启动外部工具**。隐藏冒烟不能代替真实终端、输入法、GPU 或外部 Agent 的实窗验收。

## 2. 按任务找入口

| 想做什么 | 从哪里开始 | 需要区分的状态 |
|---|---|---|
| 打开项目、查找文件、查看 Git 变更 | [项目模型](project/root.zig)、[工作区宿主](host/workspace/)、[Git 视图](shell/git/) | 项目工作线程发布扫描结果；界面只展示当前工作区的快照 |
| 编辑、保存或预览 Markdown | [编辑器宿主](host/editor/)、[编辑器视图](shell/editor/) | 输入草稿不等于磁盘内容；保存和格式化要核对文档版本 |
| 更改设置、快捷键或主题 | [设置界面](shell/settings/)、[设置宿主](host/settings/)、[配置入口](settings/root.zig) | 切换页面不等于保存；配置写入由宿主发起 |
| 配置模型、切换引擎、发送消息 | [模型服务](provider/root.zig)、[引擎](agents/)、[聊天界面](shell/chat/) | 模型服务提供模型和线路；Agent 引擎执行轮次。仅选择模型并不会启动引擎 |
| 排查补全、跳转或诊断 | [语言服务](lsp/)、[语言服务契约](contracts/language_service.zig) | 语法高亮与 LSP 独立；当前文档、服务器许可和启动状态都影响结果 |
| 运行终端、构建或调试 | [终端宿主](host/terminal/)、[任务宿主](host/tasks/)、[调试宿主](host/debugger/) | 宿主处理用户意图与信任判断；Windows 适配层负责原生进程和传输 |

## 3. 一帧里发生了什么

[main.zig](main.zig) 解析参数、装配服务和窗口；[workbench.zig](workbench.zig) 协调各宿主的帧钩子。[Shell](shell/root.zig) 用当前数据绘制界面，控件交互产生意图。下面以需要后台工作的操作为例，普通的本地选择无需启动任务。

```mermaid
sequenceDiagram
    participant H as Workbench 与宿主
    participant S as Shell 与控件
    participant W as 后台任务
    H->>S: beforeFrame 投影当前快照
    S->>S: 绘制并处理输入
    S-->>H: 提交用户意图
    H->>H: afterFrame 校验上下文与权限
    H->>W: 提交请求和必要的版本信息
    W-->>H: 返回结果并唤醒窗口
    H->>H: 后续帧核对目标是否仍有效
    H->>S: 应用有效结果并刷新视图
```

例如，用户刚发起格式化就继续输入，旧请求的结果不能覆盖新草稿。排查时先看 [保存链](host/editor/save/)，而不是在文本框里增加一次强制刷新。新功能需要后台计算时，可参考 [HostTasks](../../pkg/base/README.md)；项目扫描、语言服务等已有专用工作线程，不必再包一层线程池。

## 4. 沿调用链阅读源码

### 设置：为什么改了数值，却没有写入配置？

```mermaid
flowchart TD
    A[导航与设置页] --> B[共享字段控件]
    B --> C[页面产生变更请求]
    C --> D[设置宿主]
    D --> E[配置校验与持久化]
    E -->|成功| F[重新加载配置快照]
    F --> A
    E -->|失败| G[页面提示失败]
```

在 `shell/settings/` 中，`navigation/` 负责目录和搜索，`pages/` 放专题页，`controls/` 放可复用的字段表和数字编辑器，`documents/` 放独立的偏好和键位文档。`settings_page.zig` 组合页面，保存动作交给 `host/settings/`。配置文件的合并、注册和局部修改分别归 `settings/config/`、`registry/` 和 `persistence/`。

### Agent：一次发送如何变成消息和授权卡？

```mermaid
flowchart TD
    A[聊天输入栏] -->|发送意图| B[轮次宿主]
    B -->|准备本轮配置| C[轮次执行器]
    C --> D[Pi / OMP / DSH 适配器]
    D -->|统一事件| B
    B --> E[会话记录]
    E --> F[消息视图]
    F -->|待授权请求| G[授权卡]
    G -->|本轮允许一次或拒绝| B
```

- **输入和选择**：`shell/chat/composer/` 处理草稿与发送，`models/` 负责模型挑选，`sessions/` 管理侧栏、历史与标签。会话状态由 `conversation.zig` 持有。
- **执行和回传**：`host/agents/turn_controller.zig` 协调界面与轮次；`agents/engines/` 负责引擎发现与启动准备，`execution/` 管理进程，`adapters/` 解释各引擎的消息。
- **显示和回复**：`agents/transcript/` 把事件归入会话，`shell/chat/transcript/` 负责渲染。授权卡只返回带轮次和请求 ID 的决定，不直接执行工具。显示异常先查视图；引擎没收到回复则沿宿主和适配器排查。

### 语言服务、模型服务和平台代码

| 目录 | 维护边界 |
|---|---|
| [lsp/](lsp/) | `client/` 调度当前文档请求，`session/` 持有队列与收发线程，`protocol/` 处理消息帧、URI 和坐标，`document/` 解码文档结果，`server/` 处理本地许可与启动 |
| [provider/](provider/) | `inventory/` 定义数据和校验规则，`mutations/` 修改事务内的模型与线路，`storage/` 管理持久化和凭据，`discovery/` 负责模型发现与传输 |
| [platform/windows/](platform/windows/) | `window/` 管窗口路由与外观，`system/` 管链接和语音输入，`images/` 管原生图像解码，`logging/` 管崩溃日志和查看器辅助；`build/`、`git/`、`terminal/`、`debugger/` 分别适配本地工具 |

接口数据放在 [contracts/](contracts/)，不依赖窗口的应用用例放在 [features/](features/)。新增代码时，先确定谁持有状态、谁执行副作用，再确定目录。跨页面文案使用 [i18n](i18n/root.zig)，不要为获取翻译导入某个设置页。

## 5. 显式运行多 Agent 计划

普通聊天仍然只启动一轮。要让多个任务按依赖运行，先在使用**同一配置目录**的工作台中显式信任工作区，确认所需引擎和模型已配置。全局信任开关不代替这条目录授权。计划文件不会被自动读取。

例如，将下列内容保存为 `plan.json`。两项检查可以并行，汇总任务最后运行。前置结果按 `depends_on` 的顺序作为 JSON 行附加到提示词，仅传递助手正文，不传思考、工具预览和授权卡。

```json
{
  "concurrency": 2,
  "tasks": [
    { "id": "api", "backend": "pi", "prompt": "只读检查公开接口，列出变更风险。" },
    { "id": "tests", "backend": "dsh", "prompt": "只读检查测试覆盖，列出缺失场景。" },
    { "id": "review", "backend": "omp", "depends_on": ["api", "tests"], "prompt": "根据两项检查汇总风险，不执行工具。" }
  ]
}
```

```powershell
zig build workbench -- --workspace C:\work\demo --config-dir C:\Autocode\data --agent-plan C:\plans\plan.json --agent-result C:\plans\result.json
```

- 计划最多 1 MiB、1–32 项；并发数默认 1、最多 4。ID 只用英文字母、数字、`-`、`_`，最多 64 个字符。未知依赖、重复 ID 或依赖、环、未知字段都拒绝。单项合并前置正文后的提示不超过 128 KiB。
- `pi`、`omp`、`dsh` 使用当前配置的来源。无窗口模式拒绝收到的授权请求，不自动选择允许。**这不是沙箱**：引擎自身可能无须询问就执行工具；计划会调用模型、可能产生费用，前置结果可能发送到另一家服务。只运行已审阅的计划。写同一文件的任务必须串行。
- 结果的 `results` 数组按计划顺序列出 `id`、`backend`、`status`、`text`、`failure`。失败或超时会阻断依赖它的任务，独立任务继续；有失败时写出结果并以非零状态退出。输出路径必须不存在。撤销信任将停止执行，不发布结果。结果可能含项目内容，请保存在受控目录。

[设计与验收](../../docs/topics/14-Autocode状态机与数据流接入.md) · [会话状态机](agents/transcript/session.zig) · [事件管道](agents/pipeline/event_pipe.zig) · [依赖调度](agents/workflow/plan.zig) · [计划宿主](host/agents/plan_host.zig)

## 6. 改完后运行哪些检查？

| 修改范围 | 在仓库根目录执行 |
|---|---|
| 目录、导入、构建入口 | `zig build check` |
| 设置页与快捷键 | `zig build test-autocode-shell test-autocode-keymap` |
| 发送、授权、引擎协议和计划 | `zig build test-autocode-transcript test-autocode-agent-chat test-agent-backends test-autocode-agent-plan` |
| 调试与语言服务 | `zig build test-autocode-debugger test-autocode-lsp` |
| 全文搜索 | `zig build test-autocode-search`；[并行试验与基准](../../docs/topics/14-Autocode状态机与数据流接入.md#全文搜索保留串行默认路径)在独立分支 |
| 模型配置与发现 | `zig build test-model-services test-autocode-backend` |
| 工作台、LSP 与桌面装配 | `zig build test-workbench test-integration test-autocode-integration` |
| 构建任务与日志 | `zig build test-autocode-embedded test-autocode-logging test-autocode-panic-log` |

真实 ZLS 测试需要可用的 `zls.exe`。使用 `AUTOCODE_TEST_ZLS` 时请指定可信可执行文件的绝对路径；显式路径错误不会回退到 `PATH`。检查测试摘要中的跳过项，不能把编译成功当作真实进程验证。

进一步阅读：[工作台架构](../../wiki/active/zigui/architecture.md#8-autocode-应用结构) · [目录与验收入口](../../docs/archive/tasks/Autocode目录与职责整理计划.md) · [构建注册](../../tools/build_autocode.zig) · [参数解析](startup/startup_cli.zig)。

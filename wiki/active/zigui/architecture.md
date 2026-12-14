---
id: zigui.architecture
kind: overview
status: active
owner: zigui
updated: 2026-12-14
code_refs:
  - build.zig
  - tools/build_support.zig
  - tools/build_autocode.zig
  - app/autocode/workbench.zig
  - tests/model_services_view/root.zig
contract_refs:
  - wiki/active/contracts/dependencies.md
  - wiki/active/zigui/engineering.md
  - docs/06-Autocode工作台设计与交接.md
supersedes: [archive.zigui.02]
verified_by: []
---

# zigui 概要设计

> 本页说明模块归属与设计边界。验收进度见[产品任务](../../../docs/04-实施任务列表.md)，取舍见[规划设计 §5](plan.md#5-关键决策)，P0 接口与验证见[详细设计](p0.md)。

## 1. 仓库结构

| 位置 | 职责 |
|---|---|
| [build.zig](../../../build.zig)、[tools](../../../tools/) | 注册公共模块、产品组合、测试和发布检查 |
| `pkg/base`、`pkg/net`、`pkg/proc`、`pkg/db` | 任务、日志、网络、进程与持久化 |
| `pkg/text`、`pkg/markdown`、`pkg/toml` | 文本存储和格式解析 |
| `pkg/ui`、`pkg/svg`、`pkg/components` | UI、图形及独立导出的组合组件 |
| `pkg/wasm`、`pkg/ext_sdk`、`pkg/package_install` | 扩展执行、SDK 和包安装；产品准入由宿主管理 |
| [pkg/forma](../../../pkg/forma/README.md) | 无头建模引擎 |
| [app/autocode](../../../app/autocode/) | 工作台、宿主适配、业务规则及应用专用的语法、LSP、版本控制和终端能力 |
| `third_party`、`tests`、`examples` | 锁定的外部源码、验证入口和独立消费者 |
| `wiki/active`、`docs` | 现行设计与规范；产品任务、专题合同与验收记录 |

## 2. 包与依赖方向

[公共模块依赖图与禁止边](../contracts/dependencies.md)记录由构建声明核对的直接依赖。组合组件导入 UI，UI 导入基础包和 SVG；应用按需选择模块。不要按产品功能名推断存在同名公共包。

- `pkg/*` 不依赖 `app/`；`base` 只依赖 `std`。
- 文本、语法、LSP 和终端的模型层不依赖 `ui`。需要复用的视图放在独立的 `*_view`
  模块，依赖 `ui` 与对应模型。
- 依赖方向由 `build.zig` 的模块 imports 表达：模块只能 import 声明过的依赖。
- 公共包按能力分层，不按层号重排现有包路径。层级职责和准入见[工程规范 §4](engineering.md#4-模块化)。
- 平台代码只在 `platform/<os>/` 适配目录，按 `builtin.os.tag` 编译期选择。
- **升级影响边界：** 普通视图消费 `zigui_ui` 的逻辑坐标、输入和控件契约，原生句柄与 COM 留在平台实现。
  只有组合根或确需原生能力的宿主使用 `ui.platform`。`std.mem.Allocator`、`std.Io` 作为相应资源层的
  显式依赖注入，不另做转发封装；`std.Io` 不进入普通控件签名。
- 工具链及生成绑定的变化优先留在构建配置、包内或平台适配处，不以双版本 UI 或 `compat` 包提前兜底。
  详见[升级与接口边界评审](../../../docs/07-Zig工具链升级与接口边界建议.md)。
- **多消费者能力基线：** Zigui 以能支撑 Zig Desk 这类原生工作台为设计目标，以 Autocode 作为当前产品验证场景。
  暂缓的是 Zig Desk 的视图替换与接入验收，不是公共能力建设。新的公共接口不依赖 Autocode 的状态、文案、业务动作或存储。
  依据[公共 UI 验收基线](engineering.md#公共-ui-验收基线)随产品切片推进；不为尚无调用者的能力提前增加接口。

### 模型服务视图复用

完整模型服务页位于 `pkg/components/model_services_view`，对外模块名为 `zigui_model_services_view`，只依赖 `zigui_ui`。应用在 `build.zig` 引入该模块后，可直接使用 `Page`，也可单独使用线路表单、模型设置、已保存模型列表或候选挑选器。

宿主向 `Page.providers` 提供只读的 `catalog.Provider` 快照（不含密钥或密文），通过 `Page.options` 提供协议及请求预览规则。页面负责布局、草稿、筛选和确认；宿主在帧外消费 `Page.action`，完成保存、复制、检测或同步，更新快照及 `status`，再调用 `clearAction()`。异步任务须先复制需要保留的借用字符串。主页面不会直接访问数据库、凭据库或网络。

[独立宿主示例](../../../tests/model_services_view/root.zig)演示了整页注入数据、保存并重开线路协议、处理密钥操作和返回检测目录；可运行 `zig build test-model-services-view` 验证，不需要 Autocode。

## 3. UI 运行模型

```mermaid
flowchart LR
  E[输入 / 唤醒 / 定时] --> B["build: view(state, ctx)<br/>立即模式建树"]
  B --> L[layout<br/>两遍 flexbox]
  L --> I{本次有交互<br/>改了状态?}
  I -- 是，累计建树不足 3 次 --> B
  I -- 否 --> P[paint<br/>树 → Instance 数组]
  P --> R[Renderer]
  R --> G[D3D11]
  R --> C[CPU 光栅<br/>Tester / 截图 / 回退]
```

- **立即模式**：每个事件重跑 `view(state, ctx)`。应用状态是普通 struct，没有控件对象。
- **按 ID 保留状态**：节点 ID 由父 ID 与 key 哈希得出；悬停、按下、焦点、滚动、动画、文本框光标
  等控件状态存在以 ID 为键的 `StateStore`，连续两帧未出现的条目回收。
- **交互用上一帧布局判定**：命中测试读上一帧的矩形表。若本帧某交互改变了状态，在绘制前重建，
  画面不落后于状态；每帧共建树至多 3 次，达到上限仍有变化时记录调试事件。
- **不轮询**：只在输入、尺寸变化、唤醒、动画期间出帧，按显示器垂直同步节拍合并。
- **两个渲染器画同一份 `Instance` 数组**，像素差按产品任务 U09 核对。Tester 与实窗走同一个 `view`。

## 4. ui 包分层

| 层 | 模块 | 职责 |
|---|---|---|
| core | `types`、`context`、`frame`、`state`、`input` | 类型、建树、ID、控件状态、输入与交互 |
| layout | `layout` | measure（自下而上）、arrange（自上而下） |
| paint | `instance`、`paint`、`canvas` | 树转实例：圆角矩形、边框、阴影、字形、图片、线段、三角形 |
| render | `raster`、`png`、`d3d11` | CPU 光栅与 PNG；D3D11 |
| text | `text`（接口）、`fake_text`、`dwrite` | 字体、排版、换行、光标定位、字形光栅；图集 |
| platform | `platform/windows/*` | 窗口、消息、DPI、IME、剪贴板、光标、唤醒、节拍、UIA |
| widgets | `widgets.zig`、`controls.zig`、`containers.zig` 等 | 按钮、开关、滑块、文本框、滚动、虚拟列表、弹层、对话框、Toast、表格、图表 |
| testing | `tester` | 无窗口驱动、截图、差异图 |

文字系统通过 `TextSystem`（`ptr + vtable`）切换假文字系统与 DirectWrite。Windows 窗口在 D3D11 不可用时回退到 CPU 光栅。

## 5. 线程模型

- UI 线程：消息循环、建树、布局、绘制、提交 GPU。应用状态只在 UI 线程修改。
- 后台任务：`base.TaskPool` 执行，持有自己的输入快照与 `CancelToken`；结果写入有界 `Mailbox`，
  再调用 `Waker` 唤醒 UI 线程。UI 线程在建树前取出信箱，按任务代次丢弃过期结果。
- 子进程读写（Agent、LSP、终端）各有读线程，按帧解析后同样投递信箱。
- 禁止在 view 中做阻塞 I/O、联网或写库；帧 arena 中的数据不得交给后台线程。

## 6. 测试策略

| 层级 | 手段 |
|---|---|
| 单元 | 每个模块的 `test` 块；纯算法用随机操作序列做性质测试 |
| 离屏 UI | `Tester` + 假文字系统，确定性截图与交互断言，可在任何机器上重复 |
| 本机截图 | DirectWrite 实际字体，基线只在本机比对 |
| 渲染一致 | D3D11 离屏纹理回读对比 CPU 光栅（WARP 设备也跑） |
| 回环 | 本地 HTTP/SSE 服务、假 Agent 进程、ConPTY 跑 `cmd` |
| 模糊 | 协议解析器（SSE、JSONL、JSON-RPC、VT）用 `zig build test --fuzz` |
| 实窗人工 | IME、DPI、UIA、标题栏、拖放；列在任务列表单独勾选 |

## 7. 非 UI 能力

下表是职责设计。`syntax`、`lsp`、`term`、`vcs` 表示应用功能，不是可导入的独立 Zigui 包。

| 能力 | 对应 Rust 依赖 | 设计要点 |
|---|---|---|
| `base.log` | tracing | 结构化事件 `<module>.<object>.<action>`；span 与 trace_id 显式传递；宿主选择输出，Autocode 按日期与大小轮转 Trace 文本；字段白名单，禁止写密钥、正文、路径 |
| `base.task` | tokio | 固定大小线程池；`CancelToken`（原子标志 + 截止时间）；`Mailbox(T)` 有界队列；任务代次 |
| `net.http` | reqwest | 基于 `std.http.Client` 与 `std.crypto.tls`；流式读取、SSE 解析、取消关闭连接、超时、受控重定向（跨源剥离认证头）、代理；不支持 HTTP/2 |
| `proc` | std::process、tokio::process | 子进程与 stdin/stdout/stderr 管道；JSONL 帧读写；Job 对象保证子进程随父进程退出；ConPTY |
| `db` | sqlez、libsqlite3-sys | 编译 `sqlite3.c`；连接、预编译语句、绑定参数、事务、迁移版本表；单写线程 |
| `text` | sum_tree、rope、text | B+ 树摘要（sum_tree）、rope（按块存储 + 行/UTF-16 摘要）、锚点、编辑历史与撤销 |
| `markdown` | markdown | 纯解析模块，输出块和行内源范围；追加只重解析末尾，渲染和链接行为由调用方决定 |
| `syntax` | tree-sitter、language | 解析树增量更新、高亮查询、语言注册 |
| `lsp` | lsp | JSON-RPC 2.0 帧（Content-Length）、请求/通知/取消、能力协商 |
| `term` | alacritty_terminal | VT 解析状态机、网格与滚动缓冲、选择、宽字符 |
| `vcs` | git（调用命令行） | `git status --porcelain=v2 -z` 等输出解析、diff hunk 解析 |

## 8. autocode 应用结构

| 模块 | 职责 | 参考 crate |
|---|---|---|
| `shell` | 窗口、标题栏、活动栏、停靠区、面板、分屏、标签页、命令面板 | workspace、title_bar、command_palette、picker |
| `agents`、`host/agents`、`shell/chat` | 会话模型、Harness 接口、后端适配、事件归一化、宿主协调与对话面板 | agent_chat、agent_harness |
| `provider` | 模型服务、线路、密钥（DPAPI）、模型目录、检测与同步、启动投影 | model_provider |
| `project` | 工作区、文件树、文件监听（ReadDirectoryChangesW）、忽略规则 | project、worktree、fs |
| `shell/editor`、`host/editor` | 显示映射（换行、折叠、tab）、选区、多光标、编辑命令、渲染 | editor、multi_buffer |
| `settings` | settings.json 读取与合并、键位、主题 | settings、keymap、theme |
| `extensions`、`host/extensions`、`shell/extensions` | 清单校验、包生命周期、贡献目录与启用意图；不实现 LSP/DAP 协议 | extension、extension_host、extensions_ui |
| `shell/git`、`host/git`、`project` | Git 面板、行内标记 | git_ui |
| `shell/terminal`、`host/terminal` | 终端面板 | terminal_view |
| `zigui_markdown`、`shell/chat`、`shell/editor` | [Markdown 解析与渲染](../contracts/autocode-markdown.md)（对话消息、预览） | markdown |

应用状态按"文档/会话/面板"分对象持有，view 函数接收只读快照与意图回调结果；
副作用（启动进程、发请求、写库）由宿主对象在帧外执行。

`app/autocode/main.zig` 是组合入口；`workbench.zig` 在帧外协调后台结果和界面意图。
`shell/` 持有布局和交互状态，`settings/` 读取并合并配置，`project/` 管理文件快照、监听和预览，
`i18n/` 提供以消息键索引的中英文文案。模块通过 `build.zig` 声明依赖并只引用对方的 `root.zig` 入口。
应用级 Windows 适配放在 `platform/windows/`；仅服务项目模块的适配留在 `project/platform/windows/`。

**目录归属：先分执行边界，再按功能聚合。** 以下是主要入口；新增文件遵循[工程规范的归属表](engineering.md#autocode-文件归属含-ai-生成代码)，不预建空目录。

```text
app/autocode/
  main.zig                组合根：选择实现、注入资源、管理启动和关闭
  workbench.zig           工作台生命周期、帧调度；具体流程委托给宿主
  startup/                命令行、运行目录、启动计时与冒烟入口
  shell/<功能>/            页面、导航、布局和 UI 投影；由 shell/root.zig 装配
  host/<功能>/             窗口、任务与页面之间的协调，如 editor/、settings/、git/
  project/、settings/ 等   既有业务模块，分别持有项目、配置等状态和规则
  contracts/              前后端共用的命令、查询和只读数据契约
  features/<功能>/         领域规则、用例编排；按需使用 domain/、application/、adapters/
  platform/<os>/          应用级原生适配；功能私有的平台实现可留在该功能的适配层
  i18n/                   产品文案与语言映射
```

`shell/` 是表现层；它通过独立的项目与设置契约接收数据，不导入文件扫描、配置存储或服务商实现。`workbench.zig` 仍是桌面组合与帧生命周期协调入口。会话事件归约与 Codex 记录解析位于无 UI 的 `autocode_transcript` 模块。

模型服务使用 `contracts/model_services.zig` 与 `features/model_services/service.zig`：后端拥有配置和探测任务，执行保存、检测、同步和取消。`host/model_services/model_services_adapter.zig` 将用例结果投影给公共组件、回收帧借用数据并处理桌面剪贴板。JSON schema、DPAPI 和请求实现仍在 `provider/`。

**前后端契约的例子：删除线路。** 前端只展示入口、二次确认并提交意图。后端根据观察到的版本核对目标，再校验规则并事务提交；没有 UI 时仍不能删除最后一条线路。用 `test-autocode-shell`、`test-autocode-backend`、`test-autocode-integration` 分别验证表现层、无 UI 的模型服务用例和桌面装配。验收见[前后端分离](engineering.md#前后端分离通过用例契约交互)。

主题和语言独立于工作区状态。宿主把配置与系统外观解析成 `ui.Theme`，控件只消费语义样式令牌。
本地化文案用作显示文本和无障碍名称，不用作控件 ID；文件名、路径和文件内容不翻译。

扩展由 Autocode 宿主管理，不加入 `zigui_ui` 的依赖图。主题和图标由应用分别投影为语义颜色和本地素材；语言贡献交给语法/编辑器，语言服务器和调试适配器交给各自的协议消费者。进程所有权、信任与授权留在宿主，复用 `pkg/proc`；只在真实用例需要时补通用传输能力。详见[工作台设计 §11](../../../docs/06-Autocode工作台设计与交接.md#11-扩展支持)与[扩展设计](../../../docs/09-Autocode扩展设计.md)。

产品用例先于公共包补齐。`shell` 拥有界面状态，向后端提交意图；后端拥有业务规则及副作用。公共包只补
当前产品切片无法复用的通用能力，接口由实际消费者验证。工作台用例、Rust 源码入口和复用盘点见
[Autocode 工作台设计与交接](../../../docs/06-Autocode工作台设计与交接.md)。

[迁移前原版](../../archive/2026-12-14/02-概要设计.md)（历史资料）

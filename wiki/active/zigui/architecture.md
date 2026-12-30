---
id: zigui.architecture
kind: overview
status: active
owner: zigui
updated: 2026-12-30
code_refs:
  - build.zig
  - tools/build_support.zig
  - tools/build_autocode.zig
  - examples/ # 独立消费工程的新增和退出影响组合边界，示例不应改变根包依赖
  - app/autocode/main.zig
  - app/autocode/shell/root.zig
  - app/autocode/shell/root_test.zig
  - app/autocode/host/workspace/workspace_trust_test.zig
  - tests/proc/backend_peer.zig
  - app/autocode/agents/ # 事件、引擎发现、进程轮次、协议适配及会话记录
  - app/autocode/host/agents/ # 管理引擎、提交轮次、接收事件和恢复历史
  - pkg/model_provider/src/ # 供应商目录、模型和线路、存储与发现
  - app/autocode/shell/settings/ # 设置导航、字段控件、专题页与独立设置文档
  - app/autocode/shell/chat/ # 会话、输入框、模型选择、消息与权限卡
  - app/autocode/shell/git/ # 版本控制与历史视图
  - app/autocode/shell/layout/ # 停靠区、标签页、标题与状态
  - app/autocode/shell/navigation/ # 导航与大纲
  - app/autocode/shell/terminal/ # 终端标签与输入
  - app/autocode/shell/workspace/ # 项目视图、文档与草稿操作
  - app/autocode/shell/menus/settings_menu.zig
  - app/autocode/host/git/git_remote_host.zig
  - app/autocode/host/git/git_avatar_host.zig
  - app/autocode/host/settings/settings_log_viewer.zig
  - app/autocode/host/tasks/embedded_tasks_host.zig
  - app/autocode/startup/startup_timing.zig
  - app/autocode/host/settings/settings_projection.zig
  - app/autocode/shell/logging/ # 日志级别、列表筛选和复制范围
  - app/autocode/startup/startup_smoke.zig
  - app/autocode/startup/startup_headless.zig
  - app/autocode/workbench.zig
  - app/autocode/host/git/git_panel_host.zig
  - app/autocode/host/git/git_actions_host.zig
  - app/autocode/host/model_services/model_services_adapter.zig
  - app/autocode/host/model_services/model_services_adapter_test.zig
  - app/autocode/host/workspace/workspace_locations.zig
  - app/autocode/host/workspace/workspace_locations_test.zig
  - app/autocode/project/ # 工作区文件模型、扫描策略、后台任务与本地 Git 读写
  - app/autocode/i18n/root.zig
  - app/autocode/host/editor/save/ # 草稿版本校验、格式化与保存
  - app/autocode/host/debugger/ # 信任校验、会话所有权与界面投影
  - app/autocode/contracts/debugger_adapter.zig
  - app/autocode/contracts/debugger_session.zig
  - app/autocode/contracts/debugger_trace.zig
  - app/autocode/features/debugger/ # DAP 协议与检查数据
  - app/autocode/shell/debugger/ # 调试入口和会话状态展示
  - app/autocode/platform/windows/ # 桌面系统服务、工具进程、调试传输、终端和窗口路由
  - app/autocode/lsp/ # UI 请求协调、会话 I/O、文档解码与本地语言服务许可
  - app/autocode/settings/ # 配置加载、注册、设置值及持久化
  - pkg/ui/src/ # 即时模式 UI 的帧、控件、编辑器、渲染、测试宿主与平台实现
  - tests/model_services_view/root.zig
contract_refs:
  - wiki/active/contracts/dependencies.md
  - wiki/active/zigui/engineering.md
  - docs/topics/06-Autocode工作台设计与交接.md
supersedes: [archive.zigui.02]
verified_by:
  - ef50bb9794c5ee40d93ff284286e011de417bc23
  - f931b0861df0b0ef9a008e6f67f9fd6540b264ed
  - b780146110298defcae6f2b2bc9f3f883cfe16ea
  - db3376dde365c84dccddc67a46f0ed616f25785c
  - 4c8bce499a2f5a46a5174446534635bd1f449b74
---

# zigui 概要设计

**验证范围**：`db3376d` 的 `check` 和桌面集成验证了启动、视图与宿主拆分，当时全套测试仍有 5 项失败。`4c8bce4` 的[五目标复验](../../../docs/archive/ecosystem/17-Zig应用生态统一实施任务列表.md#2026-12-14--r01--autocode-markdown-试运行验收)覆盖 Markdown、Shell、SVG、桌面集成与原生渲染，不包含真实模型对话。

本页描述 Windows 工作台的实际装配。先读[系统运行图](../../../docs/02-概要设计.md)，再按下表定位源码。需求范围见[产品需求](plan.md)，验收进度见[产品任务](../../../docs/tasks/04-实施任务列表.md)。

## 1. 仓库结构

| 位置 | 职责 |
|---|---|
| [build.zig](../../../build.zig)、[tools](../../../tools/) | 注册公共模块、产品组合、测试和发布检查 |
| `pkg/base`、`pkg/net`、`pkg/proc`、`pkg/db` | 任务、日志、网络、进程与持久化 |
| [pkg/secrets](../contracts/runtime.md) | `zigui_secrets`：当前用户二进制保护；宿主决定用途与存储编码 |
| [pkg/model_provider](../decisions/model.provider.md) | `zigui_model_provider`：文件目录、线路、模型发现和凭据格式；不持有窗口或启动引擎 |
| [pkg/ai](../decisions/ai.chat.md) | `zigui_ai`：Chat、Responses、Messages 单次调用，不读取目录或执行工具；验证 `test-ai`、`test-net` |
| `pkg/text`、`pkg/markdown`、`pkg/toml` | 文本存储和格式解析 |
| `pkg/ui`、`pkg/svg`、`pkg/components` | UI、图形及独立导出的组合组件 |
| `pkg/wasm`、`pkg/ext_sdk`、`pkg/package_install` | 扩展执行、SDK 和包安装；产品准入由宿主管理 |
| [pkg/forma](../../../pkg/forma/README.md) | 无头建模引擎 |
| [pkg/stateless](../../../docs/topics/stateless/02-概要设计.md) | 无 UI 依赖的状态机引擎，公开模块 `zigui_stateless` |
| [pkg/diagram](../decisions/autocode.diagram.md) | `zigui_diagram`：被动 Mermaid 流程图解析和几何布局，测量与绘制归宿主 |
| [pkg/math](../contracts/dependencies.md) | `zigui_math`：不依赖字体引擎的公式排版；宿主提供度量和输出存储 |
| [app/autocode](../../../app/autocode/) | 工作台、宿主适配、业务规则及应用专用的语法、LSP、版本控制和终端能力 |
| `third_party`、`tests`、`examples` | 锁定的外部源码、验证入口和独立消费者 |
| `wiki/active`、`docs` | 现行设计与规范；产品任务、专题合同与验收记录 |

## 2. 包与依赖方向

[公共模块依赖图与禁止边](../contracts/dependencies.md)记录由构建声明核对的直接依赖。组合组件导入 UI，UI 导入基础包和 SVG；应用按需选择模块。不要按产品功能名推断存在同名公共包。

- 根构建分别注册 UI、基础包、网络、进程、解析器与视图模块。[支撑包构建](../../../tools/build_support.zig)另注册文本与 SQLite 模块。包的存在不等于工作台链接了它。
- [工作台构建](../../../tools/build_autocode.zig)以独立模块组织 Shell、项目、设置、模型服务和会话。Shell 导入项目与设置契约、语法、会话和公共视图，不直接导入项目扫描或服务商实现。设置契约本身导入 UI，不能把所有应用契约都视为无 UI 依赖。
- 工作台和离屏测试使用同一私有 Shell，直接导入[公共流程图模块](../decisions/autocode.diagram.md)。独立消费者只需 `zigui_diagram`，不导入 Shell。
- `examples/` 的组合入口只能提出示例自己的额外依赖。公共模块能够在根构建直接装配后，撤销作为过渡的跨仓工程；流程图现用 `examples/headless` 验证包外消费，不再通过 `examples/diagram` 注入相邻 Kit。
- 公开模块不反向导入工作台。Portico 只由[可选组合示例](../../../examples/ecosystem/README.md)引入。模块准入见[工程规范 §4](engineering.md#4-模块化)。

### 模型服务视图复用

完整模型服务页位于 `pkg/components/model_services_view`，对外模块名为 `zigui_model_services_view`，只依赖 `zigui_ui`。应用在 `build.zig` 引入该模块后，可直接使用 `Page`，也可单独使用线路表单、模型设置、已保存模型列表或候选挑选器。

宿主向 `Page.providers` 提供只读的 `catalog.Provider` 快照（不含密钥或密文），通过 `Page.options` 提供协议及请求预览规则。页面负责布局、草稿、筛选和确认；宿主在帧外消费 `Page.action`，完成保存、复制、检测或同步，更新快照及 `status`，再调用 `clearAction()`。异步任务须先复制需要保留的借用字符串。主页面不会直接访问数据库、凭据库或网络。

[独立宿主示例](../../../tests/model_services_view/root.zig)演示了整页注入数据、保存并重开线路协议、处理密钥操作和返回检测目录；可运行 `zig build test-model-services-view` 验证，不需要 Autocode。

## 3. UI 运行模型

### 包内职责

应用和组件只导入 `zigui_ui`，由 [root.zig](../../../pkg/ui/src/root.zig) 统一导出。目录按数据和执行阶段划分，不额外建立转发模块。

| 目录 | 职责与边界 |
|---|---|
| [core](../../../pkg/ui/src/core/) | 几何、样式、主题、输入、窗口意图和无障碍语义，不持有窗口或控件状态 |
| [text](../../../pkg/ui/src/text/) | 排版接口、UTF-8 缓冲区、字素边界；不依赖编辑器或平台后端 |
| [frame](../../../pkg/ui/src/frame/) | Context 持有帧树和跨帧状态；帧循环负责输入、布局、Canvas 命令及绘制实例生成 |
| [render](../../../pkg/ui/src/render/) | 实例布局、图片、CPU 光栅化及 PNG；不依赖控件树或窗口 |
| [widgets](../../../pkg/ui/src/widgets/) | 基础控件、可滚动容器、覆盖层、标题栏和图标 |
| [editor](../../../pkg/ui/src/editor/) | 文本框、光标、输入和补全；`edits/` 处理编辑操作，`view/` 负责可见行、折叠、装饰和命中几何 |
| [testing](../../../pkg/ui/src/testing/) | 无窗口 Tester 和确定性文字实现，驱动同一帧循环 |
| [platform](../../../pkg/ui/src/platform/) | 按目标选择实现。Windows 按窗口、系统服务、输入、渲染、文字及无障碍分组，D3D11 源文件和字节码与渲染后端同目录 |

### 一帧如何执行

[Window.frameMeasured](../../../pkg/ui/src/platform/windows/window/window.zig) 在 UI 线程调用帧前钩子、构建视图、请求重绘，然后在窗口仍可交互时调用帧后钩子。帧后钩子不表示画面已经显示。

1. [runFrame](../../../pkg/ui/src/frame/loop.zig) 根据上次布局判定输入。每次构建都运行视图、布局与绘制，第一次后清除按键和点击等一次性事件。需要更新时重复构建，单次调用上限为三次。
2. 节点树按帧重建，控件状态按 ID 保留。连续两帧未访问的状态回收；跨帧数据不借用帧分配器。
3. CPU 和 D3D11 读取同一份绘制实例。离屏测试使用 Tester；真实窗口的呈现、设备重试和回退见[详细设计](p0.md#11-d3d11u09)。

## 4. ui 包分层

[UI 使用指南](../../../pkg/ui/README.md)给出了同一视图在离屏测试和原生窗口中的用法。包内目录见[包内职责](#包内职责)，运行时选择取决于宿主：

- **输入与布局**：控件和编辑器通过 `Context` 建树。`frame/layout.zig` 先测量、后分配空间，`frame/paint.zig` 生成渲染器共用的实例。控件不直接调用原生绘制接口。
- **文字与编辑**：`text/system.zig` 定义 `TextSystem`（`ptr + vtable`），允许 Tester 使用假文字系统、Windows 使用 DirectWrite。`text/edit_buffer.zig` 保存调用方拥有的 UTF-8 数据，编辑器按控件 ID 保存交互状态。
- **平台与呈现**：`platform/root.zig` 按目标选择原生实现。Windows 后端负责输入法、系统剪贴板、无障碍、窗口唤醒和 D3D11 呈现；GPU 不可用时回退到 CPU 光栅。离屏截图不能替代原生窗口验收。

## 5. 线程模型

- [工作区线程](../../../app/autocode/project/worker/worker.zig)持有目录监听、文件读取、扫描和搜索请求。互斥锁保护请求槽和待接收结果，I/O 在锁外执行。它使用专用线程，并非所有任务都通过一个共享线程池。
- [Workbench.beforeFrame](../../../app/autocode/workbench.zig)刷新宿主状态，取出工作区更新。搜索、选中文档和 Git 面板有各自的代次。Git 面板宿主管理订阅及代次，只接收当前请求的快照。Git 标记带内容版本时还与当前文件摘要比对。
- `afterFrame` 处理确认与操作意图，并把编辑、终端、Git、扩展等动作转交对应宿主。窗口关闭前检查未保存内容；`beforeDestroy` 停止唤醒来源，`deinit` 回收工作区与界面资源。

## 6. 测试策略

| 需要核对的边界 | 构建目标 |
|---|---|
| UI 逻辑、离屏交互和图像 | `test-ui`，Windows 原生字体、窗口和 GPU 另用 `test-native` |
| 模型目录、服务视图与后端 | `test-model-provider`、`test-model-services-view`、`test-autocode-backend` |
| 工作台表现与 Windows 组合 | `test-autocode-shell`、`test-autocode-integration` |

测试入口说明覆盖面，不代表当前版本已全部运行。严格测试与实窗要求见[工程规范](engineering.md#10-测试)。

## 7. 非 UI 能力

[详细设计](p0.md#13-baseb01b02)列出任务、网络、进程、数据库和文本模块的接口。语法高亮、语言服务、终端和版本控制在工作台内接入，并非同名的独立公共包。日志由应用配置输出，默认文件按日期轮转，见[日志排障](../../../README.md#日志与调用链排查)。

## 8. Autocode 应用结构

[main.zig](../../../app/autocode/main.zig) 解析启动参数、打开配置和日志目录，按设置尝试把目标转发到现有窗口。新实例装配 DirectWrite、会话、模型服务、扩展和 Shell，注册工作台帧钩子。普通启动处理目标或恢复会话，再进入窗口消息循环；隐藏冒烟与截图使用单独的无界面流程。

普通启动不打开空白对话标签，也不把占位会话列入历史。没有要恢复的文档时显示欢迎页；选择历史会话、使用空态的智能体快捷入口或从「＋」新建后才打开对话。历史为空且未搜索时，侧栏只提供已启用的 Pi、OMP、DSH 快捷入口。搜索无结果时仍显示搜索提示；「＋」菜单保留本地对话。显式回放仍显示录制内容或导入失败提示。

右键删除历史对话需要确认，取消时保留原记录和草稿。确认后只移除选中的对话，不关闭工作台；从欢迎页删除时仍停留在欢迎页。

日志页使用生效的最低级别筛选已解析的历史记录，计数和复制均按筛选结果。模块筛选与严重程度独立。更改级别不会改写历史文件。

| 用户操作 | 主要代码位置（相对 `app/autocode/`） |
|---|---|
| 打开项目、预览、编辑 | `project/worker/` 调度扫描、预览和监听；`host/editor/` 持有草稿，`host/editor/save/` 按版本交付格式化结果和写入文件；`shell/editor/` 展示内容 |
| 版本控制 | `project/git/` 管理仓库、工作树和状态，`history/` 读取历史，`write/` 执行索引及提交事务；`host/git/` 协调意图 |
| 引擎与会话 | [轮次宿主](../../../app/autocode/host/agents/turn_controller.zig)连接界面和后台。`agents/engines/` 发现与管理引擎，`execution/` 持有进程、队列和启动配置，`adapters/` 解析各引擎协议，`transcript/` 将事件归入会话 |
| 聊天界面 | [Conversation](../../../app/autocode/shell/chat/conversation.zig) 持有会话与草稿。`sessions/` 切换会话，`composer/` 处理编辑和提交意图，`models/` 管理模型选择，`transcript/` 渲染消息与一次性权限卡。对话和编辑器共享 [Markdown](../contracts/autocode-markdown.md) |
| 模型服务 | [服务用例](../../../app/autocode/features/model_services/service.zig)通过 [zigui_model_provider](../../../pkg/model_provider/src/root.zig) 操作目录；`inventory/` 定义数据与校验，`mutations/` 修改事务内的模型和线路，`storage/` 负责凭据与原子写入，`discovery/` 负责请求及响应解析 |
| 设置界面 | [设置页](../../../app/autocode/shell/settings/settings_page.zig) 持有选中项和控件草稿；`navigation/` 建树和索引，`controls/` 复用行、字段表与数字编辑器，`pages/` 呈现各专题，`documents/` 提供独立键位和偏好文档。跨页面文案由 `autocode_i18n` 提供 |
| 设置与扩展 | `settings/config/` 加载分层配置，`preferences/` 解释设置值，`registry/` 汇总扩展贡献，`persistence/` 局部更新 JSONC；`host/settings/` 与 `host/extensions/` 投影给工作台 |
| 语言服务 | [LSP 客户端](../../../app/autocode/lsp/client/controller.zig) 协调当前文档。`session/` 持有队列和收发线程；`protocol/` 处理帧、URI 和坐标，`document/` 解码编辑器结果，`server/` 管理本地许可与启动 |
| 工具操作 | `syntax/` 提供语法能力；`host/terminal/` 和 `host/tasks/` 协调外部操作，ConPTY 及终端输入输出位于 `platform/windows/terminal/` |
| 调试 | `host/debugger/` 负责信任、确认、会话所有权和界面投影；`features/debugger/` 处理 DAP 消息、检查数据与错误映射；`platform/windows/debugger/` 负责准备、进程、管道和 TCP |

[项目模型](../../../app/autocode/project/root.zig)以明确的工作区根目录为边界，扫描、搜索、预览与文件写入共用路径和隐私约束。项目内的 `platform/windows/` 仅服务于目录监听。应用级 Windows 目录中，`build/` 和 `git/` 执行本地工具，`images/` 共用原生图片解码，`logging/` 提供崩溃日志及查看器辅助，`window/` 处理窗口路由和外观，`system/` 负责链接与语音输入。

应用级 [Windows 适配](../../../app/autocode/platform/windows/) 承接窗口路由、外观、日志、图像和链接等系统操作，以及 Git 远程命令、构建、调试和终端进程。它们不替代宿主的信任和确认判断。

调试器共享 `contracts/debugger_session.zig` 的适配器、任务及状态值。会话工作线程不访问 Shell 或 Workbench；本地化文案由 `shell/debugger/` 提供。工作台停止时，宿主先取消任务、等待会话和准备线程退出，再释放保留的输入。启动与附加的断开语义不同：附加不要求终止目标进程。

`shell/` 是表现层；它通过独立的项目与设置契约接收数据，不导入文件扫描、配置存储或服务商实现。`workbench.zig` 仍是桌面组合与帧生命周期协调入口。会话事件归约与 Codex 记录解析位于无 UI 的 `autocode_transcript` 模块。

模型服务使用 `contracts/model_services.zig` 与 `features/model_services/service.zig`：后端拥有配置和探测任务，执行保存、检测、同步和取消。`host/model_services/model_services_adapter.zig` 将用例结果投影给公共组件、回收帧借用数据并处理桌面剪贴板。「复制 API 地址」复制当前线路地址，包括该线路的未保存草稿。复制成功或失败均保留草稿和已保存的配置。目录格式与请求由 `zigui_model_provider` 管理，DPAPI 由 `zigui_secrets` 提供。

Agent Chat 的 OMP 选择由 `host/agents/agent_chat_host.zig` 读取服务模型的 reasoning/efforts 能力；`agents/execution/managed.zig` 将这些能力写入临时 provider 配置，`agents/adapters/omp.zig` 在 prompt 前用 `get_state` 严格回读模型和 thinkingLevel。托管配置缺少可用档位时不发送思考档位；不一致时以 selection failure 结束，保留用户消息并由 `shell/chat/composer/bar.zig` 显示失败提示。

OMP 引擎按 `OMP_EXECUTABLE` 显式指定、系统 `PATH` 中的 `omp.exe`、应用内安装的顺序选择；引擎位置不改变对话所选线路。输入区区分准备引擎、等待正文首字、接收正文和 OMP 报告的自动重试。重试日志仅记录次数、延迟和归类后的原因。思考详情与正文按引擎事件分别显示，不将模型自述当作实际型号的凭据。

模型弹层底部显示当前权限。点击 OMP 的「权限」行，在同一弹层内打开子页，选择「询问」「接受编辑」「自动」或「完全访问」后返回模型列表并显示新档位。会话缺省为询问；运行中也可为后续轮次改档，不改变当前轮次。「自动」遵循 OMP 设置；「完全访问」跳过 OMP 工具审批，不是沙箱。项目受限或会话设为拒绝时，子页可查看档位及禁用原因，但不可修改。Pi 和 DSH 显示当前询问或拒绝策略，不提供尚未接入的档位。

OMP 的工具授权卡允许「仅本次允许」或「拒绝」，兼容带有 `Approve Once` 的引擎请求，不代选会话或永久授权。Agent 轮次按连续 5 分钟无进展判定超时，不再限制整轮总时长。思考、回复、工具起止与重试会刷新时限；等待人工授权使用独立时限（最多 5 分钟，若引擎要求更短则从其规定）。超时会停止轮次并使授权失效；日志区分无进展、等待授权和目录查询超时。

对话过程按顺序分组，显示思考次数、工具数和失败数。可分别展开思考和工具的输入、结果；工具预览各限 4 KiB，仅在当前运行中显示，不写入日志或对话历史。正文和授权请求始终独立显示；运行期间状态行显示已用时间。

托管 Pi 发送前同样核对引擎回读的模型与线路标识。失败终态保留 Trace ID、阶段和原因类别，在「错误」级别即可记录；不记录密钥、消息或引擎的原始错误文本。托管凭据无法读取时提示检查模型服务，不把它报告成模型选择不一致。

对话输入区按「发送方式」处理 Enter 或 Ctrl+Enter。补全有匹配项时，确认候选不发送消息；只显示「无匹配项」时，发送快捷键仍然有效。中文输入仍在组字或选词时，Enter 先交给输入法。

已打开但未信任的文件夹可以浏览，不能在其中运行智能体。对话输入区提示在窗口底部点击「信任项目…」，不要求重新打开文件夹或创建项目文件。确认信任只恢复发送能力，原草稿仍需手动发送；空文件夹同样适用。

**前后端契约的例子：删除线路。** 前端只展示入口、二次确认并提交意图。后端根据观察到的版本核对目标，再校验规则并事务提交；没有 UI 时仍不能删除最后一条线路。用 `test-autocode-shell`、`test-autocode-backend`、`test-autocode-integration` 分别验证表现层、无 UI 的模型服务用例和桌面装配。验收见[前后端分离](engineering.md#前后端分离通过用例契约交互)。

主题和语言独立于工作区状态。宿主把配置与系统外观解析成 `ui.Theme`，控件只消费语义样式令牌。
[本地化入口](../../../app/autocode/i18n/root.zig)按稳定消息键选择中英文文案。文案用作显示文本和无障碍名称，不用作控件 ID；文件名、路径和文件内容不翻译。

扩展由 Autocode 宿主管理，不加入 `zigui_ui` 的依赖图。主题和图标由应用分别投影为语义颜色和本地素材；语言贡献交给语法/编辑器，语言服务器和调试适配器交给各自的协议消费者。进程所有权、信任与授权留在宿主，复用 `pkg/proc`；只在真实用例需要时补通用传输能力。详见[工作台设计 §11](../../../docs/topics/06-Autocode工作台设计与交接.md#11-扩展支持)与[扩展设计](../../../docs/topics/09-Autocode扩展设计.md)。

[分层图](../../../docs/topics/11-App与Pkg分层图.md)描述目标，不能推断所有用例都已迁入 `features/`。新增文件归属看[工程规范](engineering.md#autocode-文件归属含-ai-生成代码)。

[迁移前原版](../../archive/2026-12-14/02-概要设计.md)（历史资料）

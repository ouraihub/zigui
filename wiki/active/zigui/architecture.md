---
id: zigui.architecture
kind: overview
status: active
owner: zigui
updated: 2026-12-22
code_refs:
  - build.zig
  - tools/build_support.zig
  - tools/build_autocode.zig
  - app/autocode/main.zig
  - app/autocode/shell/root.zig
  - app/autocode/shell/root_test.zig
  - app/autocode/shell/chat/conversation.zig
  - app/autocode/shell/chat/conversation_sidebar.zig
  - app/autocode/shell/chat/conversation_test.zig
  - app/autocode/host/agents/conversation_history.zig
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
  - app/autocode/project/worker.zig
  - pkg/ui/src/frame.zig
  - pkg/ui/src/platform/windows/window.zig
  - tests/model_services_view/root.zig
contract_refs:
  - wiki/active/contracts/dependencies.md
  - wiki/active/zigui/engineering.md
  - docs/topics/06-Autocode工作台设计与交接.md
supersedes: [archive.zigui.02]
verified_by:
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
| `pkg/text`、`pkg/markdown`、`pkg/toml` | 文本存储和格式解析 |
| `pkg/ui`、`pkg/svg`、`pkg/components` | UI、图形及独立导出的组合组件 |
| `pkg/wasm`、`pkg/ext_sdk`、`pkg/package_install` | 扩展执行、SDK 和包安装；产品准入由宿主管理 |
| [pkg/forma](../../../pkg/forma/README.md) | 无头建模引擎 |
| [app/autocode](../../../app/autocode/) | 工作台、宿主适配、业务规则及应用专用的语法、LSP、版本控制和终端能力 |
| `third_party`、`tests`、`examples` | 锁定的外部源码、验证入口和独立消费者 |
| `wiki/active`、`docs` | 现行设计与规范；产品任务、专题合同与验收记录 |

## 2. 包与依赖方向

[公共模块依赖图与禁止边](../contracts/dependencies.md)记录由构建声明核对的直接依赖。组合组件导入 UI，UI 导入基础包和 SVG；应用按需选择模块。不要按产品功能名推断存在同名公共包。

- 根构建分别注册 UI、基础包、网络、进程、解析器与视图模块。[支撑包构建](../../../tools/build_support.zig)另注册文本与 SQLite 模块。包的存在不等于工作台链接了它。
- [工作台构建](../../../tools/build_autocode.zig)以独立模块组织 Shell、项目、设置、模型服务和会话。Shell 导入项目与设置契约、语法、会话和公共视图，不直接导入项目扫描或服务商实现。设置契约本身导入 UI，不能把所有应用契约都视为无 UI 依赖。
- 只有[流程图组合入口](../decisions/autocode.diagram.md)要求依赖构建暴露 `autocode_shell` 以注入共享解析和布局；工作台和离屏测试使用同一 Shell。默认构建不暴露该产品模块。
- 公开模块不反向导入工作台。Portico 只由[可选组合示例](../../../examples/ecosystem/README.md)引入。模块准入见[工程规范 §4](engineering.md#4-模块化)。

### 模型服务视图复用

完整模型服务页位于 `pkg/components/model_services_view`，对外模块名为 `zigui_model_services_view`，只依赖 `zigui_ui`。应用在 `build.zig` 引入该模块后，可直接使用 `Page`，也可单独使用线路表单、模型设置、已保存模型列表或候选挑选器。

宿主向 `Page.providers` 提供只读的 `catalog.Provider` 快照（不含密钥或密文），通过 `Page.options` 提供协议及请求预览规则。页面负责布局、草稿、筛选和确认；宿主在帧外消费 `Page.action`，完成保存、复制、检测或同步，更新快照及 `status`，再调用 `clearAction()`。异步任务须先复制需要保留的借用字符串。主页面不会直接访问数据库、凭据库或网络。

[独立宿主示例](../../../tests/model_services_view/root.zig)演示了整页注入数据、保存并重开线路协议、处理密钥操作和返回检测目录；可运行 `zig build test-model-services-view` 验证，不需要 Autocode。

## 3. UI 运行模型

[Window.frameMeasured](../../../pkg/ui/src/platform/windows/window.zig) 在 UI 线程调用帧前钩子、构建视图、请求重绘，然后在窗口仍可交互时调用帧后钩子。帧后钩子不表示画面已经显示。

1. [runFrame](../../../pkg/ui/src/frame.zig) 根据上次布局判定输入。每次构建都运行视图、布局与绘制，第一次后清除按键和点击等一次性事件。需要更新时重复构建，单次调用上限为三次。
2. 节点树按帧重建，控件状态按 ID 保留。连续两帧未访问的状态回收；跨帧数据不借用帧分配器。
3. CPU 和 D3D11 读取同一份绘制实例。离屏测试使用 Tester；真实窗口的呈现、设备重试和回退见[详细设计](p0.md#11-d3d11u09)。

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

- [工作区线程](../../../app/autocode/project/worker.zig)持有目录监听、文件读取、扫描和搜索请求。互斥锁保护请求槽和待接收结果，I/O 在锁外执行。它使用专用线程，并非所有任务都通过一个共享线程池。
- [Workbench.beforeFrame](../../../app/autocode/workbench.zig)刷新宿主状态，取出工作区更新。搜索、选中文档和 Git 面板有各自的代次。Git 面板宿主管理订阅及代次，只接收当前请求的快照。Git 标记带内容版本时还与当前文件摘要比对。
- `afterFrame` 处理确认与操作意图，并把编辑、终端、Git、扩展等动作转交对应宿主。窗口关闭前检查未保存内容；`beforeDestroy` 停止唤醒来源，`deinit` 回收工作区与界面资源。

## 6. 测试策略

| 需要核对的边界 | 构建目标 |
|---|---|
| UI 逻辑、离屏交互和图像 | `test-ui`，Windows 原生字体、窗口和 GPU 另用 `test-native` |
| 模型服务视图与后端 | `test-model-services-view`、`test-autocode-backend` |
| 工作台表现与 Windows 组合 | `test-autocode-shell`、`test-autocode-integration` |

测试入口说明覆盖面，不代表当前版本已全部运行。严格测试与实窗要求见[工程规范](engineering.md#10-测试)。

## 7. 非 UI 能力

[详细设计](p0.md#13-baseb01b02)列出任务、网络、进程、数据库和文本模块的接口。语法高亮、语言服务、终端和版本控制在工作台内接入，并非同名的独立公共包。日志由应用配置输出，默认文件按日期轮转，见[日志排障](../../../README.md#日志与调用链排查)。

## 8. Autocode 应用结构

[main.zig](../../../app/autocode/main.zig) 解析启动参数、打开配置和日志目录，按设置尝试把目标转发到现有窗口。新实例装配 DirectWrite、会话、模型服务、扩展和 Shell，注册工作台帧钩子。普通启动处理目标或恢复会话，再进入窗口消息循环；隐藏冒烟与截图使用单独的无界面流程。

普通启动不打开空白对话标签，也不把占位会话列入历史。没有要恢复的文档时显示欢迎页；选择历史会话或从「＋」新建后才打开对话。显式回放仍显示录制内容或导入失败提示。

日志页使用生效的最低级别筛选已解析的历史记录，计数和复制均按筛选结果。模块筛选与严重程度独立。更改级别不会改写历史文件。

| 用户操作 | 主要代码位置（相对 `app/autocode/`） |
|---|---|
| 打开项目、预览、编辑 | `project/` 扫描与监听；`host/workspace/` 和 `host/editor/` 协调文档与选择；`shell/editor/` 展示内容 |
| 对话与模型 | `agents/` 适配引擎、处理事件，`host/agents/` 协调会话，`shell/chat/` 展示；对话和编辑器共享 [Markdown](../contracts/autocode-markdown.md) |
| 设置与扩展 | `settings/` 读取配置，`extensions/` 管理清单和贡献，`host/extensions/` 投影给工作台 |
| 工具操作 | `lsp/`、`syntax/` 处理语言能力；`host/git/`、`host/terminal/` 和 `host/tasks/` 协调外部操作，调试器宿主在 `platform/windows/` |

`shell/` 是表现层；它通过独立的项目与设置契约接收数据，不导入文件扫描、配置存储或服务商实现。`workbench.zig` 仍是桌面组合与帧生命周期协调入口。会话事件归约与 Codex 记录解析位于无 UI 的 `autocode_transcript` 模块。

模型服务使用 `contracts/model_services.zig` 与 `features/model_services/service.zig`：后端拥有配置和探测任务，执行保存、检测、同步和取消。`host/model_services/model_services_adapter.zig` 将用例结果投影给公共组件、回收帧借用数据并处理桌面剪贴板。「复制 API 地址」复制当前线路地址，包括该线路的未保存草稿。复制成功或失败均保留草稿和已保存的配置。JSON schema、DPAPI 和请求实现仍在 `provider/`。

Agent Chat 的 OMP 选择由 `host/agents/agent_chat_host.zig` 读取服务模型的 reasoning/efforts 能力；`agents/managed.zig` 将这些能力写入临时 provider 配置，`agents/omp.zig` 在 prompt 前用 `get_state` 严格回读模型和 thinkingLevel。托管配置缺少可用档位时不发送思考档位；不一致时以 selection failure 结束，保留用户消息并由 `shell/chat/conversation_view.zig` 显示失败提示。

**前后端契约的例子：删除线路。** 前端只展示入口、二次确认并提交意图。后端根据观察到的版本核对目标，再校验规则并事务提交；没有 UI 时仍不能删除最后一条线路。用 `test-autocode-shell`、`test-autocode-backend`、`test-autocode-integration` 分别验证表现层、无 UI 的模型服务用例和桌面装配。验收见[前后端分离](engineering.md#前后端分离通过用例契约交互)。

主题和语言独立于工作区状态。宿主把配置与系统外观解析成 `ui.Theme`，控件只消费语义样式令牌。
本地化文案用作显示文本和无障碍名称，不用作控件 ID；文件名、路径和文件内容不翻译。

扩展由 Autocode 宿主管理，不加入 `zigui_ui` 的依赖图。主题和图标由应用分别投影为语义颜色和本地素材；语言贡献交给语法/编辑器，语言服务器和调试适配器交给各自的协议消费者。进程所有权、信任与授权留在宿主，复用 `pkg/proc`；只在真实用例需要时补通用传输能力。详见[工作台设计 §11](../../../docs/topics/06-Autocode工作台设计与交接.md#11-扩展支持)与[扩展设计](../../../docs/topics/09-Autocode扩展设计.md)。

[分层图](../../../docs/topics/11-App与Pkg分层图.md)描述目标，不能推断所有用例都已迁入 `features/`。新增文件归属看[工程规范](engineering.md#autocode-文件归属含-ai-生成代码)。

[迁移前原版](../../archive/2026-12-14/02-概要设计.md)（历史资料）

# Autocode 工作台：Rust 源码分析与 Zig 实施交接

本文记录 Rust 参考实现、Zig 版的模块边界和验收条件。实际完成状态以 [实施任务列表](../tasks/04-实施任务列表.md)为准；不要把本文中的目标当成已实现功能。

## 1. 入口与参考范围

- 实现仓库：`zigui/`。在 `app/autocode/` 下，`main.zig` 装配应用，`startup/` 处理启动，`workbench.zig` 调度帧，`host/<功能>/` 协调任务与窗口，`shell/<功能>/` 负责视图。新增文件先查[目录归属表](../../wiki/active/zigui/engineering.md#autocode-文件归属含-ai-生成代码)和[概要设计 §8](../../wiki/active/zigui/architecture.md#8-autocode-应用结构)。
- 只读参考：`E:/workspace/autocode-dev/autocode`，Zed 派生的 Rust 版，使用 GPUI。源码表路径相对此参考根目录，按符号定位。交互独立实现；活动栏的项目和管理使用原版 SVG，Agent 对话使用 Tabler Cat。
- 视觉目标：图 2 的深色对话工作台。窄活动栏、可搜索的左侧会话列表、中央会话标签和限宽正文、底部输入框，以及仅占中央列的终端。文件树及预览从活动栏进入；截图不用于推断实际字体或 DPI。

## 2. Rust 源码地图

| 区域 | 源码入口 | 应保留的行为 |
|---|---|---|
| 窗口与工作区 | `crates/workspace/src/multi_workspace.rs`：`MultiWorkspace::render`；`crates/autocode/src/autocode.rs`：`initialize_panels` | 窗口托管工作区；面板加载后注册，不由渲染层直接启动 I/O。 |
| 停靠布局 | `crates/workspace/src/workspace.rs`：`Workspace::render` 的 `BottomDockLayout::Contained`（约 8558 行） | 左右面板是独立列；中央列含主内容和底部停靠。拖动分隔条改变尺寸，关闭再打开保留尺寸。 |
| 标题栏和标签 | `crates/title_bar/src/title_bar.rs`：`TitleBar::render`；`crates/workspace/src/pane.rs`：`render_tab_bar` | 窗口操作与中央标签是不同职责；同一个标签容器可承载文件与会话。 |
| 顶部应用菜单 | `crates/autocode/src/autocode/app_menus.rs`：`app_menus`；`crates/title_bar/src/application_menu.rs`：`ApplicationMenu` | 菜单展开、切换、关闭和命令派发独立于侧栏、中央标签与窗口拖拽。详见 [§9](#9-顶部应用菜单)。 |
| 活动栏与树 | `crates/workspace/src/activity_bar.rs`：`bar_width`、`render_entry`；`crates/project_panel/src/project_panel.rs`：`render_entry`、`uniform_list` | 图标与可访问名称分开；文件行按可见范围构建，保持缩进、展开、选中、焦点。 |
| 会话 | `crates/agent_chat/src/chat_panel.rs`：`move_chat_to_tab`；`chat_view.rs`：`impl Item for ChatView`、`render_transcript`、`render_tool_group`；`chat_view/composer.rs`：`render_pill` | 会话可作为中央标签，也可移到停靠面板。同一个会话实体不因移动而重建。正文限宽 736，输入外壳 768 且两侧各 16，正文与输入边缘对齐；工具组可折叠。 |
| 底部终端 | `crates/terminal_view/src/terminal_panel.rs`：`TerminalPanel::render`；`terminal_view.rs`：`TerminalView::render`；`crates/terminal/src/alacritty.rs` | 面板复用标签/分屏；终端视图消费 VT 网格，不把进程输出当普通文本区域。 |
| 主题与语言 | `assets/settings/default.json`、`assets/themes/autocode/autocode.json`；`crates/theme_settings/src/theme_settings.rs`：`configured_theme`；`crates/autocode/src/autocode.rs`：`init_ui_language` | 标题、标签、侧栏、编辑器、终端各有语义颜色；主题和 `ui_language` 独立。切换语言刷新文案，而非重置工作区。默认 UI 字体 Inter，编辑字体 JetBrains Mono。 |

## 3. Zig 实施顺序与所有权

1. **工作区结构先行。** `app/autocode/shell/` 用现有工作区与文件预览替换布局原型：窄图标栏、独立侧栏、中央内容列、仅中央列内的底部停靠。保留真实文件树、稳定控件键、键盘操作及尺寸状态。暂未实现的会话或终端不伪装为可运行功能。
2. **组件随真实调用沉淀。** 图标按钮、标签、分隔条等只消费主题、稳定键和应用传入的可访问名称，返回交互结果；放 `pkg/ui/`，不依赖 Autocode。区域色从 `settings` 投影到工作台，复用通用主题，不让基础库持有产品配色、文案或布局默认值。
3. **A04 Markdown。** `pkg/markdown/` 负责 CommonMark 子集、源范围与增量追加，不依赖 UI。对话与文件预览共用多层列表、引用、带语言和复制按钮的代码块。点击链接或聚焦后按 Enter 可跳至标题、打开受信任项目内的相对文件或在默认浏览器打开 HTTP(S) 页面。文件内路径相对文档目录，对话内路径相对工作区根目录；`main.zig#L42` 指向源文件行。仅在受信任项目中加载本地 PNG、JPEG、GIF 首帧和受支持的 SVG。超限、私有、越界或不可读时保留替代文字；不执行 HTML、不自动请求网络资源。
   - 行内公式用 `$x^2$` 或 `\(x^2\)`，独立公式用 `$$…$$`、`\[…\]` 或 `math`、`latex`、`tex` 围栏。支持常用分式、根式、上下标、求和、积分和矩阵，不是完整 TeX 环境。
   - `mermaid` 围栏显示 `flowchart`、`graph` 流程图，最多 64 个节点、128 条边。其他图种、交互指令和不支持的公式保留源码。图和公式均在本机绘制；围栏的复制按钮仍复制原文。
   - 正文用 `[^来源]`，定义另起一行写 `[^来源]: 说明`，续行缩进四个空格。文末按首次引用顺序编号；点击上标定位脚注，重复引用可分别返回。每条消息单独编号，缺少定义时保留原文。
4. **会话和终端各自拥有状态。** 当前会话页只保留本次运行中的草稿和消息；`conversation.zig` 与文件预览共用 Markdown 块渲染。`terminal_pane.zig` 报告启动、输入和隐藏意图；宿主显式启动本地 ConPTY，并把有界文本快照交给视图。完整终端阶段再把伪终端归到 `proc`，把 VT 网格和滚动缓冲归到 `term`。
5. **Pi / OMP / DSH。** 对照 Rust `agent_panel.rs::render_toolbar`：在左侧对话栏点 `＋`，选择引擎创建独立会话并聚焦输入；旧版输入框下拉已移除。打开项目时用项目目录，未打开时用当前用户目录。
   `app/autocode/agents/` 分别启动 Pi `--mode rpc`、OMP `--mode rpc-ui`、DSH `--profile acp`。OMP 模型弹层底部显示会话权限，可进入子页修改后续轮次的权限；详细规则见[现行概要](../../wiki/active/zigui/architecture.md#8-autocode-应用结构)。
   优先使用绝对 `.exe` 路径 `PI_EXECUTABLE`／`OMP_EXECUTABLE`／`DSH_EXECUTABLE`。OMP 其次使用系统 PATH 的 EXE，再使用应用内安装。Pi 和 DSH 仍优先于系统 PATH 使用应用内安装。不执行 `.cmd`。
   子进程不是沙箱。一次性授权卡只回复当前请求，不会修改会话权限；工具过程卡仅显示事件，不执行工具。
   每次发送启动独立轮次，当前不向该引擎发送前序对话；停止或关闭窗口会回收整个进程树，重试重发上一条提示词。
   已支持二选一授权；自由输入、多选问题、原生续聊／重启恢复和会话内模型切换仍未接入。
6. **设置窗口。** 独立原生窗口共用设置侧栏。模型服务支持三种线路协议及服务商级 DPAPI 多密钥；编码搭档使用首条线路及其协议、首个聊天模型，并在已启用的密钥之间轮询。统一网关及未接通的设置分类不放占位操作。

编码搭档支持安装和卸载 Pi、Oh My Pi、DeepSeek Harness。安装需要 PATH 上已有 Node.js/npm 或 Bun；引擎按锁定版本安装到 `agent_engines`，不安装运行时。托管卸载只移除该引擎；系统卸载仅在 npm、Bun 或 pnpm 能唯一证明归属时允许，并在确认后复核。有对话正在运行时拒绝操作。两类卸载都保留会话、模型服务、密钥和运行时。

其他应用可依赖 `zigui_package_install`。宿主提供可信运行时、已打开的私有目录及包清单，使用 `managed` 安装、查找和移除，或使用 `global` 准备并复核已确认的卸载计划。确认 UI 独立由 `zigui_package_install_view` 提供。Windows x64 验证入口为 `zig build test-package-install`。

### 模型服务交互对照清单（Zig Desk）

| 入口 | 源码对照 | 当前边界与验收重点 |
|---|---|---|
| 新增／编辑线路 | `models/{view,route_dialog,editor}.zig` | 三种协议可选并按线路保存，预览、检测和同步使用同一套 URL 规则；Anthropic 使用原生鉴权头和分页。旧线路默认 OpenAI Chat，保留行内改址及最后一条线路保护。为兼容旧地址，OpenAI Chat 对没有 `/v1` 后缀的地址仍补 `/v1/models`。 |
| 新增／编辑服务商 | `models/{provider_dialog,provider_avatar}.zig` | 参考版有内置／自定义头像、创建时可选密钥、端点与预设；Autocode 当前是名称与地址表单。头像、创建时凭据编辑、协议与预设不能用空按钮模拟。 |
| 密钥管理／检测 | `models/{key_dialog,key_preview,detection_view}.zig`、zig-kit `ai/model_discovery.zig` | 参考版为线路级侧滑面板、行内编辑、限时显隐、按 HTTP 401／403／429 换钥；Autocode 为服务商级管理弹窗，检测逐把检查、同步使用首把启用密钥。调整之前须明确作用域、明文生命周期及取消边界。 |
| 模型列表／挑选／设置 | `models/{model_list,sync_dialog,sync_rows,model_dialog,model_dialog_parts}.zig` | 已区分即时挑选与独立设置表单；能力筛选使用显式配置。参考目录默认能力、模型限额／价格与请求参数未对齐，不当成已实现。 |

对照验收覆盖每个入口的打开、默认焦点、编辑、取消、保存失败、删除确认和退出后的列表状态。截图使用隔离数据，统一逻辑尺寸、DPI 与主题；业务语义不同处单独记录，不把同名按钮视为完成。

## 4. 交付与复用验收

- **体验验收：** 用相同窗口尺寸和缩放并排比较 Rust 截图与 Zig 原生窗口；验证侧栏贯穿底部、中央宽度、选中/悬停/焦点、小窗口裁切、中英文、明暗主题。截图不能代替功能验收。
- **行为验收：** `zig build test-workbench` 覆盖布局、键盘、标签、文件树和预览；工作台隐藏窗口冒烟用 `zig build workbench -- --hidden-smoke`。人工实窗 IME/UIA/DPI 另计。
- **复用验收：** 通用模块由另一个示例或独立测试根通过 `build.zig` 导入，只依赖公开入口；纯解析测试不启动窗口。先检查已有 `base`、`net`、`proc`、`db`、`text` 和 `zig-kit`，不重复造轮子，不为复用控件引入第二套渲染栈。
- **产物验收：** 用 `scripts\build-app.bat` 打包 Windows x64 ReleaseSafe。冒烟通过后安装到 `dist/`，
  发布入口为 `dist/autocode.exe` 和 `dist/zigui-demo.exe`。若正在运行的 EXE 锁定了目标文件，
  关闭程序后重新打包；不要把旧 EXE 或 `zig-out/` 的开发产物当作新版交付。

## 5. 标注图：六个活动栏入口与管理菜单

以下按标注图红色编号排列。Rust 的 `crates/autocode/src/autocode.rs::initialize_panels` 加载并注册面板；
`crates/workspace/src/activity_bar.rs::entries` 从左右停靠区收集有图标和说明的面板，再按
`DEFAULT_ORDER` 排序。活动栏不是六个互不相关的按钮，面板身份也不等于其当前停靠位置。
下表 Rust 路径均相对 `crates/`。

| 编号与面板键 | Rust 源码入口 | 点击目标与首条验收场景 | Zig 现状 / 任务 |
|---|---|---|---|
| 1 `ProjectPanel` · 项目文件 | `project_panel/src/project_panel.rs`：`impl Panel for ProjectPanel`、`render_entry` | 打开并聚焦文件树，不切中央标签。选中文件才打开或激活预览；折叠状态在切换面板后保留。 | 文件树和只读预览已有；解绑中央标签：A11。 |
| 2 `SearchPanel` · 项目搜索 | `search/src/search_panel.rs`：`init`、`render_toolbar`、`render_results` | 焦点进入项目全文搜索框。在临时工作区搜索已知字符串，点击结果跳到对应文件和行。不是会话搜索，也不是按文件名查找。 | 未接入；S02。首版只读搜索和跳转，替换及过滤能力单列验收。 |
| 3 `GitPanel` · 源代码管理 | `git_ui/src/git_panel.rs`：`impl Panel for GitPanel`、`icon_label`、`render_changes_header` | 在临时 Git 仓库修改文件，打开面板看到真实变更；数量徽标开启时用同一份状态计算。无仓库和 Git 不可用要区分。 | 未接入；G01 先做状态与面板，diff、暂存、提交及分支留在 P4 各任务。 |
| 4 `OutlinePanel` · 文档大纲 | `outline_panel/src/outline_panel.rs`：`impl Panel for OutlinePanel`、`impl Render for OutlinePanel` | 打开当前文档的符号层级；点击符号跳到源位置。换文档后刷新；无符号和不支持的文档不伪造大纲。 | 未接入；L05，依赖编辑器导航和可用的符号提供者。 |
| 5 `DebugPanel` · 调试 | `debugger_ui/src/debugger_panel.rs`：`impl Panel for DebugPanel`；`debugger_ui/src/debugger_ui.rs::init` | 点击只打开调试面板，不启动进程。用户明确选择配置、执行启动后才开始 DAP 会话；在隔离样例验证断点、继续、停止。 | 未接入；S03，最后实施。 |
| 6 `AgentPanel` · 对话 | `agent_chat/src/agent_panel.rs`：`impl Panel for AgentPanel`、`render_toolbar` | 打开会话列表；选择某条会话才激活对应中央标签。示例以真实会话验证切换、草稿保留和重启恢复。 | 本次运行的本地会话已有；入口合同 A11，真实会话 A09。它不是 `ChatPanel`，后者可承载停靠的对话视图。 |
| 底部齿轮 · 管理 | `workspace/src/activity_bar.rs::render_settings_menu` | 打开菜单而不是切侧栏。Rust 项目有设置、键位、主题、图标主题、扩展；菜单关闭后恢复焦点。 | 与顶栏共享会话设置、主题选择和只读键位查看；扩展入口待 EXT 系列提供真实操作。 |

## 6. Zig 状态与交互合同

A11 将左停靠区的 `active`（稳定面板键）、`open` 和 `extent` 与中央 `active_tab` 分离。
首批入口复用文件树和本地会话。切换或收起面板不销毁其筛选、展开和选中状态；仅显式选中文件或会话才导航。
当前文件树有可导航行时优先聚焦已选行或首个可见行，空树聚焦面板本身；对话侧栏聚焦搜索框。
关闭侧栏后，会话页聚焦输入框，文件页聚焦当前标签。`Ctrl+Shift+E` 是项目面板焦点切换，回到中央时不收起面板；
可配置动作派发与其他面板的专用快捷键不由 A11 实现。

| 操作 | 必须发生 | 必须不发生 |
|---|---|---|
| 点击已收起或非活动的入口 | 激活对应停靠区和面板，打开并聚焦该面板的主要控件（如搜索框） | 切换中央标签或改变另一个停靠区的显隐 |
| 再点当前已打开入口 | 收起该停靠区，把键盘焦点交还中央；重新打开保持面板状态和尺寸 | 关闭中央标签、丢弃草稿或结束后台会话 |
| 面板内选择文件、搜索结果、符号或会话 | 发出明确的导航意图；仅此动作可打开或激活中央标签并跳到目标 | 因侧栏激活事件隐式导航 |
| 使用 `ToggleFocus` 键位 | 切换面板与中央的键盘焦点；默认返回中央但不关面板 | 把键位动作与点击已打开图标的动作混用 |
| 右键或拖动活动栏入口 | S04：右键按面板能力提供停靠位置、宽度模式、隐藏；拖动改变顺序，并在重启后恢复 | 重排时改变面板身份、活动标签或会话实例 |

Rust 证据：`workspace/src/dock.rs::panel_button_action` 对已打开入口返回 dock 的显隐动作，
否则返回面板动作；`activate_panel_button` 先聚焦再派发。`workspace/src/workspace.rs::toggle_panel_focus`
是独立键位语义，默认 `assets/settings/default.json` 的 `close_panel_on_toggle` 为 `false`。
`activity_bar.rs` 的测试已有打开、切换和收起用例。管理菜单并非停靠面板，不进入面板选择状态。

实现落点：`app/autocode/shell/` 管入口、停靠与焦点，`workbench.zig` 在帧外处理业务意图，复用
`project/`、`settings/`、`conversation.zig` 与公开 `zigui_ui` 控件。产品面板键和文案不进入 `pkg/ui`。
新面板具备真实内容才能作为已接通入口发布；中间版本不添加假结果、空白路由或无动作按钮来凑齐图标。

### 源码编辑器与定义跳转

可信工作区的 UTF-8 源码打开即进入编辑器，无需点击「编辑」。标签下只保留一行路径与快捷操作；正文无输入框边框并填满窗格。行号默认显示，可从「编辑器控制」切换。受限项目仍只读，Markdown 可按设置默认打开预览并切到源码；保存不会退出编辑器，磁盘冲突不会覆盖文件或丢弃草稿。

安装随包 Zig 扩展后，语言服务在匹配文档打开时自动准备。若需要授权，从底栏「授权语言服务器…」查看待执行程序并明确允许；没有常驻的启动按钮。将 [ZLS 0.17.0](https://github.com/zigtools/zls/releases/tag/0.17.0) 用于 Zig 0.17.1，可通过 `lsp.zls.binary.path` 指定 `zls.exe` 的绝对路径。将光标放在标识符上按 F12，打开工作区内的定义并定位到目标位置；私有文件不发给服务器，启动失败在底栏显示。

Rust 参考：`editor/src/editor.rs::register_visible_buffers` 注册文档，`autocode/src/autocode.rs::initialize_pane` 组装文档工具栏，`editor/src/navigation.rs::go_to_definition` 负责跳转。

### 搜索和文件

「设置 → 搜索和文件」分为搜索、文件查找器、文件扫描三组。`Ctrl+F` 和 `Ctrl+Shift+F` 使用同一套搜索匹配规则；项目搜索是否随输入运行可单独设置。`Ctrl+P` 使用文件查找器自己的忽略规则和图标设置，「跳过活动文件」只改变初始选中项，不移除结果。

扫描排除项和包含项在 `settings.json` 中维护：排除优先，包含可覆盖 Git 忽略。打开「文件扫描」可设置按需扫描深度和符号链接策略；链接目标必须留在工作区内。重开文件可恢复本窗口中的编辑位置；启用「删除时关闭文件」仅自动关闭已确认删除且没有未保存修改的文档。

## 7. 相邻入口与验收顺序

| 区域 | Rust 源码入口 | 产品动作与交付归属 |
|---|---|---|
| 顶部标题栏 | `title_bar/src/title_bar.rs::render`、`application_menu.rs` | 应用菜单、项目区和系统窗口按钮是不同入口。A13 做顶部菜单与基础动作；设置项依赖 S01，分支信息依赖 G01。 |
| 会话侧栏顶部 | `agent_chat/src/agent_panel.rs::render_toolbar` | `＋` 打开 Agent 新建菜单；书签切换已保存消息；服务器图标打开模型服务。A09 / A08。 |
| 中央标签栏 | `workspace/src/pane.rs::render_tab_bar`、`Split Pane` 菜单、`ToggleZoom` | 返回/前进针对中央导航历史，没历史时禁用；右侧是分屏与中央窗格缩放，不是侧栏开关。A12。 |
| 输入框 | `agent_chat/src/chat_view/composer.rs::render_pill`、`render_model_chip`、`render_send_button` | 附件入口、模型选择、语音与发送分别由真实能力驱动。A09 负责对话与模型选择；附件、语音分别验证，不用截图中的模型名或按钮代替能力。 |
| 终端标签栏 | `terminal_view/src/terminal_panel.rs::apply_tab_bar_buttons` | `＋` 新建独立终端标签，不是隐藏/显示终端。M04 验证会话独立、切换和关闭生命周期。 |

1. **先验 A11、A13，再推进 A12。** A13 已用现有停靠区和窗口命令接通首批顶栏菜单；实窗验收不与 A12 混记。
   A12 单独完成中央标签导航、分屏与缩放。A08/A09 按各自前置推进，不把已规划的后端能力当成已实现。
2. **接各阶段的真实消费者：** L05 大纲、G01 Git、M04 终端，以及 S01 管理、S02 搜索、S03 调试、S04 活动栏增强。
   保留总规划的依赖顺序，不为补齐截图提前引入 DAP 或扩展运行时。
3. **逐项验收：** `zig build test-workbench` 验证入口 → 面板 → 焦点 → 再次点击收起、中央标签不变、显式导航和状态恢复。
   搜索、Git、终端、Agent 分别用隔离数据验证真实结果。在等尺寸、等缩放下对比原生画面，人工核对悬停提示、
   键盘激活、焦点返回、右键和拖放；未执行的项留空。通过 `scripts\build-app.bat` 发布到 `dist/`。

任务状态与当前入口见 [实施任务列表](../tasks/04-实施任务列表.md)，产品范围和依赖顺序见
[规划设计](../../wiki/active/zigui/plan.md)。A01 已完成的是基础外壳，不代表六项入口或交互已复刻。

## 8. 产品用例如何驱动 `pkg/`

接手一个切片时，先用 §5–§7、§9 写清「哪个入口、打开什么、焦点去哪、显式导航、何时关闭、如何复验」。
然后沿 Zig 现有消费者和 `build.zig` 的 imports 核对公开 API。下表是初始盘点，不是公共包开工清单。

| 产品用例 | 先复用 | 什么情况下补公共能力 |
|---|---|---|
| A11 面板切换与显式导航 | `pkg/ui` 的图标按钮、分隔条、稳定 ID、测试器；应用已有文件树与会话 | 先在 `shell/` 实现面板选择规则。如果面板在下一轮布局建立时无法可靠接收焦点，再补最小通用聚焦 API，并用实际面板和独立控件验证。 |
| A12 标签导航、分屏与缩放 | `pkg/ui` 的布局、标签、分隔条；应用持有中央历史和窗格状态 | 只有现有布局或输入 API 不能表达已定义场景才扩展 `ui`；不把项目、文件或会话对象放进公共布局。 |
| A13 顶部应用菜单 | `ui.menu` 的锚定弹层、关闭和焦点恢复，现有 caption 命中区与窗口动作 | 先验证一个菜单切组、键盘选项和窄窗裁切；只有现有控件不能满足用例，才补通用的菜单栏交互或标题栏内容槽。命令表、快捷键与可用条件归应用。 |
| A08/A09 模型服务与会话 | `pkg/net` 的 HTTP/SSE、`pkg/proc` 的子进程与 JSONL、`pkg/db` 的 SQLite、`pkg/markdown` 的解析 | 先查对应后端的真实用例；仅补已证实的通用流式、取消、进程或存储缺口。后端协议、模型目录和会话 schema 留在应用。 |
| S02 搜索、L05 大纲、G01 Git | 文件快照与监听、`base` 后台任务、`ui` 列表；`text` 可供文档坐标转换，`proc` 可供 Git 进程管理 | 搜索过滤策略、结果导航和 Git 面板留在应用；待真实调用确定后再定符号查询、Git 状态解析等通用边界。 |
| M04 终端标签与 S03 调试面板 | 应用已有 ConPTY 逐行会话；`pkg/proc` 已有无界面子进程接口 | 真实终端场景需要 VT 网格、滚动缓冲和生命周期，才拆入 `proc`/`term`。调试按真实 DAP 用例再定传输边界，不先造通用调试框架。 |

在任务记录里列出：**产品任务 ID → 现有 API → 复用不了的具体用例 → 最小新增接口 → 消费者测试**。
没有具体缺口则只改产品代码；需要扩展公共包时，能力、首个产品调用、独立验证一起交付。

### 8.1 A09 输入区：Rust 行为、Zig 缺口与组件边界

以下是实施合同，不代表控件已经存在。尺寸、主题和文案按输入区的实际调用验收，不能以截图替代交互。

| Rust 行为与源码入口（相对 `crates/agent_chat/src/`） | Zig 现有能力与缺口 | 实施归属与验收 |
|---|---|---|
| `chat_view.rs::build`：多行输入随内容增长；Windows 默认 Enter 发送、Shift+Enter 换行，可改 Ctrl+Enter 发送。 | `ui.textField` 固定 `rows`，视觉行按硬换行计算；多行目前用 Ctrl+Enter 提交。 | 扩展现有 `ui.textField` 的可选自动高度、软换行和提交策略，不建第二个编辑器。布局、点击、上下键、选区、caret 与 IME 共用一份行映射；测试长行、中英混排、emoji、最大高度与组合确认不误发。现有表单默认行为不变。 |
| `chat_view/completion.rs`：`@` 文件引用、`/` 命令补全；只替换光标处的词，候选打开时 Enter／Tab 不发送。 | 现有项目索引和 `virtualListReveal` 可复用；IME caret 上报不是公开的补全定位接口，现有弹层会夺取编辑焦点。 | `pkg/ui` 补编辑位置／替换与保留输入焦点的候选弹层；候选排序、文件引用、已接通命令由应用提供。方向键选、Enter／Tab 确认、Esc 只关闭；保持词外文本，组合输入优先。 |
| `chat_view/composer.rs::render_model_chip`、`model_picker.rs::pick_model`：下拉搜索并选择当前会话的模型，档位按模型支持调整。 | `ui.select` 适合短、固定列表；主题和快速打开已有搜索列表；设置页挑选器是目录增删，不是会话单选。 | 从真实消费者提取共享的搜索单选列表，按稳定 ID 返回选择意图，搜索保持焦点、候选滚动可见；业务层校验并投影选中的 `model_id`。验收包含同名模型、取消不切换、另一会话不受影响、实际启动使用所选模型。 |
| `chat_view/composer.rs::render_send_button` / `render_footer`：圆形发送／停止、右下角圆环与向上弹出的详情卡。 | `ui.iconButton` 已有交互与 UIA；`ui.menu` 只能优先向下，`ui.tooltip` 是被动文本；`Canvas.ring` 只画静态整环。 | 扩展现有图标按钮样式与锚定弹层的方向／对齐；用公共绘制契约表达占比和未知值，业务底栏只读会话快照。验证窄窗不挤掉主按钮、Esc／点外关闭并恢复焦点。未知显示 `–`，不拿本次请求 token 数代替上下文。 |
| `chat_view/attachments.rs`：选择、粘贴和拖入图片；非图片路径走引用；预览、可移除，处理中不发送。 | Win32 已有单路径选择；`Clipboard` 只有文本，未见窗口文件拖放入口。`ui.image` 已能显示预览，不负责读取文件。 | 在平台层补多选、图片剪贴板与文件拖放；附件条组件只收状态及预览并返回移除／预览意图。宿主校验文件与大小、生成真实发送载荷；验证取消保留草稿、只带图片可提交、移除后不会发送。 |
| `chat_view.rs::render`、`session.rs::send_message`、`queue_panel.rs`：待确认替换输入区；运行中默认排队；停止后不自动发下一条。 | 已有草稿、增量消息、一次性授权、停止／重试和 `scrollYFollowEnd`；未接续聊与队列。 | 问题卡、队列行及输入区由产品组件组合；会话持有草稿、排队状态和授权，宿主处理运行。验收焦点接管与恢复、编辑队列还原原草稿、停止保留队列；用依赖上一轮信息的请求验证续聊。 |

组件入口以一次调用为目标：基础能力经 `zigui_ui` 的既有控件或最小扩展暴露；完整输入区先在
`app/autocode/shell/` 封装，调用方只传快照、受控草稿和组件状态，取回用户意图。只有确认公共消费需求、
能用独立宿主证明依赖闭包时，才晋升为 `pkg/components/` 的独立构建模块。模型目录、引擎协议、
权限决策、附件文件 I/O 和队列执行不进 UI 包。主题选择器与快速打开是验证搜索列表抽取的真实消费者。

每项同时验收独立控件和工作台调用：`test-ui` 覆盖编辑和弹层，`test-workbench` 覆盖键盘、焦点、草稿和
会话状态，`test-autocode-integration` 覆盖启动投影与载荷。实窗另验中英文 IME、Tab/UIA、文件拖放、
窄窗和 DPI；同尺寸截图只验证外形。

## 9. 顶部应用菜单

### 9.1 Rust 对标与 Zig 差距

- `crates/autocode/src/main.rs` 调用 `app_menus` / `cx.set_menus`，命令及分组定义在
  `crates/autocode/src/autocode/app_menus.rs`。Windows 用 `crates/title_bar/src/application_menu.rs`
  在客户端标题栏绘制菜单，不是系统窗口按钮附带的菜单。`build_menu_from_items` 按当前焦点上下文构建动作项，
  保留禁用和勾选态，并在这一实现中展开一层子菜单；截图里的设置与键位项因此直接出现在应用下拉里。
- `ApplicationMenu::all_menus_shown` 在菜单开启、待开、常显或无障碍模式下显示完整菜单栏。
  默认 `assets/settings/default.json` 的 `title_bar.show_menus` 为 `false`；不要把截图中展开的状态当作默认态。
  `render_standard_menu` 处理悬停切组，`navigate_menus_in_direction` 处理左右方向键，
  `assets/keymaps/default-windows.json` 定义 `F10` 打开应用菜单。
- `crates/title_bar/src/title_bar.rs::render` 区分菜单、项目/工作树/分支和窗口控件：默认紧凑模式下菜单展开时
  项目信息让出空间；无障碍模式下仍可访问项目信息；启用常显菜单时有独立的项目行。Zig 首批菜单由
  `app/autocode/shell/menus/app_menu.zig` 绘制，复用窗口按钮；常显设置、分支和工作树切换不在 A13 首批范围。

### 9.2 分组与命令交付

| Rust 分组（按显示顺序） | Zig 对应动作与依赖 |
|---|---|
| `autocode` | 已接「退出」「设置」「选择主题」「查看键位」。快捷主题支持按名搜索、预览和会话确认；设置显示当前主题并保留浅色、深色及恢复启动配置的快捷项。密度和语言同样仅本次运行有效。配置写入、键位编辑与图标主题尚未接入。 |
| 文件 | 「打开文件」和「打开文件夹」共用 Windows 系统选择器，快捷键分别为 `Ctrl+O`、`Ctrl+K` 后 `Ctrl+O`。项目内文件复用现有文件树；项目外文件以其父目录为工作区。取消保留现状；文件仍为只读预览，保存随 P2。 |
| 编辑、选区 | `Ctrl+F` 查找当前只读文档，`Ctrl+Shift+F` 在项目内查找。撤销、剪切、粘贴和选区命令随编辑能力接入。 |
| 查看 | 左侧栏与底部终端保留原有显隐行为；「项目面板」打开并聚焦项目树，不切中央标签。 |
| 转到 | 返回／前进与工具栏共用历史；`Ctrl+P`／`Ctrl+E` 按文件名或相对路径打开只读预览；`Ctrl+G` 转到行／列；`F1`／`Ctrl+Shift+P` 搜索当前可执行命令。符号导航未接入。 |
| 运行 | 随 S03 接调试及相关动作；打开菜单不启动任何进程。 |
| 窗口 | A13 复用现有最小化与最大化/还原动作。 |
| 帮助 | 保留 Rust 参考版的条目位置；未接通时禁用。 |

**A13 保留紧凑入口，展开后按 Rust Windows 版顺序展示九组菜单**：`autocode / 文件 / 编辑 / 选区 / 查看 / 转到 / 运行 / 窗口 / 帮助`。设置子菜单按参考平铺；未接通的菜单项保留为禁用项，不进入键盘候选、不派发动作，也不代表功能已实现。
底部齿轮仍是 S01 的另一个入口；同一个设置动作从任何入口触发都走同一处理逻辑，不建第二套设置界面。
设置页复用 Zigui 单层对话框与可访问按钮，向宿主发出会话偏好变更意图，不读写配置。关闭后恢复原焦点；
对话框打开时 UIA 仅暴露当前层可见节点，背景节点的 Invoke、Toggle、SetValue 不可执行。嵌套弹层另行验收。

### 9.3 状态、焦点和验收

1. **紧凑 → 展开：** 点击菜单图标或按 `F10`，打开应用菜单并让焦点进入可用项。菜单打开时，鼠标悬停和左右键
   可切换分组；上下键跳过禁用项，`Enter` 只执行可用动作。可用性由应用状态给出，不由文案决定。
2. **关闭与派发：** `Esc` 或点外部关闭且不执行命令，恢复打开前仍可用的焦点；若目标已消失，回到当前中央区域。
   已执行的导航命令以目标焦点为准。按键不能同时落到中央输入框，同次动作只派发一次；组合输入时不抢按键。
3. **标题栏边界：** 菜单可点区域不能触发拖窗，空白区域仍可拖；菜单层覆盖工作区且不能超出窗口。
   展开时为可用菜单组腾空间，不改变侧栏、标签或终端状态。窄窗保持入口可达；中英文切换不重置工作区。
4. **证据：** `zig build test-workbench` 覆盖打开、跨组、取消、焦点返回和命令结果；如修改公共控件，补独立消费者检查。
   人工用同窗口尺寸、DPI、语言和相同的菜单展开状态对照两版；实测 `F10`、方向键、`Esc`、拖拽和点击命令，
   不用启动页截图替代。实窗验收分别记录菜单、命令结果及仍缺的分组；发布继续走 `scripts\build-app.bat` → `dist/`。

## 10. 命名主题选择器（S01）

- Rust 快捷入口：`theme_selector/src/theme_selector.rs` 用 `Picker::uniform_list` 浏览 `ThemeRegistry`；深色在前，组内按名称排序。高亮触发预览，勾选表示打开时的主题。未确认关闭恢复原设置。设置页的轻量下拉则确认才更新所选字段，不做浏览预览。
- Autocode 枚举内置、`theme.json` 和已启用扩展的命名主题，按名称投影到 `ui.Theme`。选择器支持搜索、即时预览和回滚；筛选后按稳定身份恢复，零结果不允许确认。轻量设置下拉仍只改会话状态。
  首段搜索为不区分 ASCII 大小写的子序列匹配，结果保持目录顺序；不复刻 Rust 模糊评分。
- Zigui 公共能力：搜索框持有编辑焦点，方向键浏览候选，IME 优先；等高列表按索引滚入视口。单层模态隔离鼠标、键盘、滚轮和 UIA；关闭恢复原焦点。公共层不接触主题配置和安装。
- 命名主题选择器确认后才局部更新 `settings.json`，保留无关键、注释及另一侧的浅色／深色主题；必要时更新外观模式以显示所选主题。先验证新快照，再原子替换配置并关闭选择器；失败保留选择供重试。正常启动默认使用 EXE 同级的 `data/`，`--config-dir` 可覆盖。
- 完整效果分项：编辑器语法颜色和斜体、终端颜色、Windows 桌面背景合成分别验收；颜色 alpha 不等于背景模糊。扩展安装需真实安装流程，不加占位按钮。
- 首段验收：同为深色的两个命名主题配色不同；选中行可见；零结果 Enter 不误确认；Esc/点外恢复主题、焦点和草稿；确认后重新打开时勾选新主题。Windows 实窗 IME/UIA/DPI 单列。

## 11. 扩展支持

**状态：EXT01 离线主题包已接通，EXT02–EXT10 未实施。** 包格式、宿主生命周期、授权、各类贡献、扩展管理页、进程协议与在线分发的完整设计见[扩展设计](09-Autocode扩展设计.md)；本节保留总体边界与 EXT01 交付记录，细节冲突时以扩展设计为准。Autocode 宿主负责扩展目录、安装/启停、信任和进程生命周期；扩展管理页只消费宿主快照、发出操作意图。普通 `zigui_ui` 消费者不依赖扩展清单解析、市场客户端或扩展运行时。Zig Desk 迁移不作为前置。

扩展页分别呈现「已安装」「已启用」和「贡献可用」：例如 LSP 包已安装，但用户未授权程序或本地程序缺失时，不显示为可用。扩展页入口随真实导入与管理动作交付，不先做占位市场。

### 11.1 Rust 参考与兼容边界

- `extension/src/extension_manifest.rs::ExtensionManifest` 区分数据贡献、语言服务器、调试适配器和 `lib`。`extension_host/src/extension_host.rs` 扫描 `themes/`、`icon_themes/`、`languages/<name>/config.toml` 与查询文件；主题注册和 WASM 加载是不同路径。安装主题后，`extensions_ui::on_extension_installed` 只打开筛选后的选择器，不自动切主题。
- `theme_extension/src/theme_extension.rs` 把主题 JSON 和图标素材交给主题注册表。兼容以真实包验证过的 `extension.toml`、主题 JSON、语言配置与查询字段为准；不因为能解析清单就声称能运行包。遇到不支持的贡献明确报告；从混合包取纯数据时要求用户显式选择，不标成整包兼容。
- `extension_api/src/extension_api.rs` 的 `language_server_command` 和 `get_dap_binary` 等回调能动态决定命令、安装和启动参数。Rust 宿主从已加载的 WASM 注册这些服务；同名清单表不是可执行描述。Zig 版首批用已安装、经用户授权的本地程序和声明式参数。依赖动态回调的现成包需要专门的适配或未来的 WIT/运行时兼容，不保证原样运行。

### 11.2 生命周期和信任边界

- 从用户明确选择的本地包导入，只写 Zig 版受管目录；不扫描或修改 Rust Autocode 的正式目录。限制清单与资源的数量和大小，只读取包内允许的普通文件；拒绝越界路径、链接和外部图标引用。整包验证成功才发布注册快照；失败保留旧版本和当前选择。若以后接在线分发，独立验收来源、版本、完整性校验与回滚。
- 按包 ID、版本及贡献类型记录来源，不以界面标签标识资源。首批主题解析优先级为显式 `theme.json` > 已启用主题包 > 内置主题；同级包贡献重名则拒绝激活冲突包，跨级覆盖须可见。停用或卸载后重新解析有效贡献；使用中的主题或图标回退，编辑器草稿和布局不重置，借用旧快照的会话安全结束后再释放。
- 安装、列出或打开调试面板本身不执行包内程序。LSP 与 DAP 仅在相应显式授权及激活条件下运行；直接传 argv，不拼 shell 命令，不默认继承应用凭据。关闭工作区或停用包时停止并回收归属进程；不把子进程隔离误称为沙箱。真实扩展测试用隔离目录和受控工作区。

### 11.3 分阶段交付与验收

| 任务 | 首个真实消费者与前置 | 完成证据 |
|---|---|---|
| EXT01 · 主题与包生命周期 | S01 命名主题选择器；复用 `settings.Config` 的主题解析与投影。先用真实离线 Catppuccin 包，不引入 WASM。 | 导入→只浏览该包主题→预览/取消→确认；重启能发现已装包；非法或冲突包不破坏原快照；停用或卸载当前主题有可验证回退。选择是否写 `settings.json` 仍归 S01。 |
| EXT02 · 图标主题 | EXT01 + 项目树和标签的文件/目录图标消费者。 | 真包的文件名、后缀、目录图标有稳定匹配顺序；缺失资源回退内置图标，坏路径或外部引用被拒绝；切换后保留展开和选中。 |
| EXT03 · 语言 | EXT01 + P2 语法/编辑器；用 HTML `config.toml` 和查询，语法先绑定随程序构建的受信 tree-sitter grammar。 | 扩展名识别、实际高亮和增量编辑；缺少或不兼容 grammar 明确报告并退回纯文本。外来 grammar 二进制支持单独验收，不从包内加载任意 DLL。 |
| EXT04 · 语言服务器 | EXT01 + EXT03 的语言注册接口 + P3 LSP 客户端和 Content-Length 分帧；为 Zig 语言绑定本地 `zls`，不依赖 HTML 语言包。 | 打开匹配文件才激活已授权服务；验 `initialize`、文档同步、诊断和跳转。关闭工作区及停用包后回收进程；取消请求后不采纳迟到结果。仅识别 manifest 不计通过。 |
| EXT05 · 调试适配器 | EXT01 + DAP 客户端；与 S03 共用首个端到端调试场景，用已安装、受信的适配器调试隔离样例。 | 打开面板不启动；显式 launch 后断点命中、继续、停止并回收适配器及受管调试进程；缺失、失败和权限拒绝状态有真实反馈。DAP 的 attach 和适配器专属配置转换另验，不宣称全量兼容。 |

- 2026-11-27 · EXT01–EXT05：对照 Rust 扩展清单、主题注册和可执行回调，更新规划、概要与任务。本轮仅文档，未运行构建或扩展。下一步做 EXT01：用隔离目录导入一个包含真实 Catppuccin JSON 和许可的主题包，验证导入、预览、重启发现和卸载回退，再接扩展页。

### 11.4 EXT01 离线闭环

`autocode-extensions [--config-dir <目录>]` 支持 `install <包目录> [--replace] [--dev]`、`list`、`enable <ID>`、`disable <ID>`、`uninstall <ID>`、`reinstall <ID>`。包是包含清单与许可证的解压目录；资源规则见[扩展设计](09-Autocode扩展设计.md)。

EXT06 起登记改为 `<目录>/extensions/index.json` 加 `installed/<ID>/` 校验副本，见[扩展设计 §5](09-Autocode扩展设计.md#5-宿主目录登记与生命周期)。旧 `.autocode-theme-packs.json` 在启动时照常读取，第一次管理命令把它迁移为新格式后删除。

安装不自动改主题。`autocode --theme-pack <ID>` 可直接打开只含该包配色主题的选择器，普通入口显示全部。外部 CLI 变更在下次启动或扩展页操作刷新时读入；配置指向缺失主题时回退。

Windows 发布版可直接双击 `dist/autocode.exe`。工作台与 CLI 共用 EXE 同级的 `data/`，需要时自动创建；已有独立 Zig 配置目录仍可通过 `--config-dir` 打开，不自动迁移。工作台和 Demo 的日志写入 EXE 同级 `logs/`。命令行使用示例：

```powershell
.\dist\autocode-extensions.exe install .\examples\extensions\catppuccin
.\dist\autocode-extensions.exe list
.\dist\autocode.exe --theme-pack catppuccin
.\dist\autocode-extensions.exe disable catppuccin
.\dist\autocode-extensions.exe enable catppuccin
.\dist\autocode-extensions.exe uninstall catppuccin
```

- 2026-11-27 · EXT01：主题包读取和原子登记位于 `app/autocode/settings/`；`theme_cli.zig` 提供管理命令，工作台复用命名主题选择器。
- `zig fmt --check build.zig app/autocode`、`zig build test-workbench --summary all` 通过（9/9 步骤，35/35 项当次执行）；覆盖冲突、越界路径、混合包、坏 JSON、显式覆盖和回退。`scripts/build-app.bat` 的 Windows x64 ReleaseSafe 冒烟和安装通过。
- 隔离目录用 Rust 参考仓库的 Catppuccin JSON 和 MIT 许可验收：移走源目录后重新启动仍可发现，`--theme-pack catppuccin --hidden-smoke` 验证预览、Esc 回滚与会话确认；停用及卸载后的工作台截图与默认配置逐字节一致，`settings.json` 原文不变。包筛选截图见 `dist/workbench-theme-pack.png`。
- 扩展页现在复用同一安装登记；导入配色包后刷新目录并打开该包选择器，不自动切换主题。实窗文件夹选择和 IME/UIA/DPI 仍待验；不提供在线市场或启用 WASM。

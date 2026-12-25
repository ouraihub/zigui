# AutoCode

本仓库包含 Zigui 原生 UI 与基础包，以及使用这些包的 AutoCode 桌面工作台。下文介绍 Windows 打包、调试和排障。

- **了解系统**：[系统现状](docs/README.md) · [产品需求](docs/01-产品需求.md) · [概要设计](docs/02-概要设计.md) · [工程规范](docs/05-工程规范.md)
- **开发与维护**：[Wiki 索引](wiki/index.md)汇总现行设计、工程规范和专题资料。编码助手另读[协作指引](AGENTS.md)。
- **产品进度**：[实施任务列表](docs/tasks/04-实施任务列表.md)记录验收状态。

## 开发工具链

使用 [Zig 0.17.1](https://ziglang.org/download/)。公共包开发不要求安装 ZLS；编辑器语言服务可选用 [ZLS 0.17.0](https://zigtools.org/zls/install/)。工具来源和升级要求见[工程规范](docs/05-工程规范.md#工具链与平台)。

**Windows** 可使用 Scoop。仅安装缺少的工具；先核对版本，若包源版本不符请改用匹配的官方发行包，不要锁定错误版本。

```powershell
scoop install zig zls
zig version
zls --version
# 确认为 0.17.1 和 0.17.0 后：
scoop hold zig
scoop hold zls
zig build test-integration -Dstrict-tests=true
```

测试默认从可信的 `PATH` 查找 `zls.exe`。需要指定版本时，在当前 PowerShell 会话设置 `$env:AUTOCODE_TEST_ZLS = Join-Path (scoop prefix zls) 'zls.exe'`，或指定其他可信安装的绝对路径。显式设置优先；旧路径失效时请修正或移除该变量。用户级环境变量变更后需重新打开终端和开发工具。

**macOS / Linux** 可通过官方发行包、Homebrew 或系统包管理器安装匹配的工具，将可执行文件所在目录加入 `PATH`。用 `zig version` 和按需执行的 `zls --version` 检查版本。可从 `zig build check-layout` 或 `zig build test-base` 开始；AutoCode 原生桌面与严格发布验证目前只支持 Windows。

## Windows 打包与清理

`scripts\build-app.bat [none|light|full]` 使用 Zig 0.17.1 构建 Windows x64 ReleaseSafe，隐藏窗口冒烟通过后安装到 `dist\`。

| 参数 | 打包成功后的操作 |
| --- | --- |
| `light`（默认） | 清理项目根目录的 `.zig-cache\`，下次构建会重建本地缓存。 |
| `none` | 保留中间产物，适合短时间内重复打包。 |
| `full` | 额外清理 `zig-out\` 下已知位置的 Autocode、扩展工具和 Demo 的 EXE/PDB。 |

清理保留 `dist\`（含用户数据）、运行日志、验收截图、全局 Zig 缓存和项目依赖。构建、冒烟或安装失败时保留中间产物。
清理失败时脚本返回非零状态，已安装的发布文件仍可使用。可单独重试 `scripts\clean.bat light`。
直接运行 `scripts\clean.bat` 默认使用 `full`。清理前请先结束使用本地缓存的其他构建。

各项目的正式入口、产物和保护范围见[打包契约](wiki/active/contracts/packaging.md)。给其他项目适配脚本时参考 [Windows 打包与清理规范](docs/topics/13-Windows打包与清理规范.md)。

## 版本发布（审核式）

`zig build release` **只生成计划**，不改版本、不提交、不打标签。审核发布通过 PATH 调用三个独立 CLI。从[兼容矩阵](wiki/active/compatibility.md#zigui-审核发布工具)下载 Windows x64 正式版，核对 ZIP 的 SHA-256，解压后把三个 EXE 所在目录加入 PATH。打开新终端，用各工具的 `--version` 确认版本。普通编译和 BAT 打包不需要这三个工具。

在干净的非浅克隆根目录操作，先同步全部标签，确认 `origin`、分支和待发提交。首次按[配置](zig-release.json)的历史分界审核，**不是**把 ZON 里的开发版本当作已发布标签。下面用 PowerShell 7.3+ 演示，版本策略可换成 `minor`、`major` 或明确的三段版本号。

```powershell
$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true
zig-publish check
zig build release -- --bump patch
$plan = '.zig-release/plan.json'
$p = Get-Content -Raw $plan | ConvertFrom-Json
$p | Select-Object base_ref,code_head,proposed_version,proposed_tag,changelog_preview
zig-wiki report --release-plan $plan
```

对照 [发布契约](wiki/active/contracts/packaging.md#发布计划与构建凭证)审核范围、变更说明和每条验证证据。未解决的阻塞项不得继续。通过[Windows 严格发布测试](wiki/active/zigui/engineering.md#windows-发布前置条件)和必需的人工验收后，再构建该计划的候选包：

```powershell
zig build test-release -Dtarget=x86_64-windows-gnu -Doptimize=ReleaseSafe "-Drelease-version=$($p.proposed_version)" --summary all
zig-publish build --release-plan $plan --mode none
zig-publish verify --release-plan $plan
```

核对 `dist/` 后仅在授权发版时执行 `zig build release-finalize -- --yes`。它会复核计划、Wiki、EXE 版本和构建凭证，更新 `build.zig.zon` 与 `CHANGELOG.md`，生成本地提交和标签。不会自动推送或创建 GitHub Release。计划文件不覆盖；下轮先将旧计划移出默认路径。失败先查工作树、提交和标签，不盲目重试。

工具命令失败时，用对应的 `zig-wiki logs --last`、`zig-publish logs --last` 或 `zig-release logs --last` 查看最近一条本机诊断。

## 语言与调试

- 在可信工作区中，调试面板的「+」打开「运行 / 调试 / 附加 / 启动」；选择任务或启动目标后直接执行，无需再次授权。
- 在「扩展」页安装对应语言包。C/C++ 调试可在打开源文件后新建调试会话，选择 LLDB DAP 或 CodeLLDB，填入带调试符号的工作区内 `.exe` 和断点行。
- Python：安装 Python 扩展，在选定的解释器环境中安装 `debugpy`，打开 `.py` 后新建调试会话。目标留空时运行当前脚本；解释器留空时使用 `PATH` 中的 `python.exe`。可填写工作区外的虚拟环境解释器绝对路径。
- C#：安装 C# 扩展，用 `dotnet build` 生成带 PDB 的 Debug 构建。打开 `.cs`，新建调试会话并填写工作区相对的 `.dll` 路径和断点行。需要本机 .NET 和 NetCoreDbg；可填写 `netcoredbg.exe` 的绝对路径，留空时从 `PATH` 查找。若 NetCoreDbg 启动失败，优先将其解压到不含非 ASCII 字符的目录（Windows 实测该安装路径会影响启动）。
- Svelte、Astro 和 Tailwind 的 npm 服务可把 `lsp.<服务器 ID>.binary.path` 指向本机 `node.exe`，并在 `binary.arguments` 中填写服务入口的绝对路径与 `--stdio`。Astro 还需设置 `lsp.astro-language-server.initialization_options.typescript.tsdk` 为本机 TypeScript 的 `lib` 目录。每个文件只使用一个语言服务器；可在语言设置中优先选 `tailwindcss-language-server`。

## 日志与调用链排查

普通日志保存在 EXE 同级的 `logs/autocode.YYYY-MM-DD.trace.log`，每条一行纯文本：

```text
[2026-12-05T10:42:07.037Z ERR] TraceId:05b287fe7fd7d54b|app.search.failed|outcome=failed|elapsed_ms=37|code=E0008
```

在 `dist` 目录运行 `rg -F 'TraceId:05b287fe7fd7d54b' .\logs -g '*.trace.log*'` 可跨日期和轮转文件搜索。
「设置 → 开发者 → 日志」中的日志级别是最低级别。选「警告」时显示警告和错误，选「调试」时显示所有级别。切换后列表、计数和复制范围立即更新，不删除历史记录。「全部模块」按 `ui`、`app` 等来源筛选。也能读旧版带日期的 JSONL 和独立崩溃日志。

控制台镜像默认关闭。在 PowerShell 中启用后，从当前终端启动 Autocode：

```powershell
$env:AUTOCODE_LOG_CONSOLE = 'trace'
Start-Process .\dist\autocode.exe -NoNewWindow -Wait
Remove-Item Env:AUTOCODE_LOG_CONSOLE
```

日志写到 `stderr`，时间为 UTC。有 Trace ID 时显示完整 ID；终端已启用 ANSI 颜色时给级别上色，重定向到文件时为纯文本。需要保存时，可给 `Start-Process` 加 `-RedirectStandardError .\trace.log`。
日志级别仍由设置或 `AUTOCODE_LOG` 控制；`off` 禁用普通日志。开启镜像不会弹出控制台窗口，也不影响磁盘日志或日志页。

对话显示「本轮失败」时，使用同一 Trace ID 找到 `app.agent.turn.finished`，查看原始日志或「复制当前日志」的 `phase` 和 `reason`。`prepare/credential` 表示无法读取本机保存的密钥，可在模型服务中重新录入；`launch` 表示引擎进程启动失败；`rpc/rejected` 表示引擎拒绝请求。日志不记录密钥、对话内容或引擎原始错误文本。

## 启动性能诊断

在 PowerShell 临时设置 `$env:AUTOCODE_STARTUP_TIMING = '1'`，用 `Start-Process .\dist\autocode.exe -Wait -RedirectStandardError .\startup.txt` 正常启动。报告首帧后写到 `stderr`，单位为微秒；不写入普通日志，不需要打开 Debug。`shown` 是窗口显示调用结束，`presented` 是第一帧内容提交（不是 DWM 上屏时间），`ready` 是进入消息循环前；三者都以进入 Autocode `main` 后为起点。`gpu_init` 包含在 `window_init` 中，不要相加。隐藏冒烟、截图和直接转发到已有窗口不输出报告。

`window_init` 可拆为建窗（`create_hwnd`）、DPI/句柄绑定（`bind_hwnd`）、定位（`place_window`）、GPU、计时器、显示（`show_window`）及前后开销。某段如果同步构建了帧，还会输出 `*_frames`、`*_view_us`（视图、布局和绘制准备）与 `*_cpu_us`（CPU 光栅化）；后两项已经包含在该段耗时内。

`gpu_init` 还细分为 D3D11 运行库加载、设备创建、着色器对象创建、管线状态和交换链。`gpu_shader_create` 是驱动创建三个着色器对象的累计耗时；应用启动不再编译 HLSL。

`restore_session` 下可看会话状态读取（`session_read`）、工作区打开（`workspace_open`，含目录校验、工作线程启动、信任检查、草稿读取和最近项目登记）与文件预览请求（`preview_request`）。`session_write` 记录启动期间实际发生的会话状态写入，可能落在首帧回调内。`first_frame_*` 拆分显式首帧的前置回调、视图构建、CPU 光栅化和后置回调；这些数字是总耗时的子项，不重复求和。

恢复到可见的文本标签时，另外输出一条 `autocode.startup.document`：`frame_built` 是内容就绪并完成视图构建的时刻（从 `main` 起算，不是提交或上屏时间），`editable` 表示该帧是否装入了可编辑缓冲区，`index`、`highlight`、`editor` 是各自耗时。窗口的第一帧可能只有加载状态。

恢复可见的文件标签时，正常情况下先提交文件内容，再加载目录树和 Git；窗口不可见或渲染迟迟未完成时，不会一直等待。`autocode.startup.workspace` 分别记录文件帧提交（`document_presented`）、目录树就绪（`tree`）、分支显示（`git_branch`）和行标记结果（`git_markers`）；无对应结果时不输出该项。

目录树或文件查找索引正在扫描时，切换文件会优先读取最新选中的文件。目录扫描继续进行，Git 行标记随后更新。

测完运行 `Remove-Item Env:AUTOCODE_STARTUP_TIMING` 恢复默认行为。比较多次启动时保持同一 EXE 和配置，分别记录首次运行和后续运行。

## 参考与来源

- PlatformIO 配置高亮查询源自 [zed-platformio v0.0.2](https://github.com/weirdo-adam/zed-platformio/tree/db1883b6e28eb31ba19ef7715c1fbe73ed124bac)，INI 解析器来自 [tree-sitter-ini](https://github.com/justinmk/tree-sitter-ini/tree/e4018b5176132b4f3c5d6e61cea383f42288d0f5)。
- 嵌入式任务调用本机工具，按 [PlatformIO Core CLI](https://docs.platformio.org/en/latest/core/userguide/cmd_run.html) 和 [Keil µVision 命令行](https://www.keil.com/support/man/docs/uv4/uv4_commandline.asp) 实现。
- C/C++、C#、Python、CSS 的解析器和高亮查询来自 [Tree-sitter grammars](https://github.com/tree-sitter)；TypeScript/TSX 使用 [Zed 的 TypeScript 语法分支](https://github.com/zed-industries/tree-sitter-typescript/tree/e2c53597d6a5d9cf7bbe8dccde576fe1e46c5899)和 [JavaScript 基础查询](https://github.com/tree-sitter/tree-sitter-javascript/tree/v0.23.1)。
- Svelte / Astro 的查询来自 [Svelte 扩展](https://github.com/zed-extensions/svelte/tree/ca6c2c6c891583a23820d9b23772e116426cc57d)和 [Astro 扩展](https://github.com/zed-extensions/astro/tree/1f08b4175c2c79d79af4ca950db30f5a83999d5f)，解析器来自 [tree-sitter-svelte](https://github.com/tree-sitter-grammars/tree-sitter-svelte/tree/3f06f705410683adb17d146b5eca28c62fe81ba6)与 [tree-sitter-astro](https://github.com/virchau13/tree-sitter-astro/tree/4be180759ec13651f72bacee65fa477c64222a1a)。Tailwind 使用 [Tailwind CSS IntelliSense](https://github.com/tailwindlabs/tailwindcss-intellisense) 的语言服务。

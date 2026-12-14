---
id: contracts.packaging
kind: contract
status: active
owner: ecosystem
updated: 2026-12-14
code_refs:
  - scripts/build-app.bat
  - scripts/clean.bat
  - tools/build_autocode.zig
  - tools/build_release.zig
  - app/autocode/features/update_check.zig
  - zig-release.json
  - tools/build_default_icons.zig
  - zig-publish.json
contract_refs:
  - docs/topics/13-Windows打包与清理规范.md
verified_by:
  - 7ed288ecf5f63a22a17945fb699347c9b2f8b854
  - 34f1a6cb1448b0ae97846a6bf74d3146a103be7c
supersedes: []
---

# Windows 发布差异

**验证范围**：`7ed288e` 记录 BAT 隐藏冒烟、安装和清理通过，10 个非发布文件摘要未变。`34f1a6c` 的[交付复验](../../../docs/archive/ecosystem/17-Zig应用生态统一实施任务列表.md#2026-12-14--跨仓最终评审修复)中，`zig-publish check` 展开 5070 项，另在临时仓库验证计划凭证；未重跑六组冷构建。

各工作树以自身 `scripts/build-app.bat` 和 `scripts/clean.bat` 为正式入口。模式 none 不删、成功默认 light、单独清理默认 full；full 只额外删除白名单文件。下表是现行脚本的行为，非自动迁移声明。验收 PS1 不算发布入口。

| 项目 | build | smoke | install 到本项目 dist | clean | preserve |
|---|---|---|---|---|---|
| zigui | fmt、demo/workbench、install | 两个隐藏窗口 | 三个 EXE、catalog、Symbols 许可 | 本地缓存；full 增列指定 EXE/PDB | 配置、数据、日志、截图 |
| zig-kit | test、test-chat-ui、examples | 离屏 PNG | 桌面示例、NanoUI 许可 | 编译缓存；full 增列示例文件 | curl 静态库、PNG |
| zig-desk | test install | 双离屏 PNG | 工作台、平台探针、六个许可 | 编译缓存；full 增列两个程序相关文件 | Kit 共享 curl、数据、截图 |
| Query | pnpm 冻结、verify、嵌入、Zig test、双构建 | 独立 ID 种子归档 | 生产 EXE、Loader、许可 | 本地缓存；full 仅默认暂存文件 | 自定义 prefix、数据库、SDK、依赖 |

所有项目先完成验收再清理，清理入口保留 `dist/`。输入工具链见[兼容矩阵](../compatibility.md)。

R04 对照后，Zigui 与 Portico 的正式入口继续使用 `scripts/build-app.bat`。`zig-publish` 可用于试验打包、产物核验与清理预览。桌面 Workbench 的编排及旧产物迁移职责收敛后，再复评入口切换。实测见[打包入口评估](../../../docs/archive/ecosystem/17-Zig应用生态统一实施任务列表.md#2026-12-14--r04--打包入口评估)。

## 发布计划与构建凭证

Zigui 通过[独立 CLI](../../../README.md#版本发布审核式)管理版本，BAT 仍是日常正式打包入口。审核式版本发布使用计划绑定的候选包，不能用普通 BAT 输出代替凭证，也不能在确认前用 BAT 重装 `dist/`。

- **范围**：[配置](../../../zig-release.json)指定 `initialBase` 为最后一笔旧协议提交 `7ed288ecf5f63a22a17945fb699347c9b2f8b854`。该提交及其祖先不进入提交审核或自动更新日志，不代表它们通过审核。首次计划需确认 `base_ref` 为此完整 SHA，逐笔检查之后的非合并提交，包括 `34f1a6c` 和 `749bf5c`。没有可达版本标签时按 `0.0.0` 计算首次递增；有真实版本标签后按标签起算。不得移动分界来跳过新提交，不得用临时标签代替历史审核。
- **版本**：`zig build release` 生成计划，`zig-publish build --release-plan .zig-release/plan.json` 将 `proposed_version` 作为 `-Drelease-version` 传给构建。AutoCode 更新检查和三个 EXE 的 Windows 版本资源使用同一输入。普通编译仍取 `build.zig.zon`，即使存在旧计划。版本为三段十进制数，每段不超过 65535，PE 文件和产品版本的第 4 段固定为 0。
- **核验**：安装前和 `zig-publish verify --release-plan .zig-release/plan.json` 均核对三份 PE 版本。`zig-out/zig-publish-receipt.json` 绑定代码提交、计划和清单摘要、目标及已安装文件摘要；凭证只在可信本机有效，不提交，不是签名。`reviewedOnly` 禁用传统交互入口。`release-finalize` 用同一配置重算标签与计划，并复查 Wiki、影响报告和凭证；不能代替严格测试、人工验收和发布批准。

### 工具调用方式

新版审核构建只接受本轮重新生成的暂存文件，旧版凭证需重新构建。EXE 审核发布使用完整清单，构建参数显式传 `{release-version}`，每份 EXE 均启用 `check_release_version`。简化配置仅用于日常打包和运行。Zigui 现有清单已经声明两项要求。此前发布的历史凭证不作改写。

独立 CLI 与项目级构建依赖使用同一份项目配置。`--planned` 是默认计划路径的显式短写；自定义计划仍用 `--release-plan FILE`。Zigui 沿用上面的独立 CLI 入口，原打包脚本与本地版本确认分开。历史设计与发布范围见[工具链验收归档](../../../docs/archive/toolchain/19-Zig开发工具链实施任务列表.md)。

## Portico 发布试运行 R02

[脚本变更 `e636806..3ea45f1`](https://github.com/ouraihub/portico/compare/e6368069f95401d3c8f999c05b65852fb5fa1887..3ea45f1acc9139b78bed5840b622c8582c65baa5)为根目录和四个示例引入统一的 BAT 入口，桌面 Workbench 的原 BAT/PowerShell 发布链由新的 `scripts/build-app.bat` 接手。五份 `zig-publish.json` 已回迁 Portico 主工作树，版本见[兼容矩阵](../compatibility.md)。在下表各项目根执行，无需试验工作树。BAT 是正式发布入口。

| 目标 | 管理的 `dist/` 相对路径 | 验收 |
|---|---|---|
| 根目录 | `hello.exe`、`users.exe`、`resources/application.zon` | `check test test-compile-errors install`，已有 ZON 保留 |
| `examples/desktop` | `portico-desktop-example.exe`、`WebView2Loader.dll`、`WebView2-LICENSE.txt` | Zig 测试、GUI PE、Loader 摘要和许可 |
| `examples/personal-workbench` | `personal-workbench.exe` | 临时 SQLite 数据目录中的 `/login` |
| `examples/ssr-svelte` | `ssr-svelte.exe` | Zig 测试、控制台 PE |
| `examples/workbench-desktop` | `workbench-desktop.exe`、`WebView2Loader.dll`、`WebView2-LICENSE.txt`、`data/README-setup.txt`、`workbench-desktop-windows-x64.zip` | 前端检查和 Zig 测试，控制台验收程序通过隔离 `/login`，ZIP 包含其余四份发布文件 |

- `light` 只回收本项目 `.zig-cache/`。`full` 追加 `zig-out/bin/` 和 `zig-out/portico-release/bin/` 中清单列出的 EXE/PDB，以及桌面目标的 Loader 和许可。桌面 Workbench 还纳入 `zig-out/portico-acceptance/bin/` 的对应文件。根清理不进入示例项目。
- 清理保护发布目录、数据库及 WAL/SHM、配置、插件、日志、内嵌资产、SDK、`node_modules`、`zig-pkg` 和全局缓存。桌面 Workbench 的 BAT 安装含旧版迁移，会移除 `dist/` 下 `personal-workbench.exe` 和 `personal-workbench-windows-x64.zip`。试验 CLI 保留这两个文件。见[实施清单 P26 与 R02](../../../docs/archive/ecosystem/17-Zig应用生态统一实施任务列表.md)。
- 在五个项目根分别运行 `zig-publish check`、`zig-publish verify` 和 `zig-publish clean --dry-run --mode none|light|full`（每次指定一种模式）。`verify` 检查已安装文件。构建、冒烟和真实清理证据见 P26。

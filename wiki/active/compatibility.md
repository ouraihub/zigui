---
id: ecosystem.compatibility
kind: overview
status: active
owner: ecosystem
updated: 2026-12-15
code_refs:
  - build.zig.zon
  - scripts/build-app.bat
contract_refs:
  - docs/archive/ecosystem/14-Zig应用生态统一规划设计.md
verified_by:
  - 7ed288ecf5f63a22a17945fb699347c9b2f8b854
supersedes: []
---

# 兼容矩阵与升级记录

从 zigui 根目录定位。记录的是试运行输入版本，不等同于新工具已经发版。三仓均用 Zig 0.17.1。用各仓 `git remote get-url origin`、`git rev-parse HEAD` 与 `build.zig.zon` 分别核实来源、修订和包版本。

| 工作树 / origin | 基线分支与提交 | 包版本、平台、实际调用者 |
|---|---|---|
| `.` [ouraihub/zigui](https://github.com/ouraihub/zigui.git) | main `7ed288ecf5f63a22a17945fb699347c9b2f8b854` | 0.0.1，Windows x64，Autocode、Demo；zig-desk 当前直接依赖 zig-kit，不计作已迁移 |
| `../portico` [ouraihub/portico](https://github.com/ouraihub/portico.git) | 初始基线 `e636806`，P26/R02 以 `3ea45f1` 隔离试验。五目标配置已随 `c84a2de1c06c434187e336a74fd17a8750ad29d3` 回迁本地主分支 | 0.1.0，Query、hello/users、四个独立示例。WebView2 或 Linux WebKitGTK 仅桌面选用 |
| `../zig-release` [topaihub/zig-release](https://github.com/topaihub/zig-release.git) | master `90ec462a1ef1e757fab5c4fdc2c9418d60fb8c1e` | 0.2.0，原有版本工具，工作树增加 plan/finalize，不要求框架链接 |

Zigui 的[包清单证据](../summaries/zigui-7ed288e.md)仅支持该基线的包版本和最低 Zig 版本。正式发布使用的编译器另按[工程规范 §1](zigui/engineering.md#1-工具与格式)核验。

### Zigui 审核发布工具

[审核式发布](contracts/packaging.md#发布计划与构建凭证)使用下列 Windows x64 正式版。各发布页提供 ZIP 和 `.sha256` 校验文件。三个 EXE 通过 PATH 调用。

| 工具 | 推荐版本 | Zigui 验证入口 |
|---|---|---|
| zig-wiki | [v0.2.0](https://github.com/ouraihub/zig-wiki/releases/tag/v0.2.0) | `zig-wiki check`、`zig-wiki report --release-plan <计划文件>` |
| zig-publish | [v0.2.0](https://github.com/ouraihub/zig-publish/releases/tag/v0.2.0) | `zig-publish check` |
| zig-release | [v0.4.0](https://github.com/topaihub/zig-release/releases/tag/v0.4.0) | `zig build release -- --bump patch` |

### Portico Windows 发布

五个目标统一使用 Zig 0.17.1、`x86_64-windows-gnu`、`ReleaseSafe`。根目录检查和编译反例依赖 Git Bash。两个 Workbench 的隔离冒烟使用 Node.js 24，桌面 Workbench 还用 `pnpm@12.29.0` 执行冻结锁文件安装、`check` 和 `build`。`3ea45f1` 更新了 desktop、personal-workbench、ssr-svelte、users 和 workbench-desktop 的前端锁文件。其他 Windows 打包目标使用已有内嵌资产。

两个桌面目标使用 WebView2 SDK 1.0.4370.26，x64 Loader SHA-256 为 `37996d81f0f3a13e93549f74f722fce25d70b00e93e4a470c34b75d7231bfd1d`，发布包附带 SDK 许可。桌面 Workbench 的 TLS 补丁作用于本项目缓存里的 Zig 库副本。P26 的实测 Node 版本为 24.21.0。Evergreen 运行时与人工桌面验收单列。见[发布产物与清理合同](contracts/packaging.md#portico-发布试运行-r02)。

## 每次候选升级复制以下表头，逐项填值

| 组件 | 隔离输入与缓存 | 必记结果 |
|---|---|---|
| Zig | 完整路径与 `zig version`，独立 `--cache-dir`、`--global-cache-dir`、`--prefix` | 两个单框架与组合测试、反例、EXE 架构、回滚版本 |
| Node | 固定 node.exe 与 PATH，临时工作树和 node_modules | `node --version`、前端 check/build、锁文件差异 |
| pnpm | 独立 `PNPM_HOME`、store、冻结 lockfile | 实际版本、install 退出码、依赖变动、嵌入资产 |
| WebView | 独立 SDK、Loader 哈希、临时 profile 和数据库 | SDK/运行时版本、许可证、回环与人工窗口分别记录 |

每行附候选/基准 SHA、机器、日期、执行命令、耗时、通过/失败/跳过/缓存/未执行及决策。不得把候选目录写回默认缓存或 `dist`。变更前后记录在[日志](../log.md)，跨框架升级另跑[组合契约](contracts/application-composition.md)。

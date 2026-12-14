# Zig 开发工具链统一与 CLI 易用性设计

> **已归档 · 历史设计。** 本文记录设计目标，不代表已安装版本的能力。发布版本与验证结果见[19 号验收清单](19-Zig开发工具链实施任务列表.md)。

目标：安装一次、项目初始化一次、日常一条命令。项目维护者提交配置，其他开发者不需要复制脚本。三仓独立维护和发版。

## 使用者入口

以下是**业务项目根目录的终端命令**，按需要选一行；不是 Zig 代码。安装独立程序时，将所需 EXE 所在目录加入 PATH。编译业务项目仍需 Zig，分析历史和版本管理仍需 Git。

| 需求 | 首次接入 | 日常操作 | 项目拥有的文件 |
|---|---|---|---|
| 维护知识库 | `zig-wiki init` | `zig-wiki check`、`zig-wiki impact`、`zig-wiki report` | `wiki/` |
| 构建和运行 | `zig-publish init` | `zig-publish build`、`zig-publish run`、`zig-publish verify` | `zig-publish.json` |
| 管理版本 | `zig-release init` | `zig-release plan` 预览；简单模式 `patch`、`minor`、`major` 交互确认 | `zig-release.json`、已有 `build.zig.zon` |

每个工具无参数或 `-h`、`--help` 打印用法，`-V`、`--version` 显示工具版本，`--verbose` 在标准错误输出细节，不污染 JSON。参数错误说明下一步。初始化支持 `--dry-run`，只创建可安全判定的缺失文件，拒绝无效配置和链接，不覆盖、不改 Git、根 `AGENTS.md` 或 `.gitignore`。已有部分配置若不能无损合并，提示人工处理。不执行项目脚本来发现配置。

## 三个独立命令的约定

### zig-wiki

`init` 登记索引、维护日志、活动概览和 `wiki/schema/AGENTS.md`。只登记能确认的入口；无证据时保留空 `verified_by`。正文、审核和测试结果由维护者提供。归档、原件、摘要按需创建。初始化以外的扫描不改 Wiki。

`check` 核对结构和引用；`impact` 默认比较 HEAD 和第一父提交，真正的根提交使用完整树。无提交或历史不全给出可操作错误。`--working-tree` 与 `--diff BASE..HEAD` 显式选择其他范围，报告展示真实范围。`report` 给人看摘要，`--format json` 供机器读取。复核记录必须与固定范围、页面及执行证据相符，变更后重新提示；不能靠忽略列表、提交声明或更新时间冒充验证，绝不自动执行历史命令。

### zig-publish

`init` 识别标准单 EXE 及安装路径，配置以 `name`、`target`、`optimize` 表达常规项目。无法静态确定或存在多个入口时提示选择，不从旧产物猜清单。默认构建使用 Zig install，暂存于 `zig-out/bin/`，交付到 `dist/`。完整清单的检查、命令、冒烟、产物、资源、保护和清理语义保持不变。多产物和非标准安装显式维护。

`build` 运行可信命令，经暂存和安装检查后按声明清理。`run` 默认构建并保留缓存；`--no-build` 先核验已装文件。`--app NAME` 只能选择清单声明的可执行文件，`--` 后的参数原样交给程序，不经 shell。`verify` 不构建。`clean` 只预览，`clean --apply` 才执行；不删发布目录、用户数据和全局缓存。

### zig-release

`init` 读取 Git 状态、清单版本与可达标签，提示已有 Wiki 和打包配置，不擅自跳过旧提交。`plan` 默认补丁递增，仅生成新计划。简单模式确认后更新版本与 CHANGELOG、创建本地提交和标签；不默认推送。`reviewedOnly` 禁止简单模式。保留历史分界 `initialBase` 和真实版本标签优先规则。

## 审核式发布

1. `zig-release plan` 固定提交范围及下一版本；计划不覆盖。
2. `zig-wiki report --planned` 复算范围。人工复核影响和验证证据；修订代码需新计划，纯 `docs/`、`wiki/` 修订按原协议处理。
3. 审核通过后 `zig-publish build --planned` 写入绑定代码、清单、计划和产物的凭证；`zig-publish verify --planned` 可独立复验。含版本资源的项目必须把计划版本传到编译阶段。
4. 通过项目测试、人工验收并获得授权后才执行 `zig-release finalize --yes`。本地版本提交和标签、远程推送、GitHub Release 是三个不同动作。

`--planned` 仅是 `--release-plan .zig-release/plan.json` 的显式短写，与自定义路径互斥。无标志不发现残留计划。保持错误码、原有清单和 BAT 入口，不减弱审核或覆盖保护。

## 项目级源码依赖

业务项目 `build.zig.zon` 固定各工具的源码 URL 与哈希，`build.zig` 用 `addWikiStep`、`addPublishStep`、`addReleaseStep` 选择性注册。`zig build wiki -- check`、`zig build publish -- build`、`zig build release -- plan` 转发到同一 CLI。工具按宿主平台构建、工作目录为业务根。联合审核显式传入依赖产物，不要求全局安装；业务 EXE 不链接工具。源码入口与独立 CLI 共用上述配置，不要求项目依赖这份设计或清单。

## 实现边界

各仓沿用 CLI、应用用例、核心规则、文件系统/Git/进程适配的已有分层，不建第四仓。初次分发目标 Windows x64，源码包保留独立构建能力。发布前逐个核验二进制版本、ZIP 内容、摘要、离线消费和真实清单兼容性。
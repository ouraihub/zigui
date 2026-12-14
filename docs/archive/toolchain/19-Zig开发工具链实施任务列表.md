# Zig 开发工具链实施任务列表

> **已结项 · 历史验收记录，停止续写。** P0–P9 共 10 项已完成。原方案见[18 号设计](18-Zig开发工具链统一与CLI易用性设计.md)，现行打包与发布要求见[发布契约](../../../wiki/active/contracts/packaging.md)。

| ID | 交付 | 验收条件 | 状态 |
|---|---|---|---|
| P0 | 三工具基本交互 | 三个程序均验证无参帮助、长短帮助和版本；`init --dry-run --verbose` 只预览 | 完成 |
| P1 | Wiki 初始化 | 生成四页，重复执行保留修改。`zig-wiki` 7/7 测试通过 | 完成 |
| P2 | 打包初始化 | 标准单 EXE 自动识别；多目标不猜测，`--name` 显式选择；拒绝混用简化与完整清单 | 完成 |
| P3 | 应用运行 | `run` 构建启动、`--no-build`、带空格和选项参数透传均通过；缺失产物及越界选择被拒绝。`zig-publish` 19/19 测试通过 | 完成 |
| P4 | 版本初始化 | 无标签和已有历史均不改版本、提交和标签；保留审核模式。`zig-release` 32/32 测试通过 | 完成 |
| P5 | 影响分析和证据 | 根提交、第一父提交、指定范围、工作树未跟踪项、提交日志及页面摘要匹配与失效已验证 | 完成 |
| P6 | 联合发布 | `python -B tests/release_flow.py` 通过，含 `--planned` 与显式计划互斥、拒绝旧凭证及文档跟进 | 完成 |
| P7 | 构建依赖 | 临时项目使用三个本地源码依赖，PATH 中无三工具，完成 init、run、plan、report、build、verify 和 finalize | 完成 |
| P8 | 兼容回归 | Zigui 5070 项、Portico 根和四个示例合计 13 项清单检查及清理预览通过，原配置未变化。未重新构建这六个产品 | 完成 |
| P9 | 版本交付 | Windows x64 正式版：[zig-wiki v0.1.0](https://github.com/ouraihub/zig-wiki/releases/tag/v0.1.0) · [zig-publish v0.1.0](https://github.com/ouraihub/zig-publish/releases/tag/v0.1.0) · [zig-release v0.3.0](https://github.com/topaihub/zig-release/releases/tag/v0.3.0) | 完成 |

## 验收边界

- Zig 0.17.1，Windows x64。单测命令 `zig build test install -Doptimize=ReleaseSafe --summary all`；`zig-release` 的测试模块使用 Debug。复验时 `zig-publish` 两个测试目标复用缓存。发布演练仅在临时 Git 项目生成本地标签。
- 初次验收发现简化格式未识别 `ReleaseSafe`、依赖选项的嵌套括号导致安装入口漏识别；修正后分别在独立程序和无全局 CLI 的构建入口验证通过。
- `zig-release` 初次全目录格式检查报告 `tests/git_test.zig`，已修正单元素参数列表并通过格式复验。源码入口运行时保留活动构建缓存；实际清理使用独立 CLI。
- 简化打包面向标准 Windows EXE；动态名称、自定义安装目录与多文件交付需维护者确认。证据来自明确指定的本地复核文件，不是签名，不豁免阻塞项。

## 发布前复评

- P1：计划构建隔离旧暂存输出、使用 schema 2 凭证。简化清单仅用于日常 EXE；审核发布必须显式注入版本并核对 PE。交互确认后检查工作区、HEAD 和版本基线。
- P2：Wiki 初始化先校验拟补齐页面，复核依据结构化字段。标准 EXE 从 AST 解析，`run` 透传正常退出码；无标签不得将包降级。
- A01：`zig-release/tests/release_flow.py` 以相同 Git 样例核对生产与消费端。增加八组协议样例，覆盖 API、范围、文档、未知及重复字段。复评后 `zig-wiki` 8/8、`zig-publish` 20/20、`zig-release` 32/32；联合回归通过。
- D01/D02：Windows 候选 ZIP 按项目包含程序、文档、示例源码、构建文件、源码、测试和 MIT 许可。发布前校验文件集合、离线链接和摘要；不分发缓存及示例编译输出。
- P9（2026-12-14）：获授权后发布上述三个正式版，标签依次指向 `159713120e`、`6340f39371`、`99a646aa99`。正式 ZIP 仅新增或更新 `CHANGELOG.md`，程序与验收候选逐字节一致。三个 GitHub Release 均为 Latest；`gh release download` 回下载的 ZIP 与 `.sha256` 共六个附件均与本地一致，解压后的 `--version` 与各自标签一致。

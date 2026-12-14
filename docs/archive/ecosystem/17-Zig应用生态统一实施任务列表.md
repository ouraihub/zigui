# Zig 应用生态统一实施任务列表

> **已结项 · 历史验收记录，停止续写。** 本文保存生态试运行的 34 项验收和交付修订。下文的规则、暂停指令和恢复顺序只适用于当时的计划，不是当前待办。新任务从 [Wiki 索引](../../../wiki/index.md) 开始；[产品清单](../../tasks/04-实施任务列表.md)独立编号、独立验收。
>
> 原设计：[14 规划](14-Zig应用生态统一规划设计.md) · [15 概要](15-Zig应用生态统一概要设计.md) · [16 详细设计](16-Zig应用生态统一详细设计.md)。

<a id="接手先读"></a>

## 结项概览

**34 项：完成 34，待验收 0，进行中 0，阻塞 0，待开始 0。** “待验收”表示已有实现或文件，不代表已通过。

| 阶段 | 完成 / 总数 | 结项结果 |
|---|---:|---|
| P0 盘点 | 5 / 5 | 已有兼容矩阵、依赖图、脚本差异、文档索引和独立仓库决策 |
| P1 契约 | 4 / 4 | 两个框架独立编译，组合四项行为已实际复验 |
| P2 发布 | 10 / 10 | Zigui、Portico 打包对照和三工具发布计划交接通过 |
| P3 知识库 | 10 / 10 | 只读来源、摘要模板与两轮健康巡检已验收 |
| P4 试运行 | 5 / 5 | 完成仓库边界复评，维持独立仓库与独立发布 |

**本清单已结项。** 后续维护按[巡检说明](../../../wiki/schema/health-report.md)生成新报告，参考[结项时对照](../wiki-health/2026-12-14/stale-report.md)。各仓独立本地交付，不等于正式发布、产品实窗验收或授权推送。

归档说明（2026-12-14）：34/34 结项状态不变。产品现状从[读者入口](../../README.md)查阅，8 页历史证据和本次迁移的检查结果见[第 04 轮复核](../wiki-health/2026-12-14/stale-report-04.md)。未重跑产品测试，未执行发布。

### 结项后校正（单独验收，不计入 34 项）

| 范围 | 状态 | 验收 |
|---|---|---|
| P1-01–05 | 完成 | 文件保护、计划凭证、保留目录、初始化文件和 ZIP 实际内容通过针对性回归 |
| P2-01–08 | 完成 | 提交日志、严格版本、逐提交文档、Wiki 复算、清单和嵌套编译器、并发 UI 回归通过 |
| 架构与两项交付 | 完成 | 发布工具分层并保留 `addReleaseStep`。Portico 主树已快进且保留 SQL 差异。各仓本地提交见下表，Zigui 以当时的交付提交为准 |

### 工作区地图

以下为本地交付版本，未推送。跨机器恢复前需另行传递这些 Git 对象。不要复制缓存、SDK、产物或用户数据。

| 仓库 | 本地修订 | 交接边界 |
|---|---|---|
| Zigui | `34f1a6cb1448b0ae97846a6bf74d3146a103be7c` | [Wiki 索引](../../../wiki/index.md)、`examples/ecosystem`、打包清单和布局检查；组合示例使用同级 `portico` |
| Portico | `c84a2de1c06c434187e336a74fd17a8750ad29d3` | `master` 快进至 `ecosystem/p26-publish` 的交付点。原 MSSQL 注册与测试留在主工作树，未纳入交付 |
| zig-publish | `a5ecbfd5f5915685b05acf7b321bafc253697299` | 构建凭证、文件保护及工具链 |
| zig-wiki | `a38183652dfce08fcd54ed91606b3c19fdd677c0` | 独立核对仓库、提交、文档及 trailers |
| zig-release | `7b4dbca2c03356dfefa78dadbe59fae850dec49a` | CLI、用例、核心规则、适配层；三工具临时仓库验收入口 `tests/release_flow.py` |

## 规则

> 以下为试运行期间的记录规则，结项后不再执行。

1. 任务状态只用：待开始 / 进行中 / 待验收 / 阻塞 / 完成。
2. 失败、跳过、缓存复用和未执行的人工验收分开记录。
3. 不为验证而提交发布产物、缓存、用户数据、日志、SDK 或临时数据库。
4. 任何物理合并、公开包重命名、数据格式改变、删除文档和自动 push 都需要单独决策。
5. 每轮追加日期、任务 ID、改动、命令、结果、未验收项和下一步。
6. 开始一项先改对应行；每次落盘一个可交接改动、收到验证结果或出现阻塞，立即更新该行和顶部汇总。任务结束、切换仓库、交接或中断前追加检查点，不等全部完成再补。并行任务由主执行者统一回填。
7. 每次检查点至少写清：日期、ID、仓库/文件、已执行命令及结果、未验收项、下一条操作。没跑写“未执行”；缓存只记缓存；不可用计划命令、设计稿、旧版通过或子任务状态代替证据。
8. 接手人先读本页，再看对应工作树差异和失败位置。恢复时从第一个未解决问题继续，不依赖聊天记录、Agent 名、临时日志或会话 Todo。状态冲突时按可复核证据下调，并保留原因。

## P0：事实盘点与边界

| ID | 状态 | 任务与验收条件 | 实施证据、验收结果或缺口 |
|---|---|---|---|
| E01 | 完成 | 固定三仓、分支、工具链和消费者，可复核远程与版本 | [兼容矩阵](../../../wiki/active/compatibility.md)列出三个仓库的路径、远程、基线 SHA、包版本与消费者 |
| E02 | 完成 | 模块图及禁止依赖表与构建导入一致 | [依赖边界](../../../wiki/active/contracts/dependencies.md)按两个框架的构建声明核对，区分可选模块与必需依赖 |
| E03 | 完成 | 盘点 BAT/PS1 的构建、冒烟、安装、清理和保留范围 | [流程差异表](../../../wiki/active/contracts/packaging.md)列出九个目标，区分发布入口与人工验收脚本；不是 CLI 对照结果 |
| E04 | 完成 | 盘点当前、历史及过时文档，活动页有状态和代码引用 | [索引](../../../wiki/index.md)已分类 01–17，六个活动页已写 `status/code_refs`；机器校验另计 W02 |
| E05 | 完成 | 评审“不物理合并、先组合”，明确依据 | [已批准 ADR](../../../wiki/active/decisions/architecture.keep-repositories.md)记录禁止边和重审条件；不等于 R05 复评 |

## P1：生态契约

| ID | 状态 | 任务与验收条件 | 实施证据、验收结果或缺口 |
|---|---|---|---|
| E10 | 完成 | Zig、Allocator、Io、错误、日志、取消；两边示例分别编译 | [运行时合同](../../../wiki/active/contracts/runtime.md)。Zigui `test-ui check-layout` 9/9 步、140/140 测试通过，Portico `test-users` 11/11 步、27/27 测试通过 |
| E11 | 完成 | 应用组合边界；最小应用不引入另一框架也能构建 | Zigui `snapshot` 3/3 步，生成 320×160 PNG；Portico `zig build` 5/5 步，编译并安装 hello/users。命令从各自仓根执行 |
| E12 | 完成 | 独立可选示例，不改消费者；UI、HTTP、关闭和失败各有测试 | [组合根](../../../examples/ecosystem/src/app.zig)和[四个用例](../../../examples/ecosystem/tests/main.zig)已落盘。独立临时本地缓存复验 4/4 测试，组合应用重新编译并安装至临时前缀 |
| E13 | 完成 | 兼容矩阵及 Zig/pnpm/WebView/Node 隔离升级验收模板 | [兼容矩阵](../../../wiki/active/compatibility.md)已逐项列出独立输入、缓存、命令、结果、回滚要求；未实际升级工具链 |

## P2：zig-publish 设计和原型

`P20–P24` 的文件名相对 `../zig-publish/`，`P27–P29` 相对 `../zig-release/`。以下所有待验命令均针对工作树源码，不使用旧 EXE 代替重建。

| ID | 状态 | 任务与验收条件 | 实施证据、验收结果或缺口 |
|---|---|---|---|
| P20 | 完成 | 独立 Zig CLI；`check`、`clean --dry-run` 可运行 | 修正 `src/path.zig` 类型后构建 3/3 步。临时项目 `check`、`clean --dry-run` 退出 0，输出正确，暂存文件和缓存无删除 |
| P21 | 完成 | 声明式配置及路径校验；拒绝 dist、缓存、SDK、源码及 junction 重叠 | 用例覆盖受保护目录、大小写重复、祖先目标、硬链接、全量预检。临时项目的真实 Windows junction 被拒绝，首个缓存目标和联接点目标文件均保留 |
| P22 | 完成 | 命令按阶段执行，失败保留现场、退出码稳定 | 版本、子进程、冒烟失败分别返回 4/6/7。暂存 EXE 被 Windows 锁住时安装成功、清理返回 11，安装文件和用户数据保留。README 已同步 |
| P23 | 完成 | PE/架构/子系统、SHA-256、许可、ZIP 清单；Query 和 Workbench 夹具通过 | `src/verify_tests.zig` 3/3 通过，覆盖错误架构、子系统、截断、摘要错误、空许可、ZIP 漏项/多项及本地记录不一致 |
| P24 | 完成 | 逐文件原子安装；十个保留文件摘要不变，锁定和链接目标失败 | `tests/safety.zig` 通过首次初始化、重复安装、十文件摘要、变更检测、锁和真实硬链接断言。隔离 CLI 安装与显式清理后用户数据保留 |
| P25 | 完成 | Zigui 试验配置替代脚本，先与 BAT 对照再迁移 | [zig-publish.json](../../../zig-publish.json) 的隔离 `full` 对照通过。两边均完成隐藏冒烟，`dist` 路径集合一致，非 EXE 文件摘要一致，三 EXE 摘要不同且 CLI 产物通过 PE 校验。清理范围及七个保留夹具断言通过 |
| P26 | 完成 | Portico 根和四示例分别配置，产物与清理边界对齐 | `../portico-p26` 五目标通过隔离 BAT/CLI 对照。共核验 13 项发布文件，根配置首次创建与重装保留、两个 Workbench 冒烟、四项 ZIP 内容和三种清理模式均通过 |
| P27 | 完成 | 三工具通过文件交接，发布默认不构建、不推送 | 临时仓库 `plan → report → build/verify → finalize` 通过。产物缺失时拒绝且未启动构建。旧入口确认后仅本地落 tag，`finalize` 默认未推送至隔离远端 |
| P28 | 完成 | `plan` 校验 type/scope/body/trailer；缺关键字段时 finalize 拒绝 | 分别缺失 `Affected`、`Verification`、`Docs-Impact` 时标记 incomplete 并拒绝 finalize，HEAD、版本文件和 tag 保持原样。破坏性变更与多行迁移说明对照通过 |
| P29 | 完成 | `.zig-release/plan.json` 固定 `base_ref/code_head`；路径和 trailers 可消费 | 验证首次发布的 `null` 基线、后续 tag 对应完整哈希、计划不覆盖、篡改和过期拒绝。只含文档的后续提交可纳入本地 release，代码范围保持固定 |

## P3：LLM Wiki 文档体系

`W05–W06b` 的源码相对 `../zig-wiki/`；活动知识库在 `zigui/wiki/`。`docs check` 是设计中的检查名，目标命令为 `zig-wiki check`。

| ID | 状态 | 任务与验收条件 | 实施证据、验收结果或缺口 |
|---|---|---|---|
| W01 | 完成 | 新会话可定位 active/archive/sources 和 AI 操作协议 | [维护协议](../../../wiki/schema/AGENTS.md)已区分当前合同、历史和只读来源；目录内容分别见 W04、W07 |
| W02 | 完成 | front matter、稳定 ID、page-schema 和初始页面；检查通过 | [schema](../../../wiki/schema/page-schema.md) 已接入索引，六个初始活动页有稳定 ID，真实 `check --format json` 扫描 10 页，退出 0 |
| W03 | 完成 | active、索引和追加日志；全部活动页有索引与入链 | [索引](../../../wiki/index.md)、[日志](../../../wiki/log.md) 与六个活动页验收通过。真实检查无孤儿、重复 ID 或无效日志项，原初始化记录保留 |
| W04 | 完成 | 迁移现行规划、概要、详细、规范；原版归档并双向关联 | [四份现行页及原版映射](../../../wiki/index.md#zigui-现行设计与规范)已获批准。四份快照正文比对通过，双入口检查 19 页，无断链、孤儿或元数据错误 |
| W05 | 完成 | Git diff 影响分析覆盖 build、API、目录变更 | 临时 Git 仓库跑 `impact --diff <base>..<head> --format json`，按提交范围命中 build 修改、API 新增/删除及改名前后路径。目录前缀近似项进入 `missing_docs`，工作树仍干净 |
| W06 | 完成 | `check` 报告失效路径、状态、断链 | 临时项目双根结果一致，坏状态和断链退出 1。P25 配置和 schema 落盘后，真实知识库检查 10 页，退出 0。首次失败证据见检查点 |
| W06a | 完成 | 只读 Markdown/JSON，陈旧、影响、冲突、孤儿、人工确认；退出码稳定 | 最终单测 5/5。临时项目验证双格式、0/1/2、日志校验、重复 ID、孤儿页、拒绝写入 Wiki 与覆盖既有输出。报告提示未验证引用并阻断仍处于 active 的互替冲突；正文矛盾由人工复核 |
| W06b | 完成 | 消费 `report --release-plan`，预览仅展示，不作事实 | `src/release_plan.zig` 复算 Git 范围、提交集和真实 trailers。伪造路径或验证字段被拒绝，预览修改只改展示，后续文档提交未扩展代码范围。验证声明仍标为 `unverified` |
| W07 | 完成 | 只读来源与摘要模板，附证据和置信度 | [模板](../../../wiki/schema/source-summary.md)与[样例](../../../wiki/summaries/zigui-7ed288e.md)区分事实、推断与采纳决定。原件 SHA-256 与固定提交一致，检查与报告前后不变，21 页无阻塞 |
| W08 | 完成 | 每轮/每周健康报告，可归档比较，不自动修改活动页或历史 | [两轮摘要](../wiki-health/2026-12-14/stale-report.md)与原始 JSON 已归档。无结构阻塞，8 条证据提示不变。独立复核列出 2 处补链建议和 1 处正文表述风险 |

## P4：试运行与迁移决策

| ID | 状态 | 任务与验收条件 | 实施证据、验收结果或缺口 |
|---|---|---|---|
| R01 | 完成 | UI 需求试运行，变更、合同、任务、进度和 stale report 可追踪 | `b35f1fd..4c8bce4` 的 54 个变更文件均可追踪，可复算报告退出 0。[Markdown 合同](../../../wiki/active/contracts/autocode-markdown.md)关联产品 A04 和工作台设计。五个自动化测试目标 417/417 通过。详见[验收记录](#2026-12-14--r01--autocode-markdown-试运行验收) |
| R02 | 完成 | Portico 脚本试运行，同步产物、清理、工具链合同 | 五目标清单、13 项已安装产物和三种清理预览通过，40 个 `dist` 文件的摘要保持一致。固定范围报告命中打包和工具链两页，完成发布相关项复核。详见[打包合同](../../../wiki/active/contracts/packaging.md#portico-发布试运行-r02)、[工具链矩阵](../../../wiki/active/compatibility.md#portico-windows-发布)与文末验收记录 |
| R03 | 完成 | 组合需求试运行，示例和 ADR 证明独立复用 | 独立临时本地缓存执行组合测试 4/4，组合可执行文件 3/3 步构建成功。E11 独立对照与组合证据已记入 [ADR](../../../wiki/active/decisions/architecture.keep-repositories.md#composition-pilot-r03) |
| R04 | 完成 | 比较冷构建、失败边界、维护成本与可读性，决定是否替换 BAT | 六组冷构建及产物对照通过，完成失败边界和维护成本评估，BAT 保持正式入口。见文末 R04 验收 |
| R05 | 完成 | 根据共享代码、构建、发布与治理成本复评合仓 | [现有 ADR](../../../wiki/active/decisions/architecture.keep-repositories.md#repository-review-r05)记录四项复评、证据边界和重新评估条件。维持两仓独立及应用可选组合 |

## 推荐实施顺序

```text
E01-E05 -> 提交协议 -> E10-E13 -> P20-P24 -> W01-W08 -> Release Plan 交接 -> R01-R05
                         |                     |
                         +-- P25-P27 ----------+
```

先做事实和契约，后做工具；先做 Wiki 最小闭环，后迁移历史文档。任何阶段都可以停止物理合并，但不应因此阻塞独立框架和应用开发。

## 检查点与恢复顺序

以下按时间保留各轮记录，后续复验可取代早期结论。追溯最终版本请看[工作区地图](#工作区地图)和[跨仓最终评审修复](#2026-12-14--跨仓最终评审修复)。

### 2026-12-14 · 暂停开发，保存跨仓交接

- **已核对**：E01–E05、E13、W01 的矩阵、图、索引、决策、模板和协议见各行。文档验收不是运行验证。
- **通过但复用缓存**：E12 在 `examples/ecosystem/` 运行 `zig build test --summary all` 和 `zig build --summary all`，两次各 3/3 步成功，分别为 `run test cached` 和 `install ecosystem cached`。3 是构建步骤数，不是测试用例数。
- **失败**：W06 在 `../zig-wiki` 运行 `zig build test` 报旧测试不兼容；未取得修复后的通过结果。根布局检查的示例缓存排除改动也未复验。
- **未执行**：新版三工具联调、真实项目 CLI 打包/清理、独立构建对照、历史归档及手工实窗验收。未统计到可用的跳过数，不记作零跳过。各项目既往 BAT 发布成功不能证明 CLI 已通过。
- **暂停边界**：本次按用户要求中止后台实现，未执行正式发布、提交、打标签、推送或删除文档。先保留工作树，等待恢复指令。

恢复后按以下顺序进行（以下是计划，不是运行结果）：

1. W06 → W05/W06a：在 `../zig-wiki` 解决测试失败，分别验证 `zig build test --summary all`、`zig build` 和临时夹具中的 `check/impact/report`。仓库路径相对项目根，页面链接相对所在页，不能把整个项目当 Wiki 递归扫描。
2. E10/E11 → R03：分仓验证单框架构建和 Zigui `zig build check-layout`，再在组合目录使用独立本地缓存重跑四种行为测试。不要为获得冷构建删除用户缓存。
3. P20–P24：在 `../zig-publish` 重建、跑负例和临时项目。先验证 `clean --dry-run`，只在隔离夹具验证 `--apply`。P25/P26 六个目标逐一建立配置，保留现有 BAT 作为对照。
4. P28/P29 → W06b → P27：在 `../zig-release` 编译和运行测试，临时 Git 仓库生成 `.zig-release/plan.json` 并交给 `zig-wiki report --release-plan`；校验拒绝路径。不得把未提交工作树当作固定提交范围。
5. W02/W03 → W04/W07/W08 → R01–R05：校验真实知识库，补齐迁移、报告与试运行。每个 ID 以原验收条件为准，不用相邻任务的通过替代。

后续检查点按日期追加在此；同一轮的实时状态只改上方对应行与汇总，保留既往失败证据。

### 2026-12-14 · P20–P24 / W05–W06b · 两个工具已独立推送

按用户授权，仅推送工作区地图所列两份开发快照。两仓 `git push -u origin main` 均成功建立远程分支；`wc -l` 检查源码与测试均未超过 500 行。未重跑编译、测试或执行正式发布，不改变任务验收状态。功能开发仍暂停，恢复时先处理 W06。

### 2026-12-14 · W06 / W05 / W06a · Wiki 检查、影响分析与报告验收

- `../zig-wiki/src/{scan,metadata,paths,model,main,report,impact}.zig` 和 `tests/wiki_test.zig` 对齐 Zig 0.17.1。沿用报告分组和 arena，区分 Wiki 扫描范围与仓库引用根，补归档互指、日志、重复 ID、孤儿及显式互替冲突。同步 CLI 说明，修正 `wiki/log.md` 初始化条目的 ID 格式并保留原记录内容。
- 首次 `zig build test --summary all` 复现 3 个旧接口编译错误；其后发现旧 `EnumSet.initEmpty` 和运行期夹具拼接错误。最终同命令 3/3 步、5/5 测试通过，`zig build --summary all` 3/3 步通过。改动 Zig 文件 `zig fmt --check` 通过，`wc -l build.zig src/*.zig tests/*.zig` 最大 194 行。
- 临时 Git 仓库 `check --format json` 双根同结果，干净退出 0，坏状态和断链退出 1，参数/根/diff 错误退出 2。`impact --diff <base>..<head> --format json` 覆盖 build 修改、API 新增/改名/删除、目录归属与遗漏文档，临时 Git 工作树仍干净。`report` 验证 Markdown 与稳定 JSON、未验证提示和输出保护，最终 CLI 另验证日志格式失败路径。
- Zigui 根与 `wiki/` 下 `check --format json` 均扫描 9 页并退出 1，仅有 P25 `zig-publish.json` 缺失引用。发布计划跨仓联调未执行，当前工作区没有 `../zig-release`。下一条操作为 Zigui `zig build test-ui --summary all`、Portico `zig build test-users --summary all`，随后验收单框架示例和组合用例。

### 2026-12-14 · E10 / E11 / R03 · 独立构建与组合试运行验收

- Zigui `zig build test-ui check-layout --summary all` 9/9 步、140/140 测试通过。日志中的 `style_card: 796 pixels differ` 来自刻意触发差异的负例断言。`zig build snapshot --summary all -- --out <临时目录>/counter.png` 3/3 步成功，确认产出 320×160 RGBA PNG。
- Portico 首次 `zig build test-users test-example-hello --summary all` 因后一个名称不是公开目标而退出 1。`zig build -l` 列出实际目标，随后 `zig build test-users --summary all` 11/11 步、27/27 测试通过，`zig build --summary all` 5/5 步并编译安装 `hello` 和 `users`。`examples/ecosystem/README.md` 使用实测命令。
- 在 `examples/ecosystem/` 用独立临时本地缓存运行 `zig build test --cache-dir <临时目录> --summary all`，3/3 步、4/4 测试实际运行，通过 UI、HTTP、关闭与失败恢复用例。`zig build --cache-dir <临时目录> --prefix <临时目录>/install --summary all` 3/3 步成功。复用系统全局缓存，未执行手工实窗验收。证据已写入仓库边界 ADR。
- 下一条操作在 `../zig-publish` 运行 `zig build test --summary all` 和 `zig build --summary all`。正式打包、发布计划联调和仓库复评未执行。

### 2026-12-14 · P20–P24 · zig-publish 原型验收

- `../zig-publish` 首次 `zig build test --summary all` 8/10，通过的 3 项产物夹具覆盖 Query 与 Workbench。两个 Windows 失败来自标准库 `Dir.hardLink` 未实现。首次 `zig build --summary all` 因 `src/path.zig` 只读父路径赋值失败。修正类型、在测试中用 `CreateHardLinkW` 建真实夹具后重跑，测试 10/10、构建 3/3 步通过。覆盖全量预检、目标祖先关系、十文件摘要、初始化和锁定安装失败。
- 隔离项目执行 `check`、`clean --dry-run`、`verify`、`build --mode none` 和 `clean --apply --mode full`，验证删改范围与保留数据。负例验证退出 2/3/4/6/7。真实 Windows junction 拒绝通过，缓存与联接目标均完整。锁住暂存 EXE 运行 `build --mode full`，安装成功后清理返回 11，已安装文件和用户数据完整。同步 `../zig-publish/README.md`。
- 真实 BAT 对照、正式打包及发布计划联调未执行。下一步按 P25 建 Zigui 配置并在隔离工作树对照，再推进 Portico 五个目标。P27–P29 需要恢复原交接的 `zig-release` 工作树。

### 2026-12-14 · P25 / W02 / W03 · Zigui 打包与 Wiki schema

- 在根目录新增 `zig-publish.json`，按 BAT 的 Zig 0.17.1、Windows x64 ReleaseSafe、格式检查和隐藏冒烟声明三项 EXE、catalog 与 Symbols 许可。CLI `check` 展开 5070 项。
- 在两个 `git archive HEAD` 临时源码副本分别运行 `scripts\build-app.bat full` 和 `zig-publish build --mode full`。CLI 执行两个暂存 EXE 的隐藏冒烟，安装 5070 项，`zig-publish verify` 验证全部安装文件。两边 `dist` 均有同一组 5075 个文件（含五个保留夹具），非 EXE 的 SHA-256 一致，三个 EXE 摘要不同。清理清单及七个保留夹具的断言全部完成。外层命令在输出断言结果后到达 420 秒截止，未取得外层正常退出码。剩余临时副本已单独清理。
- 新增 `wiki/schema/page-schema.md` 并接入索引。从 Zigui 根和 `wiki/` 根运行 `zig-wiki check --format json`，均扫描 10 页、返回 0，JSON 完全一致，无断链、孤儿、重复 ID 或日志错误。`zig build test --summary all` 复验命中缓存，变更源码 `zig fmt --check` 通过。
- BAT 保持正式入口。P26 已用 `git ls-tree -r --name-only origin/master` 确认脚本齐全，并从该提交的 `scripts/package-windows.bat` 和 `examples/desktop/build.zig` 确认桌面 SDK 许可由 BAT 直接复制。下一条操作是在隔离副本先验根目录的 hello/users 与 `resources/application.zon` 首次安装。正式发布、实窗验收、冷构建成本比较与发布计划联调未执行。

### 2026-12-14 · P26 · Portico 五目标打包对照

- 以 `3ea45f1` 创建 `../portico-p26` 和 `../portico-p26-bat`，分别运行 `zig-publish build --mode none` 与 `scripts\build-app.bat none`。五组均正常退出。测试工具链为 Zig 0.17.1、Node.js 24.21.0、pnpm 12.29.0 和官方 WebView2 SDK 1.0.4370.26。
- 根目录 3 件、desktop 3 件、personal-workbench 1 件、ssr-svelte 1 件、workbench-desktop 5 件。`zig-publish check` 和 `verify` 五组均通过。根目录完整检查与构建 63/63 步，初始 ZON 与模板逐字节一致，修改后两边重装均保留。desktop 两项测试通过，Loader 和许可 SHA-256 与 BAT 一致。两个 Workbench 均通过隔离 `/login` 冒烟。桌面 Workbench 通过 3 项 Zig 测试和前端检查，ZIP 四项条目均与各自 `dist` 文件逐字节一致。EXE 对照检查产物路径与 PE 类型。
- 五组分别实测 `none`、`light`、`full` 与 CLI dry-run。`none` 和 dry-run 无删除，`light` 仅删项目缓存，`full` 额外删清单中的 EXE、PDB、Loader 和许可。日志、SQLite 及 WAL/SHM、用户配置、插件和非清单文件保留，根清理未触及子项目。按发布清单边界，CLI 保留 `dist` 中旧名的 `personal-workbench.exe` 和 `personal-workbench-windows-x64.zip`，Workbench BAT 的旧版迁移会删除这两个文件。
- 交付位于隔离工作树 `../portico-p26`。BAT 保持正式发布入口，P26 未触发正式发布。下一项 R02 复用本节证据。

### 2026-12-14 · P27–P29 / W06b · 发布计划交接验收

- `zig-release` 从 `90ec462` 补齐 `plan`、协议校验和 `finalize`。`zig-wiki report --release-plan` 读取固定范围，并独立核对 Git 提交、变更路径和 trailers。用法见两个工具的 README。
- Zig 0.17.1 构建通过，`zig-release` 7/7 项测试通过，`zig-wiki` 5/5 项测试通过。`python tests/release_flow.py` 在临时仓库跑通首次与后续计划、无产物门禁、显式确认、默认不推送、计划篡改与过期、预览隔离、仅文档后续提交和破坏性变更。真实 Zigui Wiki 检查 10 页，退出 0。
- 正式项目未执行 `finalize`。下一项 R02 从 P26 实测记录和 Portico 发布差异继续。

### 2026-10-10 · R02 · Portico 发布试运行验收

- 固定范围为 `e6368069f95401d3c8f999c05b65852fb5fa1887..3ea45f1acc9139b78bed5840b622c8582c65baa5`。同步 Zigui 的 `wiki/active/contracts/packaging.md`、`wiki/active/compatibility.md` 及隔离工作树 `../portico-p26/README.md`。脚本变更包括统一五个 BAT 入口、替换桌面 Workbench 旧 PowerShell 发布链、更新五份前端锁文件。
- 在 `../portico-p26` 的五个项目根分别执行 `zig-publish check`、`zig-publish verify`、`zig-publish clean --dry-run --mode <模式>`，25 次调用均退出 0。每个目标的 `none` 和 `light` 分别列出 0 和 1 个路径，`full` 按根、desktop、personal-workbench、ssr-svelte、workbench-desktop 顺序列出 9、9、5、5、13 个路径。清理候选的存在状态和 40 个 `dist` 文件的 SHA-256 均保持一致。BAT 与 CLI 的两份 Loader、两份许可证、根配置和安装说明摘要一致，两套 Workbench ZIP 的四个条目均与各自的发布文件逐字节一致。
- Portico 无正式 Wiki，本轮在临时副本放入打包和工具链的路径归属页。夹具首轮目录引用缺用途注释，补齐后 `zig-wiki check` 扫描 3 页、退出 0。`zig-wiki impact --diff e636806..3ea45f1 --format json` 命中打包 23 次、工具链 12 次，报告 35 条待复核路径、2 页缺提交验证证据、7 个未覆盖文件，退出 1。发布相关的 `docs/02-工程规范.md` 已人工逐项对照并同步至打包合同。另六个命中涉及 SQL、Schema 和 Tunnel 源码与测试，保留为独立审阅项。
- 本轮复验 P26 留存的产物并生成清理预览。构建、冒烟和实际清理结果引用 P26。冷构建比较在 R04，人工实窗验收未执行。BAT 为正式入口。下一项 R01 从 Zigui Markdown 变更继续。

### 2026-12-14 · R01 · Autocode Markdown 试运行验收

- 固定范围 `b35f1fdeab124deaeeedbb50a698054e4735a1a5..4c8bce499a2f5a46a5174446534635bd1f449b74` 覆盖 54 个变更文件。新建 [Markdown 合同](../../../wiki/active/contracts/autocode-markdown.md)，从 Wiki 索引可达，指向产品 A04、工作台设计 §3、独立解析模块、会话和预览渲染、Windows 宿主与验证入口。用于复验的代码与构建入口和该范围末提交一致。
- `zig-wiki impact --diff b35f1fd..4c8bce4 --format json` 首次退出 1，有 49 个无归属文件与 2 条过期引用。补齐合同归属后 54 个文件均命中该页，退出 0。登记复验证据后，Markdown 合同无过期引用。依赖图和打包合同各剩 1 条提示，均指向 `tools/build_autocode.zig`。人工复核确认该处为工作台新增 `zigui_svg` 导入，保留两页各自的验证记录。
- `zig build test-markdown test-autocode-shell test-svg --summary all` 通过 229/229 项（19、203、7）。Shell 测试执行并复用编译缓存。`zig build test-autocode-integration test-native --summary new` 通过 188/188 项（162、26）。桌面测试输出 `Unsupported marker type 0xd9`，构建统计为 40/40 步成功。
- 产品 A04 的真实模型流式输出及人工实窗验收待执行。下一项 R04 从 P25/P26 的打包对照和清理边界继续。

### 2026-12-14 · R04 · 打包入口评估

Zigui `7ed288e` 与 Portico `3ea45f1` 各目标使用源码归档及 P25/P26 试验改动。Windows x64、Zig 0.17.1、ReleaseSafe，同机串行执行 `scripts\build-app.bat none` 和 `zig-publish build --mode none`，逐组交替先后顺序。每次的本地和全局编译缓存、输出目录独立，预置已锁定的依赖源码，复用 WebView2 SDK 和 pnpm 内容存储，前端 `node_modules` 重新生成。这是每入口每目标一次冷编译的打包总耗时，未单计依赖下载及清理时间。

| 目标 | BAT（秒） | CLI（秒） | 相同发布路径数 |
|---|---:|---:|---:|
| Zigui | 227.60 | 222.77 | 5070 |
| Portico 根 | 125.77 | 118.49 | 3 |
| desktop | 108.57 | 100.24 | 3 |
| personal-workbench | 144.73 | 146.44 | 1 |
| ssr-svelte | 75.78 | 76.53 | 1 |
| workbench-desktop | 335.12 | 335.82 | 5 |

- 表中打包均退出 0，CLI 安装核验通过。非 EXE 普通文件摘要一致，EXE 摘要各有差异。桌面 Workbench 两份 ZIP 内四个条目与各自发布目录逐字节一致。首轮外层 1800 秒截止中止桌面 Workbench BAT，使用新缓存单独复跑通过。
- 在个人 Workbench 隔离副本分别注入参数错误、工具缺失、编译错误、冒烟失败、目标文件锁和安装后暂存 PDB 锁。BAT 参数错误退出 2，其他失败退出 1。CLI 对应退出 2、4、6、7、9、11，损坏已安装 PE 的独立 `verify` 退出 8。锁定安装目标时旧产物及用户数据保留。BAT 的首次清理锁序列在安装阶段退出，改用独立副本复验后，两边均先完成安装，再报告清理失败并保留已装程序和数据。另用目录占用清理文件路径，CLI 预检拒绝并保留缓存，BAT 删除缓存后失败。
- 维护面按物理行统计。Zigui 两个 BAT 共 139 行，CLI 清单 50 行。Portico BAT 入口与辅助文件共 641 行，五份 CLI 清单共 105 行，当前 Workbench 辅助 JS 为 232 行（BAT 基线 176 行），CLI 仍需维护私有工具链、前端和双构建编排。通用 CLI 另有 702 行生产 Zig。清单集中展示路径和保留项，阶段退出码更易排查。Workbench 暂存及构建命令在双入口下需要同步修改。
- **保留 BAT 正式入口。** 单次耗时差异不足以作为切换依据。CLI 预检有实测收益，仍需收敛双入口的 Workbench 编排并明确旧版文件迁移属于哪个入口。Zigui 正式发布仍需现行严格测试门禁，人工实窗验收另行记录。下一项 R05 复用本节维护成本证据。

- R04 测量结束后整理两个工具的分层。`zig-publish` 的清单规则、文件系统和进程调用分别由独立模块负责，`zig-wiki` 的影响规则与 Git、文件系统适配分开。两仓分别通过 `zig fmt --check` 和 `zig build --summary all`，`zig-wiki` 测试 6/6 通过。在 Zigui 根运行 `zig-wiki check --format json`，11 页无阻塞，R01 固定范围报告仍命中 54 个 Markdown 文件并保留 2 条过期提示。`zig-publish check` 展开 5070 项，`clean --dry-run --mode light` 仅列出 `.zig-cache`，同时指定 `--dry-run` 和 `--apply` 退出 2。测量表对应重构前的版本。

### 2026-12-14 · R05 · 仓库边界复评

- 核对 Zigui、Portico 的根 `build.zig.zon` 和组合示例的 `build.zig`、`build.zig.zon`。跨框架依赖与共享 `Seats` 服务由组合示例持有。构建、发布和维护证据沿用 R03、R04 的实测记录。
- 更新[仓库边界 ADR](../../../wiki/active/decisions/architecture.keep-repositories.md#repository-review-r05)及 Wiki 日志。结论为独立仓库、独立发布和可选组合。候选合仓结构的构建、治理和回滚成本尚无实测，重评条件在 ADR 中列明。
- 在 Zigui 根运行 `zig-wiki check --format json`，扫描 11 页，退出 0。下一步 W04，从现行文档和归档关系梳理开始。

### 2026-12-14 · W04 · 现行文档与原版归档

- 按批准的映射，`docs/01、02、03、05` 分别迁至 `wiki/active/zigui/` 的 `plan.md`、`architecture.md`、`p0.md`、`engineering.md`。旧路径保留现行与历史入口。专题引用直接指向现行页，未改写历史进度记录或产品任务状态。
- `wiki/archive/2026-12-14/` 保存迁移前工作树原文，含 05 未提交内容。扣除归档头、历史提示与相对链接重定位，四份正文逐份比对一致。`supersedes` 与 `replaced_by` 一一对应。现行页区分计划与实际模块，按源码校正帧循环、测试、网络、日志与存储接口。
- 复核 34 个章节链接通过。本机 Wiki 二进制一度缺失；在 `../zig-wiki` 执行 `zig build --summary all` 成功后，项目根及 `wiki/` 下分别复跑 `zig-wiki check --format json`，均扫描 19 页并退出 0。
- `zig build check-layout --summary all` 通过 3/3 步；临时夹具中错放的应用文件被拒绝，提示指向现行工程规范 §4。`zig fmt --check` 在构建入口和两个包入口通过，`tools/check_layout.zig` 仍有迁移前缓存排除条件的两行缩进差异（`zig fmt --stdin` 对照），未改动该段。未执行产品测试、发布或推送。下一项 W07。

### 2026-12-14 · W07 · 只读来源与摘要

- 以 `git cat-file blob 7ed288ecf5f63a22a17945fb699347c9b2f8b854:build.zig.zon` 首次导入[原件](../../../wiki/sources/zigui/7ed288e/build.zig.zon)，不覆盖同名路径。[摘要](../../../wiki/summaries/zigui-7ed288e.md)逐条列出 `evidence` 与 `confidence`，兼容矩阵补充出处。最低版本声明不能证明候选工具链可用于发布，未更改发布规则。
- Zigui 根执行 `zig-wiki check --format json` 和 `zig-wiki report --format json`，均扫描 21 个 Markdown 文件并退出 0。报告中 8 页缺 `verified_by` 提交证据，均为非阻塞提示。检查前后 `sha256sum -c -` 均通过，原件与 Git 来源摘要一致。未执行产品测试或候选升级。下一项 W08。

### 2026-12-14 · W08 · 健康报告与结项

- Zigui 根执行 `zig-wiki report --format json --output docs/wiki-health/2026-12-14/<轮次>.json`，保存 [01](../wiki-health/2026-12-14/01.json) 与 [02](../wiki-health/2026-12-14/02.json)。同日基线和新增巡检说明后分别扫描 21、22 页，均退出 0，按 `jq -s` 分组比较无新增、消失或数量变化的发现。
- [复核摘要](../wiki-health/2026-12-14/stale-report.md)区分结构检查、活动页间链接与正文判断。检查未自动修订合同或历史。缺少提交证据的 8 页仍需按实际验收补证。以后每轮或每周按[说明](../../../wiki/schema/health-report.md)手动巡检，另存新轮次。未配置定时任务，未执行产品构建、发布或推送。
- 临时 Wiki 中 `report` 同时检出孤儿、断链和活动页替代冲突，退出 1；覆盖已有报告、写入 `active/` 或 `archive/` 均被拒绝，退出 2。夹具原文及已有报告的 SHA-256 不变。真实 `zig-wiki check --format json` 扫描 22 页无阻塞；两轮归档摘要校验通过，实时报告与第二轮一致，34 个任务 ID 唯一且全部完成。

### 2026-12-14 · 跨仓最终评审修复

- 从 P1 数据保护和发布一致性开始。Portico 主工作树含本地 SQL 改动，交付不得覆盖或提交这些改动。按本轮要求仅做本地提交，不推送或打标签。
- 发布链新增 `zig-publish build --release-plan .zig-release/plan.json` 与对应 `verify`；普通 `verify` 仅核查结构。`zig-release/tests/release_flow.py` 增加旧产物、错误仓库、伪造提交和逐提交文档检查。Portico 的 ZIP 样例在 `examples/workbench-desktop/tests/release-files.mjs`。
- Portico 已批准从 `3ea45f1` 建立本地发布适配分支，保留主树 SQL 差异后快进。`docs/` 保留产品任务、历史记录、专题设计和报告；已迁移的现行规则只在 Wiki 维护。
- Portico 本地 SQL 补丁不能直接套用，上游已删除相邻空行。备份后用三方合并保留 MSSQL 注册并快进主树，原测试文件字节未变。`node examples/workbench-desktop/tests/release-files.mjs` 通过；`zig build test-users stage-release-config --summary all` 在交付树通过 27/27，主树复验命中缓存。五份 Portico 清单 `check` 共 13 项，Zigui 清单展开 5070 项。
- 工具仓分别执行 `zig build test --summary all` 与 `zig build --summary all`：发布 31/31、打包 13/13、Wiki 6/6。三工具加入 PATH，临时 Git 仓库执行 `python tests/release_flow.py` 通过；含大日志、缺凭证、旧产物、已装内容改动、错仓库、篡改声明、文档后续提交及嵌套编译器。凭证依赖可信构建环境，不提供签名保证。
- `examples/ecosystem` 执行 `zig build test --summary all` 通过 4/4，主树快进后复验为缓存。`zig build check-layout` 通过；`zig-wiki check --format json` 22 页无阻塞。`zig-release` 全目录格式检查仍报告原有 `tests/git_test.zig`；Zigui 原有布局脚本缩进见 W04。未重跑六组冷构建、Windows 实窗或正式发布。后续按实际任务和 Wiki 维护，不再追加生态试运行任务。

# Zig 应用生态统一详细设计

> **已结项 · 详细设计基线。** 下文的命令、字段和路径是当时的设计示例。现行规则见[打包契约](../../../wiki/active/contracts/packaging.md)与[Wiki 维护协议](../../../wiki/schema/AGENTS.md)，工具参数以各工具当前版本为准。

## 1. `zig-publish.json`

```json
{
  "toolchain": { "zig": "0.17.1", "node": "24", "pnpm": "12.29.0" },
  "target": "x86_64-windows-gnu",
  "optimize": "ReleaseSafe",
  "verify": [
    "zig fmt --check build.zig pkg src tests",
    "zig build check",
    "zig build test"
  ],
  "smoke": [
    { "program": "dist/app.exe", "args": ["--hidden-smoke"] }
  ],
  "artifacts": [
    { "source": "zig-out/bin/app.exe", "destination": "app.exe", "kind": "pe-x64" }
  ],
  "preserve": ["dist/data", "dist/logs"],
  "clean": {
    "light": [".zig-cache"],
    "full": [".zig-cache", "zig-out/bin/*.pdb"]
  },
  "licenses": [],
  "hooks": {
    "frontend": null,
    "pre_build": null,
    "post_verify": null
  }
}
```

字段规则：

- 所有路径相对仓库根；允许 `dist` 作为目的地，但不能作为 staging prefix。
- `verify` 是命令数组，不通过 shell 拼接；每个命令退出码必须为 0。
- `smoke` 只允许项目声明的可自动退出命令；交互验收另列。
- `artifacts` 是唯一允许安装/替换的文件集合。
- `preserve` 不能与 `clean`、staging 或 artifact 目标重叠。
- `hooks` 是受限适配点，必须声明输入、输出和失败行为；默认无 hook。
- 配置里不保存密码、token、绝对 SDK 路径或用户目录。

## 2. CLI 命令合同

## 2.1 `release-plan.json` 交接格式

```json
{
  "schema": 1,
  "repository": "portico",
  "base_ref": "v0.1.0",
  "code_head": "abc123",
  "proposed_version": "0.1.1",
  "proposed_tag": "v0.1.1",
  "commits": [
    {
      "hash": "abc123",
      "type": "fix",
      "scope": "router",
      "subject": "reject duplicate route parameters",
      "trailers": {
        "Change-Class": "api",
        "Docs-Impact": "update",
        "Release-Note": "yes",
        "Affected": ["pkg/router/src/declaration.zig"],
        "Verification": ["zig build test-compile-errors"]
      },
      "complete": true
    }
  ],
  "changed_paths": ["pkg/router/src/declaration.zig"],
  "changelog_preview": "..."
}
```

`zig-wiki report --release-plan` 必须信任的字段只有 `base_ref`、`code_head`、`changed_paths`、`commits[].trailers` 和提交 hash；`changelog_preview` 只展示，不作为文档事实。`complete=false`、未知 trailer、路径不在 diff、验证命令没有证据时报告为 `unverified`，不能提升为 `confirmed`。

```text
zig-publish check [--config zig-publish.json]
zig-publish build [--mode none|light|full] [--config ...]
zig-publish clean [--mode light|full] [--config ...]
zig-publish verify [--config ...]
zig-wiki check [--root wiki]
zig-wiki impact --diff <base>..<head> [--root wiki]
zig-wiki report [--diff <base>..<head>] [--root wiki] [--output <path>]
zig-wiki archive <page> --reason <slug> --replaced-by <page>
```

默认行为：

- `build` 默认 `light`，只在 build、smoke、install、verify 全部成功后清理。
- `clean` 默认 `full`，不删除 `dist` 中未列入 artifacts 的文件。
- 任意失败返回非零；安装后清理失败返回专用错误阶段，但不回滚已验证发布文件。
- `--dry-run` 只对 `check` 和 `clean` 开放，不模拟 build 成功。
- 不默认执行 `git commit`、`git tag` 或 `git push`；版本发布交给 `zig-release`。

## 3. 清理安全算法

1. 解析仓库根为真实目录；拒绝根路径、盘符根、UNC 根和目录联接点。
2. 对每个 clean path 做祖先检查，禁止指向 `dist`、用户数据、共享缓存、SDK、依赖目录。
3. 删除前递归 `lstat`，发现 symlink/junction/reparse point 立即失败，不跟随。
4. 普通文件缺失视为成功；存在目录替代文件、硬链接、重解析点或权限错误为失败。
5. 先完整预检，再执行删除；删除中失败保留剩余现场并返回路径。
6. `preserve` 做 hash/存在性核对，打包前后内容必须一致。

## 4. Artifact 安装算法

1. 检查 staging 文件是非空普通文件、目标架构和子系统正确。
2. 检查目标目录不是链接，目标文件不是目录、链接或多链接文件。
3. 在目标同卷临时文件中复制，逐字节/sha256 核验。
4. 用原子 rename/replace 替换已管理目标；不截断非管理文件。
5. 替换后再次核验目标；失败报告 source、destination 和阶段。
6. ZIP 由临时目录显式创建，回读条目，拒绝多余或缺失文件。

## 5. Zigui/Portico 适配映射

### 5.1 zigui

```json
{
  "verify": [
    "zig fmt --check build.zig pkg app tests tools examples",
    "zig build check",
    "zig build test-release -Dtarget=x86_64-windows-gnu -Doptimize=ReleaseSafe"
  ],
  "artifacts": [
    { "source": "zig-out/bin/autocode.exe", "destination": "autocode.exe", "kind": "pe-x64" },
    { "source": "zig-out/bin/autocode-extensions.exe", "destination": "autocode-extensions.exe", "kind": "pe-x64" }
  ],
  "clean": { "light": [".zig-cache"], "full": [".zig-cache", "zig-out/bin/*.pdb"] }
}
```

### 5.2 portico

根项目 artifacts 为 `hello.exe`、`users.exe` 和缺失时初始化的 `resources/application.zon`。独立示例各有自己的配置和 `dist`，根清理不跨项目。

- `desktop` 需要 WebView2 SDK 和 Loader hash。
- `workbench-desktop` 需要 pnpm frontend build、私有 Zig 标准库适配、acceptance build、临时数据回环 smoke 和 4 项 ZIP 清单。
- `personal-workbench` 使用临时 SQLite 数据和 `/login` smoke。
- `ssr-svelte` 使用嵌入资产和内存 HTTP tests。

## 6. 文档页面元数据

每个 `wiki/active` 页面顶部使用 YAML front matter；只允许这些字段：

```yaml
---
id: architecture.portico
kind: overview
status: active
owner: portico
updated: 2026-12-14
code_refs:
  - build.zig
  - pkg/desktop/build.zig
contract_refs:
  - docs/02-工程规范.md
supersedes: []
---
```

规则：

- `id` 稳定，不随文件名轻易改变。
- `status` 为 `active`、`draft`、`deprecated`、`archived`。
- `updated` 必须与最后一次确认同步的日期一致，不自动伪造。
- `code_refs` 只引用仓库内真实路径；目录引用必须标明用途。
- `supersedes` 引用被替代页面的 `id`，归档页反向写 `replaced_by`。

## 6.1 `zig-release plan` 消费者合同

第一版 `zig-release` 可在不改变现有 `release` 命令的前提下增加 `plan` 子步骤，或由外部 wrapper 调用现有 Git/version 模块生成同样的 JSON。不能把 `zig-wiki` 作为 zig-release 的运行时依赖。

建议命令：

```text
zig-release plan --bump patch --output .zig-release/plan.json
zig-release finalize --plan .zig-release/plan.json
```

`plan` 阶段只读 Git、版本文件和已存在的提交 trailers，不写版本、CHANGELOG、tag、commit 或 push。`finalize` 才允许在清洁工作树、`zig-wiki check` 和 `zig-publish verify` 通过后执行版本文件、CHANGELOG、commit、tag 和 push；默认不自动执行构建。

`plan.json` 最小字段：

```json
{
  "schema": 1,
  "repository": "portico",
  "base_ref": "v0.1.0",
  "code_head": "abc123",
  "proposed_version": "0.1.1",
  "proposed_tag": "v0.1.1",
  "changed_paths": [],
  "commits": [],
  "changelog_preview": "..."
}
```

旧版本的 `zig-release` 没有 `plan` 命令时，先由外部 wrapper 生成同样的 JSON；不要修改 `zig-release` 的核心发布行为来临时塞入 Wiki 逻辑。

## 7. 文档同步协议

### 7.1 代码变更后

1. 获取 `git diff --name-status <base>..<head>`。
2. 按 `code_refs` 和路径所有权生成影响列表。
3. 读取受影响 active 页面和 `index.md`，不先读取 archive 作为当前合同。
4. 对每条架构/接口断言分类：`confirmed`、`stale`、`conflict`、`unknown`。
5. AI 只可在工作树生成更新；若改架构、模块边界、兼容矩阵或安全规则，必须产生决策条目。
6. 更新页面、index、log；被替代页面移动 archive，不覆盖其历史内容。
7. 运行 `docs check`，人工复核冲突后才提交。

### 7.2 新来源/新需求进入 Wiki

```text
sources/immutable input
  -> source summary
  -> affected concept pages
  -> architecture/contract impact
  -> index update
  -> log append
```

原始来源不修改。推断必须写 `evidence` 和 `confidence`；未验证的内容不能写成现行合同。

### 7.3 查询结果回写

只有具有长期价值的分析才写入 active；临时问答保留在会话或 log，不创建无意义页面。新页面必须有入链，index 必须列出它。

## 7.1 提交协议校验

`zig-release plan` 校验：

- subject 的 `type/scope` 是否在配置允许集合。
- `BREAKING CHANGE` 是否同时存在迁移说明。
- `Affected` 路径是否存在并位于本次 diff。
- `Verification` 是否非空；只记录命令，不声称命令成功。
- `Docs-Impact` 与文档变更是否一致：`update` 没有 active 文档变化时标记 `incomplete`，`none` 触及公共契约时标记 `review`。
- trailer 是否单值/多值符合 schema，重复 trailer 只允许 `Affected` 和 `Verification`。

`zig-wiki report` 根据这些字段缩小影响面，但仍需读取代码和 active 文档确认；提交消息不是架构真相。

## 8. `docs check` 规则

## 8.1 `zig-wiki report` 合同

`report` 是面向 AI 和人工评审的只读汇总命令，不是自动修复器。它组合 `check`、可选的 `impact` 和页面元数据扫描，生成 Markdown 或 JSON 报告。

输入：

- Wiki 根目录，默认 `wiki/`。
- 当前 Git 工作树和可选 `--diff <base>..<head>`。
- 页面 front matter、`index.md`、`log.md` 和 `code_refs`。

报告必须包含：

| 区块 | 内容 |
|---|---|
| `broken_links` | 指向不存在文件或页面的本地链接 |
| `invalid_metadata` | 缺少/重复 ID、非法状态、日期或反向归档关系 |
| `stale_code_refs` | 代码引用不存在、最近被修改但文档未重新验证的页面 |
| `affected_pages` | Git diff 影响的 active 页面及匹配原因 |
| `conflicts` | 同一合同的互相矛盾页面，交给人工决策 |
| `orphans` | 无入链的 active 页面；入口页和明确标记的孤立页除外 |
| `missing_docs` | 代码路径/公共契约变化但没有对应 active 页面 |
| `unverified` | 没有 `verified_by` 或引用的提交不存在的页面 |
| `recommendations` | 建议阅读、更新、归档或补充测试的动作，不自动执行 |

输出与退出码：

- 默认输出到 stdout；`--output` 写入临时或指定报告文件，不覆盖 active 文档。
- `--format json` 输出机器可读结果；默认 Markdown。
- `0`：没有阻断项；`1`：存在断链、非法元数据、冲突或缺少必要文档；`2`：参数、Git 或 Wiki 结构不可读取。
- `report` 不把“可能陈旧”直接判为代码失败；`stale_code_refs`、`conflicts` 和 `missing_docs` 必须分别列出置信度和人工确认原因。
- AI 读取报告后提出文档 diff；人工确认后再运行 `zig-wiki check`，不由 `report` 自动修改、移动或删除页面。

- 页面有合法 front matter、稳定 id、状态和日期。
- active 页面没有指向不存在的本地文档链接。
- `code_refs` 路径存在；符号引用使用模块/类型/命令名，不绑定行号。
- archive 页面不能被 active index 当作当前合同，除非明确标记 historical。
- index 无重复 id；每个 active 页面至少有一条索引记录。
- log 条目为追加格式：`## [YYYY-MM-DD] <operation> | <id>`。
- 检查 supersedes/replaced_by 对称性、孤立页面、无入链页面和矛盾状态。
- 生成 `stale-report.md`，不自动修改内容。

## 9. 失败与人工确认

CLI/AI 遇到以下情况停止并报告，不自动选择：

- 两个 active 页面对同一契约有冲突。
- 代码引用存在但实现和文档描述无法判定谁是正确来源。
- 需要删除文档、重写历史或移动多个页面但没有明确 supersedes 关系。
- 清理路径与用户数据、共享缓存或 SDK 重叠。
- artifact 清单与 build 输出不一致。
- 需要 Git push、版本 tag、正式发布或真实服务凭据。

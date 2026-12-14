# Zigui Agent Instructions

## 第 17 号生态计划：先恢复进度

1. 先读 [README](README.md) 与 [实施清单 · 接手先读](docs/17-Zig应用生态统一实施任务列表.md#接手先读)，再看清单末尾最新检查点。按该页的暂停或恢复指令行事，不从头重做。产品 `docs/04` 的相同编号属于另一份计划。
2. 对照工作区地图检查各项目现有改动和未跟踪文件。读 [工程规范](wiki/active/zigui/engineering.md)、[Wiki 索引](wiki/index.md) 和目标项目自己的规则。设计文档只描述目标，不能证明已经实现。
3. 任务开始、产出可交接改动、验证返回或出现阻塞时，当场更新清单对应行和汇总。切换项目或暂停前追加日期、任务 ID、文件、命令与结果、未验收项和下一步。不要只更新聊天 Todo，也不要把缓存命中写成新执行的测试。
4. 只在第 17 号清单维护实时进度；其他入口只指向它。交接不授权发布、提交、打标签或推送。

## zig-wiki 工具约束

Read README.md and the consumer repository's root AGENTS.md before changing behavior.

This is a standalone read-only documentation analysis tool. It must not depend on zigui or portico, execute untrusted release commands, modify wiki pages, commit, tag or push. Keep every source/test file under 500 lines.

Commit protocol:

```text
<type>(<scope>): <subject>
Change-Class: api|behavior|internal|build|docs|security|test
Docs-Impact: none|review|update
Affected: <path>
Verification: <actual command>
```

Test with temporary fixtures. Preserve deterministic output, relative paths, symlink refusal and exit codes 0 clean, 1 findings, 2 input/usage errors.

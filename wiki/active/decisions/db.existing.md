---
id: db.existing
kind: decision
status: active
owner: zigui
updated: 2026-12-30
code_refs:
  - pkg/db/src/Db.zig
  - tests/db/root.zig
contract_refs:
  - wiki/active/zigui/p0.md
supersedes: []
verified_by: []
---

# SQLite：打开已有应用库不得隐式迁移

`Db.open` 是面向新库或已决定采用 WAL 的读写入口，允许创建和转换日志模式；`Db.openReadOnly` 要求现有 WAL。不要用它们来检查未知的旧应用库。

- 由宿主持有目录锁、校验路径及归属，先 `Db.openExisting(path, .read_only)`，在只读连接上按应用规则检查数据库身份、版本和表结构。失败直接返回，不能改用 `open`。宿主需防止检查和写入之间文件被交换。
- 已有文件可用 `.read_write` 重开；无 CREATE，不把只读降级当写成功。两个模式均保留原有日志模式，不指定同步级别，沿用 SQLite 对该连接的默认策略。只读不等于不需要目录权限：WAL 读者仍可能需要共享内存和伴随文件。
- 事务仍经 `tx`，外键、忙等待、线程和语句生命周期同常规入口。`changes()` 只在同连接成功执行 DML 后立即读取；不包含外键级联和触发器，不可用它判断查询或失败语句的结果。

公共包不含宿主 schema、版本判定、数据根锁或系统 DLL 的加载策略。`zig build test-db` 验证已有文件、原日志策略和直接变更计数；见[测试](../../../tests/db/root.zig)。

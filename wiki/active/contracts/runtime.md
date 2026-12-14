---
id: contracts.runtime
kind: contract
status: active
owner: ecosystem
updated: 2026-12-14
code_refs:
  - build.zig
contract_refs:
  - docs/14-Zig应用生态统一规划设计.md
verified_by: []
supersedes: []
---

# Runtime contract

- Projects pin Zig 0.17.1 and verify the full executable version before release.
- Allocators and `std.Io` are explicit dependencies at composition boundaries.
- Owned handles and buffers have paired initialization and deinitialization.
- Errors, cancellation, thread ownership and cleanup are explicit contracts.
- Framework packages do not depend on application state or each other implicitly.

- 调用方指定分配器；借用的输入只活到调用返回，跨线程前复制或移交所有权。`std.Io` 由宿主持有，子任务退出前不得释放。
- 适配层保留错误类别，业务失败与取消分开；日志仅写操作、代次、耗时和错误名，不写请求体、密钥或用户文件内容。不要强制两个框架共用日志实现。
- 退出先停止接收新意图，取消在途任务、等待退出、丢弃旧代次结果，再释放 UI 和 I/O。失败路径执行相同回收。

单框架编译分别走 Zigui `zig build test-ui` 和 Portico `zig build test-users`；跨框架见[组合合同](application-composition.md)。

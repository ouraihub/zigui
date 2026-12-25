---
id: contracts.runtime
kind: contract
status: active
owner: ecosystem
updated: 2026-12-25
code_refs:
  - build.zig
  - pkg/base/src/tasks/task.zig
  - pkg/base/src/tasks/task_pool.zig
  - pkg/base/src/tasks/host_tasks.zig
  - tests/stateless/host_tasks.zig
  - examples/ecosystem/tests/main.zig
contract_refs:
  - docs/archive/ecosystem/14-Zig应用生态统一规划设计.md
verified_by:
  - c31dd1db00db598b17b324e406827f300829538d
  - 5c20aeee9adcdd6ea7ab1c2503b9f5792bf47b8a
  - 34f1a6cb1448b0ae97846a6bf74d3146a103be7c
supersedes: []
---

# Runtime contract

**验证范围**：`5c20aee` 收录的[第 6 轮](../../../docs/archive/product/10-进度记录-基础阶段.md#2026-11-26第-6-轮)记录 `test-base` 的并发投递、协作取消和过期结果丢弃。`34f1a6c` 的[关闭用例](../../../examples/ecosystem/tests/main.zig)验证丢弃未处理意图、关闭实际监听器并拒绝重启；不承诺跨平台取消时限。
- Projects pin Zig 0.17.1 and verify the full executable version before release.
- Allocators and `std.Io` are explicit dependencies at composition boundaries.
- Owned handles and buffers have paired initialization and deinitialization.
- Errors, cancellation, thread ownership and cleanup are explicit contracts.
- Framework packages do not depend on application state or each other implicitly.

- 调用方指定分配器；借用的输入只活到调用返回，跨线程前复制或移交所有权。`std.Io` 由宿主持有，子任务退出前不得释放。
- 适配层保留错误类别，业务失败与取消分开；日志仅写操作、代次、耗时和错误名，不写请求体、密钥或用户文件内容。不要强制两个框架共用日志实现。
- 退出先停止接收新意图，取消在途任务、丢弃旧代次结果。后台任务仍在借用的 UI、服务和 I/O 必须等任务退出后再释放；失败路径遵循同一约束。
- [组合示例](../../../examples/ecosystem/src/app.zig)的 [HTTP 处理器](../../../examples/ecosystem/src/http.zig)只借用 `Seats`，不持有窗口或文字系统。窗口循环结束后先释放窗口和文字系统，再由 `Session.stop` 丢弃待处理意图并停止监听，最后释放服务。关闭用例验证监听器关闭和拒绝重启，不验证窗口析构顺序。

单框架编译分别走 Zigui `zig build test-ui` 和 Portico `zig build test-users`；跨框架见[组合合同](application-composition.md)。

## 后台任务回到宿主线程

`zigui_base.HostTasks` 在创建任务组的线程上交付结果。工作线程通过 `Waker` 请求唤醒，宿主调用 `drain()` 才会执行完成或清理回调。关闭时先销毁任务组，再释放共享池和唤醒对象。见 [HostTasks 使用指南](../../../pkg/base/README.md) 和[状态机集成测试](../../../tests/stateless/host_tasks.zig)。

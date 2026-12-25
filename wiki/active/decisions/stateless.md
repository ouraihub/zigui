---
id: decisions.stateless
kind: decision
status: active
owner: zigui
updated: 2026-12-25
code_refs:
  - tools/build_stateless.zig
  - tools/bench_stateless.zig
  - examples/stateless/ # 订单与红绿灯：带载荷和无载荷的公开接口消费端
  - pkg/stateless/src/root.zig
  - tests/stateless/root.zig
  - tests/stateless/parity/ # Zig 消费端与固定轨迹
  - tests/stateless/upstream/root.zig
  - pkg/stateless/src/model/ # 配置、规则存储、回调与只读元数据
  - pkg/stateless/src/runtime/ # 实例、事件队列、守卫判定、查询和迁移执行
  - pkg/stateless/src/formats/ # 版本化快照、Graphviz DOT 与 Mermaid 导出
contract_refs:
  - wiki/active/contracts/dependencies.md
  - docs/topics/stateless/03-详细设计.md
supersedes: []
verified_by:
  - 7f589cac6829ad3a03bce5f3c71a9450b44ab819
  - 338e47c3174ef06d8f0e3ba0ffffc4a54b0c226f
---

# 状态机作为独立引擎

验证范围：`zig build test-stateless test-stateless-parity` 运行消费者、上游移植场景和 15 条固定基线。基线已与真实 Stateless 5.21.0 核对，不等于所有 CLR 行为都已复现。

[使用指南](../../../pkg/stateless/README.md)区分冻结的规则定义和每个业务对象持有的实例。`model` 保存规则、动作和描述；`runtime` 让查询与分派共用守卫判定。`formats` 的图形导出读取定义，快照只记录版本和当前状态，不序列化回调或待处理事件，也不在恢复时重新执行进入动作。

[订单](../../../examples/stateless/order.zig)用带金额的事件演示校验和入账；[红绿灯](../../../examples/stateless/traffic_light.zig)演示无参数事件。`zig build stateless-order` 和 `zig build stateless-traffic-light` 验证公开调用方式。[微基准](../../../tools/bench_stateless.zig)仅衡量简单双状态同步切换，不代表含异步回调的应用吞吐量。

按 5.21.0 选择同层唯一开放的同步守卫规则，异步组仍求值。诊断、只读配置视图和图形导出共享命名元数据。异步动态迁移需要提前返回时由 `SyncCall` 持有任务，宿主负责 `finish`；不允许后台任务脱离所有者继续改写业务状态。

[上游用例移植与差异](../../../docs/topics/stateless/04-上游测试与差异.md)按 Stateless 5.21.0 测试标识逐项对应。`test-stateless-upstream` 不依赖 .NET。`test-host-tasks` 只在测试消费端组合 `zigui_base` 和 `zigui_stateless`，引擎本身仍只依赖标准库。

`zigui_stateless` 仅导入标准库，按应用需要显式选择。定义冻结后只读共享，实例由单个执行者持有；调度、日志和快照存储归宿主。[Autocode 接入设计](../../../docs/topics/14-Autocode状态机与数据流接入.md)区分会话、DAP 和语言服务的状态所有者，不把业务规则放进 UI 或 base。

[需求评审](../../../docs/topics/stateless/01-需求评审与计划.md) · [概要](../../../docs/topics/stateless/02-概要设计.md) · [API 与验证](../../../docs/topics/stateless/03-详细设计.md)。默认以实例内定长 FIFO 串行处理嵌套事件，也可显式选择立即处理。异步任务由宿主 `std.Io` 调度，单次分派依次等待各回调；外部存储、启停和订阅归单个实例。若需要并发写入或多个活动叶状态，重新评审执行和所有权模型。

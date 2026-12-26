---
id: decisions.dataflow
kind: decision
status: active
owner: zigui
updated: 2026-12-25
code_refs:
  - tools/build_dataflow.zig
  - pkg/dataflow/src/root.zig
  - pkg/dataflow/src/contracts/ # 容量、完成和错误契约
  - pkg/dataflow/src/runtime/ # 图、执行者、类型化端口和连接
  - pkg/dataflow/src/blocks/ # 缓冲、变换、分组和消费
  - pkg/dataflow/src/ext/ # 流式枚举、订阅、组合端口和外部委托
  - examples/dataflow/ # 设备示例
  - tests/dataflow/ # 独立消费和 .NET 行为对照
contract_refs:
  - pkg/dataflow/README.md
  - wiki/active/contracts/dependencies.md
supersedes: []
verified_by:
  - 9526abf0fb56a4a75b060f6ef66c84f8b279c567
---

# 有界数据流与宿主交付分离

[zigui_dataflow](../../../pkg/dataflow/README.md) 是只依赖 Zig 标准库的独立模块。图拥有节点、链接和并发执行者。线程池任务和窗口帧不是消息容量，也不决定何时可以丢弃设备样本。消费端通过有界 FIFO、按序变换、成组提交和保留最新值分别表达可靠传输与预览。

容量、关闭和故障传播见组件使用指南。执行块的上下文必须覆盖任务退出；向 UI 交付须经宿主自己的线程边界。Autocode 的 Agent 事件路径经过 A/B 后使用原生有界 FIFO；Dataflow 仍是独立模块和实验能力，不强行替换性能更高的专用路径。[协议适配器](../../../app/autocode/agents/adapters/)不访问 UI。

验证入口：`zig build test-dataflow dataflow-device`。`zig build test-dataflow-parity` 用 Zig 对比 24 条已在 TPL Dataflow 8 核对过的固定轨迹；不承诺 CLR 调度器、全部拓扑或硬实时性能。

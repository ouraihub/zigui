---
id: agent.dispatch
kind: decision
status: active
owner: zigui
updated: 2026-12-30
code_refs:
  - build.zig
  - pkg/agent/src/root.zig
  - examples/headless/agent.zig
contract_refs:
  - wiki/active/contracts/dependencies.md
  - wiki/active/contracts/runtime.md
  - wiki/active/decisions/ai.chat.md
supersedes: []
verified_by: []
---

# 单目标工具调度与审批

通过 `dependency.module("zigui_agent")` 导入[运行时](../../../pkg/agent/src/root.zig)。宿主提供 `zigui_ai.Client`、目标、身份、允许公开的工具和取消令牌。`Run.init` 后单线程调用 `start`，需要审批时将问题交给宿主并返回，不保持 HTTP 连接。宿主核实回复者身份后以 `answer` 继续。所有输入（含初始消息、凭据及工具上下文）须保持有效；`deinit` 释放响应和本次执行的存储。只允许跨线程请求取消，不重入执行器。

- SDK 验证完整响应、批内调用 ID 和 JSON 对象。超过总调用数或某工具限额时整批不执行。未知工具、业务参数错误、越界、拒绝、过期都回填对应 ID 的错误，已完成的动作不回滚。调用与模型步骤分开计数；在步骤上限后不再请求模型。
- `prepare` 只校验，不产生副作用。批准绑定用户、项目、会话、运行、步骤与调用序号；同一身份组合不复用运行号。一次回复只消费当前操作。批准后复核权限、资源、版本、规范化参数、费用上限和单调时钟有效期。旧回复不能消费下一项。协议调用 ID 只用于结果配对。
- `execute` 只能使用获准计划；宿主负责在实际提交处原子核对授权和资源版本、登记操作身份，并在保存成功后返回结果。给模型的文本须经过宿主筛选，使用运行分配器或稳定存储。结果未确认或回调出错时终止，不自动重试。回调已发生的动作不能靠取消撤销。
- 本契约仅限进程内串行执行，不提供跨进程恢复、并发会话协调、作业队列或费用预留。宿主可在启动前给取消令牌设置总时限。

[无窗口消费者](../../../examples/headless/agent.zig)：根目录 `zig build test-agent`；`examples/headless` 下 `zig build agent`。合成传输经过真实 SDK 编解码，不调用计费端点。

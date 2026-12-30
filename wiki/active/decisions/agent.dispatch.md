---
id: agent.dispatch
kind: decision
status: active
owner: zigui
updated: 2026-12-30
code_refs:
  - build.zig
  - pkg/agent/src/ # 调度、会话池、检查点与上下文
  - examples/headless/agent.zig
  - examples/headless/recovery.zig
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
- 每个 Run 单执行者。多个会话共享 `Pool` 才能互斥和合并预留；同一用户、项目和会话已有执行时返回 `Busy`。上限以微单位计，按宿主给出的最高价保守预留，不等同于实际账单。模型与工具分别登记，未知价格在硬上限下不放行；免费须显式给零。池只在本进程内有效，跨进程全局余额由宿主统一维护。
- `context_bytes` 按内容字节而非模型 Token 计量。只压缩已闭合的旧工具批次；保留用户约束、系统消息及最新批次，必要输入超限返回 `ContextTooLarge`。快照保存完整历史，不保存流式草稿。

## 每轮模型请求

`Config.model` 将原生搜索、推理档位、输出上限和单轮超时传给 SDK；剩余总时限优先。`http_status` 借用本次运行独占的输出位置，每轮清空。只向模型展示尚有额度的工具，超限调用仍由运行时拒绝。恢复时若请求策略发生改变，宿主必须更新 `registry`。

`Config.rounds` 是可选的同步宿主回调。`begin` 在发送前标记步骤，`accept` 只在 SDK 完整响应后、工具执行前借出只读响应。用量、引用和非流式文本在回调内复制；不得重入或释放响应。拒绝调用批次应返回错误，不要在回调中执行工具。流式正文仍由 delta 交付，不能再次追加最终正文。该回调不是持久提交通知。

## 断流和恢复

`Config.store` 启用版本化检查点。宿主按会话、运行和预期 revision 原子替换，失败立即停止新动作。检查点包含私有业务数据，只允许从已认证的可信存储恢复，不包含凭据字段或函数地址。宿主提供新句柄和相同配置，端点、授权或工具实现改变必须更新 `registry`。`Run.restore` 后用 `proceed` 读取终态、恢复待批操作或查询任务；审批同时受墙钟和单调时钟限制。宿主应提供可靠时钟。

- 模型与工具调用前先保存意图；未知提交只按原操作查询，不能确认时返回 `reconcile`，不自动重发。作业回执不是完成结果。先登记等待再查询，完成事实作为新消息，按操作、版本、作业号核对；重复或迟到通知不重写结果。宿主负责保留权威作业结果，取消本地执行不自动取消远端任务。
- 事件以 scope、revision、fragment 排序；流式文本仅供显示，`finished` 在终态保存成功后发布。重连读取最新 `Snapshot` 后再消费更新事件，不重复发射已保存的终态。事件回调必须短小，不能重入执行器。

[无窗口消费者](../../../examples/headless/agent.zig)：根目录 `zig build test-agent`；`examples/headless` 下 `zig build agent`。合成传输经过真实 SDK 编解码，不调用计费端点。

---
id: autocode.embedded
kind: decision
status: active
owner: zigui
updated: 2026-12-30
code_refs:
  - tools/build_autocode.zig
  - app/autocode/agents/execution/embedded.zig
  - app/autocode/agents/execution/turn.zig
  - app/autocode/agents/execution/embedded_test.zig
  - app/autocode/host/agents/agent_chat_host.zig
  - app/autocode/shell/chat/conversation.zig
contract_refs:
  - wiki/active/decisions/agent.dispatch.md
  - wiki/active/decisions/model.provider.md
supersedes: []
verified_by: []
---

# AutoCode 内嵌引擎

在新建会话菜单显式选择 Embedded。模型选择器显示受管来源和模型；未绑定可用来源时不发送，不自动转到原生配置或另一个服务商。外部引擎 Pi、OMP、DSH 保持各自安装、启动和权限设置。内嵌不是第四个安装包，不改变已有默认引擎或会话后端。

内嵌轮次通过 `zigui_agent` 请求模型。只有已信任的项目和声明支持工具的模型可以请求读取 UTF-8 文件或替换最近读取文件的唯一文本片段。读取意味着授权向当前模型发送文件正文；读写分开询问。仅支持工作区相对路径，拒绝私有模式、隐藏路径和链接；实际写入由编辑器版本校验与原子替换保护。没有通用命令工具。停止不撤销已提交的操作。

同一轮内的工具结果由运行时配对。新一轮只发送本次提示，不自动外发旧记录。历史保留会话选择和显示状态，不复用待审批动作。`zig build test-agent-backends test-autocode-agent-chat test-autocode-backend` 分别覆盖进程协议、内嵌回环、会话恢复、模型展示和服务选路。协议测试使用隔离对端，不等于真实外部服务验收。

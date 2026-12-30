---
id: ai.chat
kind: decision
status: active
owner: zigui
updated: 2026-12-30
code_refs:
  - build.zig
  - pkg/ai/src/ # 三种推理协议的请求、流式解析和传输契约
  - pkg/net/src/http.zig
  - pkg/net/src/sse.zig
  - examples/headless/chat.zig
contract_refs:
  - wiki/active/contracts/dependencies.md
  - wiki/active/contracts/runtime.md
supersedes: []
verified_by: []
---

# 单次模型请求：Chat Completions、Responses 与 Anthropic Messages

Zig 0.17.1。宿主通过 `dependency.module("zigui_ai")` 导入[公开入口](../../../pkg/ai/src/root.zig)。只需 `zigui_net` 和 `zigui_base`，不加载 UI、Provider、Agent、Kit 或 curl。未复制外部模型目录，不附加第三方再分发许可。

- 在工作线程中提供线程安全分配器、可取消的 `std.Io`、目标、消息与取消令牌。`key = null` 表示宿主明确允许匿名。根地址使用 HTTPS；明文只允许 IPv4 回环或固定到回环的 localhost。图片仅接受宿主授权的 PNG、JPEG、GIF 或 WebP 字节。未声明的能力不能使用。
- `complete` 和 `stream` 各发一次 POST，不自动重试或跟随重定向。回调借用文本只到返回前有效，返回 false 即取消。成功结果由调用者 `defer response.deinit()`；最终正文替换草稿。未提供的用量为 null。非 2xx 不派发正文，其他 HTTP 消费者默认行为不变。
- `Request.http_status` 可选指向本次调用独占的 `?u16`，入口清空，传输返回状态后填入原始状态码。宿主可区分 401、403 等诊断，不读取错误正文，不从错误种类推断状态码。
- 每次最多 16 个调用，单项参数 64 KiB，合计 256 KiB，响应 8 MiB，单个 SSE 事件沿用 4 MiB。按索引合并，拒绝身份冲突、重复 ID、非对象参数和残帧。Chat 流式工具调用必须同时有 `tool_calls` 和 `[DONE]`，并等 HTTP 正常结束才可交付。SDK 不执行工具；宿主仍须核对工具名、参数模式与授权，使用调用 ID 回填结果。
- `Target.protocol` 默认为 `.openai_chat`。另可用 `.openai_responses`、`.anthropic_messages`。根地址缺路径时补 `/v1`，自定义路径保持原样。Messages 只接受首条系统消息，未指定输出上限时预留 4096；`minimal` 不支持，`none` 显式关闭推理。Messages 使用版本头和 `x-api-key`，OpenAI 使用 Bearer。
- Responses 按 `output_index` 与响应项 ID 核对工具片段，在成功的 `response.completed` 信封中按输出顺序交付，结果用 `call_id` 而非响应项 ID 回填。Messages 按索引关闭内容块，在合法停止原因与 `message_stop` 后交付，工具失败由 `Message.tool.is_error` 表达。拒绝、冲突、缺终态或终态后还有事件时整批失败。
- 只有 Responses 和 Messages 支持原生搜索，须同时打开目标与请求的 `web_search`。`citations` 是按地址去重的引用元数据，不触发下载或本地工具。`usage.input` 是含缓存的总量；OpenAI 的缓存读量已含于输入，Messages 的缓存读写量另加一次。明细缺失不当作 0 返回。
- `Client.transport` 默认使用 [zigui_net 直连传输](net.direct.md)，Windows 走 WinHTTP/Schannel，其他平台走标准库。首次请求前确定传输，不因错误自动切换。宿主可注入 `Transport`，必须同步完成单次 POST、仅派发 2xx 正文、遵守剩余总时限、取消和回调中止，返回前结束所有回调。不得保留 `Post` 的凭据或内容，不得重试或跟随重定向。curl 只由外部对照工程显式装配。
- [无窗口调用示例](../../../examples/headless/chat.zig)：在 `examples/headless` 执行 `zig build ai`。根目录 `zig build test-ai test-net` 覆盖编解码、分块与回环，不是公网 TLS 或真实供应商互操作证明。

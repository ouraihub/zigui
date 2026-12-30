---
id: net.direct
kind: decision
status: active
owner: zigui
updated: 2026-12-30
code_refs:
  - build.zig
  - pkg/net/src/http.zig
  - pkg/net/src/platform/windows/winhttp_api.zig
  - pkg/ai/src/transport.zig
  - pkg/model_provider/src/discovery/discovery.zig
  - app/autocode/features/update_check.zig
  - app/autocode/host/git/git_avatar_fetch.zig
  - tests/net/http_test.zig
  - examples/headless/chat.zig
contract_refs:
  - wiki/active/contracts/dependencies.md
  - wiki/active/contracts/runtime.md
supersedes: []
verified_by: []
---

# 单次直连 GET 与 POST

使用 `zigui_net.http.streamDirect` 发送不允许重定向的请求。Windows 通过 WinHTTP 和系统证书验证服务端，其他平台使用 Zig 标准库。模型目录、AI SDK、更新检查和头像获取共用这个入口。需要通用重定向或错误正文的调用方继续使用 `http.stream`。

- 从后台线程调用，传入已批准的 HTTPS 地址；明文只允许字面 IPv4 回环地址。拒绝用户信息、片段、非法请求头和调用方指定的 HTTP 分帧头。只向接收方交付 2xx 正文；其余返回状态，不重发请求，不换地址或后端。
- URL、头、请求体、取消令牌和接收方均借用至函数返回。接收回调串行执行，分块只在回调内有效，返回 `.stop` 表示中止。不能把一次回调当作一个事件，也不能阻塞等待 UI。超时是全请求预算，不为每次读取续期。
- 只有 HTTP 正常结束才完成。声明长度未读完、取消或断流时丢弃未确认的工具批次。网络错误不能证明供应商未计费。Windows 的系统库只在 Windows 目标链接，SDK 默认路径不要求 Kit 或 curl。

根目录执行 `zig build test-net test-ai test-model-provider test-autocode-backend test-autocode-update test-autocode-version-control`。回环覆盖分块、预取消、超时、状态隔离、截断与上传；真实 TLS 互操作单独验收。

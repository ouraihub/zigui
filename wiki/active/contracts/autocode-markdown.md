---
id: contracts.autocode-markdown
kind: contract
status: active
owner: ecosystem
updated: 2026-12-30
code_refs:
  - pkg/markdown/src/ # Standalone parser, source ranges and append boundaries
  - app/autocode/shell/editor/ # Preview, highlighting and shared Markdown renderer under markdown/
  - app/autocode/shell/chat/ # Conversation rendering, scroll and message-local navigation
  - app/autocode/shell/workspace/workspace.zig
  - app/autocode/shell/root.zig
  - app/autocode/host/editor/ # Local preview resources and link dispatch
  - app/autocode/host/workspace/workspace_scan_host.zig
  - app/autocode/host/workspace/workspace_trust.zig
  - app/autocode/host/terminal/terminal_host.zig
  - app/autocode/platform/windows/system/links.zig
  - app/autocode/platform/windows/images/decode.zig
  - app/autocode/workbench.zig
  - pkg/svg/src/ # Bounded SVG decoding for document images
  - pkg/ui/src/text/system.zig
  - pkg/ui/src/testing/fake_text.zig
  - pkg/ui/src/editor/view/viewport.zig
  - pkg/ui/src/platform/windows/text/dwrite.zig
  - pkg/ui/src/platform/windows/text/dwrite_api.zig
  - pkg/ui/src/platform/windows/text/dwrite_cache.zig
  - tests/markdown/ # Independent Markdown parser consumer
  - tests/svg/root.zig
  - tests/windows/dwrite_test.zig
  - tools/build_autocode.zig
  - pkg/diagram/src/ # Passive flowchart parsing, layout and geometry tests
contract_refs:
  - docs/tasks/04-实施任务列表.md
  - docs/topics/06-Autocode工作台设计与交接.md
  - wiki/active/decisions/autocode.diagram.md
verified_by:
  - ef50bb9794c5ee40d93ff284286e011de417bc23
  - f931b0861df0b0ef9a008e6f67f9fd6540b264ed
  - f80ada894a442b8cff83dbd1dc6a251b6dcb26e8
  - 4c8bce499a2f5a46a5174446534635bd1f449b74
supersedes: []
---

# Autocode Markdown 渲染与导航

对应产品任务 [A04](../../../docs/tasks/04-实施任务列表.md#p1-agent-工作台)，功能范围见[工作台设计 §3](../../../docs/topics/06-Autocode工作台设计与交接.md#3-zig-实施顺序与所有权)。生态试运行范围为 `b35f1fd..4c8bce4`，复验记录见[第 17 号清单 R01](../../../docs/archive/ecosystem/17-Zig应用生态统一实施任务列表.md)。

| 所有者 | 可观察合同 | 验证入口 |
|---|---|---|
| `zigui_markdown` | 解析保留源范围，流式追加与整段解析等价，保留未变前缀。独立消费者通过公开模块读取列表、引用、代码、表格和行内结构。 | `zig build test-markdown` |
| Autocode shell | 文件预览和对话共用块渲染。代码复制保留原文。标题与脚注跳转限定在当前预览或消息内。用户主动离开底部后，追加内容保留滚动位置。公式和 Mermaid 的支持范围与源码回退见工作台设计。 | `zig build test-autocode-shell` |
| Autocode Windows 宿主 | 链接由显式手势触发。预览中的文件路径相对文档，对话中的文件路径相对工作区。宿主检查本地资源的信任、路径与隐私边界，并在信任撤销后清除图片缓存。外部图片保留替代文字。 | `zig build test-autocode-integration` |
| 渲染依赖 | 文档 SVG 按受支持范围解析。DirectWrite 的测量、绘制和缓存区分普通与斜体。`TextSystem` 的显式换行使用 UTF-8 字节范围，Mermaid 标签显式启用自动折行。 | `zig build test-svg`、`zig build test-native` |

标题跳转用当前文档或消息渲染时登记的标题标签与控件 ID 定位。重复标题按出现顺序匹配后缀，引用块的容器层级不参与定位。

## Mermaid 流程图

文件预览和 Agent Chat 均通过 Shell 导入公开模块 [`zigui_diagram`](../decisions/autocode.diagram.md)。工作台、测试和独立宿主使用同一个引擎，不需要相邻仓库。

- `mermaid.parse` 只接受完整的被动 `graph` / `flowchart`，限制为 32 KiB、64 个节点和 128 条边。图和标签借用围栏正文与帧 arena，仅当前帧有效。
- Shell 用当前主题测量、折行，按图索引传入新测量的节点和边标签；`layout.arrange` 返回逻辑点坐标和画布范围。Shell 按值转换矩形与路径点，负责原生绘制、横向滚动和可访问文本。
- 解析拒绝或布局报错时不创建图形画布，仍以普通代码展示。工具栏复制原始正文，包括末尾换行。`zig build test-diagram test-autocode-mermaid` 分别覆盖引擎和 Shell 交互。

A04 的真实模型流式输出和人工实窗验收仍待确认。

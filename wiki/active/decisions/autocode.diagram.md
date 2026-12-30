---
id: autocode.diagram
kind: decision
status: active
owner: zigui
updated: 2026-12-30
code_refs:
  - build.zig
  - pkg/diagram/src/ # 被动语法、坐标布局与两组行为测试
  - examples/headless/flowchart.zig
  - tools/build_autocode.zig
  - app/autocode/shell/editor/markdown/special.zig
  - app/autocode/shell/editor/markdown/flow.zig
  - app/autocode/shell/editor/markdown/flow_test.zig
  - app/autocode/shell/editor/markdown/mermaid_parse_test.zig
  - app/autocode/shell/editor/markdown/extensions_test.zig
contract_refs:
  - wiki/active/contracts/autocode-markdown.md
  - wiki/active/contracts/dependencies.md
supersedes: []
verified_by:
  - f931b0861df0b0ef9a008e6f67f9fd6540b264ed
  - f80ada894a442b8cff83dbd1dc6a251b6dcb26e8
---

# AutoCode Mermaid：统一使用公开引擎

## 公共模块与宿主边界

Zig 0.17.1 消费工程用 `dependency.module("zigui_diagram")` 注册导入。模块来自原工作台同源的 Kit `37c1dfe9`，只依赖标准库，适用于不创建窗口的宿主。见[包外样例](../../../examples/headless/flowchart.zig)。根目录执行 `zig build test-diagram`；切到 `examples/headless` 后执行 `zig build diagram`，状态机样例另用 `zig build test install`。

- `mermaid.parse(arena, bytes)` 只接受被动流程图子集。图借用输入字节和 arena；两者需保持有效。非法、超限、不支持的输入或分配失败返回 null，宿主保留原文；失败也须释放 arena。限制为 32 KiB、64 节点、128 条展开后的边。
- `layout.arrange` 按图中顺序读取节点和标签尺寸，缓冲区长度须与节点和边一一对应。宽高应大于零且不超过 65536，无标签用两个零。成功返回画布尺寸，读取 `box`、`label` 与 `points[0..len]`；调用者持有缓冲区，可重复排版。非法图、无效测量或内存不足不应改写调用者状态。宿主负责真实字体、绘制、滚动与回退。

## AutoCode 组合方式

根构建创建一次 `zigui_diagram`，工作台 Shell 的文件预览、聊天围栏、解析及几何测试直接引用它。图表不再需要单独注入，应用不公开 Shell，也不再保留第二个解析器和布局器。验收依据是相同输入的图结构、几何与[原文回退和复制](../contracts/autocode-markdown.md#mermaid-流程图)，而不是仅比较模块名。

## 验证入口

从 ZigUI 根目录执行，不要求检出 Zig Kit：

```sh
zig build test-diagram test-autocode-mermaid test-markdown --summary all
zig-wiki check
```

用 `--verbose` 可核对最终编译的 `zigui_diagram` 指向 `pkg/diagram/src/root.zig`。实窗另用 `zig build workbench -- --config-dir <隔离目录> --new-window <测试文档.md>`，确认流程图可见、残缺流程图和不支持的语法保留源码；逐个复制并核对围栏正文（包含末尾换行，不含定界符）。

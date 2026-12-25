---
id: autocode.diagram
kind: decision
status: active
owner: zigui
updated: 2026-12-25
code_refs:
  - examples/diagram/build.zig
  - examples/diagram/build.zig.zon
  - tools/build_autocode.zig
  - app/autocode/shell/editor/markdown/diagram.zig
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

# AutoCode Mermaid：显式选择共享引擎

`zig_kit_diagram` 尚无可锁定的发布修订。Zig 0.17.1 会递归解析本地 `.path` 的清单，即使标为 `lazy`；远程包的相对依赖也不能越出包目录。因此仅[组合入口](../../../examples/diagram/build.zig.zon)依赖同级 `zig-kit`，不要求普通检出、包消费者或发布脚本准备另一个仓库。

组合构建给 Zig Kit 传 `design=false`（等价于其 `-Ddesign=false`），只取公开模块 `zig_kit_diagram`，注入实际工作台和测试共用的 Shell。没有第二套 UI，不直接导入依赖内部文件。未检出兼容的 `zig-kit` 时联调应失败。独立构建暂用原引擎；取得可复现的版本和包哈希后，切换根依赖时一并移除本地引擎、注入选项与临时组合入口，不维护两套语法。

## 验证入口

使用 Zig 0.17.1，从 zigui 根目录执行。前两条不要求同级仓库；后两条要求同级 `zig-kit` 已导出该模块，首次解析可能需要获取各包声明的构建依赖。

```sh
zig build test-autocode-mermaid test-markdown --summary all
zig-wiki check
cd examples/diagram
zig build test --summary all
zig build check-autocode --summary all
```

`test` 与根 `test-autocode-mermaid` 执行同一组 [Markdown 断言](../contracts/autocode-markdown.md#mermaid-本地联调)。附加 `--verbose` 可核对编译命令中 Shell 的 `autocode_diagram` 来源，确认联调不编入本地引擎或 NanoUI。`check-autocode` 仅 Windows 目标提供，只编译工作台，不启动、安装或修改 `dist/`。这些命令不是实窗验收。

# zigui_ui：原生界面使用指南

`zigui_ui` 是 Zig 0.17.1 的即时模式 UI 包。应用保存业务数据，`view` 函数根据这些数据描述当前界面。按钮、输入框等控件在构建时返回交互结果，不需要为每个控件维护一个窗口对象。

**业务代码只导入 `@import("zigui_ui")`**。公开接口集中在 [src/root.zig](src/root.zig)。`core/`、`frame/`、`widgets/` 等是包内实现目录，不是需要分别注册的模块。

## 快速开始：点击一次，计数加一

在 zigui 根目录选择一种方式体验现有示例：

| 想做什么 | 命令 | 结果 |
|---|---|---|
| 不开窗口，查看点击后的界面 | `zig build snapshot -- --click Increment --out zig-out/counter.png` | 生成 320 × 160 的 PNG，计数为 1 |
| 在 Windows 上操作控件 | `zig build demo` | 打开包含计数器、主题切换、输入法和滚动容器的窗口 |

这两个入口使用同一个[计数器视图](../../examples/counter.zig)。`snapshot` 用 `FakeText` 将字符画成矩形，方便跨机器比较布局。看到方块是正常的；想看真实字体请运行 `demo`，想验证计数值请用下面的测试。

将代码保存到 zigui 根目录的 `ui_counter_test.zig`：

```zig
const std = @import("std");
const ui = @import("zigui_ui");

const Counter = struct {
    count: usize = 0,

    fn view(self: *Counter, c: *ui.Context) void {
        const panel = ui.div(c).column().sizeFull().center().gap(12).bg(c.theme.background);
        defer panel.end();

        ui.textf(c, .{ .size = 24 }, "Count: {d}", .{self.count});
        if (ui.button(c, "Increment", .{ .variant = .primary }).clicked) {
            self.count += 1;
        }
    }
};

test "一次点击只增加一次，文本在同一帧更新" {
    var state: Counter = .{};
    var tester = try ui.Tester.init(std.testing.allocator, .{
        .size = .{ .w = 320, .h = 160 },
    });
    defer tester.deinit();

    tester.frame(ui.View.init(&state, Counter.view));
    try tester.expectText("Count: 0");
    try tester.click("Increment");
    try std.testing.expectEqual(1, state.count);
    try tester.expectText("Count: 1");
}
```

不用修改构建脚本，在 zigui 根目录执行：

```sh
zig test --dep zigui_ui -Mroot=ui_counter_test.zig --dep zigui_base --dep zigui_svg -Mzigui_ui=pkg/ui/src/root.zig -Mzigui_base=pkg/base/src/root.zig -Mzigui_svg=pkg/svg/src/root.zig
```

正式接入时参考 [build.zig](../../build.zig)：把已注册的 `zigui_ui` 加入消费端模块的 `imports`。`zigui_ui` 自身依赖 `zigui_base` 和 `zigui_svg`，仅复制 `pkg/ui` 并不能独立构建。若业务代码直接使用 `HostTasks`，还要为消费端显式导入 `zigui_base`。

## 1. 为什么先画文字、后改数值，画面仍能更新？

界面不是一串立即写入屏幕的绘图命令。框架先构建节点树，再计算布局并生成绘制实例。同一帧内，如果交互要求重建，`view` 会再次读取更新后的业务状态。

```mermaid
flowchart TD
    A[窗口事件或 Tester 输入] --> B[根据上次布局确定输入目标]
    B --> C[调用 view 构建节点树]
    C --> D[测量内容并分配布局]
    D --> E[生成绘制实例和命中区域]
    E --> F[清除点击、按键等一次性事件]
    F --> G{需要重建且本帧构建不足 3 次？}
    G -->|是| C
    G -->|否| H[使用本帧最终结果]
    H --> I[Windows 窗口呈现]
    H --> J[Tester 查询节点或离屏渲染]
```

计数器中，第二次构建会读到 `count == 1`，但不会再收到同一次点击。**不要把提交任务、写文件等副作用无条件放在 `view` 里**。让它们由 `.clicked`、`.submitted` 等明确事件触发，或由宿主在帧外处理。详见[帧循环](src/frame/loop.zig)。

## 2. 按任务查找模块

| 我想做什么 | 常用公开接口 | 源码与示例 |
|---|---|---|
| 设置颜色、主题、尺寸、输入和无障碍语义 | `ui.Theme`、`ui.Color`、`ui.Rect`、`ui.Style`、`ui.input`、`ui.Semantic` | [core](src/core/) · [交互测试](../../tests/ui/interaction_test.zig) |
| 构建视图，管理控件身份和帧状态 | `ui.View`、`ui.Context`、`c.key`、`c.keyInt`、`c.useState` | [frame](src/frame/) · [布局测试](../../tests/ui/layout_flex_test.zig) |
| 排版、按钮、选择框、滑块、弹窗 | `ui.div`、`ui.text`、`ui.button`、`ui.select`、`ui.slider`、`ui.dialog` | [widgets](src/widgets/) · [控件示例](../../examples/controls.zig) |
| 滚动、长列表、右键菜单 | `ui.scrollArea`、`ui.virtualList`、`ui.virtualListReveal`、`ui.contextMenu` | [容器](src/widgets/containers.zig) · [交互示例](../../tests/ui/containers_test.zig) |
| 存储和测量文字，处理 UTF-8 编辑 | `ui.EditBuffer`、`ui.EditRange`、`ui.text_system` | [text](src/text/) · [编辑缓冲区](src/text/edit_buffer.zig) |
| 输入、多行编辑、折叠和补全 | `ui.textField`、`ui.TextFieldOptions`、`ui.completionPopup` | [editor](src/editor/) · [输入框测试](../../tests/ui/text_field_test.zig) |
| 绘制图形、SVG 和位图 | `ui.canvas`、`ui.svgIcon`、`ui.SvgCache`、`ui.image` | [画布](src/frame/canvas.zig) · [SVG 示例](../../tests/ui/svg_icon_test.zig) |
| 离屏渲染和导出 PNG | `ui.Pixmap`、`ui.raster`、`ui.png` | [render](src/render/) · [截图工具](../../tools/snapshot.zig) |
| 模拟点击、键盘和滚动 | `ui.Tester`、`ui.FakeText` | [testing](src/testing/) · [Tester 示例](../../tests/ui/tester_test.zig) |
| 打开原生窗口、接入字体和平台事件 | `ui.platform.Window`、`ui.platform.WindowOptions`、`ui.platform.DirectWriteText` | [platform](src/platform/) · [Windows 示例](../../tools/demo.zig) |

## 3. 状态应该放在哪里？

```mermaid
flowchart TD
    Q{下次构建还需要这份数据吗？}
    Q -->|不需要| F[局部变量或 c.alloc 分配的临时数据]
    Q -->|需要| B{控件消失后还要保留吗？}
    B -->|需要| A[应用状态或业务对象]
    B -->|不需要| W[按控件 ID 保存的交互状态]
    A --> A1[订单、计数、编辑缓冲区]
    W --> W1[光标、选区、滚动位置]
```

- **应用状态**：`ui.View.init(&state, view)` 借用 `state`，不会复制它。只要窗口或 `Tester` 还可能调用视图，状态地址就必须有效。
- **控件身份**：父节点和子节点的 key 共同决定 ID。没有显式 key 时，同级顺序会参与身份计算。列表会插入、删除或排序时，在创建行之前用 `c.keyInt(item.id)` 或 `c.key(item.key)`，不要用变化的行号。`c.useState(T, id)` 的同一 ID 必须始终对应同一类型。
- **临时数据**：帧分配器在每次构建开始时重置，甚至可能发生在同一帧内。不要跨构建保存节点、临时字符串或切片，更不能直接交给后台线程。

### 容器和列表

`ui.div(c)` 开始一个容器，`.row()` 横向排列，`.column()` 纵向排列。`.gap(n)` 是子项间距，`.p(n)` 是内边距。布局使用逻辑点，窗口按 DPI 缩放。每个容器都要配对 `end()`；如果后续还有同级控件，用单独的 Zig 作用域限制 `defer` 的范围。

普通内容用 `ui.scrollArea`。对于定高长列表，使用 `ui.virtualListReveal(c, label, count, rowHeight, height, reveal)`，只构建 `list.first..list.stop` 的行。每行的实际高度要与 `rowHeight` 对齐；`reveal` 传目标行号或 `null`。见[十万行滚动示例](../../tests/ui/containers_test.zig)。

### 文本输入

应用初始化时创建 `ui.EditBuffer.init(allocator)`，退出时调用 `deinit()`。在视图里用 `const r = ui.textField(c, "搜索", &state.query, .{ .key = "search" });` 绑定该缓冲区。不要每次构建都重新初始化或覆盖文本。

| 返回字段 | 如何处理 |
|---|---|
| `r.changed` | 用 `state.query.text()` 读取当前 UTF-8 内容。若要异步使用，先复制或移交独立存储 |
| `r.submitted` | 处理提交，例如确认搜索。多行输入的换行和提交取决于 `submit` 配置 |
| `r.failure` | 非空时处理编辑错误，不要把失败当作已保存 |

文字范围使用 **UTF-8 字节偏移**，不是字符序号。编辑器内部按[输入与光标](src/editor/)、[缩进和括号等编辑操作](src/editor/edits/)、[视口和装饰](src/editor/view/)划分。原生输入法示例见 [ime_demo.zig](../../tools/ime_demo.zig)。

## 4. 从无窗口测试接入 Windows

`Tester` 和 Windows 窗口都接收 `ui.View.init(&state, view)`。迁移同一视图时，主要替换宿主，而不是重写控件。

1. 创建 `ui.platform.DirectWriteText`，让它的生命周期覆盖窗口和所有使用它的视图。
2. 在稳定地址上初始化 `ui.platform.Window`，向 `win.init` 传入分配器、`text.system()`、视图和窗口选项。需要动画时传入 `.io`；`.gpu = null` 选择 CPU/GDI，`.auto` 尝试硬件和 WARP。
3. 调用 `win.frame()` 构建首帧，再调用 `win.run()` 处理消息。销毁时先停止使用窗口的后台唤醒源，再释放窗口、业务状态和文字系统。完整顺序见 [demo.zig](../../tools/demo.zig)。

需要定位平台问题时，Windows 实现分为[窗口和消息循环](src/platform/windows/window/)、[输入与 IME](src/platform/windows/input/)、[系统服务](src/platform/windows/system/)、[字体排版](src/platform/windows/text/)、[渲染后端](src/platform/windows/render/)和[无障碍](src/platform/windows/accessibility/)。

### 在 UI 线程接收后台结果

```mermaid
sequenceDiagram
    participant U as UI 线程
    participant T as HostTasks 工作线程
    participant W as Windows 消息循环
    U->>T: 点击后提交独立输入
    T->>T: 执行计算或 I/O
    T-->>W: 结果入队，调用窗口 Waker
    W->>U: 请求一帧
    U->>U: 帧前调用 tasks.drain()
    U->>U: 完成回调修改业务状态
    U->>U: view 读取新状态并构建界面
```

在 UI 线程初始化 `HostTasks`，用 `win.waker()` 请求重绘，在 `frame_hooks.before` 中交付结果。不要从工作线程修改 `Context`、调用控件或直接驱动同一状态机。窗口销毁前可以通过 `before_destroy` 清理依赖窗口的唤醒源。详见 [HostTasks 使用指南](../base/README.md) 和 [Stateless 使用指南](../stateless/README.md)。

## 5. 如何验证和排查问题？

| 症状 | 优先检查 |
|---|---|
| `tester.click` 报 `NotFound` | 是否先调用了 `tester.frame()`？控件是否在当前构建的可见范围内？使用的是可访问名称还是内部 key？ |
| 查找报 `Ambiguous` | 是否有多个同名交互控件？提供可区分的名称，或用 `find` 获取唯一容器的位置后按坐标 `clickAt` |
| 列表排序后光标或选中状态跑到另一行 | 行是否使用稳定业务 ID？相同父节点下是否出现重复 key？ |
| 点击一次却重复提交 | 是否把副作用写在每次构建都会执行的路径，而不是事件分支里？ |
| 后台任务完成但画面没变 | 是否请求了新帧？宿主是否在构建视图前调用了 `drain()`？ |

在 zigui 根目录执行 `zig build test-ui` 运行 UI 包测试；需要验证 Windows 原生行为时执行 `zig build test-native`。`Tester` 默认使用假文字系统和内存剪贴板，能检查状态、布局和交互，但不能替代真实字体、系统输入法或 GPU 呈现验收。

[公开接口](src/root.zig) · [UI 分层与帧循环](../../wiki/active/zigui/architecture.md#包内职责) · [详细设计](../../wiki/active/zigui/p0.md)

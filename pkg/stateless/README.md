# zigui_stateless：类型化状态机

用状态和事件描述业务流程，例如订单支付、审批、设备启停。基于 Zig 0.17.1，只依赖标准库，不需要窗口、线程池或 .NET 运行时。

**只有一个公开模块 `zigui_stateless`。** 业务代码通过 [src/root.zig](src/root.zig) 使用它，不需要逐个导入 `model`、`runtime` 或 `formats`。定义保存规则，可以共享；实例保存当前状态和事件队列，通常每个业务对象创建一个。

## 快速开始

在 zigui 根目录运行现成的例子：

```sh
zig build stateless-order
zig build stateless-traffic-light
```

[订单示例](../../examples/stateless/order.zig)演示带金额的支付、取消和审计；[红绿灯示例](../../examples/stateless/traffic_light.zig)演示无参数事件。

下面的测试对同一笔订单依次支付 50、120 和 80。只有第二次支付会触发状态迁移和入账动作。

```mermaid
stateDiagram-v2
    direction LR
    [*] --> created
    created --> paid : pay(120) / recordPayment
    note left of created
        pay(50)：金额不符
        返回 guard_rejected，未入账
    end note
    note right of paid
        pay(80)：重复支付
        返回 ignored，已收金额仍为 120
    end note
```

将代码保存为 zigui 根目录下的 `order_test.zig`：

```zig
const std = @import("std");
const fsm = @import("zigui_stateless");

const State = enum { created, paid };
const Event = union(enum) { pay: u32 };
const Order = struct { due: u32, received: u32 = 0 };
const Machine = fsm.StateMachine(State, Event, Order, .{});
const rules = Machine.define(.created, configure);

fn configure(d: *Machine.Definition) Machine.ConfigError!void {
    try d.permitAll(.created, .pay, .paid, &.{.{
        .condition = .{ .sync = exactAmount },
        .description = "支付金额与应付金额不符",
    }});
    try d.onEnterFrom(.paid, .pay, recordPayment);
    try d.ignore(.paid, .pay);
}

fn exactAmount(order: *const Order, event: *const Event) bool {
    return order.due == event.pay;
}

fn recordPayment(order: *Order, tr: *const Machine.Transition) void {
    order.received = tr.event.pay;
}

test "金额不符不入账，支付成功只入账一次" {
    const t = std.testing;
    var order: Order = .{ .due = 120 };
    var m = try Machine.init(&rules, &order);

    try t.expectEqual(.guard_rejected, try m.tryFire(.{ .pay = 50 }));
    try t.expectEqual(.created, m.state());
    try t.expectEqual(0, order.received);
    const reasons = m.lastRejection().?.unmet().?;
    try t.expectEqualStrings("支付金额与应付金额不符", reasons[0]);

    try t.expectEqual(.ok, try m.fire(.{ .pay = 120 }));
    try t.expectEqual(.paid, m.state());
    try t.expectEqual(.ignored, try m.fire(.{ .pay = 80 }));
    try t.expectEqual(120, order.received);
}
```

无需改动 `build.zig` 即可运行：

```sh
zig test --dep zigui_stateless -Mroot=order_test.zig -Mzigui_stateless=pkg/stateless/src/root.zig
```

正式接入时，参考 [tools/build_stateless.zig](../../tools/build_stateless.zig)。在 zigui 工程中复用已注册的模块，把 `zigui_stateless` 加入消费端模块的 `imports`。其他工程也可以将整个 `pkg/stateless` 目录放入项目，以 `src/root.zig` 为模块入口；不要只复制 `root.zig`。

## 模块导航

### 多笔订单如何共用一套规则？

```mermaid
flowchart TB
    D["共享定义 rules（冻结后只读）"]
    A["实例 A：created"] -->|读取规则| D
    B["实例 B：paid"] -->|读取规则| D
    A -->|读写| CA["订单 A：已收 0"]
    B -->|读写| CB["订单 B：已收 120"]
```

每次 `Machine.init(&rules, &order)` 都创建一个新实例。即使使用同一份 `rules`，也要为不同订单传入各自的 `order`，否则回调会修改同一份业务数据。

### 按任务查找接口

| 需要做什么 | 公开入口 | 实现与示例 |
|---|---|---|
| 定义状态、事件、规则和容量 | `fsm.StateMachine`、`fsm.Options`、`Machine.Definition` | [model](src/model/) · [配置示例](../../tests/stateless/configuration.zig) |
| 触发事件、查询当前状态、处理嵌套事件 | `m.fire`、`m.tryFire`、`m.state`、`m.isInState` | [runtime](src/runtime/) · [队列示例](../../tests/stateless/queue.zig) |
| 判断能否执行、解释拒绝原因 | `m.canFireDetailed`、`m.lastRejection`、`Machine.Diagnostics` | [守卫判定](src/runtime/resolution.zig) · [诊断示例](../../tests/stateless/compatibility.zig) |
| 监听进入、退出、迁移及生命周期 | `d.onEnter`、`d.onExit`、`m.callbacks`、`m.activate` | [订阅](src/model/callbacks.zig) · [回调示例](../../tests/stateless/callbacks.zig) |
| 读取状态、动作、条件和目标元数据 | `d.getInfo()`、`m.getInfo()` | [元数据](src/model/info.zig) · [查询示例](../../tests/stateless/upstream/metadata/root.zig) |
| 保存进度、导出流程图 | `m.snapshot`、`m.restore`、`d.writeDot`、`d.writeMermaid` | [formats](src/formats/) · [快照示例](../../tests/stateless/formats.zig) |

下文中 `d` 表示定义，`m` 表示实例。`Machine` 是应用调用 `fsm.StateMachine(State, Event, Context, options)` 得到的具体类型。

## 1. 配置规则

`State` 用枚举；无参数的 `Event` 也用枚举，带参数则用 `union(enum)`。`Context` 是业务数据类型，初始化时传入它的指针。没有业务数据时可用 `void`。

- **规则在编译时已知**：像上面的例子一样用 `Machine.define(initial, configure)`，配置错误会在编译时报告。
- **启动时组装规则**：用 `var d = Machine.Definition.init(initial)`，注册完后 `try d.seal()`，再 `try Machine.init(&d, &ctx)`。冻结后再修改会返回 `error.Frozen`。
- **规则数量运行时才确定**：创建类型时选择 `.{ .mode = .dynamic }`，用 `Machine.Definition.initDynamic(initial, allocator)` 和 `defer d.deinit()`。同样需要 `seal()`。所有实例停止使用后才能释放定义。

| 业务意图 | 配置方法 | 行为 |
|---|---|---|
| 普通迁移 | `permit(from, trigger, to)` | 退出原状态，进入目标状态 |
| 有条件迁移 | `permitIf(from, trigger, to, guard)`、`permitAll` | 单个守卫或一组必须全部通过的条件 |
| 由事件参数选择目标 | `permitDynamic(from, trigger, pick)` | 选择器返回目标状态；`describeRule` 可补充候选目标和选择条件 |
| 保持状态但执行业务动作 | `internal(state, trigger, action)` | 不执行退出或进入动作 |
| 重新进入当前状态 | `permitReentry(state, trigger)` | 执行退出和进入；不要用 `permit` 指向自身 |
| 接收事件但不处理 | `ignore(state, trigger)` | 返回 `.ignored`，不会继续查父状态 |
| 复用父状态的规则 | `substateOf(child, parent)` | 子状态没有可用规则时查父状态；`isInState(parent)` 包含子状态 |
| 进入父状态后自动向下迁移 | `initialTransition(parent, child)` | `child` 必须是直接子状态；可逐层配置 |

同一层、同一事件的多条条件规则应互斥，不能靠注册先后决定优先级。异步分派会评估同步、异步两组守卫，优先选择唯一开放的同步规则；选中组有多个匹配项时返回 `error.AmbiguousTransition`。守卫应无副作用，因为查询和实际分派会分别求值。

### 保持通话时，为什么还能静音？

[电话呼叫示例](../../tests/stateless/phone.zig)将 `on_hold` 声明为 `connected` 的子状态。处于 `on_hold` 时调用 `m.fire(.mute)`，引擎按以下顺序查找规则：

```mermaid
flowchart TD
    H["当前状态 on_hold"] --> Q{"子状态如何处理 mute？"}
    Q -->|示例中没有本地规则| P["向父状态 connected 查找"]
    P --> I["命中 internal，执行静音动作"]
    I --> R["仍在 on_hold，计时器继续运行"]
    Q -->|如果子状态显式配置 ignore| X["返回 ignored，不再查父状态"]
```

这里 `m.state()` 返回 `.on_hold`，而 `m.isInState(.connected)` 也为 `true`。把计时器的启停挂在 `connected` 的进入和退出动作上，保持和恢复通话就不会重复启动计时器。

## 2. 选择查询和分派接口

| 接口 | 适用场景 |
|---|---|
| `try m.canFire(event)` | 判断给定参数能否处理；显式忽略也算可处理，不执行动作 |
| `try m.canFireDetailed(event, &report)` | 解释按钮为什么不可用；`report` 的类型是 `Machine.Diagnostics` |
| `try m.permittedTriggers(&buf)` | 枚举允许的事件标签，带参数事件使用类型默认值 |
| `try m.permittedEvents(candidates, &buf)` | 按真实载荷筛选候选事件，例如判断不同支付金额是否允许 |
| `try m.fire(event)` | 默认严格模式；没有自定义未处理回调时，无规则报 `error.UnhandledTrigger`，条件拒绝报 `error.GuardRejected` |
| `try m.tryFire(event)` | 把上述两种业务拒绝分别作为 `.not_permitted` 和 `.guard_rejected` 返回；队满、歧义等错误仍需处理 |

`report.unmet()` 为 `null` 表示没有规则，空切片表示允许，非空切片包含去重后的失败原因。默认保留 16 项，超出后 `report.truncated` 为真。`m.lastRejection()` 借用最近一次分派的拒绝报告，下一次分派前应读完或复制所需内容。

## 3. 回调、队列与异步

### 进入动作里再次调用 `fire`，哪个事件先完成？

[队列示例](../../tests/stateless/queue.zig)中，事件 `x` 让状态从 `a` 变到 `b`，进入 `b` 的回调又发送事件 `y`。默认 FIFO 模式下，`.queued` 只表示已入队，不表示 `y` 已处理。

```mermaid
sequenceDiagram
    participant App as 调用方
    participant M as 状态机
    participant C as 业务回调
    participant Q as FIFO 队列
    App->>M: fire(.x)
    M->>C: onExit(a)
    M->>M: 写入状态 b
    M->>C: onTransitioned(a → b)
    M->>C: onEnter(b)
    C->>M: fire(.y)
    M->>Q: 将 y 入队
    M-->>C: .queued
    C-->>M: onEnter(b) 结束
    M->>C: onTransitionCompleted(a → b)
    Q-->>M: 取出 y
    M->>M: 完成 b → a 的迁移
    M-->>App: .ok，此时状态为 a
```

同一状态可注册多个动作；只针对某个事件执行时用 `onEnterFrom`。`activate()` / `deactivate()` 显式执行资源启停回调，不等同于状态的进入和退出。进入动作失败时目标状态已经写入，不会自动回滚业务副作用。

### 队列设置与异步调用

- **队列容量**：默认容量 8，满时返回 `error.QueueFull`。`.queue_capacity = 0` 拒绝递归；确实需要嵌套立即执行时选 `.firing_mode = .immediate`。
- **异步守卫或动作**：用 `permitIfAsync`、`onEnterAsync` 等注册，宿主提供 `std.Io`。先 `var task = m.fireAsync(io, event);`，再 `const result = try task.await(io);`。示例见 [async.zig](../../tests/stateless/async.zig)。同步通知遇到异步订阅会在执行该组之前报 `error.AsyncRequired`。
- **异步动态目标需要提前返回**：使用 `Machine.SyncCall`。`start` 返回 `null` 时必须调用 `finish()` 收回结果或错误；等待期间不要移动句柄或访问实例。一般业务优先用 `fireAsync`。
- **跨线程**：同一实例只由一个执行者驱动。`await` 不保证回到 UI 线程。用 [`zigui_base.HostTasks`](../base/README.md) 把后台结果交回宿主线程，再在完成回调里调用 `fire`。见[跨线程集成示例](../../tests/stateless/host_tasks.zig)。

定义、上下文、外部状态、描述字符串和借用切片必须在使用期间保持有效。队列按值保存事件，但不会深拷贝事件里的指针或切片；异步和排队事件处理完之前不能释放底层数据。

## 4. 外部状态、快照与流程图

- **已有业务状态字段**：用 `Machine.initExternal(&rules, &ctx, &slot)` 直接读写该字段；自定义读写逻辑用 `Machine.initWithAccessors`。见[外部存储与动态路由](../../tests/stateless/routing.zig)。
- **保存和恢复**：`const bytes = try m.snapshot(&buf);` 返回借用缓冲区的切片，持久化由宿主负责。`try m.restore(bytes);` 按版本和状态名恢复，不重放回调，不恢复上下文或待处理队列。状态名或语义不再兼容时调整 `snapshot_version`。
- **检查配置**：`m.getInfo().states()` 遍历已配置状态，`initialState()` 单独读取初态。`describeHook`、`describeRule` 给最近登记的动作或规则补上业务名称、说明或动态目标提示；这些信息也用于图形导出。
- **导出文本**：给 `rules.writeDot(writer)` 或 `rules.writeMermaid(writer, .LR)` 传入 `*std.Io.Writer` 并用 `try` 处理写入错误。Mermaid 方向支持 `.LR`、`.RL`、`.TB`、`.BT`，传 `null` 使用默认方向。输出是定义图，不是运行轨迹。见 [DOT](../../tests/stateless/upstream/graphs/dot.zig) 和 [Mermaid](../../tests/stateless/upstream/graphs/mermaid.zig) 示例。

## 验证与参考

在 zigui 根目录执行：

| 命令 | 用途 |
|---|---|
| `zig build check-stateless` | 编译检查消费端 |
| `zig build test-stateless` | 运行组件测试、移植场景和编译失败反例 |
| `zig build test-stateless-upstream` | 只跑上游移植场景及对应的参数反例，无需 .NET |
| `zig build test-stateless-parity` | 用 Zig 比对 [15 条固定参考轨迹](../../tests/stateless/parity/expected.txt)，无需额外 SDK |
| `zig build test-host-tasks` | 验证后台结果回到宿主线程后再驱动状态机 |

[选项与错误集合](src/model/types.zig) · [详细设计](../../docs/topics/stateless/03-详细设计.md) · [与 .NET Stateless 的差异](../../docs/topics/stateless/04-上游测试与差异.md)

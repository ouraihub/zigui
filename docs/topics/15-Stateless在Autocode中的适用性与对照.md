# Stateless 在 Autocode 中的适用性与代码对照

## 这份文档解决什么问题？

Zig 可以直接用 `enum`、`union(enum)`、`switch` 和错误返回实现状态机。引入 `zigui_stateless` 不是因为 Zig 做不到，而是为了把**允许哪些状态迁移、哪些迁移必须拒绝、拒绝原因如何统一**集中成一份可检查的规则。

这份文档使用本项目的 Autocode Agent 会话和嵌入式构建审批作为例子，逐段对比：

1. 只用 Zig 原生代码时如何写。
2. 使用 `zigui_stateless` 后如何写。
3. 两种实现分别解决什么问题。
4. 什么时候应该使用，什么时候应该保持原生实现。

结论先说：

> **简单状态值用原生 Zig；存在多个入口、迟到事件、一次性授权、审批边界或非法迁移风险的流程，用 Stateless 管理迁移规则。**

Stateless 主要带来工程质量收益，不应宣传为更快。它不会替代互斥锁、内存管理、线程、进程回收、权限检查或持久化。

---

## 1. Stateless 提供的最小模型

项目中使用的公开入口只有一个：

```zig
const fsm = @import("zigui_stateless");
```

一个状态机由四部分组成：

| 部分 | Zig 类型 | 作用 |
|---|---|---|
| 状态 | `enum` | 当前阶段，例如 `idle`、`running`、`waiting` |
| 事件 | `enum` 或 `union(enum)` | 外部动作，例如 `start`、`done`、`permission_requested` |
| 上下文 | 任意业务类型 | 状态机回调读取或修改的业务对象 |
| 定义 | `Machine.define(...)` | 编译期冻结的迁移规则 |

最小示例：

```zig
const std = @import("std");
const fsm = @import("zigui_stateless");

const State = enum { idle, running, finished };
const Event = enum { start, done, cancel };
const Context = struct { result: ?[]const u8 = null };
const Machine = fsm.StateMachine(State, Event, Context, .{});

const definition = Machine.define(.idle, configure);

fn configure(d: *Machine.Definition) Machine.ConfigError!void {
    try d.permit(.idle, .start, .running);
    try d.permit(.running, .done, .finished);
    try d.permit(.running, .cancel, .finished);
}

test "only configured transitions are accepted" {
    var context: Context = .{};
    var machine = try Machine.init(&definition, &context);

    try std.testing.expectEqual(.ok, try machine.tryFire(.start));
    try std.testing.expectEqual(.running, machine.state());
    try std.testing.expectEqual(.ok, try machine.tryFire(.done));
    try std.testing.expectEqual(.finished, machine.state());
    try std.testing.expectEqual(.not_permitted, try machine.tryFire(.start));
}
```

关键点：`definition` 是共享的只读规则；每个业务对象有自己的 `Machine` 实例和当前状态。规则不是把业务对象复制到框架里，业务数据仍由应用持有。

---

## 2. 本项目的真实状态：Agent 会话

Autocode Agent 会话不是只有一个布尔值。它至少同时面对：

- 发送新提示词。
- 重试上一轮，但不能重复写用户消息。
- 流式正文和思考增量。
- 工具开始和工具完成。
- 请求一次性授权。
- 接收授权决定。
- 轮次完成、失败、取消或超时。
- 迟到的旧轮次事件。
- 会话恢复，但不能恢复成仍可执行的授权卡。

最终实现位于归档 Tag `autocode-lifecycle-ab` 对应的 `14e92fd`。代码文件：

- [Session](https://github.com/ouraihub/zigui/blob/autocode-lifecycle-ab/app/autocode/agents/transcript/session.zig)
- [事件定义](https://github.com/ouraihub/zigui/blob/autocode-lifecycle-ab/app/autocode/agents/events.zig)
- [会话测试](https://github.com/ouraihub/zigui/blob/autocode-lifecycle-ab/app/autocode/agents/transcript/session.zig#L370)

会话的业务状态是带载荷的 `union(enum)`：

```zig
pub const Phase = union(enum) {
    idle,
    running,
    waiting: usize,
    finished: Outcome,
};
```

`waiting` 不是简单的 `true`。它携带授权卡在 transcript 中的索引；`finished` 携带最终结果。这样，状态和业务载荷仍然只有一个来源。

### 2.1 不使用 Stateless：原生 Zig 写法

下面是缩小后的原生写法，逻辑本身完全合法，也很容易开始：

```zig
const Phase = union(enum) {
    idle,
    running,
    waiting: usize,
    finished: Outcome,
};

fn start(self: *Session) Error!void {
    switch (self.phase) {
        .idle, .finished => self.phase = .running,
        .running, .waiting => return error.InvalidEvent,
    }
}

fn requestPermission(self: *Session, summary: []const u8) Error!void {
    switch (self.phase) {
        .running => {},
        .idle, .waiting, .finished => return error.InvalidEvent,
    }

    const copy = try self.copyText(summary);
    errdefer self.gpa.free(copy);
    const index = self.entries.items.len;
    try self.entries.append(self.gpa, .{ .permission = .{
        .id = self.next_permission_id,
        .summary = copy,
    } });
    self.phase = .{ .waiting = index };
}

fn decide(self: *Session, id: u64, decision: Decision) Error!void {
    const index = switch (self.phase) {
        .waiting => |value| value,
        .idle, .running, .finished => return error.InvalidEvent,
    };

    const permission = &self.entries.items[index].permission;
    if (permission.id != id) return error.InvalidEvent;
    permission.status = if (decision == .allow_once) .allowed else .denied;
    self.phase = .running;
}
```

这段代码没有错。问题出现在状态迁移规则会分散到越来越多的函数：

```zig
fn retry(self: *Session) Error!u64 {
    switch (self.phase) {
        .finished => {},
        .idle, .running, .waiting => return error.InvalidEvent,
    }
    // 生成新轮次，但不能复制上一条 user 消息。
}

fn apply(self: *Session, event: Event) Error!void {
    switch (event) {
        .text_delta => switch (self.phase) {
            .running => {},
            .waiting, .idle, .finished => return error.InvalidEvent,
        },
        .permission_requested => switch (self.phase) {
            .running => {},
            .waiting, .idle, .finished => return error.InvalidEvent,
        },
        .done => switch (self.phase) {
            .running, .waiting => {},
            .idle, .finished => return error.InvalidEvent,
        },
        // 继续增加事件分支……
    }
}
```

随着事件增加，容易出现四类维护问题：

1. **规则复制**：`begin`、`retry`、`apply`、`finish` 各自写一份允许状态判断。
2. **迁移遗漏**：新状态加入后，某个函数的 `switch` 忘记处理它。
3. **载荷更新顺序不一致**：先写 `phase` 还是先分配授权文本，失败时是否留下半个状态。
4. **迟到事件难审查**：旧轮次检查和当前阶段检查混在协议事件处理里。

原生方式仍然适合小型状态机。这里的问题不是 `switch` 不够快，而是规则分布在多个业务入口后，审查成本开始超过框架成本。

### 2.2 使用 Stateless：把迁移规则集中

最终 Session 的规则定义等价于：

```zig
const MachineState = std.meta.Tag(Phase);
const MachineEvent = union(enum) {
    start,
    retry,
    permission_requested: usize,
    decide,
    done: Outcome,
};

const Machine = fsm.StateMachine(
    MachineState,
    MachineEvent,
    Session,
    .{ .queue_capacity = 0, .max_callbacks = 0 },
);

fn configureMachine(d: *Machine.Definition) Machine.ConfigError!void {
    try d.permit(.idle, .start, .running);
    try d.permit(.finished, .start, .running);
    try d.permit(.finished, .retry, .running);
    try d.permit(.running, .permission_requested, .waiting);
    try d.permit(.waiting, .decide, .running);
    try d.permit(.running, .done, .finished);
    try d.permit(.waiting, .done, .finished);
}

const machine_definition = Machine.define(.idle, configureMachine);
```

业务函数先完成业务前置检查和分配，再提交迁移：

```zig
fn transition(self: *Session, event: MachineEvent) Error!void {
    var state = std.meta.activeTag(self.phase);
    var machine = Machine.initExternal(
        &machine_definition,
        self,
        &state,
    ) catch unreachable;

    _ = machine.fire(event) catch return error.InvalidEvent;

    self.phase = switch (state) {
        .idle => unreachable,
        .running => .running,
        .waiting => .{ .waiting = event.permission_requested },
        .finished => .{ .finished = event.done },
    };
}
```

授权请求的提交顺序：

```zig
const summary = try self.copyText(request.summary);
errdefer self.gpa.free(summary);

try self.transition(.{ .permission_requested = self.entries.items.len });
self.entries.appendAssumeCapacity(.{ .permission = .{
    .id = request.id,
    .summary = summary,
} });
```

这里保留了项目自己的载荷处理：分配失败不会生成授权卡；迁移规则由 Stateless 检查；最终 `Phase` 仍由 Session 持有。Stateless 没有替代 transcript，也没有替代 allocator。

### 2.3 两种写法的对照

| 问题 | 原生 `switch` | Stateless |
|---|---|---|
| 状态保存 | `Phase` 自己保存 | `Phase` 仍自己保存，机器借用状态标签 |
| 规则位置 | 分散在 `begin`、`apply`、`decide`、`finish` | `configureMachine` 集中声明 |
| 非法迁移 | 每个函数自行返回错误 | `tryFire` 统一返回 `.not_permitted` 或错误 |
| 事件带载荷 | 业务函数自行读取 | 事件类型仍是 `union(enum)`，载荷仍由业务处理 |
| 内存分配 | 业务自己负责 | 业务自己负责 |
| 线程安全 | 业务自己负责 | 业务自己负责 |
| 旧轮次检查 | 业务自己负责 | 业务自己负责；状态机不认识 generation |
| 协议解析 | 业务自己负责 | 业务自己负责 |
| 状态图导出 | 需要另写工具或注释 | 可从 Definition 导出 Mermaid / DOT |
| 小型流程代码量 | 通常更少 | 通常更多 |
| 规则审查 | 需要查多个函数 | 先看一张规则表，再看载荷动作 |

**最重要的边界**：Stateless 只管理“状态 A 收到事件 X 能否到状态 B”。它不管理“这个事件来自哪个进程、是否属于当前 generation、是否已经通过工作区信任、文本如何分配”。

---

## 3. 实际能防住什么错误？

### 错误一：已完成的会话重新接收正文

原生代码中必须在每一个正文入口检查：

```zig
if (self.phase != .running and self.phase != .waiting)
    return error.InvalidEvent;
```

Stateless 规则没有 `finished -> text_delta` 迁移，因此集中规则检查可以防止未来新增入口忘记允许列表。注意，当前项目仍保留事件类型检查和 generation 检查；两者不能删除。

### 错误二：授权卡过期后再次允许

会话完成时，业务动作必须把等待中的权限标记为 `expired`，并清除一次性 reply：

```zig
if (self.phase == .waiting) {
    self.entries.items[self.phase.waiting].permission.status = .expired;
}
self.reply = null;
```

状态机确保 `finished -> decide` 没有迁移。业务代码确保具体授权卡被过期。两层职责不同。

### 错误三：嵌入式构建没有批准就启动

最终 Tag 中新增了独立生命周期定义：

- [嵌入式生命周期状态机](https://github.com/ouraihub/zigui/blob/autocode-lifecycle-ab/app/autocode/platform/windows/build/lifecycle.zig)
- [构建执行器](https://github.com/ouraihub/zigui/blob/autocode-lifecycle-ab/app/autocode/platform/windows/build/embedded.zig)

状态图：

```mermaid
stateDiagram-v2
    [*] --> checking
    checking --> approval: review_ready
    approval --> checking: approve
    checking --> running: begin
    running --> succeeded: exit 0
    running --> warnings: Keil warning
    running --> failed: error
    checking --> canceled: cancel
    approval --> canceled: cancel
    running --> canceled: cancel
```

规则代码：

```zig
const Event = enum {
    review_ready,
    approve,
    begin,
    succeeded,
    warnings,
    failed,
    canceled,
};

const Machine = fsm.StateMachine(
    View.Phase,
    Event,
    Context,
    .{ .firing_mode = .immediate },
);

fn configure(d: *Machine.Definition) Machine.ConfigError!void {
    try d.permit(.checking, .review_ready, .approval);
    try d.permit(.approval, .approve, .checking);
    try d.permit(.checking, .begin, .running);
    try d.permit(.running, .succeeded, .succeeded);
    try d.permit(.running, .warnings, .warnings);
    try d.permit(.running, .failed, .failed);
    try d.permit(.running, .canceled, .canceled);
    try d.permit(.checking, .canceled, .canceled);
    try d.permit(.approval, .canceled, .canceled);
}
```

测试可以直接验证规则，而不需要启动真实编译器：

```zig
test "approval and launch order" {
    var context: Context = .{};
    var phase: View.Phase = .checking;
    var machine = try Machine.initExternal(&definition, &context, &phase);

    try std.testing.expectEqual(.not_permitted, machine.tryFire(.approve));
    try std.testing.expectEqual(.ok, machine.tryFire(.review_ready));
    try std.testing.expectEqual(.ok, machine.tryFire(.approve));
    try std.testing.expectEqual(.ok, machine.tryFire(.begin));
    try std.testing.expectEqual(.not_permitted, machine.tryFire(.approve));
}
```

这就是 Stateless 在本项目中的典型价值：**把审批顺序变成可独立测试的编译期规则**。

---

## 4. LSP 和调试器为什么也适合？

### LSP

LSP 通道状态是：

```text
starting -> ready
starting -> failed
starting -> stopping -> closed
ready    -> failed
ready    -> stopping -> closed
failed   -> stopping -> closed
closed   -> closed      （幂等关闭）
```

它同时有：

- 初始化响应可能迟到。
- 首个错误需要保留。
- `shutdown` 和 `exit` 有顺序要求。
- 关闭后普通请求必须拒绝。
- 同一个通道有请求队列、generation、文档版本和 trace。

Stateless 只负责上述阶段迁移；请求队列仍由 LSP `Queue` 管理。

### 调试器

调试器生命周期包括：

```text
starting -> running -> paused -> running
starting -> paused       （早于 configurationDone 的断点）
starting/running/paused -> stopping -> stopped
starting/running/paused -> stopped
```

暂停、恢复、断开和迟到 DAP 事件都必须遵守当前阶段。Stateless 让“停止后不能恢复”“运行中不能重复恢复”成为显式规则；DAP request、线程 ID、断点表和进程句柄仍然属于调试器业务层。

---

## 5. 哪些地方不要使用 Stateless？

### 5.1 只有一个布尔值

```zig
if (running) {
    // do work
}
running = false;
```

如果只有两个状态、没有迟到事件、没有多个入口，加入状态机通常是负担。

### 5.2 纯数据转换

```zig
const output = try parse(input);
return normalize(output);
```

这不是生命周期，不需要状态机。

### 5.3 高频内层循环

例如逐字符扫描、语法高亮、匹配器内部循环。状态机的迁移调用和诊断能力不应放入每个字符的热路径。

### 5.4 已经是稳定协议状态机的第三方适配器

Pi、OMP、DSH 的协议阶段需要严格遵守各自线协议；适配器可以用本地 `Phase` 和 `switch`，除非状态规则跨多个宿主入口、已经出现重复或容易漏迁移。不要为了“所有枚举都用 Stateless”而改造。

### 5.5 仅仅为了减少几行代码

Stateless 引入的最小成本包括：

- 一个 `StateMachine` 类型实例化。
- 一份冻结定义。
- 事件类型和状态类型的契约维护。
- 构建模块依赖。
- 需要理解 `.tryFire`、`.fire`、`ignore`、守卫和回调语义。

如果它没有减少规则分散、非法迁移或测试成本，就不值得使用。

---

## 6. `permit`、`ignore`、守卫和业务检查怎么分工？

### `permit`

表达无条件的合法迁移：

```zig
try d.permit(.running, .done, .finished);
```

### `ignore`

表达“这个事件可以安全地被吃掉，但不改变状态”：

```zig
try d.ignore(.closed, .close);
```

适合幂等关闭等情况。不应滥用 `ignore` 来隐藏错误；如果一个旧事件可能造成数据损坏，应拒绝而不是忽略。

### `permitIf`

表达迁移前的纯守卫：

```zig
try d.permitIf(.created, .pay, .paid, exactAmount);
```

守卫应该只判断，不分配、不写文件、不发送网络请求。查询和实际分派可能分别求值守卫。

### 业务函数

业务函数负责：

- 校验 generation、request ID、文件身份和信任状态。
- 进行必要的内存分配。
- 复制借用切片。
- 更新 transcript、进程句柄、队列或授权卡。
- 在分配失败时保持原状态不变。
- 调用 `transition` 提交状态迁移。

不要把文件 IO、进程启动或 UI 操作塞进状态机的守卫里。

---

## 7. `tryFire` 还是 `fire`？

项目的 UI 和协议边界通常使用 `tryFire`：

```zig
switch (try machine.tryFire(event)) {
    .ok => {},
    .ignored => {},
    .not_permitted => return error.InvalidEvent,
    .guard_rejected => return error.InvalidEvent,
    else => return error.InternalStateMachine,
}
```

区别：

| API | 行为 | 适用位置 |
|---|---|---|
| `tryFire` | 业务拒绝作为 `FireResult` 返回 | 处理迟到、重复、用户输入和协议事件 |
| `fire` | 未处理或守卫拒绝可以抛错 | 业务已经保证事件合法的内部路径 |
| `canFire` | 只查询，不执行动作 | UI 是否显示按钮 |
| `canFireDetailed` | 返回拒绝原因 | 显示或记录为什么不能迁移 |

对于外部事件，推荐 `tryFire` 加业务层错误映射。对于必须成立的内部迁移，可以使用 `fire`，但仍应让测试覆盖这个不变量。

---

## 8. 对性能和内存的影响

### 8.1 Stateless 不应按“更快”选择

Stateless 的主要收益是：

- 规则集中。
- 状态图可导出。
- 非法迁移有统一结果。
- 迁移表可在编译期检查。
- 测试可以不启动完整业务环境验证状态规则。

它可能增加一次迁移解析和状态机实例的代码量。对 Agent 会话、LSP、调试器和审批流程而言，这个成本换来了更清晰的边界；对字符扫描和简单标志位则不划算。

### 8.2 不要把 Dataflow 的结果外推给 Stateless

本项目对 Dataflow 做过 A/B：Agent 事件路径中原生 FIFO 的中位数约为 `188.68 ns/条`，Dataflow BufferBlock 约为 `409.59 ns/条`，所以事件路径切回原生实现。

这不能说明 Stateless 没有价值，因为两者解决的问题不同：

- Dataflow：消息交付、容量、背压、完成传播和并行执行。
- Stateless：业务状态迁移、守卫、拒绝原因和生命周期规则。

Stateless 是否值得，主要看规则复杂度和错误风险，不看单次迁移是否比 `switch` 快。

---

## 9. 决策清单

对一个新 Autocode 模块，逐项回答：

| 问题 | 是 | 否 |
|---|---|---|
| 是否有 3 个以上明确阶段？ | 倾向使用 Stateless | 原生 `enum` 足够 |
| 是否有 2 个以上入口会修改阶段？ | 倾向使用 Stateless | 原生 `switch` 足够 |
| 是否存在迟到、重复或乱序事件？ | 倾向使用 Stateless + generation 校验 | 原生实现即可 |
| 是否有审批、授权或安全边界？ | 倾向使用 Stateless，并单独测试非法迁移 | 仍需普通校验 |
| 是否需要输出状态图或审查迁移表？ | 使用 Stateless | 不必引入 |
| 是否处于逐字节、逐行或极高频循环？ | 不使用 | — |
| 是否只是后台线程成功/失败两个结果？ | 通常不使用 | 原生 `union(enum)` 足够 |
| 是否需要锁、队列、IO 或进程控制？ | Stateless 不能替代这些机制 | — |

经验规则：

```text
状态少 + 入口少 + 没有迟到事件       => 原生 Zig
状态多 + 迁移多 + 非法路径代价高     => Stateless
状态多但只是协议解析局部变量         => 先保持原生
高频循环                             => 原生 Zig
审批/授权/停止/关闭/恢复              => 优先评估 Stateless
```

---

## 10. 推荐迁移步骤

不要一次性把整个项目改成 Stateless。建议每次只迁移一个有测试的生命周期：

1. 画出当前真实状态，不把 UI 展示字段误当成控制状态。
2. 列出所有外部事件和每个事件的合法来源状态。
3. 先写原生实现的行为测试，固定成功、失败、迟到和重复事件。
4. 用 `enum` / `union(enum)` 定义状态和事件。
5. 用 `Machine.define` 声明迁移规则。
6. 让业务对象继续拥有数据、锁和资源；状态机只借用状态槽或通过 accessor 读写。
7. 把分配和身份校验放在迁移提交前，确保失败不留下半状态。
8. 为每条重要非法迁移增加测试。
9. 运行原有调用者测试，不只运行状态机自身测试。
10. 如果规则没有变得更集中、更可测或更安全，就撤回这次引入。

---

## 最终建议

本项目当前的选择是：

- Agent transcript：使用 Stateless。
- LSP lifecycle：使用 Stateless。
- Debugger lifecycle：使用 Stateless。
- Embedded build approval lifecycle：使用 Stateless。
- Agent 事件 FIFO：使用原生 Zig，因为 A/B 显示 Dataflow 更慢。
- 全文搜索：使用原生串行路径，因为并行没有收益且内存占用更高。
- 简单的协议阶段、数据转换和高频循环：继续使用原生 Zig。

如果你要评估一个新模块，先问：

> **这个模块最危险的问题是“算得慢”，还是“在错误阶段做了正确的动作”？**

前者先做原生实现和基准；后者优先考虑 Stateless。

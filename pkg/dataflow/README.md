# zigui_dataflow：有界数据处理管线

把设备采集、并行计算、批量写入拆成独立步骤。每个步骤是一个**块**，块之间用带类型的端口传递消息。下游处理不过来时，上游可以等待、限时重试，或明确选择只保留最新值。

**只需导入 `zigui_dataflow` 一个模块**。它使用 Zig 0.17.1 标准库，不依赖窗口、.NET 或第三方协程运行时。若关心的是「设备现在能否启动」而非「每帧如何处理」，用 [zigui_stateless](../stateless/README.md) 表达状态和规则。

## 快速开始

在 zigui 根目录运行[设备示例](../../examples/dataflow/device.zig)，不需要连接硬件：

```sh
zig build dataflow-device
```

示例输入 12 帧，输出 3 批统计，预览保留第 11 号帧。`JoinBlock` 按两路各自的 FIFO 顺序配对，不按帧号查找；写入回调会检查两边帧号，错配时报 `FrameMismatch`。

```mermaid
flowchart LR
    A[原始帧] --> B[3 个并行校准任务]
    B -->|按输入顺序交付| C[Join 配对]
    R[参考读数] --> C
    C --> D[Batch 每 4 对一批]
    D --> E[串行校验与写入]
    E --> F[保留每批统计]
    E --> G[只保留最新预览]
```

### 自己搭一条管线

下面的测试只保留缓冲和校准两步。给 `42` 和 `9` 各减去偏移量 `2`，即使第二个任务先算完，仍应依次读到 `40` 和 `7`。保存为仓库根目录的 `sample.zig`：

```zig
const std = @import("std");
const df = @import("zigui_dataflow");

fn calibrate(ctx: *anyopaque, token: *const df.Token, v: i32) anyerror!i32 {
    try token.check();
    const bias: *const i32 = @ptrCast(@alignCast(ctx));
    return v - bias.*;
}

test "校准结果按采集顺序交付" {
    const io = std.testing.io;
    var bias: i32 = 2;
    var graph = df.Graph.init(std.testing.allocator, io);
    defer graph.deinit();
    const input = try df.BufferBlock(i32).init(&graph, .{ .capacity = 2 });
    const stage = try df.TransformBlock(i32, i32).init(
        &graph, .{ .capacity = 2, .max_concurrency = 2 }, calibrate, &bias,
    );
    _ = try input.output.linkTo(&stage.input, .{ .propagate_completion = true });
    try input.input.send(io, 42);
    try input.input.send(io, 9);
    input.input.complete();
    try std.testing.expectEqual(40, try stage.output.receive(io));
    try std.testing.expectEqual(7, try stage.output.receive(io));
    try stage.node.completion.wait(io);
}
```

```sh
zig test --dep zigui_dataflow -Mroot=sample.zig -Mzigui_dataflow=pkg/dataflow/src/root.zig
```

接入自己的工程时，参考 [构建注册](../../tools/build_dataflow.zig)，将 zigui 依赖的 `module("zigui_dataflow")` 加到消费模块的 `imports`。也可复制整个 `pkg/dataflow`，以 [src/root.zig](src/root.zig) 为模块入口，不要只复制入口文件。

**先消费输出，再等完成。** 普通块如果还存有无人读取的结果，就不会正常完成。持续生产请先接消费者，或让生产和读取并发进行。上游 `post` 成功不代表数据已写入磁盘。

## 模块导航

| 要做什么 | 公开接口 | 源码与用例 |
|---|---|---|
| 设置容量、并发度、排序和完成状态 | `Options`、`Completion`、`Token` | [契约 contracts](src/contracts/) · [取消与执行](../../tests/dataflow/execution.zig) |
| 连接端口，发送、读取和关闭 | `Graph`、`Node`、`Target(T)`、`Source(T)` | [运行时 runtime](src/runtime/) · [基础用例](../../tests/dataflow/root.zig) |
| 处理、缓存、分发、分组 | `ActionBlock`、`TransformBlock`、`BufferBlock`、`BatchBlock`、`JoinBlock` 等 | [处理块 blocks](src/blocks/) · [分组用例](../../tests/dataflow/groups.zig) |
| 接入设备、订阅、流式枚举、组合子管线 | `CustomSource`、`CustomTarget`、`Observable`、`receiveAll`、`Propagator` | [扩展 ext](src/ext/) · [管线用例](../../tests/dataflow/pipelines.zig) |

### 一条消息如何通过图？

`Graph` 拥有块、链接和工作线程，初始化后不要移动它。`input` 是接收消息的 `Target`，`output` 是提供消息的 `Source`，`node` 保存该块的生命周期和统计。`linkTo` 的两端必须在同一张图内，消息类型必须匹配。每个执行块使用固定数量的工作线程，图锁只协调接纳、路由和状态，计算回调在锁外执行。

```mermaid
sequenceDiagram
    participant P as 采集端
    participant B as Buffer
    participant T as Transform
    participant C as 消费端
    P->>B: send 42
    B->>T: 尝试交付队首
    alt 变换块有容量
        T-->>B: 接纳，缓冲区移走队首
        T->>T: 工作线程计算 40
        C->>T: receive
        T-->>C: 返回 40，归还容量
    else 变换块已满
        T-->>B: 暂时拒绝，42 留在队首
        C->>T: 取走上一条结果
        B->>T: 空间恢复后重试 42
    end
```

## 1. 选择容量和发送方式

| 场景 | 调用 | 接收端已满时 |
|---|---|---|
| 采集线程不能等 | `try input.post(v)` | 返回 `error.Full`，消息仍由调用者处理 |
| 每一条都必须交付 | `try input.send(io, v)` | 等待接纳，关闭时返回 `error.Closed` |
| 现场设备有时限 | `try input.sendTimeout(io, v, timeout)` | 超时返回 `error.Timeout`，不会事后补投 |

默认每块容量为 16 个元素，并发度为 1。`ActionBlock` 的排队任务和运行中任务都占容量；`TransformBlock` 的结果在下游取走前仍占容量。`TransformManyBlock` 的首个输出接替输入配额，后续每个输出另占一份；输出队列满时，`emit` 等待消费者。若一个输入会展开成多条结果，不要在同一线程先发送全部输入、再开始读取。

`BatchBlock` 的容量不能小于批大小。它为可能提前结束的批次预留空间；传输大帧时应使用稳定的帧池和轻量句柄。消息按值复制，指针或切片指向的内容不会深拷贝。设备不能暂停时，必须另定停采、落盘或丢帧策略。

## 2. 按业务选块

| 需求 | 使用方式 |
|---|---|
| 生产者快于消费者 | `BufferBlock(T)`，按容量缓冲；`input.post(v)` 满时返回 `error.Full`，`input.send(io,v)` 可取消地等空间，`sendTimeout(io,v,timeout)` 限制等待 |
| 串行设备操作 | `ActionBlock(T).init(&graph, opts, callback, &ctx)`，回调签名同上，结果改成 `anyerror!void`；默认并发为 1 |
| 并行校准、推理 | `TransformBlock(In,Out)` 默认保序；`.ensure_ordered = false` 按就绪次序交付。`initAsync` 接收返回 `std.Io.ConcurrentError!Block.Future` 的函数，见[异步测试](../../tests/dataflow/concurrency.zig) |
| 一帧拆多条记录 | `TransformManyBlock(In,Out)`，在回调末尾多接一个 `*df.Emitter(Out)`，按需 `try out.emit(item)`；下游满时暂停，空展开合法 |
| UI 最新读数、一次性配置 | `BroadcastBlock(T)`、`WriteOnceBlock(T)`，`tryReceive()` 不移走保留值，迟到订阅者也可读取。只写一次的块拒绝第二次写入 |
| 批量写入 | `BatchBlock(T,4)`，输出 `Block.Output`，通过 `batch.slice()` 借用有效前缀；`triggerBatch()` 提前封批，完成默认发尾批，`.partial = .discard` 才丢弃 |
| 采集值配参考值 | `JoinBlock(A,B)` / `JoinBlock3(A,B,C)`，写 `inputs[0]` 等端口，读取元组。`BatchedJoinBlock(A,B,n)` 及三路版按总条数封批，各路独立保序 |
| 从多个源选一条 | `df.Source(T).choose(io, &.{ &a.output, &b.output })` 返回 `.index` 和 `.value`，同一图同时就绪时按参数顺序选一个 |
| 异构输入选一条 | `df.choose2(io, &sensor.output, &alarm.output)` 或 `choose3`，按 `.first`、`.second`、`.third` 区分载荷类型，只消费命中的源 |
| 等待或批量读取 | `try output.outputAvailable(io, timeout)` 等待但不取走，终态无数据返回 `false`。`receiveTimeout` 限时取一条，`tryReceiveIf` 只检查队首，`tryReceiveAll(&buf)` 返回实际写入的切片，`count()` 查看未取走的数量 |
| 流式枚举 | `var it = df.receiveAll(T, &source.output);` 然后 `while (try it.next(io)) |v| { ... }`。无预取；保留源每个版本只读一次，结束后检查源 `completion` 区分正常结束、故障和中止 |
| 动态观察 | `const obs = try source.output.asObservable();` 然后 `const sub = try obs.subscribeTo(&target.input);`。`sub.unsubscribe()` 退订，不关闭借入的目标。也可 `subscribe(callback, ctx)`。见[订阅测试](../../tests/dataflow/upstream/extensions/observers.zig) |

## 3. 多路交付、阶段取消和反馈

```mermaid
flowchart LR
    A[采集] --> F[ReliableBroadcastBlock]
    F --> Q1[独立 FIFO 1] --> D[写盘]
    F --> Q2[独立 FIFO 2] --> W[告警]
```

普通源连接两个目标时，一条消息只会被一个目标接收。写盘和告警都需要同一条数据时，改用可靠广播。把下面的测试追加到 `sample.zig`，复用上面的 `std` 和 `df` 导入，再运行同一条测试命令。

```zig
test "写盘和告警各收到一次相同的读数" {
    const io = std.testing.io;
    var graph = df.Graph.init(std.testing.allocator, io);
    defer graph.deinit();
    const fan = try df.ReliableBroadcastBlock(u32).init(&graph, .{ .capacity = 4 });
    const disk = try fan.subscribe();
    const alarm = try fan.subscribe();
    try fan.input.post(42);
    fan.input.complete();
    try std.testing.expectEqual(42, try disk.output.receive(io));
    try std.testing.expectEqual(42, try alarm.output.receive(io));
    try fan.node.completion.wait(io);
}
```

- `subscribe()` 不回放旧值；每路从 `.output` 读取或 `linkTo`。任一路满或没有订阅者时，`post` 返回 `error.Full`，`send` 等待，所有队列都不部分写入。快路可继续消费已入队的消息。`alarm.unsubscribe()` 丢弃该路未读内容并解除背压。若告警处理器失败，宿主应观察其终态并决定停采或退订，不能默认忽略告警。完成只表示队列排空，不是磁盘提交或进程崩溃后的重放保证。
- 绑定专用写入端用 `const sub = try fan.subscribeTo(&writer.input);`。该端提前关闭或故障时自动退订，未交付数量见 `sub.node.metrics().dropped`，错误见 `sub.node.completion.cause()`。其他路继续。绑定后不要再从同一端口竞争读取；发布者成功不能代替写入端成功。
- `try graph.cancelStages(&.{ &alarm.node, &alarmWriter.node });` 同时取消一条支路，其他支路继续。回调在同图等待其他端口时用 `try dst.input.sendWithToken(token, value, .none)` 或 `try src.output.receiveWithToken(token, .none)`；无需把整图取消才能退出。外部 SDK 阻塞操作仍需要自己的超时。
- [反馈用例](../../tests/dataflow/pipelines.zig)中，`df.Feedback(T).init(&first.input, .{ .max_iterations = 1000 }, step, &ctx)` 返回串行接收端。把末端 `linkTo(&back.input, .{ .propagate_completion = true })`，中间各边也传播完成。`step(ctx, token, value)` 返回下一条消息，或返回 `null` 关闭首端。只投一颗种子；预算按整条回路计，回送超时或超限会使回送端和仍活动的首端故障。没有次数上限的静态回边会返回 `error.Cycle`。

### 接入第三方驱动

`df.CustomSource(T).initWithHooks(&graph, opts, produce, &ctx, hooks)` 运行一次生产函数 `produce(ctx, token, out: *df.Emitter(T))`，用 `try out.emit(value)` 逐条发送。接收端使用 `df.ActionBlock(T).initWithHooks`，变换使用 `TransformBlock` 或 `TransformManyBlock`。回调退出后 `hooks.fault` 通知已有错误，`hooks.close` 做一次清理。载荷底层存储必须独立于被关闭的驱动，直至下游退出。`df.Propagator(In,Out).init(&first.input, &last.output)` 把同图子管线包装为一对端口，子图内部负责连接和完成传播。见[完整接入和故障示例](../../tests/dataflow/pipelines.zig)。

## 4. 连接、故障和退出

需要按登记顺序等待多次读取时，为每次读取准备独立的 `var request: df.Source(T).ReceiveRequest = .{};`，调用 `try output.receiveAsync(&request)`，用 `try request.wait(timeout)` 获取结果。记录地址必须固定，退出作用域前必须等待或 `request.cancel()`。单独启动多个 `io.concurrent` 则不保证线程获得图锁的顺序。

外部接收队列用 `CustomTarget(T).initWithReady(&graph, accept, ctx, ready)`，队列恢复后调用 `notifyReady()`。`ready` 和 `accept` 在图锁内执行，只能做短时非阻塞操作，不能重入。同步投递错误使发送源故障；投递后发生的业务错误只属于处理节点，可用 `failedInput()` 查看触发首个回调故障的输入浅拷贝。

- `asObservable()` 缓存每个源的适配器。各在线订阅者最多积压一条待投递消息，慢路阻止下一轮分发；订阅端故障会通知仍在线的其他观察者。需要分支故障隔离时用 `ReliableBroadcastBlock`。两者不能追回上游已经覆盖的预览值。
- 有限回边可以用 `linkTo(&first.input, .{ .max_messages = 31 })`。预算耗尽自动断边，最后的结果要由另一条边或外部读取。禁止回边传播完成；满环可能停滞，需要超时和错误出口时优先使用 `Feedback`。
- `.initially_canceled = true` 在登记时取消，不运行生产回调。`.max_messages_per_task = 8` 让执行线程每处理八条让出一次 CPU。`node.describe(&buf)` 使用借用的 `.name_format`（默认 `"{0} Id={1}"`），`node.snapshot()` 读取同一时刻的状态和计数。
- 第三方端口通过 `MessageHeader.init(id)`、`MessageSource(T)`、`input.offerMessage(...)` 预留、消费或释放。`SendOffer(T)` 和 `Receiver(T)` 将外部委托接入可等待的发送、读取和选择。见[分组故障测试](../../tests/dataflow/upstream/negotiation.zig)和[委托示例](../../tests/dataflow/upstream/delegates.zig)。

- `const edge = try src.output.linkTo(&dst.input, .{});` 动态连接。`edge.unlink()` 可重复调用。`.filter` 是纯谓词，`.append = false` 插到最前；`.max_messages = 1` 交付一次后撤销。普通源全拒绝时保留队首，可在最后显式连接 `NullTarget(T).init(&graph)`。
- `.greedy = false` 用于 Batch 和 Join：单独 `post` 不被立即接受，使用上游连接或并发 `send`，不要在同一线程先等左路再发右路。`output.reserve()` 可暂时固定普通队首，必须 `consume()` 或 `release()`。
- `.propagate_completion` 在每条边单独开启。源故障令目标故障；源取消请求目标正常完成。若多条上游共用一个普通目标，等全部上游完成再由宿主关目标。需要整图停机用 `graph.cancel()`。
- `node.completion.wait(io)` 等待该节点，`waitTimeout(io,timeout)` 允许限制等待。`error.Faulted` 后查 `cause()` 和 `errors()`；`error.Canceled` 表示取消。若末端失败，上游没有自动反向取消，宿主要停采并取消图，避免无人消费时生产者永久等待。
- 图拥有节点和边，allocator、Io、回调上下文和指针消息的底层数据由调用者持有。不要移动图、复制端口、从回调内销毁图、把驱动复用的帧地址直接交给异步消费者。关闭时先停产，等待外部调用结束，最后 `graph.deinit()`。未完成的图会取消并回收，不会自动替你冲刷末批。

### 正常退出与紧急停机

```mermaid
flowchart TD
    A[停止外部生产者] --> B{需要保留已接收数据吗}
    B -->|是| C[关闭入口并继续消费剩余输出]
    C --> D[等待末端完成，检查错误]
    B -->|否| E[取消整张图，唤醒阻塞操作]
    D --> F[等待外部调用和异步任务退出]
    E --> F
    F --> G[销毁图，再释放上下文和帧池]
```

工作线程退出依赖协作取消。外部设备 I/O 应设置超时并定期检查 `token.check()`；不要在回调里等待自身完成。并行 Action 的外部副作用不保证顺序，要求按序写盘时用并行保序变换接单写者。

## 5. 设备示例和验证

在 zigui 根目录运行：

```powershell
zig build dataflow-device
zig build check-dataflow check-layout
zig build test-dataflow
zig build test-dataflow-upstream
zig build test-dataflow -Doptimize=ReleaseSafe
zig build test-dataflow-parity
```

`zig build test-dataflow-stability -Doptimize=ReleaseSafe -- 3600` 在同一张图上持续运行一小时；不传秒数只运行一秒冒烟。[压测程序](../../tests/dataflow/soak/main.zig)逐条核对两路序号，报告吞吐、P99 延迟上界和排队峰值。任一路丢失、重复、乱序、超容量，或单次发送、排空超过 5 秒，均视为失败。Windows 还检查相对预热样本的工作集增长是否超过 32 MiB、线程数增长是否超过 2。短测不能代替长时间运行和设备现场验收。

`test-dataflow` 同时运行上游移植用例和基线测试。若只想检查消息顺序、容量拒绝、分组及终态，运行 `zig build test-dataflow-parity`。它将 [Zig 消费端](../../tests/dataflow/parity/main.zig)的输出与[已核对的 24 条参考轨迹](../../tests/dataflow/parity/expected.txt)逐字节比较。构建和测试都只需要 Zig，不会运行外部参考程序。

`test-dataflow` 包含 `test-dataflow-upstream`，两者均只需要 Zig。移植基线为 [dotnet/runtime v8.0.0](https://github.com/dotnet/runtime/tree/5535e31a712343a63f5d7d796cd874e563e5ac14/src/libraries/System.Threading.Tasks.Dataflow/tests/Dataflow)。在[移植目录](../../tests/dataflow/upstream/)按 `类名.方法名` 查找，`#1` 起对应 `InlineData` 源码行序。`DIFF` 标示采用不同契约或缩小范围验证的场景，`COMPILE` 是预期编译失败的参数反例，`UNSUPPORTED` 只列原因、不注册空测试。移植测试通过不表示 .NET 与 Zig 行为全部相同。

移植时注意：处理回调主动返回 `error.Canceled` 只跳过本条输入，已发出的展开项不回滚；需要停止整个阶段时调用 `node.cancel()`。`NullTarget` 忽略完成和故障请求，不能作为管线完成信号。Zig 使用显式图所有权、有限容量、线程让出和本地图事件，不提供 CLR 的 GC、ETW、反射属性或 TaskScheduler 身份语义。

参考：[独立消费者测试](../../tests/dataflow/) · [TPL Dataflow 源码](https://github.com/dotnet/runtime/tree/v8.0.0/src/libraries/System.Threading.Tasks.Dataflow/src)

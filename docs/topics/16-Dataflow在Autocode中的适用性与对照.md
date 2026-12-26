# Dataflow 在 Autocode 中的适用性与代码对照

## 这份文档解决什么问题？

Zig 原生的线程、`std.Io`、互斥锁、条件变量和数组队列已经足够实现很多异步功能。`zigui_dataflow` 不是“所有后台代码都应该使用”的线程池包装器。它适合表达**多个有界处理阶段之间的消息流**，尤其是需要背压、并行变换、保序、批量、分支、合流、取消和完成传播的场景。

本文使用 `zigui` 的设备数据管线作为正面示例，使用 Autocode Agent 事件交付和全文搜索作为反例，并对比：

- 只用原生 Zig 怎么写。
- 使用 `zigui_dataflow` 怎么写。
- Dataflow 解决了什么具体问题。
- Dataflow 增加了什么成本和风险。
- 什么时候应该使用，什么时候应该切回原生实现。

结论先说：

> **Dataflow 的价值是管理复杂消息拓扑和生命周期，不是保证更快。先做相同语义、相同容量、相同取消和相同所有权约束的 A/B 测试；没有稳定收益就使用更简单的原生实现。**

项目当前的实测决定：

- Agent 事件交付使用原生有界 FIFO。
- Autocode 全文搜索使用原生串行路径。
- `zigui_dataflow` 保留为独立模块和适合的设备/批处理管线能力，不强行进入 Autocode 热路径。

---

## 1. Dataflow 的最小模型

项目中只需要导入一个公开模块：

```zig
const df = @import("zigui_dataflow");
```

核心对象：

| 对象 | 作用 |
|---|---|
| `Graph` | 拥有块、连接和执行资源；不能在运行中移动或复制 |
| `BufferBlock(T)` | 有界缓存；负责接收和提供 `T` |
| `TransformBlock(In, Out)` | 将输入变换成输出；可配置并发和保序 |
| `ActionBlock(T)` | 消费消息并执行副作用；没有输出 |
| `BatchBlock(T, N)` | 聚合成固定批次 |
| `JoinBlock(A, B)` | 按两路 FIFO 配对输入 |
| `BroadcastBlock(T)` | 将同一消息分发给多个订阅者 |
| `Token` | 协作取消和阶段检查 |
| `Completion` | 查询正常结束、故障或取消 |

最小的并行校准管线：

```zig
const std = @import("std");
const df = @import("zigui_dataflow");

fn calibrate(
    ctx: *anyopaque,
    token: *const df.Token,
    value: i32,
) anyerror!i32 {
    try token.check();
    const bias: *const i32 = @ptrCast(@alignCast(ctx));
    return value - bias.*;
}

test "calibration stays ordered" {
    const io = std.testing.io;
    var bias: i32 = 2;
    var graph = df.Graph.init(std.testing.allocator, io);
    defer graph.deinit();

    const input = try df.BufferBlock(i32).init(
        &graph,
        .{ .capacity = 2 },
    );
    const stage = try df.TransformBlock(i32, i32).init(
        &graph,
        .{ .capacity = 2, .max_concurrency = 2, .ensure_ordered = true },
        calibrate,
        &bias,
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

`max_concurrency = 2` 允许两个变换同时运行；`ensure_ordered = true` 仍保证输出顺序与输入顺序一致。注意：保序不是免费功能，它需要保存先完成但不能先交付的结果。

---

## 2. 什么时候值得使用 Dataflow？

满足的条件越多，越适合 Dataflow：

| 判断问题 | 如果答案是“是” | 结论 |
|---|---|---|
| 是否存在两个以上清晰的处理阶段？ | 例如读取 → 解码 → 校准 → 合流 → 批写入 | 倾向使用 |
| 阶段之间是否有不同速度？ | 快速生产、慢速写盘或网络发送 | 需要背压 |
| 是否需要限制内存？ | 每个阶段有独立容量和积压上限 | `BufferBlock` 适合 |
| 是否能安全并行处理输入？ | 每个输入独立、回调无共享写入 | `TransformBlock` 适合 |
| 是否要求输出按输入顺序？ | 并行计算但顺序写盘 | 使用保序变换 |
| 是否需要批量提交？ | 每 4 条或每 100 条一起写入 | `BatchBlock` 适合 |
| 是否需要合流？ | 数据帧和参考读数按 FIFO 配对 | `JoinBlock` 适合 |
| 是否需要一份数据送多个消费者？ | 写盘、告警、统计同时消费 | `BroadcastBlock` 或可靠广播 |
| 是否需要取消、故障传播和完成传播？ | 停止时要唤醒整条管线 | Dataflow 能减少手工连接代码 |
| 是否处理的是持续流，而不是一次函数调用？ | 设备、日志、文件变更、网络消息 | 倾向使用 |

反过来，如果只是一个生产者、一个消费者、一个固定数组，而且没有多阶段拓扑，原生 Zig 通常更清楚、更快。

---

## 3. 正面示例：设备校准、合流、批量写入

仓库的设备示例位于：

- [`examples/dataflow/device.zig`](https://github.com/ouraihub/zigui/blob/main/examples/dataflow/device.zig)
- [`pkg/dataflow/README.md`](../../pkg/dataflow/README.md)

它的管线是：

```mermaid
flowchart LR
    A[原始帧] --> B[3路并行校准]
    R[参考读数] --> C[Join按FIFO配对]
    B --> C
    C --> D[Batch每4条]
    D --> E[串行写入]
    B --> F[预览广播]
```

它适合 Dataflow 的原因：

1. 原始帧和参考读数是两个独立输入。
2. 校准可以并行执行。
3. 校准结果要按输入顺序交付。
4. 两路数据需要按 FIFO 合流。
5. 写入端希望批量提交。
6. 预览和持久化是两个不同消费者。
7. 每个阶段需要独立容量，防止一处积压无限增长。

代码骨架：

```zig
var graph = df.Graph.init(gpa, io);
defer graph.deinit();

const source = try df.BufferBlock(RawFrame).init(
    &graph,
    .{ .capacity = 4 },
);
const references = try df.BufferBlock(Reference).init(
    &graph,
    .{ .capacity = 8 },
);
const calibrated = try df.TransformBlock(RawFrame, Calibrated).init(
    &graph,
    .{ .capacity = 8, .max_concurrency = 3, .ensure_ordered = true },
    calibrateFrame,
    ctx,
);
const joined = try df.JoinBlock(Calibrated, Reference).init(
    &graph,
    .{ .capacity = 8 },
);
const batches = try df.BatchBlock(Pair, 4).init(&graph, .{});
const writer = try df.ActionBlock(Batch).init(
    &graph,
    .{ .capacity = 4 },
    writeBatch,
    ctx,
);

_ = try source.output.linkTo(&calibrated.input, .{ .propagate_completion = true });
_ = try calibrated.output.linkTo(&joined.inputs[0], .{ .propagate_completion = true });
_ = try references.output.linkTo(&joined.inputs[1], .{ .propagate_completion = true });
_ = try joined.output.linkTo(&batches.input, .{ .propagate_completion = true });
_ = try batches.output.linkTo(&writer.input, .{ .propagate_completion = true });
```

### 原生 Zig 版本会怎样？

可以写成一条显式工作循环：

```zig
var raw_queue: BoundedQueue(RawFrame, 4) = .{};
var reference_queue: BoundedQueue(Reference, 8) = .{};
var calibrated_queue: BoundedQueue(Calibrated, 8) = .{};
var pair_batch: [4]Pair = undefined;
var batch_len: usize = 0;

while (!stop_requested.load(.acquire)) {
    if (raw_queue.pop()) |raw| {
        const calibrated = try calibrateFrame(raw);
        while (!calibrated_queue.tryPush(calibrated)) {
            try waitForConsumerOrStop();
        }
    }

    if (reference_queue.pop()) |reference| {
        // 还要手工保存尚未匹配的左右两侧。
        try matchReference(reference);
    }

    while (takePair()) |pair| {
        pair_batch[batch_len] = pair;
        batch_len += 1;
        if (batch_len == pair_batch.len) {
            try writeBatch(pair_batch[0..batch_len]);
            batch_len = 0;
        }
    }
}
```

这也能工作，但继续扩展时必须自己维护：

- 左右输入各自的队列和配对规则。
- 校准工作线程和结果顺序。
- 哪个队列满了以后生产者如何等待。
- 批次未满时正常结束如何处理。
- 写入失败是否停止采集，还是仅关闭一条分支。
- 预览消费者落后时是否阻塞写入。
- 每条线程如何响应取消。
- 哪个资源最后释放。

Dataflow 的价值在这里不是“少写几行”，而是把这些**拓扑、容量、连接和完成传播**变成可复用的运行时契约。

---

## 4. 反例一：Autocode Agent 事件交付

Autocode Agent 的事件路径是：

```text
一个协议线程 -> 一个宿主线程
```

事件包括正文增量、工具事件、授权请求和终态。项目需要：

- 固定容量 128。
- 总正文预算 4 MiB。
- 总事件预算 65,536。
- 事件入队前深拷贝借用切片。
- 停止时唤醒满队列的生产者。
- UI 线程批量取走事件。
- 未读事件由 Turn 释放。
- 结果和最后一批事件顺序一致。

最适合的结构是原生 FIFO：

```zig
pub const EventPipe = struct {
    items: [capacity]Event = undefined,
    count: usize = 0,
    bytes: usize = 0,
    frames: usize = 0,

    pub const capacity = 128;

    pub fn send(self: *EventPipe, gpa: Allocator, event: Event) !void {
        if (self.count == capacity) return error.Full;
        const owned = try copyEvent(gpa, event);
        self.items[self.count] = owned;
        self.count += 1;
    }

    pub fn take(self: *EventPipe, out: *[capacity]Event) usize {
        const len = self.count;
        @memcpy(out[0..len], self.items[0..len]);
        self.count = 0;
        return len;
    }
};
```

`Turn` 在队列满时用自己的 mutex 和 condition 等待，停止、授权和 watchdog 共享同一个控制边界。没有第二个转换阶段，也没有并行计算。Dataflow 在这里增加了：

- Graph 和节点生命周期。
- BufferBlock 的线程调度。
- 消息从业务队列复制到图缓冲的额外边界。
- 停机时图完成状态和未读消息回收的额外规则。
- 对一个生产者、一个消费者来说没有拓扑收益的调度开销。

项目做过相同事件顺序、相同容量和相同释放要求的 A/B 测试：

| 场景 | 原生 FIFO | Dataflow BufferBlock |
|---|---:|---:|
| 跨线程事件交付中位数 | 188.68 ns/条 | 409.59 ns/条 |
| 批量取事件中位数 | 46.67 ns/条 | 102.87 ns/条 |

所以 Agent 事件交付最终使用原生 FIFO。**这不是 Dataflow 错误，而是此处的拓扑太简单。**

---

## 5. 反例二：Autocode 全文搜索

搜索看起来很适合并行：扫描文件、匹配文本、汇总结果。但实际约束很多：

- 目录扫描必须保留稳定顺序。
- 文件读取由 `project.Model` 所有，不能让多个线程随意访问同一个可变模型。
- 文件数、文件大小、总字节、命中数和正则预算必须全局一致。
- 命中顺序必须和串行路径一致。
- 上下文和 Unicode 列必须一致。
- 取消必须及时。
- 结果要按前 200 条截断。

试验版先预读文件，再用有序 `TransformBlock` 并行匹配。结果正确，但同一小样本中：

| 路径 | 端到端中位数 | 文件正文峰值 |
|---|---:|---:|
| 串行 | 2.787 ms | 32 KiB |
| 四路 Dataflow | 2.788 ms | 128 KiB |

没有稳定加速，正文内存峰值增加四倍，因此搜索保留原生串行路径。实验归档在 Tag：

- [`autocode-search-dataflow-ab`](https://github.com/ouraihub/zigui/releases/tag/autocode-search-dataflow-ab)

这个案例说明：

> 如果为了并行而增加预读、结果排序、全局预算协调和内存保留，必须把这些成本计入端到端基准，不能只测匹配回调的吞吐。

---

## 6. 原生实现和 Dataflow 实现的职责差异

### 原生 Zig 更适合什么？

```zig
const queue: [128]Event;
var count: usize = 0;
var mutex: std.Io.Mutex = .init;
var changed: std.Io.Condition = .init;

// 一个生产者、一个消费者、固定容量、固定顺序。
```

适合：

- 一个生产者和一个消费者。
- 固定容量数组已经足够。
- 没有多阶段转换。
- 没有批量、合流、广播或动态分支。
- 队列所有权容易写清楚。
- 业务需要极简停机路径。
- A/B 显示原生实现更快。

### Dataflow 更适合什么？

```zig
const source = try df.BufferBlock(Raw).init(&graph, .{ .capacity = 8 });
const transform = try df.TransformBlock(Raw, Clean).init(
    &graph,
    .{ .capacity = 16, .max_concurrency = 4, .ensure_ordered = true },
    clean,
    ctx,
);
const batches = try df.BatchBlock(Clean, 32).init(&graph, .{});
const sink = try df.ActionBlock(Batch).init(&graph, .{ .capacity = 2 }, write, ctx);
```

适合：

- 三个或更多阶段有明确边界。
- 阶段速度明显不同，需要独立背压。
- 输入之间可以独立并行处理。
- 需要保序、批量、广播、合流或分支故障隔离。
- 图结构会继续扩展，而不是一次性写死。
- 需要统一观察每个节点的完成、故障和积压。
- 手写多个条件变量和完成协议已经比引入图运行时更复杂。

---

## 7. Dataflow 不会替你解决什么？

### 不会自动深拷贝切片

```zig
const frame = buffer[0..len];
try input.send(io, frame);
// frame 指向的 buffer 仍必须活到消费者完成，除非你先复制。
```

消息按值传递，指针和切片指向的数据不会自动复制。异步管线必须明确谁拥有底层字节。

### 不会自动实现磁盘事务

`output.receive()` 成功只代表消息被消费者取走，不代表文件已经 `flush`、`sync` 或在进程崩溃后可以恢复。写入节点必须自己定义事务和失败策略。

### 不会自动反向取消所有上游

末端消费者故障后，宿主通常需要停止生产并取消相关节点，避免上游继续向无人消费的端口等待。

### 不会替代外部 I/O 超时

`token.check()` 只能在回调重新获得执行机会时生效。阻塞的第三方 SDK、设备驱动或子进程调用仍需要自己的 timeout、终止和 join 机制。

### 不会保证有副作用的并行顺序

并行 `ActionBlock` 中的写文件、发请求、更新数据库等副作用不自动按输入顺序执行。需要顺序副作用时，使用并行保序变换后接一个并发度为 1 的写入节点。

---

## 8. 容量、背压和停止策略

Dataflow 适合有界管线，但容量必须按业务语义选择：

| 发送方式 | 满队列行为 | 适合场景 |
|---|---|---|
| `post(value)` | 立即返回 `error.Full` | 生产者不能等待；业务可以丢弃、重试或降采样 |
| `send(io, value)` | 等待空间或关闭 | 每一条数据都必须交付 |
| `sendTimeout(io, value, timeout)` | 到时返回 `error.Timeout` | 设备或协议有明确时限 |
| `tryReceiveAll(buf)` | 批量取当前已有数据 | UI 帧或批处理消费 |

停止通常分两种：

### 优雅停止：保留已经接收的消息

```zig
source.input.complete();
try sink.output.receiveAll(io, &buffer);
try sink.node.completion.wait(io);
```

适合日志落盘、设备最后一批统计和需要完整交付的数据。

### 紧急取消：不再等待剩余消息

```zig
graph.cancel();
try node.completion.wait(io);
graph.deinit();
```

适合窗口关闭、工作区撤销信任、用户取消操作。仍然要等待外部生产线程退出，不能让外部回调继续访问已销毁的上下文。

---

## 9. 选择 Dataflow 前的 A/B 清单

不要先写 Dataflow，再找理由保留。先固定以下合同：

| 对照项 | 原生实现和 Dataflow 必须相同 |
|---|---|
| 输入 | 同一批输入、同一顺序、同一失败数据 |
| 输出 | 数量、内容、顺序和截断结果一致 |
| 容量 | 阶段积压上限一致 |
| 内存 | 统计消息、切片、批次和中间结果峰值 |
| 取消 | 同一个取消时刻和最大退出延迟 |
| 故障 | 同一个首错、后续节点状态和资源回收结果 |
| 完成 | 输入关闭后的尾批、终态和错误原因一致 |
| 外部副作用 | 测试替身记录同样的调用顺序和次数 |
| 测量 | 包含图创建、销毁、读取、汇总和必要的复制 |

建议至少测：

```text
1. 小输入，确认固定成本。
2. 正常大输入，确认吞吐和端到端延迟。
3. 慢消费者，确认背压和内存上限。
4. 中途取消，确认生产者和消费者都退出。
5. 单个节点失败，确认其他节点不会永久等待。
6. 尾批不足，确认是否提交或丢弃符合合同。
7. 长时间运行，确认积压不会逐步增长。
```

只有在结果一致且收益稳定时，才把 Dataflow 接入默认路径。一次比原生快并不够；如果方差很大、内存更高或代码复杂度更高，应保留原生版本。

---

## 10. Autocode 的最终决策

当前项目的选择如下：

| Autocode 场景 | 选择 | 原因 |
|---|---|---|
| Agent 协议事件 → 宿主 UI | 原生有界 FIFO | 一生产者一消费者；A/B 显示原生更快 |
| Agent 会话状态归约 | Stateless | 重点是非法迁移、授权和迟到事件，不是消息拓扑 |
| LSP 生命周期 | Stateless | 启动、失败、停止和关闭规则集中审查 |
| 调试器生命周期 | Stateless | 暂停、恢复、停止和迟到 DAP 事件有明确迁移边界 |
| 嵌入式构建审批 | Stateless | 未审核不能启动，审批顺序是安全边界 |
| 全文搜索 | 原生串行 | Dataflow 并行无稳定加速且内存峰值更高 |
| 设备多阶段采集示例 | Dataflow | 并行校准、FIFO 合流、批量写入和预览分支构成真实拓扑 |
| 简单协议解析 | 原生 Zig | 局部阶段少，不需要图生命周期 |

判断新模块时，先问：

> **我是在管理一个复杂的消息拓扑，还是只是在等待一个后台结果？**

- 复杂拓扑：评估 Dataflow。
- 单个后台结果：先用原生 `Thread`、`Io.Event` 或专用队列。
- 状态迁移风险：评估 Stateless，而不是 Dataflow。
- 追求性能：先做原生 A/B，不因已有框架而强行使用。

---

## 11. 推荐接入步骤

1. 画出生产者、消费者、阶段和副作用。
2. 为每条边写出容量、所有权和关闭语义。
3. 先实现最小原生版本，写结果、取消和资源释放测试。
4. 记录端到端基线，包含固定成本和内存峰值。
5. 用 `BufferBlock`、`TransformBlock`、`BatchBlock`、`JoinBlock` 或 `BroadcastBlock` 表达真实拓扑。
6. 禁止让回调共享可变状态，必要时使用消息或明确的同步边界。
7. 同时测试满队列、慢消费者、尾批、节点失败和取消。
8. A/B 结果不稳定时保留原生实现。
9. Dataflow 更快但内存明显更高时，按业务容量判断是否值得；不能只看吞吐。
10. 如果没有多阶段拓扑或背压收益，删除 Dataflow 版本。

最终原则：

> **Dataflow 用来减少复杂流式系统的手工协调，不用来装饰简单后台任务；性能必须实测，所有权必须显式，退出必须可验证。**

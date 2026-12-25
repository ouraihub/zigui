# zigui_base：HostTasks 后台任务使用指南

`HostTasks` 适合把搜索、文件读取、计算等工作交给后台线程，再由宿主线程更新界面或驱动状态机。它是 [`zigui_base`](src/root.zig) 的一部分，使用 Zig 0.17.1，复用调用方提供的 `TaskPool`，不依赖窗口或 Stateless。

**工作线程执行 `work`，宿主线程调用 `drain()` 才会执行完成回调。** 宿主线程是调用 `tasks.init()` 的线程。如果要在回调中更新 UI，就在 UI 线程初始化并收取结果。

```mermaid
sequenceDiagram
    participant H as 宿主线程
    participant P as TaskPool 工作线程
    participant M as 结果邮箱
    H->>P: run 提交输入，预留结果位置
    Note over H: 取得 Ticket，继续处理其他事件
    P->>P: work 计算，检查取消令牌
    P->>M: 写入结果，投递槽位编号
    M-->>H: Waker 通知宿主有结果
    H->>M: drain 取出本批结果
    M-->>H: 返回已就绪的槽位编号
    H->>H: 释放槽位，调用 finish 或 discard
```

## 快速开始：后台计算，宿主更新结果

下面的测试把 `21` 交给工作线程。即使后台已经算出 `42`，宿主上的 `answer` 也要等到 `drain()` 才会改变。将代码保存为 zigui 根目录下的 `host_tasks_test.zig`：

```zig
const std = @import("std");
const base = @import("zigui_base");
const t = std.testing;

const Reply = struct { value: u64, worker: std.Thread.Id };
const Outcome = base.CancelToken.Error!Reply;
const Tasks = base.HostTasks(Host, u32, Outcome, 4);

const Host = struct {
    answer: ?u64 = null,
    worker: ?std.Thread.Id = null,
    delivered_on: ?std.Thread.Id = null,
    failure: ?base.CancelToken.Error = null,

    fn complete(self: *Host, result: Outcome) void {
        self.delivered_on = std.Thread.getCurrentId();
        const reply = result catch |err| {
            self.failure = err;
            return;
        };
        self.answer = reply.value;
        self.worker = reply.worker;
    }
};

fn double(io: std.Io, input: u32, token: *const base.CancelToken) Outcome {
    try token.check(io);
    return .{ .value = @as(u64, input) * 2, .worker = std.Thread.getCurrentId() };
}

fn wake(ptr: *anyopaque) void {
    const ready: *std.Io.Event = @ptrCast(@alignCast(ptr));
    ready.set(t.io);
}

test "结果只在宿主线程 drain 时交付" {
    const owner = std.Thread.getCurrentId();
    var pool: base.TaskPool = undefined;
    try pool.init(t.allocator, t.io, 2, 8);
    defer pool.deinit();

    var host: Host = .{};
    var ready: std.Io.Event = .unset;
    var tasks: Tasks = undefined;
    tasks.init(&pool, &host, .{ .ptr = &ready, .wakeFn = wake }, null);
    defer tasks.deinit();

    _ = try tasks.run(21, double, Host.complete);
    try ready.waitTimeout(t.io, .{
        .duration = .{ .raw = .fromMilliseconds(5000), .clock = .awake },
    });
    try t.expect(host.answer == null);
    try t.expectEqual(1, try tasks.drain());
    if (host.failure) |err| return err;
    try t.expectEqual(42, host.answer.?);
    try t.expect(host.worker.? != owner);
    try t.expectEqual(owner, host.delivered_on.?);
    try t.expectEqual(0, try tasks.drain());
}
```

在 zigui 根目录执行，不需要修改构建脚本：

```sh
zig test --dep zigui_base -Mroot=host_tasks_test.zig -Mzigui_base=pkg/base/src/root.zig
```

测试用 `std.Io.Event` 等待一次通知，5 秒是测试的等待上限，不是任务超时。**不要在 UI 线程照搬这个等待。** 在应用中用线程安全的 `Waker` 请求下一帧，在宿主事件循环或构建帧之前调用 `_ = try tasks.drain();`。如果宿主已经定期调用 `drain()`，初始化时可将 `waker` 传为 `null`。

## 1. 各模块负责什么？

业务代码只导入 `@import("zigui_base")`。包内按职责分为 [tasks](src/tasks/)（后台工作和宿主交付）、[logging](src/logging/)（日志记录、格式与输出）和 [errors](src/errors/)（稳定错误码、失败信息和追踪 ID）。下面是任务相关接口：

| 公开接口 | 职责 | 使用场景 |
|---|---|---|
| [`base.HostTasks`](src/tasks/host_tasks.zig) | 管理一组同类型输入、结果、任务票据和宿主回调 | 业务代码通常只操作这一层 |
| [`base.TaskPool`](src/tasks/task_pool.zig) | 固定数量的工作线程和有界待执行队列 | 应用初始化时创建，多个任务组可共享 |
| [`base.Waker`](src/tasks/task.zig) | 通知宿主有结果可取 | 请求下一帧或唤醒事件循环，不在这里更新 UI |
| [`base.CancelToken`](src/tasks/task.zig) | 让工作函数检查取消请求 | 开始工作前及耗时循环的分段边界调用 `try token.check(io)` |
| [`base.Mailbox`、`base.Generation`](src/tasks/task.zig) | 跨线程投递、区分请求代次 | `HostTasks` 已封装，通常不用自己创建 |

`base.HostTasks(Host, Input, Result, capacity)` 返回一个具体的 Zig 类型：

- `Host` 是接收回调的业务对象类型，`init` 时传入 `*Host`。工作函数不接收这个指针。
- `Input` 是单次任务的输入。传入切片只会复制切片描述符，不会复制内容。
- `Result` 是工作函数的返回类型。可能失败时用错误联合，例如 `error{Canceled, Timeout, ReadFailed}!Data`，由回调处理工作错误。
- `capacity` 是该组可同时占用的槽位数，必须大于零。排队中、执行中、完成但尚未取走的任务都占槽位。

示例中 `pool.init(..., 2, 8)` 表示 **2 个工作线程、最多 8 个等待执行的任务**；`HostTasks(..., 4)` 则给本组保留 4 个槽位。即使线程池空闲，本组已有 4 个结果未收取时继续提交也会返回 `error.Full`。

## 2. 选择 `run` 还是 `runLatest`？

| 业务需求 | 提交方式 | 交付规则 |
|---|---|---|
| 导入多份文件，每份都要处理 | `try tasks.run(input, work, finish)` | 组保持打开时，每份结果都交给自己的 `finish`，按投递顺序交付，不保证提交顺序 |
| 搜索建议、实时预览，只显示最新请求 | `try tasks.runLatest(input, work, finish)` | 只交付同组最后一次成功提交的 `runLatest` 结果，旧结果转交 `discard` |

### 为什么旧搜索结果不会覆盖新结果？

假设两个请求都成功提交，查询 `zigui` 比更早提交的 `zig` 先完成：

```mermaid
sequenceDiagram
    participant H as 搜索框宿主
    participant A as 工作线程 A
    participant B as 工作线程 B
    H->>A: runLatest 搜索 zig（第 1 代）
    H->>B: runLatest 搜索 zigui（第 2 代）
    B-->>H: 第 2 代结果就绪
    H->>H: drain → finish，显示 zigui 的结果
    A-->>H: 第 1 代结果晚到
    H->>H: drain → discard，保留当前显示
```

- 代次在**成功提交**后才更新。新请求因队满被拒绝，不会使已接受的旧请求过期。
- 是否过期在 `drain()` 时判断。即使旧结果先算好，只要交付前已有更新的成功提交，它也会被丢弃。
- `runLatest` 不会停止旧工作，也不会使普通 `run` 过期。需要节省算力时，保留旧票据并显式请求取消。
- 一个任务组只有一条最新代次记录。搜索框和缩略图预览应使用不同的组，可以共用同一个池。若希望新旧请求同时在途，组容量至少要为 2。

## 3. 取消、失败与队满

`run` 和 `runLatest` 成功时返回 `Tasks.Ticket`。保存它，在**同一个任务组**上调用 `const requested = try tasks.cancel(ticket);`。

`true` 只表示票据仍匹配、取消请求已发出；工作可能已经算完，所以仍可能收到成功结果。`false` 表示票据未匹配当前槽位。即便排队时已经取消，工作函数仍会执行，以便检查令牌并释放输入。取消不会强制中断阻塞的 I/O。

| 发生位置 | 结果 | 应如何处理 |
|---|---|---|
| `run` / `runLatest` | `error.Full` | 任务组或线程池已满。保留输入，按业务合并、延迟重试或拒绝；不要在 UI 线程忙等 |
| `run` / `runLatest` | `error.Closed` | 组或线程池已经关闭，不再提交 |
| `run` / `runLatest` / `cancel` / `drain` | `error.WrongThread` | 把操作交回初始化该组的宿主线程 |
| `drain` | `error.Reentrant` | 不要在完成或清理回调中再次调用 `drain()` |
| `work` | `error.Canceled` 或业务错误 | 作为 `Result` 交付，由 `finish` 或 `discard` 处理，不会变成 `drain()` 的错误 |

`drain()` 只处理调用时已就绪的一批，返回收取的结果数，**包括被丢弃的结果**。它不等待所有工作完成，返回 `0` 也不代表没有在途任务。槽位在回调前释放，因此回调能提交后续任务，新结果留给下一次 `drain()`。

## 4. 结果归谁？什么时候释放？

```mermaid
flowchart TD
    S[提交任务] --> A{提交成功？}
    A -->|否| U[调用方仍负责释放输入]
    A -->|是| W[work 接管输入并返回 Result]
    W --> D[宿主 drain 收取结果]
    D --> C{组已关闭或结果过期？}
    C -->|否| F[finish 应用或释放结果]
    C -->|是| X[discard 只清理结果]
```

`tasks.init(&pool, &host, waker, discard)` 的最后一个参数与 `finish` 签名相同：`fn (*Host, Result) void`。示例只返回数值，直接丢弃无需释放，所以传 `null`。如果结果拥有堆内存、文件句柄等资源，必须提供清理回调，不能只在正常完成时释放。

- **输入**：成功提交后，`work` 负责清理自己接管的资源，包括提前取消和失败路径。借用的输入必须保持有效，不能让后台任务读取已释放或正在被改写的缓冲区。
- **结果**：`finish` 和 `discard` 只会选其一。若工作函数把输入缓冲区转交给结果，不能在返回前又释放同一缓冲区。
- **地址稳定**：初始化后不要移动 `tasks`、`pool`，也不要让 `Host` 或 `Waker.ptr` 指向已失效的地址。线程池使用的分配器和线程安全的 `std.Io` 必须活到线程池销毁。

## 5. 关闭窗口和退出应用

1. **停止接收工作**：宿主调用 `tasks.close()`，拒绝新提交并请求取消本组任务。它不等待任务退出，也不关闭共享池。关闭后，尚未交付的结果走 `discard`。
2. **等待并清理**：在宿主线程、回调之外调用 `tasks.deinit()`。它会自动执行 `close()`，等待工作线程完成投递和唤醒，再清理剩余结果。工作函数如果一直阻塞，`deinit()` 也会等待。
3. **释放宿主资源**：组销毁后才能释放它借用的宿主和唤醒对象。所有组都销毁后，再调用 `pool.deinit()`。快速开始中的两个 `defer` 按逆序执行，正好满足这个顺序。

如果业务要求所有结果都调用 `finish`，应先停止产生新请求，跟踪已接受的任务并继续 `drain()`，等全部交付后再关闭。不要把 `close()` 当作等待正常交付的接口。

## 6. 与 Stateless 配合及验证

让宿主持有状态机，工作线程只返回数据。宿主在 `finish` 中根据结果调用 `m.fire(.{ .loaded = reply.value })` 或 `m.fire(.failed)` 并处理分派错误。不要在 `work` 或 `wakeFn` 里直接操作同一台状态机。

- [真实跨线程集成示例](../../tests/stateless/host_tasks.zig)：工作线程完成后仍是 `loading`，宿主收取结果后才进入 `ready`。
- [HostTasks 测试](src/tasks/host_tasks_test.zig)：最新结果、取消、过期票据、组关闭和跨线程误用。
- [Stateless 使用指南](../stateless/README.md) · [宿主运行时契约](../../wiki/active/contracts/runtime.md)。

在 zigui 根目录运行 `zig build test-base` 验证基础包，运行 `zig build test-host-tasks` 验证任务组和状态机的协作。

# Autocode 状态机与数据流接入设计

目标是把已有业务约束变成可执行规则，而不是让所有功能依赖同一个调度器。[Stateless](../../pkg/stateless/README.md)控制合法迁移；Dataflow 仅在实测有收益时控制交付、容量与结束。窗口、工作区信任、进程和模型凭据仍归应用。两个包彼此独立，不把应用逻辑放入 `pkg`。各阶段列出验收条件，文末记录实测范围。

## P0：一次发送只有一个所有者

```mermaid
sequenceDiagram
    participant H as 工作台宿主
    participant T as Turn 进程线程
    participant Q as 有界 FIFO
    participant S as 会话记录
    H->>H: 检查工作区身份、引擎和模型
    H->>S: begin 或 retry，生成轮次号
    H->>T: 启动现有协议适配器
    T->>Q: 按协议顺序移交拥有的事件
    T-->>H: 唤醒窗口
    H->>Q: 每帧批量取走事件
    H->>S: 按轮次归约，处理授权和增量
    H-->>T: 仅向匹配请求回复一次
    T->>Q: 停收并保留未读消息
    H->>S: 处理最后一批后提交终态
```

### A05 会话规则

[Session](../../app/autocode/agents/transcript/session.zig) 保留带载荷的 `phase` 作为唯一会话阶段。共享冻结的迁移定义，不让可移动会话长期持有指向自身的指针。授权卡索引、轮次、工具 ID、进度和结束原因是业务数据。先检查代次、事件合法性及所需分配，再提交状态；分配失败不得留下无记录的授权等待。不能通过切换会话、重试或恢复历史重新激活旧授权。

```mermaid
stateDiagram-v2
    [*] --> idle
    idle --> running : 发送或回放
    running --> waiting : 新授权请求
    waiting --> running : 对应请求一次性决策
    waiting --> finished : 结束并过期授权
    running --> finished : 完成、取消、超时或失败
    finished --> running : 新消息或合法重试
```

准备中、回复中、重试中属于 `progress`，停止请求属于宿主对进程的控制，不再复制一份会话状态。等待授权期间仍允许既有工具结束和进度通知；拒绝新工具、正文增量、重复授权。重试不得重复写用户消息。宿主先核对 session、turn 和 stopping，工作线程核对请求 ID 和截止时间。停止后不再接纳新回复。

### A07 交付与资源

[Turn](../../app/autocode/agents/execution/turn.zig) 持有固定地址的原生有界 FIFO。保留每轮 4 MiB、65,536 事件和 128 KiB 输入限制。适配器借出的切片在入队前复制；取走后由宿主释放，未读事件由 Turn 释放。结果和最后一批必须一致，不能先见终态再见文本。阻塞等待不能占有停止、授权和看门狗所用的锁。停机先唤醒满队列，再 join 并释放未读载荷。Dataflow 试验因吞吐无收益和更高内存占用不进入默认路径。

[轮次宿主](../../app/autocode/host/agents/turn_controller.zig) 保持 `beforeFrame` 交付和 `afterFrame` 意图处理。工作线程只唤醒窗口；不直接碰 UI，不把管道读线程再套进 HostTasks。验证：错误 ID、迟到回复、代次切换、空增量、满队列停机、终态顺序和分配泄漏；实管道夹具覆盖 Pi、OMP、DSH。

## P1：按边界引入，不替换专用协议

| 功能 | 决策与不变量 | 验收 |
|---|---|---|
| 调试器 | Windows 调试会话在原互斥锁内迁移；准备、运行、暂停、停止和终态与展示文案分离。DAP 请求、断点和挂起线程 ID 仍由协议层管理 | 非运行态不暂停，非暂停态不恢复；停止后迟到事件不复活。启动模式释放子进程，附加模式只断开 |
| LSP | 通道在原锁内管理启动、就绪、失败和关闭，保留双向收发、请求 ID、代次和文档版本。失败/关闭后拒绝普通请求 | 初始化成功、出错、超时、停止中到达响应、重复关闭；保留优雅 shutdown / exit |
| 全文搜索 | 在独立分支比较同一快照的串行和有序并行路径；默认保持串行。安全读取和全局预算由原拥有者控制，不并发修改模型、共享匹配器或 arena | 结果一致；小样本无稳定加速且并行占用四倍正文内存，因此不进入工作台 |

## P2：显式多 Agent 工作流

以工作台独立的 `--agent-plan` 模式运行，不扫描项目自动执行，不影响普通聊天。只接受用户明确指定的计划、工作区和配置，必须有匹配规范路径和 inode 的显式信任；原始目录不可用、权限不明或撤销时拒绝启动或停机。沿用原生 Pi/OMP/DSH `Turn`、超时与进程回收；无交互的计划拒绝所有授权请求，不从计划读取可执行路径、密钥或提权选项。并发任务共享目录而非隔离沙箱，可能写同一文件的任务必须声明依赖。

1. 先完整解析并验证有界任务集。任务有唯一 ID、引擎、提示和依赖 ID；未知依赖、自依赖、重复项、环、空提示、过大输入在启动任何进程前失败。
2. 宿主单线程管理依赖和结果，只有所有前置成功才调度。并发上限由计划显式约束；稳定 ID 关联结果，不用 FIFO Join 猜配对。每个活跃任务独立拥有 Turn、授权和输出；前置正文按依赖声明顺序附加给后续任务。
3. 任一任务失败或超时阻断其后继，独立分支可继续。汇总按原任务顺序输出结构化结果，不把提示/正文写进通用日志；结果非全成功不能报告成功。异常退出先停止所有活跃任务再回收。
4. 验证依赖顺序、乱序回传、缺失与重复、并发上限、拒绝授权、失败隔离、输入限制、失信取消和退出清理。通过本地协议进程验证，不使用真实账户或计费模型。

## 工程验收

复用 `build.zig` 的同一份包模块，业务引擎和测试根显式导入；`zigui_ui`、`zigui_base` 不反向依赖业务引擎。执行位置/编译检查和相关会话、后端、调试、语言服务、搜索及桌面集成测试。使用独立临时配置运行 `--hidden-smoke`；不把冒烟等同于真实 IDE、外部模型或设备验收。产品清单只记录有证据的验收项。

### 实测结果（Windows x64，Zig 0.17.1）

- **会话与事件**：[事件管道](../../app/autocode/agents/pipeline/event_pipe.zig)使用原生有界 FIFO，覆盖载荷复制、容量、停机和资源释放。原生管道测试验证 300 条增量完整交付、128 条满队列时停止并回收生产者。A/B 测量中，原生交付中位数为 188.68 ns/条，Dataflow 为 409.59 ns/条；因此不保留 Dataflow 默认实现。会话测试覆盖错误轮次、授权过期、重试和分配失败。
- **调试与语言服务**：[调试生命周期](../../app/autocode/platform/windows/debugger/lifecycle.zig)和 [LSP 通道](../../app/autocode/lsp/session/exchange.zig)的定向测试通过，覆盖提前暂停、停止后迟到事件、失败后拒绝就绪和保留首错。工作台通过独立配置的隐藏启动冒烟。
- **计划模式**：使用 [本地协议进程](../../tests/proc/backend_peer.zig)替代真实引擎运行工作台 CLI。两个前置任务均拒绝授权，汇总任务收到按依赖 ID 排列的原始正文，不包含工具预览。成功退出 `0`；报告已存在、工作区失信和任务失败均退出 `1`。已有报告不变，失信不发布，分支失败时按声明顺序得到 `blocked`、`failed`、`completed`。参数和计划示例见 [Autocode 使用说明](../../app/autocode/README.md)。
- **复验入口**：`zig build check check-layout test-autocode-search test-autocode-transcript test-agent-backends test-autocode-agent-plan test-autocode-agent-chat test-autocode-debugger test-autocode-lsp test-autocode-integration -j4 --summary all` 通过，112/112 步，汇总 293/293 项通过（部分目标复用缓存）。不含真实付费模型、人工实窗交互、设备兼容性或长时间运行验收。

### 全文搜索：保留串行默认路径

在 `experiment/autocode-search-dataflow` 分支运行 `zig build bench-autocode-search -Doptimize=ReleaseSafe`。同一个临时工作区内创建 32 个 32 KiB 文件，每个有 512 行和一次命中。先逐项比对结果，再交替执行各五次，取中位数。计时包含目录扫描、安全读取、匹配、汇总及并行图的创建与回收。输入峰值只统计同时持有的文件正文，不是进程 RSS。串行对照与并行版共用试验分支的匹配和汇总代码，未测量改造前后的性能差异。

| 路径 | 端到端中位数 | 输入峰值 |
| --- | ---: | ---: |
| 试验分支串行对照 | 2.787 ms | 32 KiB |
| [四槽有序并行](https://github.com/ouraihub/zigui/blob/experiment/autocode-search-dataflow/app/autocode/project/search/dataflow.zig) | 2.788 ms | 128 KiB |

本样本未见可区分的加速，并行同时保留的文件正文为串行的四倍，因此搜索试验保留在独立分支，不进入工作台。事件交付另做了 15 个样本的 ReleaseSafe A/B：原生 FIFO 为 188.68 ns/条，Dataflow BufferBlock 为 409.59 ns/条；批量取事件为 46.67 ns/条和 102.87 ns/条。原生实现既快又少一层调度，已切回默认路径。Stateless 不以微基准淘汰，保留在有明确非法迁移风险的会话、LSP、调试器和嵌入式构建审批流程。
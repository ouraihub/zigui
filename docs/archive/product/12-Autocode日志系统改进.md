# Autocode 日志系统改进实施说明

> 已归档。下文为实施时的方案，当前日志格式和排障方式见[项目说明](../../../README.md#日志与调用链排查)。

面向后续实施者（人或模型）。本文只描述要做什么、在哪做、怎么验收；现状结论均来自对
`pkg/base/src/log.zig`、`pkg/base/src/log_sinks.zig`、`app/autocode/main.zig` 的实测，
不含推测。

冲突时的优先级：[工程规范 §8](../../../wiki/active/zigui/engineering.md#8-日志规范) → 本文 → 调用点既有习惯。
本文不改变 §8 已定的字段白名单、事件命名与级别语义，只补齐实现与界面。

## 1. 改进前的基线

**已有，不要重写：**

| 能力 | 位置 | 说明 |
| --- | --- | --- |
| 结构化 JSONL 记录 | `pkg/base/src/log.zig` `Record` / `writeJson` | 固定 `ts`、`level`、`event`，其余为类型化字段 |
| 编译期字段白名单 | `log.zig` `toValue` | `[]const u8`、结构体、切片一律编译失败；只接受整数、浮点、布尔、枚举、`TraceId`、`Code`、`log.safe(...)` |
| 事件名校验 | `log.zig` `checkEvent` | 必须 `<module>.<object>.<action>`，小写加下划线 |
| 级别 | `log.zig` `Level` | `debug` / `info` / `warn` / `err` |
| 文件 sink 与大小轮转 | `log_sinks.zig` `FileSink` | 5 MiB 上限，超限后改名 `<name>.1` 并新建；旧 `.1` 被覆盖，**只保留一份** |
| 内存 sink | `log_sinks.zig` `MemorySink` | 逐条保存 JSON 行，供测试和将来的日志页读取 |
| 可注入时钟 | `log.zig` `ioClock` | 测试可固定时间 |
| 失败码与 trace 类型 | `pkg/base/src/failure.zig` | `Code`（`E0008` 形式）、`TraceId`（u64，`none` 为 0） |

**改进前接线**：`app/autocode/main.zig`
`exe_dir/logs/autocode.log`，`FileSink` 默认 5 MiB，`Logger` 级别硬编码 `.info`。

**缺口：**

1. **没有按日期轮转**：只有一个 `autocode.log` 和一份 `autocode.log.1`，跨天不切分，无法按天定位。
2. **没有 panic 记录**：`app/autocode/main.zig` 无任何 panic hook；崩溃后日志停在最后一条正常记录，
   与 autorail 的"panic 同步写 ERROR + 关联 trace"差距最大的就是这一项。
3. **trace_id 零使用**：`pkg/base` 提供 `TraceId`，`app/` 下没有任何调用点传 `.trace`，
   多线程操作（LSP、扩展宿主、扫描、终端、Agent）无法串起来。
4. **级别不可配**：`main.zig` 写死 `.info`，没有设置项，也没有环境变量覆盖。
5. **没有日志界面**：`MemorySink` 已具备承载能力，但 UI 未接入，用户只能自己找文件。
6. **调用点偏少且集中在 warn**：全 `app/` 共 39 处（`err` 3、`info` 2、其余 `warn`），
   根操作只有 `app.workbench.started` / `app.workbench.closed` 两条，缺少"一个操作一个终态"。

## 2. 目标

参照 `autorail/docs/design/native-multi-agent/06-logging.md`，按 zigui 的能力裁剪成六项：

| 编号 | 目标 | 可复用 | 工作量判断 |
| --- | --- | --- | --- |
| L1 | 按日期轮转，保留 14 天 | `FileSink` | 中：文件名含日期 + 清理 |
| L2 | panic 同步写 ERROR，关联 trace | `Sink.write` | 中：hook 不能用环形队列 |
| L3 | trace_id 贯穿根操作与子操作 | `TraceId`、`SpanContext` | 大：跨模块接线 |
| L4 | 级别可配（设置 + 环境变量） | `Level` | 小 |
| L5 | 日志页面：查看、搜索、筛选、复制 trace | `MemorySink` | 中 |
| L6 | 敏感信息保护 | 已有，保持 | 零：只需回归验证 |

## 3. 实施项

### L1 按日期轮转

**目标**：普通日志写到 EXE 同级 `logs/autocode.YYYY-MM-DD.trace.log`，按 UTC 日期切换。

- 普通日志每条一行纯文本：`[YYYY-MM-DDTHH:MM:SS.mmmZ LVL] TraceId:…|event|key=value`。无 Trace ID 时省略前缀；字段中的空格、分隔符、控制字符和非 ASCII 字节用 `%HH` 转义。不写颜色码，也不另存 JSONL 副本。
- 按记录时间选择文件；保留当前 UTC 日期及前 13 天。同日有活跃文件和一份 `.trace.log.1`，每份最多 5 MiB。旧的带日期 JSONL 继续按原保留期清理，不往旧文件追加新格式。
- 清理仅匹配本 sink 的有效日期文件名，不删除旧版 `autocode.log`、无关文件或用户数据。
- 多进程用独占锁协调写入和轮转；锁忙或写入失败只计入 `dropped`，日志目录不可用不阻止启动。

**验收**：临时目录中验证跨日、同日超限、过期日的两份文件都被清理，旧版和不匹配文件保留；运行 Autocode 冒烟测试。

### L2 panic 同步写 ERROR

**目标**：Zig panic 退出前尽力保留一条错误记录；操作关联随 L3 接入。

- `std.debug.FullPanic` 使用预先打开的 `logs/autocode.panic.jsonl` 句柄，同步追加 `app.panic.unhandled` 后终止进程。不进入普通日志的锁、轮转、级别过滤或队列。
- 只写时间、级别、事件、稳定错误码及可用的 TraceId。不向日志或 stderr 输出原始 panic 消息、源码路径或栈文本。没有操作上下文时不伪造 TraceId。
- 写入是尽力而为，不保证断电持久化；不覆盖访问违规、系统强杀或日志句柄尚未就绪时的 panic。访问违规仍可查 Windows 事件查看器。

**验收**：隔离子进程在没有普通 logger 的情况下触发 panic，验证非零退出、单条可解析错误记录及消息不泄露。`AUTOCODE_LOG=off` 的产品验证归 L4，真实调用链关联归 L3。

### L3 trace_id 贯穿

**目标**：每个用户可见的根操作有唯一 trace，子操作继承。

- 复用 `pkg/base/src/failure.zig` 的 `TraceId`，不新建类型。生成用 `TraceId.generate(random)`。
- 需要接入的根操作（按优先级）：

  | 根操作 | 入口 | 理由 |
  | --- | --- | --- |
  | 工作区打开/切换 | `workbench.zig`、`host/workspace/workspace_locations.zig` | 已有 `open_failed`、`scan_failed` |
  | 文件保存 | `host/editor/workspace_editor_save.zig` | 已有 3 个 warn，失败最需要关联 |
  | 项目扫描 | `host/workspace/workspace_scan_host.zig` | 跨线程 |
  | LSP 请求 | `lsp/controller.zig` | 跨线程 + 子进程 |
  | 扩展安装、启停、卸载与撤销授权 | `host/extensions/extension_actions.zig`、`host/extensions/extension_host.zig` | 应用侧配置变更与文件写入 |
  | 终端启动 | `host/terminal/terminal_host.zig` | 跨进程 |
  | Agent 会话 | `agents/controller.zig` | 跨进程、长生命周期 |

- 根操作创建 `Span`；任务和消息显式携带 `SpanContext`，子操作在同一 trace 下创建独立 span。普通日志不读线程局部状态；仅 panic 临时关联用显式作用域。
- 单一所有者记录终态 `ok`、`failed`、`canceled` 或 `timeout`。耗时用单调时钟计算；失败附稳定错误码，不记录原始错误。
- 日志页可按完整的 16 位十六进制 trace ID 筛选。

**验收**：每个接入的根操作至少一个测试或脚本，证明①成功路径产出一条 info 终态且带 trace；
②失败路径子操作与终态 trace 相同；③不同根操作的 trace 不重复；
④取消时不产生成功终态。

### L4 级别可配

**目标**：默认 `info`；设置项与环境变量可改；`debug` 放开同一 Autocode logger 上的调试记录，不改外部进程的日志策略。

- 在「设置 → 开发者 → 日志」中选择调试、信息、警告或错误，对应 `logs.level` 的 `debug` / `info` / `warn` / `err`。默认 `info`；级别是新日志的写入门槛，不会删除已有记录。
- 环境变量 `AUTOCODE_LOG` 优先于设置项，取值 `off` / `info` / `debug` / `warn` / `err`。
  `off` 时 `Logger` 置为 `disabled`，但 **L2 的 panic 记录仍写**。
- 没有设置 `AUTOCODE_LOG` 时，在设置页更改级别会立即生效；设置了环境变量时，级别控件不可编辑。
- `AUTOCODE_LOG_CONSOLE=trace` 可将同一批通过级别过滤的事件同时输出为单行 Trace 文本到 `stderr`，默认关闭。不影响磁盘写入、日志页面或独立的 panic 写入。

**验收**：①无设置无环境变量时级别为 `info`；②`AUTOCODE_LOG=debug` 时出现 debug 记录；
③`AUTOCODE_LOG=off` 时普通记录为空但 panic 记录存在；④非法值回落到 `info` 并记一条 warn。

### L5 日志页面

**目标**：在 Autocode 内查看最近日志，可搜索、筛选、复制 trace，不用翻文件。

- 入口为「设置 → 开发者 → 日志」。合并本进程最近 2000 条记录，以及独立 panic 文件和最近普通日志分段的尾部；每个分段最多读 256 KiB，跳过开头半行和结尾未完成行，去除内存与磁盘的重复记录。
- `logs.visible` 默认关闭，只控制是否显示日志，不影响记录。仅在日志页打开且已开启显示时读取日志，每两秒自动刷新，也可手动刷新。
- 列表显示 UTC 时间、级别、短 Trace ID、事件、层级和结果摘要；支持事件、层级、只看问题与文本的交集筛选。实时记录直接提供结构化字段，历史支持读取纯文本和旧 JSONL。点击短 ID 切换该链路，开始行可复制完整诊断 ID。「复制当前日志」保留筛选结果每条记录的原始行。读取和刷新不产生日志。
- 不可解析的行用占位文字标记，不猜字段；仍可通过「复制当前日志」获取原始行。

**验收**：离屏组件测试覆盖 ①按级别筛选；②文本搜索命中与不命中；③trace 筛选；
④截断行不显示为完整记录；⑤刷新不产生新的日志记录。

### L6 敏感信息保护（保持）

- 已有编译期白名单，**不允许为了"多记点信息"放宽 `toValue`**。
- 新增调用点自查：不得出现路径、URL、密钥、正文、用户输入、SQL、原始错误文本。
  需要时长/大小/分类时记整数或枚举。
- `log.safe` 在类型中保存编译期常量，不接受运行时字符串；新增结构化字段仍须经过同一白名单。

**验收**：`zig build test-base`；另有一个编译失败测试已存在（`test-compile-fail`），
确认新增的复合字段写法仍被拒绝。

## 4. 实施顺序

1. **L1**：先完成普通日志的文件策略和产品接线。
2. **L2**：独立的应急写入路径，不进入普通 sink 的锁或轮转逻辑。
3. **L4**：小改动，让调试期能打开 debug。
4. **L3**：逐根操作接入，每接入一个就提交一次，便于二分。
5. **L5**：最后做，依赖 L3 的 trace 才有筛选价值。
6. **L6**：全程约束，最后回归。

## 5. 明确不做

- 不引入 `std.log` 全局 writer，不替换 `base.log`。
- 不做结构化字段的运行时 schema 或动态字段名。
- 不做远程上传、崩溃上报服务。
- 不给每个帧、每个 token 写日志。
- 普通日志保留 14 个 UTC 日期；独立 panic 文件不参与普通日志轮转，不做日志压缩。

## 6. 验证命令

```
zig fmt --check build.zig app pkg/ui/src pkg/base/src tools/build_autocode.zig tests/proc/panic_log_peer.zig tests/proc/panic_log_test.zig tests/compile_fail/log_string.zig
zig build test-base test-compile-fail test-autocode-logging test-agent-backends
zig build -Dtarget=x86_64-windows-gnu -Doptimize=ReleaseSafe test-autocode-panic-log
set CI=true && scripts\build-app.bat
```

每项完成后在 `docs/10-进度记录.md` 写明命令、结果与未验收项；未验证不得标完成。

## 7. 与 autorail 的差异

| 项 | autorail | zigui 采用 |
| --- | --- | --- |
| 日志库 | `tracing` + subscriber | `pkg/base` 自研，白名单在编译期，不需要运行时字段策略 |
| 轮转 | 日期 + 保留 14 个 | 同（L1） |
| trace | `TraceContext::root` + guard 自动写终态 | 上下文结构携带，手动写终态；Zig 无 RAII |
| panic | Rust hook 同步写 | `std.debug.FullPanic` 覆盖（L2） |
| 级别 | `EnvFilter` 语法 | 单级别 + 环境变量（L4），不实现过滤表达式 |
| 日志页 | 独立面板 + tail 读文件 | 同思路，复用工作台 dock 惯例（L5） |

## 8. 风险

- **L3 是最大风险**：跨线程/跨进程接线容易漏，且容易为省事引入全局或线程局部，
  这会让 trace 变假。接入前先画出每个根操作的上下文传递路径，评审后再动手。
- **L2 的 panic 路径**：一旦在 panic 处理里再分配内存或再加锁，可能死锁或二次崩溃；
  sink 必须是已有句柄、无分配路径。这是本项的主要难点。
- **L1 的删除操作**：清理旧日志必须严格匹配自己生成的文件名模式，否则有删用户数据的风险。

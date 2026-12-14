# 来源摘要：Zigui 的最低 Zig 版本

- source_id：`zigui.manifest.7ed288e`
- origin：[ouraihub/zigui 的 build.zig.zon](https://github.com/ouraihub/zigui/blob/7ed288ecf5f63a22a17945fb699347c9b2f8b854/build.zig.zon)，提交 `7ed288ecf5f63a22a17945fb699347c9b2f8b854`。
- captured：2026-12-14，[原件](../sources/zigui/7ed288e/build.zig.zon)，524 字节，SHA-256 `5b65f4c8822f206ac21295aa61168925caf3387dd21436b4a325a796e0ae9965`。
- scope：只说明该提交的包声明，不证明本机工具链、已发布版本或其他 Zig 版本的运行结果。

从仓库根目录运行以下命令复核原件；摘要更新后仍应返回 `OK`。

```sh
printf '%s  %s\n' 5b65f4c8822f206ac21295aa61168925caf3387dd21436b4a325a796e0ae9965 wiki/sources/zigui/7ed288e/build.zig.zon | sha256sum -c -
```

## 原文事实

| 事实 | evidence | confidence |
|---|---|---|
| 包名为 zigui，清单版本为 0.0.1 | 原件第 2–3 行：`.name = .zigui`、`.version = "0.0.1"` | high：直接声明 |
| 最低 Zig 版本为 0.17.1 | 原件第 5 行：`.minimum_zig_version = "0.17.1"` | high：直接声明 |

## 推断与待核实项

| 推断或未知项 | evidence | confidence | 验证办法 |
|---|---|---|---|
| 两处版本号一致可能让读者把最低版本当作发布资格 | 原件第 5 行与[工程规范 §1](../active/zigui/engineering.md#1-工具与格式)均写 0.17.1，但约束对象不同 | medium：存在表述混淆的可能，没有误用记录 | 升级评审分别列出清单最低版本、实际编译器版本和发布验收结果 |
| 更高版本的 Zig 能否用于正式发布 | 原件没有候选编译器的测试或回滚记录 | low：该来源不足以判断 | 按[候选升级验收](../../docs/archive/product/07-Zig工具链升级与接口边界建议.md#4-升级验收建议)隔离验证 |

## 影响与处理

| 受影响页面 | 断言状态 | 架构或合同影响、采纳决定与理由 |
|---|---|---|
| [ecosystem.compatibility](../active/compatibility.md) | confirmed | 该基线的包版本与矩阵一致，补充来源链接，不扩大支持范围。 |
| [zigui.engineering](../active/zigui/engineering.md#1-工具与格式) | confirmed | 现行规范已区分最低版本与发布固定版本，无需更改规则。 |
| [contracts.runtime](../active/contracts/runtime.md) | unknown | 仅凭清单不能批准候选工具链；保留既有发布约束，不改变架构或公共接口。 |

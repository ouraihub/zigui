# forma：无头 3D 建模引擎

给 AI agent 用的 3D 建模能力：生成实体、检查是否水密、导出模型文件。
整个目录自成一体，复制到别的 Zig 0.17.1 项目后，在 `build.zig` 里按 `tools/build_forma.zig` 注册即可使用。

## 分层

| 包 | 模块名 | 内容 | 依赖 | 状态 |
|---|---|---|---|---|
| `mesh` | `zigui_forma_mesh` | 向量、包围盒、多边形网格、三角化、网格检查（水密、亏格、体积、包围盒） | `std` | 已完成 |
| `modeling` | `zigui_forma_modeling` | 基本体：box、cylinder、cone、sphere、torus、pipe | mesh | 已完成 |
| `modeling` | 同上 | 布尔、倒角、抽壳、阵列等操作 | mesh | 待做 |
| `formats` | `zigui_forma_formats` | glb、stl、obj、3mf、step 导出 | mesh | 待做 |
| `render` | `zigui_forma_render` | 不用 GPU 的 4 视图 PNG 预览 | mesh | 待做 |
| `lang` | `zigui_forma_lang` | Forma-Pipe 语言解析与执行、事务快照 | modeling、formats、render | 待做 |
| agent 入口 | — | 命令行、MCP 服务（eval / inspect / tx / export）、wasm | lang | 待做 |

上层只能依赖下层，依赖关系由构建脚本的模块 imports 强制。

## 坐标与单位

Z 轴向上，单位米。基本体中心在原点，外法线朝外，每个面带语义标签
（box 的 top/bottom/front/back/left/right，柱体的 side/top/bottom，管子的 bore 等）。

## 命令

在 zigui 根目录执行：

| 命令 | 作用 |
|---|---|
| `zig build test-forma` | mesh 和 modeling 全部单元测试 |
| `zig build test-forma-mesh` / `test-forma-modeling` | 只测一个包 |
| `zig build forma-compare` | 用 `tests/cases.json` 的用例和参照引擎逐字段比较网格检查结果；需要 Node.js，`-Dforma-ref=<目录>` 指定参照 forma 仓库，默认 `../../forma` |

`tools/forma_invariants.zig` 是命令行工具 `forma-invariants`：读取用例 JSON，按 Forma-Pipe 的参数规则生成基本体，输出每个用例的网格检查结果 JSON。

## 网格检查字段

| 字段 | 含义 |
|---|---|
| `watertight` | 没有开放边、没有非流形边、环绕方向一致 |
| `non_manifold_edges` / `boundary_edges` | 被 3 个以上面共用的边 / 只属于一个面的边 |
| `genus` | 亏格，等于贯穿孔数（水密时有效） |
| `volume` / `surface_area` | 体积（立方米）/ 表面积 |
| `bbox_min` / `bbox_max` / `size` | 包围盒 |
| `tags` | 每个标签被多少个面使用 |

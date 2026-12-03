# forma：无头 3D 建模引擎

给 AI agent 用的无头 3D 建模包。当前可执行 Forma-Pipe 脚本、生成基本体、检查网格和管理场景。
在其他 Zig 0.17.1 项目使用时，可按 `zigui/tools/build_forma.zig` 注册所需模块。

## 分层

| 包 | 模块名 | 内容 | 依赖 | 状态 |
|---|---|---|---|---|
| `mesh` | `zigui_forma_mesh` | 向量、包围盒、多边形网格、三角化、网格检查（水密、亏格、体积、包围盒） | `std` | 已完成 |
| `modeling` | `zigui_forma_modeling` | 六种基本体、按包围盒对齐与放置 | mesh | 已完成 |
| `modeling` | 同上 | 布尔、倒角、抽壳、阵列等操作 | mesh | 待做 |
| `formats` | `zigui_forma_formats` | glb、stl、obj、3mf、step 导出 | mesh | 待做 |
| `render` | `zigui_forma_render` | 不用 GPU 的 4 视图 PNG 预览 | mesh | 待做 |
| `scene` | `zigui_forma_scene` | 零件、检查点、撤销、严格校验与观测 | mesh | 已完成 |
| `lang` | `zigui_forma_lang` | Forma-Pipe 解析和执行 | mesh、modeling、scene | 已支持当前建模指令 |
| agent 入口 | — | CLI、MCP 与 WASM 接口 | lang、scene 等 | 待做 |

上层只能依赖下层，依赖关系由构建脚本的模块 imports 强制。

## 坐标与单位

Z 轴向上，单位米。基本体中心在原点，外法线朝外，每个面带语义标签
（box 的 top/bottom/front/back/left/right，柱体的 side/top/bottom，管子的 bore 等）。

## 命令

在 zigui 根目录执行：

| 命令 | 作用 |
|---|---|
| `zig build test-forma` | 检查网格、建模、场景和语言层 |
| `zig build forma-compare` | 对比基本体不变量、脚本输出和事务结果；需要 Node.js，可通过 `-Dforma-ref=<目录>` 指定参照引擎，默认 `../../forma` |
| `zig build forma-cases -- scripts pkg/forma/tests/script_cases.json` | 执行脚本用例，输出每步的结果或诊断 JSON；无需参照引擎 |

## Forma-Pipe 支持范围

- 支持赋值、变量引用、注释、跨行管道、算术、数学函数、元组、列表与关键字参数。
- 支持 `box`、`cyl`、`cone`、`sphere`、`torus`、`pipe`，以及 `rot=`、`at=`、`z0=`。多点 `at=` 目前只接受无需布尔并集的放置。
- 支持 `move`、`rot`、`scale`、`align`、`align_z0`、`on`、`mat` 和 `color`。材质已存入网格，尚无导出入口。
- `zigui_forma_lang.eval` 执行脚本并返回观测。失败不会提交零件、检查点或撤销历史；已知但尚无实现的命令返回 `Unsupported`。

布尔、倒角、抽壳、截面查询、导出和 MCP 不在本阶段。现有 `.omp` 配置不变。

## 网格检查字段

| 字段 | 含义 |
|---|---|
| `watertight` | 没有开放边、没有非流形边、环绕方向一致 |
| `non_manifold_edges` / `boundary_edges` | 被 3 个以上面共用的边 / 只属于一个面的边 |
| `genus` | 亏格，等于贯穿孔数（水密时有效） |
| `volume` / `surface_area` | 体积（立方米）/ 表面积 |
| `bbox_min` / `bbox_max` / `size` | 包围盒 |
| `tags` | 每个标签被多少个面使用 |

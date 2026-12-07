# forma：无头 3D 建模引擎

给 AI agent 用的无头 3D 建模包。可执行 Forma-Pipe 和 Forma-DSL（Compact）脚本、检查网格、管理场景和导出模型。
在其他 Zig 0.17.1 项目使用时，可按 `zigui/tools/build_forma.zig` 注册所需模块。

## 分层

| 包 | 模块名 | 内容 | 依赖 | 状态 |
|---|---|---|---|---|
| `mesh` | `zigui_forma_mesh` | 网格、三角化、网格检查、截面与间隙查询 | `std` | 已实现 |
| `modeling` | `zigui_forma_modeling` | 基本体、曲线、扫掠、放样、布尔、倒角、抽壳、阵列、网格变形和减面 | mesh | 已接入语言层 |
| `formats` | `zigui_forma_formats` | GLB、STL、OBJ 导入与导出；3MF、STEP 导出 | mesh | 已实现 |
| `render` | `zigui_forma_render` | CPU 四视图 PNG、带尺寸的 SVG | mesh | 已完成 |
| `scene` | `zigui_forma_scene` | 零件、检查点、撤销、严格校验与观测 | mesh | 已完成 |
| `lang` | `zigui_forma_lang` | Forma-Pipe 和 Forma-DSL 解析与事务执行 | mesh、modeling、scene | 已实现 |
| agent 入口 | `forma` / `forma-server` | CLI、stdio MCP、独立 WASM、HTTP 服务 | lang、scene、formats、render | 已实现 |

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
| `zig build install-forma -Doptimize=ReleaseSafe` | 安装独立命令到 `zig-out/bin`，不打包桌面应用 |
| `zig build test-forma-native` | 用 Node.js 验证 CLI 和 MCP 的网格与场景导出 |
| `zig build install-forma-wasm` | 在 `zig-out/bin` 安装 `forma-wasm.wasm` 和 Node.js 适配器 `forma.mjs` |
| `zig build test-forma-wasm` | 用 Node.js 检查 WASM 会话 API |
| `zig build install-forma-server -Doptimize=ReleaseSafe` | 安装 HTTP 服务；支持 `GET /health`、`GET /spec`、`POST /v1/eval` 和 `POST /v1/process` |

例如新建 `demo.forma`，写入 `sleeve = pipe(0.05, 0.03, 0.02, segs=48)`，然后运行：

```powershell
zig build forma -- eval demo.forma --out demo.glb --render demo.png --draw demo.svg
```

也可直接运行安装后的 `forma.exe`。`--out` 根据扩展名选择格式；`--size` 设置 PNG 边长
（128–2048，默认 512）。`--part NAME` 选择零件；不指定时取最后修改且仍在场景中的零件，没有这样的零件时拼接其余零件。`--scene --out scene.glb` 则把各零件导出为独立节点。
输出目录须已存在，命令不会覆盖同名文件；每个输出单独安装，不保证多个文件一起提交。

- GLB 为 Y-up、米，含法线、UV 和 PBR 材质。OBJ 支持平滑法线和已有 UV。STL、OBJ 保持 Z-up；格式不记录单位，导入时按米解释。
- 3MF 和 STEP 记录米单位。STEP 接受单个闭合、朝外的平面分片壳（可有通孔），不接受分离壳体或独立内腔壳，也不拟合圆柱面或 NURBS。
- PNG 和 SVG 都有正、右、顶和等轴测四个视图。SVG 标注外形尺寸，不代替加工图纸。
- `.blend` 由原生 CLI / MCP 调用 Blender 后台导出。可用 `FORMA_BLENDER`（兼容 `BLENDER_BIN`）指定可执行文件，或将 Blender 加入 `PATH`。

## OMP 接入

运行 `zig build install-forma -Doptimize=ReleaseSafe` 后，在使用端项目的 `.omp/mcp.json` 中将 `forma` 的 `command` 设为安装后可执行文件的绝对路径，`type` 设为 `stdio`，`args` 设为 `["mcp"]`。在 OMP 中运行 `/mcp reload`，然后用 `/mcp test forma` 检查连接。

`eval` 执行建模脚本（默认严格检查，脚本失败时整段回滚）；传 `dialect: "compact"` 切换方言。`inspect` 检查场景，传 `topic` 可查询语法；`tx` 管理检查点、回滚、撤销和重置；`export` 写模型或预览。场景保存在服务进程内，重启前请另存脚本。相对导出路径以服务工作目录为准；父目录须已存在，不覆盖文件。用 `part` 指定零件，或以 `scene: true` 导出多节点 GLB。

## Forma-Pipe 支持范围

- 支持赋值、变量引用、注释、跨行管道、算术、数学函数、元组、列表与关键字参数。
- 支持 `box`、`cyl`、`cone`、`sphere`、`torus`、`pipe`，以及 `rot=`、`at=`、`z0=`。多点放置会合并相交实例。
- 支持 `move`、`rot`、`scale`、`align`、`align_z0`、`on`、`mat` 和 `color`。
- `zigui_forma_lang.eval` 执行脚本并返回观测。失败不会提交零件、检查点或撤销历史。

- `add(other)` / `cut(other)` / `intersect(other)` 为并集、差集、交集；`at=` 可以指定一个或多个刀具平移位置。布尔运算拒绝无法生成合格实体的几何输入。
- `bevel(vertical, 0.2, segs=3)` 给闭合的平面分片网格倒角。可选 `horizontal`、`top_rim`、`bottom_rim`、`outer_rim`、`sharp`、`all`，也可用 `"dihedral>45"` 指定角度。`segs` 范围为 1–8；复杂交汇或过宽的倒角可能因自交被拒绝。
- `shell(0.15, open_top=true)` 向内抽壳。凸实体按面法向偏置；凹实体按顶点法向近似偏置，若内壁交叠或塌陷则报错。开启时去掉最高的水平顶面，关闭时保留封闭内腔。
- `array(3, step=(2,0,0))` 与 `radial(4, r=3, axis=z)` 支持 `union=false` 保留互相分离的实例；默认合并相交实例。单次最多 256 个实例。严格模式不接受重叠的独立壳。

- `section(part, z)` 返回水平截面面积并报告闭环数、周长和 XY 包围盒；`clearance(a,b)` 返回最小距离并报告最近点，接触或相交时返回零并报告轴向包围盒间隙。
- `thread(r_minor,r_major,pitch,turns)` 生成分片外螺纹；`loft([(z,[(x,y),...]),...],segs=24)` 在不同高度的闭合轮廓之间生成实体。
- `load("mesh.glb")` / `load("mesh.obj")` / `load("mesh.stl")` 从 CLI / MCP 的工作目录读取已有网格；GLB 默认 Y-up，OBJ / STL 默认 Z-up，可指定 `yup=`。严格执行仍要求导入网格为合格实体。
- `bezier`、`nurbs` 可为 `tube`、`sweep` 和曲线变形生成路径；`extrude2d` 支持带孔轮廓，`text3d` 生成分片立体文字。
- 网格编辑包括 `extrude`、`inset`、`subsurf`、`solidify`、`deform`、`bisect`、`remesh`、`decimate`、`smooth`、`flat` 和 `unwrap`。可用 `forma spec <主题>` 或 MCP `inspect(topic=...)` 查询 `deform`、`curves`、`uv`、`remesh`、`scene` 的参数。

WASM 支持两种方言、不读取本地文件、也不能调用 Blender，导出返回内存字节。HTTP 服务使用每请求独立场景；`load` 只读取请求上传的资产，不能读取主机文件。

## 网格检查字段

| 字段 | 含义 |
|---|---|
| `watertight` | 没有开放边、没有非流形边、环绕方向一致 |
| `non_manifold_edges` / `boundary_edges` | 被 3 个以上面共用的边 / 只属于一个面的边 |
| `genus` | 亏格，等于贯穿孔数（水密时有效） |
| `volume` / `surface_area` | 体积（立方米）/ 表面积 |
| `bbox_min` / `bbox_max` / `size` | 包围盒 |
| `tags` | 每个标签被多少个面使用 |

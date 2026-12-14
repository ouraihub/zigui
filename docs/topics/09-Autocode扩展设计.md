# Autocode 扩展设计

> 设计与交付状态分开。已交付项及剩余门槛见[实施任务列表](../tasks/04-实施任务列表.md#扩展ext)。

## 1. 目标与边界

用户和第三方不改 Autocode 源码，就能用本地扩展包增加主题、图标主题、语言、代码片段、语言服务器（LSP）和调试适配器（DAP）。

- **归属**：扩展宿主放 `app/autocode/extensions/`，各项贡献交给对应消费者。`pkg/wasm` 解释核心 WASM，不依赖产品协议；`zigui_ui` 不依赖扩展系统。
- **兼容目标**：读取 Zed/Autocode `extension.toml` schema 1 的**子集**，数据文件（主题 JSON、图标主题 JSON、`config.toml`、`.scm` 查询、片段 JSON）尽量原样复用。兼容以真实包验收为准；能解析清单不等于能运行包。
- **不做**：原样安装 Zed 市场的 WASM、WIT 组件模型、WASI、DLL 插件、从包内加载 grammar 二进制或默认联网下载。代码类扩展用 Zig 与 Autocode SDK 按功能重写；在线分发归 EXT09。
- **数据隔离**：只读写 Zig 版自己的配置目录，不扫描或修改 Rust Autocode/Zed 的正式扩展目录。测试一律使用隔离目录和受控工作区。

## 2. 参考来源

参考根：`E:/workspace/autocode-dev/autocode/crates/`（只读）。行号会变，按符号定位。

| 主题 | Rust 入口 | 本文采用的结论 |
|---|---|---|
| 清单 | `extension/src/extension_manifest.rs::ExtensionManifest`、`provides` | 字段与分类推导照搬；Rust 静默忽略未知键，Zig 版拒绝 |
| 宿主生命周期 | `extension_host/src/extension_host.rs::ExtensionStore`、`extensions_updated`、`add_extension_to_index` | 加载/卸载顺序照搬；Rust 无回滚、无内容校验、片段无法注销，Zig 版补齐 |
| 授权 | `extension/src/capabilities.rs`、`extension_host/src/capability_granter.rs` | Rust 默认全通配授权；Zig 版拒绝包内 `capabilities`，改为用户逐项授权 |
| 打包校验 | `extension_cli/src/main.rs`、`extension/src/extension_builder.rs` | 不做打包器；导入时执行同类内容校验 |
| 扩展页 | `extensions_ui/src/extensions_ui.rs::ExtensionsPage`、`components/extension_card.rs` | 布局、分类和入口动作照搬；数据改为纯本地，增加启用/停用 |
| 主题 | `theme_extension/src/theme_extension.rs`、`theme/src/registry.rs` | EXT01 已实现 |
| 图标主题 | `theme/src/icon_theme_schema.rs`、`file_icons/src/file_icons.rs::get_icon` | schema 与六步匹配照搬；Rust 不校验资源路径，Zig 版导入时校验 |
| 语言 | `language_core/src/language_config.rs::LanguageConfig`、`language_core/src/queries.rs`、`language/src/available_languages.rs::find_for_file` | 匹配算法照搬；grammar 只用随程序构建的内置版本 |
| 片段 | `snippet_provider/src/format.rs`、`snippet/src/snippet.rs::Snippet::parse`、`editor/src/completions.rs` | 格式与 tabstop 语法照搬；注册表支持按来源移除 |
| LSP | `language_extension/src/extension_lsp_adapter.rs` | 启动命令由 WASM 回调改为声明式加用户授权 |
| DAP | `debug_adapter_extension/src/extension_dap_adapter.rs` | 同上；locator 不做，留给 EXT10 |

真实样例包：[`zed-extensions/zig`](https://github.com/zed-extensions/zig) v0.4.2（commit `996432e`，Apache-2.0）和 EXT01 已用的 Catppuccin 主题包。逐文件对照见 §10。

## 3. 扩展分层

| 层 | 用户提供 | 能做什么 | 状态 |
|---|---|---|---|
| L1 声明式包 | `extension.toml`、JSON、TOML、`.scm` | 主题、图标主题、语言、片段，以及用 argv 声明的 LSP/DAP | 正式公开接口，EXT01–EXT08 |
| L2 WASM 扩展 | Zig 源码编为 freestanding 核心 WASM，遵守 Autocode ABI | L1 无法表达的回调 | EXT10 |
| Zed WASM 二进制 | 已发布的 Rust/WIT 组件 | 不直接运行；按功能移植 | 不在复刻范围 |

- 选择 L1 的依据：Zig 扩展 v0.4.2 中，除调试定位外的内容都可以声明（§10）。数据文件不执行代码，导入时可完整校验，停用和回退可预测。
- L2 借鉴 Zed 的版本化接口与显式能力边界；不移植 wasmtime。纯 Zig 解释器不启用 JIT、WASI 或通用进程接口。外部 LSP / DAP 仍走 `pkg/proc` 和 §6 授权。
- 原生 DLL 插件不做：崩溃会带走宿主，ABI 难以稳定，也没有信任边界。

## 4. 包格式（L1，schema 1）

### 4.1 目录

```
<包根>/
  extension.toml            必需；目录名不要求等于 id，导入后按 id 存放
  LICENSE 或 LICENSE.md     必需；原文保存，扩展页可查看
  themes/*.json             主题（EXT01）
  icon_themes/*.json        图标主题（EXT02），资源文件放 icons/ 或清单引用的包内路径
  languages/<目录>/          语言（EXT03）：config.toml 与 *.scm
  snippets/*.json 或 snippets.json   片段（EXT08）
  debug_adapter_schemas/<名>.json    DAP 配置 schema（EXT05）
```

只读取清单声明的路径，不按目录自动发现贡献（Rust 会扫描 `themes/`、`icon_themes/`、`languages/`，Zig 版不这样做，避免隐式生效）。为兼容未写数组的 Zed 包，导入报告可以列出「目录中有但清单未声明」的文件，由作者补清单，不自动启用。

### 4.2 `extension.toml` 字段

| 字段 | 要求 | 说明 |
|---|---|---|
| `id` | 必填 | `[a-z0-9][a-z0-9-]{0,63}`；作为目录名和登记键 |
| `name`、`version` | 必填 | `version` 是 semver 字符串，升级时比较 |
| `schema_version` | 必填，值为 `1` | 缺失、`0`、`>1` 或旧 `extension.json` 一律拒绝 |
| `description`、`authors`、`repository` | 可选 | 扩展页显示；`repository` 只显示，不访问 |
| `themes`、`icon_themes` | 字符串数组 | 包内 JSON 路径 |
| `languages` | 字符串数组 | 包内语言目录 |
| `snippets` | 字符串或数组 | 包内 JSON 路径 |
| `[language_servers.<id>]` | 见 §7.5 | 名称、语言和声明式启动参数 |
| `[debug_adapters.<id>]` | 见 §7.6 | 名称、启动参数和 schema |
| `[grammars.<名>]` | 只允许不带 `repository` 的引用 | 用于声明「本包依赖内置 grammar」；带仓库地址即拒绝 |

当前 EXT01 解析器只接受单行标量和字符串数组。EXT06 换成完整 TOML 子集解析：表、内联表、表数组、字符串/整数/布尔/数组，拒绝日期时间和多行字面量外的其他扩展语法。解析器放在扩展模块内，不进入公共包，除非出现第二个真实消费者。

### 4.3 首版拒绝

整包拒绝并在导入报告中说明原因：`lib`、`extension.wasm`、`Cargo.toml`、带 `repository`/`rev`/`commit` 的 `grammars`、`grammars/*.wasm`、`capabilities`、`language_model_providers`、`debug_locators`、`slash_commands`、`context_servers`、`indexed_docs_providers`、`agent_servers`、任何未知键。

当前安装器仍拒绝包内代码；未来只有显式声明且通过 EXT10 验收的 Autocode 模块才允许启用，不凭文件后缀隐式加载。

拒绝而不是忽略，是为了让用户知道某项贡献不会生效。Zed 生态的混合包（如 Zig 扩展）不能整包导入：用户可以把其中的数据文件另存为纯数据包（§10 给出改写方法）。是否提供「只导入数据部分」的显式选项留到 EXT07 之后按需求决定，不做隐式剥离。

### 4.4 资源限制与路径规则

- 每包最多 256 个非 SVG 文件，其中图标主题 JSON 最多 16 份（每份 2 MiB）；普通主题 JSON 上限 1 MiB，许可证 64 KiB。图标资源最多 8,192 个、每个 256 KiB，整包仍为 16 MiB；最多安装 64 个包。数值集中于 `extensions/limits.zig`。
- 路径一律相对包根，使用 `/`。拒绝绝对路径、盘符、`..` 越出包根、空段、NUL、符号链接、硬链接、重解析点和设备文件。导入只复制清单引用的普通文件和许可证，不复制其他内容。
- 所有文本必须是 UTF-8。JSON 允许注释和尾逗号（与 Zed 一致），重复键报错。

## 5. 宿主：目录、登记与生命周期

### 5.1 模块

`app/autocode/extensions/`（构建模块 `autocode_extensions`）拥有包读取、校验、登记和启停；不依赖 `shell/` 或 `settings/`。EXT06 已实现的公开入口：

- `registry.snapshot(arena, io, config)`：只读。返回每个登记包的 `Entry` 与已加载的 `Package`（停用为空；副本摘要不符时为空并带 `failure` 错误名）。消费者借用 arena，不持有包目录句柄。
- `registry.change(gpa, io, config, Action, Check)`：`install{path, replace, dev}`、`reinstall(id)`、`enable`、`disable`、`uninstall`。`Check` 由使用方提供，对变更后的启用包集合做内容校验（目前是 `settings.extension_themes.check`，拒绝主题冲突和坏 JSON）。CLI 与将来的扩展页调用同一函数，失败返回精确错误集。
- `authorize` 与可本地化的 `Report` 随 EXT04/EXT07 的真实消费者加入。

文件划分：`toml.zig`（TOML 子集）、`manifest.zig`、`package.zig`（读包与摘要）、`index.zig`、`store.zig`（暂存、备份、恢复）、`legacy.zig`（EXT01 登记）、`registry.zig`、`limits.zig`。EXT01 的 `settings/theme_package.zig`、`theme_registry.zig` 与 `theme_cli.zig` 已删除；发布物改为 `autocode-extensions.exe`，旧子命令保持可用。

### 5.2 磁盘布局

```
<config-dir>/extensions/
  index.json             登记快照（原子替换）
  index.lock             管理命令的独占锁
  installed/<id>/        已校验的包副本，只含清单引用的文件和许可证
  staging/<随机名>/       导入中的临时副本；下一次管理命令前删除
  backup/<id>/           仅在替换或卸载期间存在
```

`<config-dir>` 默认为 EXE 同级的 `data/`，不依赖启动时的工作目录，不与 Rust 版共享。显式 `--config-dir` 覆盖默认值且目录须已存在。旧 `.autocode-theme-packs.json`：启动时若无 `index.json` 就只读它；第一次管理命令把它转换为 `installed/<id>/`（生成的清单加 `themes/theme-N.json`）并发布 `index.json`，成功后才删除旧文件和旧锁。

### 5.3 `index.json`

```json
{
  "index_version": 1,
  "extensions": [{
    "id": "catppuccin", "name": "Catppuccin", "version": "0.2.12",
    "enabled": true, "dev": false,
    "source": "D:\\packs\\catppuccin",
    "sha256": "<installed 副本各文件路径、长度与内容的 SHA-256>",
    "installed_at": 1795780800,
    "provides": ["themes"]
  }]
}
```

- `dev = true` 表示「开发扩展」：`reinstall <id>` 从记录的 `source` 重新读取、校验并替换副本。不使用符号链接（Windows 上需要额外权限，且源目录变动会绕过校验）。
- 启动时逐包重新读取 `installed/<id>/` 并核对 `sha256`；不符的包标为失败，不影响其他包。贡献名称摘要（`contributions`）和授权（`grants`）在 EXT07、EXT04 需要时加入，`index_version` 届时升为 2。

### 5.4 导入与替换

1. 取 `index.lock`；同一配置目录的第二个管理命令立即报 `Busy`，不排队、不静默丢弃（Rust 会丢弃）。
2. 按 §4 读取源目录，只把引用文件复制到 `staging/<随机名>/`，在副本上完整校验：清单、路径、大小、各贡献的内容校验（§7 各节的「导入校验」）、与已安装包的冲突。
3. 同 id 已安装时报 `AlreadyInstalled`，除非显式 `--replace`（扩展页为「替换为此版本」确认），版本相同也可替换。先用 `Check` 校验变更后的启用包集合，再把副本写入 `staging/`、读回核对摘要；然后把 `installed/<id>` 改名到 `backup/<id>`、把副本改名为 `installed/<id>`，最后发布索引。发布失败则恢复备份，成功后删除备份。
4. 运行中的窗口不受影响，变更在下次启动生效（§5.6）。

卸载：先把 `installed/<id>` 改名到 `backup/<id>`，发布索引，再删备份。每次管理命令在取锁后先执行恢复：删除 `staging/`，按已发布索引恢复或丢弃 `backup/`，删除索引中没有的 `installed/` 目录，因此中途崩溃不会留下与索引不一致的副本。

### 5.5 启动激活顺序

读取 `index.json`，对每个 `enabled` 包重新解析 `installed/<id>/`，再按以下顺序注册到各消费者：

1. 语言（只引用内置 grammar）
2. 主题
3. 图标主题
4. 片段
5. LSP 定义（只登记，打开匹配文件时才启动）
6. DAP 定义（只登记，显式启动调试时才运行）

每个包独立成败：任一贡献校验失败，该包整体标为 `failed`，其余包继续。停用和卸载的效果等于「下次启动时不注册」，对应顺序是上表倒序，进程类贡献先停进程并等待回收。

冲突规则：内置贡献优先；两个启用的包提供同名主题、图标主题、语言、LSP 或 DAP 时，后导入的包在导入时就被拒绝（`Conflict`，报告冲突的包 id 和名称）。启动时若因手工改动出现冲突，按 id 字典序保留第一个，其余标为 `shadowed` 并在扩展页显示。片段不判冲突，同前缀全部列出。

当前主题或图标主题失效时回退到内置默认值，并保留用户设置原值；扩展恢复后自动生效。不改写 `settings.json`。

### 5.6 热重载

工作台与扩展 CLI 共用事务入口：在登记锁内按候选启用包构建配置快照并编译查询；成功后才发布登记。工作台接收已准备好的快照，在帧外替换旧快照并更新当前预览，不重建窗口。准备失败保留原登记、包副本和当前快照。当前不监视目录或 CLI 外部改动。

## 6. 信任与授权

- **数据贡献**（主题、图标主题、语言、片段、DAP schema）不执行代码，校验通过即可启用。
- **本机进程**（LSP / DAP）必须逐项授权。清单与 WASM 回调只提供候选命令，不授权或启动程序。宿主不执行包内的本机二进制。授权记录：`{kind, name, program, args, sha256, decision, at}`。
- 首次需要启动时（打开匹配文件或点击启动调试），宿主暂停该服务并显示授权提示：扩展名、服务名、将运行的绝对路径和参数。选择「允许」后写入 `grants`；「拒绝」记住并不再提示，可在扩展页撤销。程序路径或哈希变化时视为新程序，重新询问。
- 子进程直接传 argv，不经 shell；环境变量只传清单声明和用户设置的键，加上 `PATH`、`SystemRoot`、`TEMP` 等最小集合，不继承模型服务密钥等应用凭据。工作目录为工作区根。关闭工作区、停用扩展或退出时停止并回收进程树。
- 包里的 `capabilities` 段拒绝（§4.3）。Rust 默认授予全部能力，Zig 版没有默认授权。
- 不把进程隔离称为沙箱。扩展页和文档对可执行贡献统一提示「将以当前用户身份运行本机程序」。

## 7. 各类贡献

每节给出格式、首个真实消费者、导入校验和首版拒绝项。注册表接口统一为 `add(extension_id, 贡献)` 与 `removeExtension(extension_id)`，内置贡献的 `extension_id` 为空且不可移除。

### 7.1 主题（EXT01，已实施）

格式与行为见[工作台设计 §11.4](06-Autocode工作台设计与交接.md#114-ext01-离线闭环)。EXT06 迁移后不改变用户可见行为。

### 7.2 图标主题（EXT02）

- **格式**：Zed `IconThemeFamilyContent`：`{name, author, themes:[{name, appearance, directory_icons{collapsed,expanded}, named_directory_icons{目录名:{collapsed,expanded}}, chevron_icons{collapsed,expanded}, file_stems{文件名:键}, file_suffixes{后缀:键}, file_icons{键:{path}}}]}`。`path` 相对包根。
- 未显式声明 `icon_themes` 时扫描 `icon_themes/*.json`。接受 Zed 的 `./` 包相对 SVG 路径和空值箭头配置；裸 `icons/` 保留原有的回退约定。读取真实文件前仍检查相对路径并禁止跟链。
- **匹配**（照搬 `file_icons.rs::get_icon`，每步先查 `file_stems` 再查 `file_suffixes`）：完整文件名 → 逐次去掉第一个点前的部分（`a.module.js` 试 `module.js`、`js`）→ 多段扩展名 → 隐藏文件名去点（`.zshrc` 试 `zshrc`）→ 普通扩展名 → `default` 键。文件夹：`named_directory_icons` → 通用 `directory_icons`。
- **合并与回退**：Zig 版随系统选择随包 `Symbols Light`／`Symbols Dark`，未选扩展主题时直接使用它。扩展主题缺项或 SVG 无法绘制时回退 Symbols，再回退通用字形。Rust 版另用 `autocode Classic` 作为主题间回退；Zig 对齐逐层回退行为，不复制 Classic 的资源。
- **资源**：首版只接受 SVG，由 EXT02 在 `pkg/ui` 补 SVG 子集渲染（路径、基本形状、填充、描边、变换；不支持脚本、外部引用、`<image>`、`<foreignObject>`、滤镜），并以 `currentColor` 跟随主题。PNG 不接受，避免 HiDPI 模糊和额外解码路径。SVG 渲染是公共能力，项目树是首个消费者。
- **消费者**：项目树、当前文件标签、快速打开和项目全文搜索共用图标提供器。安装或导入图标包后打开仅列该包变体的选择器；方向键和搜索预览，Esc 恢复原选择，确认才写入 `settings.json`。菜单可重新打开选择器，设置页可恢复随系统默认。
- **导入校验**：校验引用键和资源路径；缺失资源拒绝整个包，某个变体的资源全不可渲染时也拒绝。个别超出 SVG 渲染子集的资源走逐层回退。
- **验收**：在隔离配置中验证真包安装、导入、预览、取消及确认重载；验证停用与卸载恢复 Symbols、重新启用恢复扩展图标、随包资源缺失时使用通用字形。项目树展开状态不得被主题切换重置；越界路径和外部引用必须拒绝。

### 7.3 语言（EXT03）

- **当前格式**：清单 `languages` 显式列出 `languages/<目录>/config.toml`；支持 `name`、`grammar`、`path_suffixes`。同目录可提供 `highlights.scm`；没有查询的旧包仍可识别文件，但按纯文本显示。
- **语法与匹配**：只接受随程序静态链接的 grammar（当前为 Zig）。注册表按不区分 ASCII 大小写、最长的文件名后缀匹配；同名语言冲突拒绝，等长后缀保持登记顺序。
- **查询**：安装前编译；支持 `#eq?`、`#match?`、`#any-of?`、`#set! priority`，未知形式报错。有界执行，失败不交付部分高亮。语言注册表拥有编译后的查询，预览只消费已计算的 UTF-8 区间和作用域。
- **配色**：预览读取当前主题 `style.syntax.<scope>.color`，先匹配完整作用域，再逐段回退到父作用域。同一作用域按主题专属覆盖、全局覆盖、主题定义取色；都缺失时回退到内置浅色或深色语法色，最终使用正文色。只接入颜色，不解析字体样式或字重。
- **验收**：原版查询分别捕获函数声明和调用；独立包可用更具体的后缀改变高亮；坏查询不覆盖现有版本；停用后匹配回退。括号、缩进、大纲、其他查询和增量编辑仍待对应消费者。

### 7.4 片段（EXT08）

- **格式**：VS Code 片段 JSON 子集：顶层 `{片段名: {prefix, body, description}}`，三者可为字符串或字符串数组（数组按 `\n` 连接），无 `prefix` 时用片段名。文件名主干决定作用域：`snippets.json` 为全局，其他主干为语言作用域键（语言名小写，去掉 `/` 和 `\`）。
- **body 语法**（照搬 `snippet.rs::Snippet::parse`）：`$N`、`${N}`、`${N:默认}`（可嵌套）、`${N|a,b|}`、转义 `\$ \\ \}`；同号 tabstop 镜像编辑；`$0` 为终点，缺省时补在末尾。变量（`$TM_FILENAME`、`$CLIPBOARD` 等）和 transform 不支持：该条片段拒绝并报告，其余条目保留。
- **来源**：用户目录 `<config-dir>/snippets/*.json` 与扩展清单 `snippets`。项目级片段不做（Rust 版也未启用）。
- **注册表**：按「来源（用户文件路径或扩展 id）→ 片段列表」存放，支持整体移除，避免 Rust 版重载重复和卸载残留。同前缀片段全部列出，不去重。
- **消费者**：编辑器补全列表。前缀匹配规则照搬 `completions.rs::snippet_completions`（向前最多 128 字节、首字符相同、模糊匹配、最多 100 条），片段项排在 LSP 项之后，详情显示 description；确认后进入 tabstop 会话（Tab/Shift+Tab 移动，Esc 结束）。第二个消费者是命令面板「插入片段」。管理入口：设置菜单「代码片段」按作用域打开或新建用户文件。
- **用户文件重载**：用户目录的文件在保存后由编辑器通知重载；解析失败保留旧内容并显示错误位置（Rust 静默保留，Zig 版要提示）。扩展片段随 §5.6 生效。
- **验收**：全局与语言片段分别出现在补全中；tabstop、占位、选项和镜像编辑正确；含变量的条目被单独拒绝；停用扩展后其片段消失；坏 JSON 不清空已有片段。

### 7.5 语言服务器（EXT04）

```toml
[language_servers.zls]
name = "zls"
languages = ["Zig"]
command = "zls"                     # 程序名（在 PATH 中查找）或绝对路径；不得指向包内文件
args = []
env = {}                            # 只允许字符串值
language_ids = { "Zig" = "zig" }    # 可选，缺省为语言名小写
initialization_options = {}         # 可选，静态 JSON
settings_key = "zls"                # 用户设置 lsp.<key> 的键，缺省为表名
```

- **解析顺序**（对应 Zig 扩展 `language_server_binary` 的前两步）：用户设置 `lsp.<key>.binary.path`/`arguments` → 清单 `command` 在 `PATH` 中查找 → 失败则显示「未找到 zls」，给出设置路径的方法。不缓存、不下载。
- **配置**：`workspace/configuration` 返回用户设置 `lsp.<key>.settings`（对应 Zig 扩展 `language_server_workspace_configuration`）；`initialization_options` 由用户设置覆盖清单值。
- **生命周期**：打开首个匹配语言的文件时，按 §6 授权后启动；每个（工作区，服务）一个进程；关闭工作区或停用扩展时 `shutdown`/`exit`，超时后结束进程树。
- **前置**：EXT03 的语言注册表，P3 的 LSP 客户端（Content-Length 分帧、请求取消、迟到结果丢弃）。
- **首版不做**：动态初始化/工作区配置、schema 回调、跨服务器注入、自定义补全与符号标签、自动下载服务器。
- **验收**：受控 Zig 工作区中，本机 `zls` 经授权后完成 `initialize`、文档同步、诊断和跳转；拒绝授权则不启动且可在扩展页撤销；程序文件变化后重新询问；关闭工作区和停用扩展后无残留进程；取消请求后不采纳迟到结果。

### 7.6 调试适配器（EXT05）

```toml
[debug_adapters.lldb-dap]
name = "lldb-dap"
command = "lldb-dap"
args = []
env = {}
transport = "stdio"                 # 或 { tcp = { host = "127.0.0.1", port = 0 } }，port 0 表示由宿主分配并以 {port} 传入 args
schema_path = "debug_adapter_schemas/lldb-dap.json"
```

- **schema**：合法 JSON Schema；读取或解析失败则该适配器不注册（照搬 Rust），schema 用于调试配置文件的校验和补全。
- **请求类型**：读调试配置中的 `request`（`launch`/`attach`），不需要回调。
- **用户覆盖**：`dap.<name>.binary`、`args`、`env` 全部生效（Rust 版扩展适配器忽略 args/env，这里修正）。
- **消费者**：S03 调试面板，用户手写的调试配置指定适配器名后启动。
- **首版不做**：locator（由构建任务推导调试目标，见 EXT10）、场景格式转换、二进制下载。
- **验收**：与 S03 同一隔离样例：打开面板不启动；授权后显式 launch，断点命中、继续、停止并回收适配器和被调试进程；适配器缺失、启动失败、拒绝授权分别有可见反馈。attach 另行验收。

## 8. 扩展管理页（EXT07）

### 8.1 入口

- 动作 `open_extensions{category: ?Category, id: ?[]const u8}`（对应 Rust `Extensions{category_filter, id}`），默认键 `Ctrl+Shift+X`。顶部应用菜单与底部齿轮的管理菜单各加「扩展」项，走同一动作。
- 带分类打开的调用方：主题选择器底部「管理主题扩展…」(`themes`)、图标主题下拉旁的链接(`icon_themes`)、调试面板「调试适配器扩展…」(`debug_adapters`)。
- 页面是中央标签页（`center.zig` 新增 `.extensions`），已存在时复用并应用新的分类和定位，不重复打开。

### 8.2 布局

从上到下（参照用户截图与 `extensions_ui.rs::render`，去掉依赖市场的部分）：

1. 标题「扩展」，右侧按钮「导入扩展…」（对应 Rust 的「安装开发扩展」）。
2. 搜索框「搜索扩展…」按名称、ID、描述、作者做不区分 ASCII 大小写的子串匹配；右侧「全部 / 已安装 / 未安装」。随包目录与本地登记按 ID 合并，已安装记录优先，停用仍属于已安装。
3. 分类行：全部、主题、图标主题、语言、代码片段、语言服务器、调试适配器。只显示已实现贡献的分类，未实现的不出现；分类由 `provides` 推导，与 Rust 规则一致。
4. 卡片列表，按名称排序；失败和被遮蔽的包排在最前，便于发现。
5. 空状态：无任何扩展时说明「导入扩展…」的用法和包格式链接；有扩展但筛选无结果时显示「没有匹配的扩展」。

### 8.3 卡片

- 第一行：名称、版本、贡献标签（主题、语言…）、状态徽标；右侧主按钮。
- 第二行：描述，截断一行。
- 第三行：作者；右侧「仓库」链接（只复制或用系统浏览器打开，宿主不访问）和「⋯」菜单。
- 展开详情（点击卡片）：贡献清单（每个主题、语言、服务的名称）、许可证全文、源目录、导入时间、未支持字段与忽略文件列表、授权记录。

| 状态 | 徽标 | 主按钮 | 「⋯」菜单 |
|---|---|---|---|
| 已启用 | 无 | 停用 | 重新导入（仅开发扩展）、卸载、复制 id |
| 已停用 | 已停用 | 启用 | 卸载、复制 id |
| 失败 | 加载失败 | 查看原因 | 重新导入、卸载 |
| 被遮蔽 | 被 `<id>` 遮蔽 | 查看冲突 | 停用、卸载 |
| 需授权 | 需授权 | 授权… | 拒绝、卸载 |
| 已拒绝授权 | 已拒绝 | 重新询问 | 卸载 |

「贡献可用」与「已启用」分开表示：LSP 包已启用但未授权或 `PATH` 中找不到程序时，徽标显示原因，不显示为可用。

### 8.4 交互

- **导入扩展…**：系统文件夹选择框，宿主在帧外发布受管副本。配色包导入成功后打开只显示该包主题的选择器；图标包可从设置页选择。失败显示原因。
- **卸载**：二次确认。卸载后刷新主题目录，失效的当前主题回退，不改写用户配置。
- **键盘**：搜索框 → 筛选 → 分类 → 卡片列表依次 Tab；列表内上下键移动，Enter 展开详情，主按钮可用 Tab 到达；Esc 收起详情。焦点在操作后保持在同一卡片。
- **CLI 等价**：每个页面动作都有 `autocode-extensions` 子命令，写入同一 `index.json`；外部 CLI 变更在下次启动或页内操作刷新快照时读入。

### 8.5 不做（直到 EXT09）

下载量、在线搜索、在线下载／升级、版本选择器、按文件类型推荐扩展（`extension_suggest.rs`）、自动更新。随包扩展已可离线安装，不需要在线服务。

### 8.5a EXT07 首版实现状态

已实现：中央标签（`shell/extensions/extensions_page.zig` + `host/extensions/extension_host.zig`）、两处菜单入口、搜索与筛选、随包 Catppuccin 目录、帧外导入、启停、卸载二次确认、开发扩展重新导入。随包安装校验包摘要，随后与手动导入使用同一登记及主题预览流程。

尚未实现：`Ctrl+Shift+X`、带分类／ID 的入口参数、卡片详情、「⋯」菜单、失败报告逐文件列出、窗口获得焦点时重读索引。状态行中「被遮蔽」「需授权」「已拒绝授权」随真实来源加入。

### 8.6 验收

隔离配置目录中：导入 Catppuccin 后列表、筛选、分类和搜索正确；停用、启用、卸载与 CLI 结果一致并在重新加载后生效；坏包导入失败时显示具体文件与原因，已有登记不变；同一配置目录 CLI 持锁时页面报「忙」；窄窗（480 px）卡片不溢出；中英文切换不重置筛选；Tab 顺序、Esc 和关闭后焦点恢复符合公共 UI 基线；UIA 能读出卡片名称、状态和按钮。

## 9. WASM 扩展（L2，EXT10）

### 9.1 范围与发布

- 扩展作者用 Zig 0.17.1 编译 `wasm32-freestanding`、`-mcpu=mvp` 的核心模块。Autocode 自有 ABI，不兼容 Zed/WIT/WASI。纯数据贡献仍走 L1。
- 首个样例参考 `zed-extensions/zig` 的 zls 选择行为：用户配置优先，其次宿主给出的 `PATH` 查找结果；不下载、不启动。真正启动由 EXT04 授权；调试定位随 EXT05、S03 的消费者接入。
- 自有扩展市场逐包移植；纯数据按许可证复用，保留所需声明与来源版本。EXT09 负责可复现打包和索引摘要，不把未经验证的包标为兼容。

### 9.2 ABI v1

- 从宿主和 SDK 共用的版本与 DTO 开始。首个回调只接收已筛选的 zls 配置和查找结果，不提供任何宿主导入。请求 `{"configured_path":null,"discovered_path":null}`；有结果时返回 `{"path":"…"}`。
- 必需导出：`memory`、`autocode_abi_version() -> i32`、`autocode_buffer() -> i32`、`autocode_call(request_len: i32) -> i32`。宿主把 UTF-8 JSON 写到 `autocode_buffer` 给出的偏移，调用后从同一偏移读取；正数是响应长度，零是无结果，负数是请求失败。宿主每次重新获取内存切片，校验范围后解析，响应由宿主拥有。
- 每次用独立实例：模块最多 256 KiB，线性内存最多 16 页，缓冲区 4 KiB，ABI 调用合计 1,000,000 fuel。不允许 start、WASI、网络、文件、环境、进程或其他导入。陷阱或预算耗尽即销毁实例；fuel 不等于墙钟超时。
- 产品包将显式声明模块路径和 ABI 版本；导入只验证，不执行。目前仅运行构建生成的受信样例，不接入安装器或市场。

### 9.3 验收与开放门槛

- 运行时：用 Zig guest 验证宿主调用、死循环、陷阱与内存上限；再跑独立的选定规范用例。
- SDK：验证配置优先、只读查找回退与无结果；拒绝错误版本、签名、越界缓冲与非法输入输出。离线闭环不代替真实 LSP 启动验收。
- 第三方代码启用前须独立安全评审、模糊测试与资源及故障隔离验收；规范回归不是安全证明。

## 10. 对照样例：zed-extensions/zig v0.4.2

| 原文件 | Zed 中的作用 | Zig 版处理 | 对应任务 |
|---|---|---|---|
| `extension.toml` 基本字段 | 元数据 | 原样 | EXT06 |
| `[grammars.zig] repository, commit` | 打包时拉取并编译 WASM grammar | 使用静态链接的同版 Zig grammar，不加载包内二进制 | EXT03 |
| `languages/zig/config.toml` | 后缀 `.zig`／`.zon`、注释、括号、`debuggers` | 数据包只保留当前消费的语言名、grammar 与后缀 | EXT03 |
| `highlights.scm`、其他 `.scm` | 高亮、括号、缩进、大纲、嵌入语法 | 原样使用 `highlights.scm`；其他查询未激活 | EXT03 |
| `runnables.scm`、`tasks.json`、`textobjects.scm`、`debugger.scm` | 可运行项、任务、文本对象、调试变量 | 未支持，导入报告列出并忽略 | 任务/调试功能落地后另定 |
| `[language_servers.zls]` + `src/zig.rs::language_server_command` | 查用户设置 → `which zls` → 缓存 → GitHub 下载 | 补 `command = "zls"`；用户设置与 `PATH` 查找由宿主做；不下载 | EXT04 |
| `language_server_workspace_configuration` | 返回用户 `lsp.zls.settings` | 宿主按 `settings_key` 返回 | EXT04 |
| `[debug_locators.zig-locator]` + `dap_locator_create_scenario`/`run_dap_locator` | 把构建任务转为调试启动请求 | 有消费者后用 Zig SDK 按行为移植 | EXT10（EXT05、S03 后） |
| `Cargo.toml`、`src/zig.rs` | WASM 扩展本体 | 不直接安装；参考行为，用 Zig SDK 重写 | EXT10 |

已发布的纯数据适配包在 `examples/extensions/zig/`，包括清单、Apache-2.0 许可、语言定义和字节不变的上游 `highlights.scm`。zls 和调试契约另按 EXT04、EXT05 验收。

查询和任务中的 `$ZED_FILE` 等变量在支持任务时映射为 `$AUTOCODE_FILE`，同时接受 `$ZED_*` 别名，便于复用。

## 11. 在线分发（EXT09，最后）

只在 EXT07 本地页面稳定后开始，并单独验收。

- **来源**：可配置的索引 URL（默认无），用户显式添加。接口形状可参考 Rust 的 `GET /extensions`、`/extensions/{id}`、`/extensions/{id}/{version}/download`，但不默认连接 Zed 服务。
- **完整性**：索引条目必须带归档 sha256；下载后先校验摘要，再走 §5.4 的同一导入流程（Rust 只核对 Content-Length）。签名验证另立子项。
- **安全解包**：拒绝绝对路径、`..`、链接、设备文件条目；解包大小受 §4.4 限制。
- **版本**：显式选择版本安装；升级是「替换为此版本」，失败回滚；不做静默自动更新，最多提示「有新版本」。
- **界面**：复用随包目录已有的「未安装」筛选和安装入口，再增加远程来源状态、版本选择；离线时保留本地与随包目录。下载量仅在目录实际提供时显示。
- **验收**：本地 HTTP 测试服务器提供索引与归档；摘要不符、截断、越界条目、断网分别失败且已安装版本不变；升级失败回滚；不访问任何未配置的地址。

## 12. 任务与顺序

| 任务 | 内容 | 前置 | 首个消费者 |
|---|---|---|---|
| EXT01 | 离线主题包（已实施，待人工实窗） | S01 主题选择器 | 主题选择器 |
| EXT06 | 扩展宿主：`extensions/` 模块、TOML 子集、`index.json`、迁移、替换与回滚、`autocode-extensions` CLI | EXT01 | EXT01 的主题包（行为不变） |
| EXT07 | 扩展管理页 | EXT06 | 主题包的启停、卸载和导入 |
| EXT02 | 图标主题与 SVG 子集渲染 | EXT06；项目树 | 项目树 |
| EXT03 | 语言包 | EXT06；P2 grammar 与高亮 | 编辑器高亮 |
| EXT08 | 代码片段 | EXT03；编辑器补全与 tabstop 会话 | 补全列表 |
| EXT04 | 语言服务器 | EXT03；P3 LSP 客户端；§6 授权 | Zig 工作区 + `zls` |
| EXT05 | 调试适配器 | EXT06；DAP 客户端；S03 | 调试面板 |
| EXT09 | 在线分发 | EXT07 | 扩展页 |
| EXT10 | 核心 WASM、宿主 ABI、Zig SDK、按功能移植 | Zig 样例与规范回归；产品回调分别依赖 EXT04、EXT05/S03 | 离线 Zig 样例，之后 zls 与调试定位 |

EXT10 运行时与 SDK 可先离线验证，不阻塞 EXT03；产品回调随 EXT04、EXT05/S03 接入。EXT09 在本地管理及第三方安全门槛通过后开放分发。每项分别记录命令、结果与未验收项。

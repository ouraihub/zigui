const std = @import("std");
const mermaid = @import("autocode_diagram").mermaid;
const t = std.testing;

fn parse(arena: *std.heap.ArenaAllocator, source: []const u8) !mermaid.Graph {
    return mermaid.parse(arena.allocator(), source) orelse error.ExpectedFlowchart;
}

test "Agent Chat Markdown Mermaid package fan-out keeps forward references and new definitions" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const g = try parse(&arena,
        \\flowchart TB
        \\  app[app/autocode] --> components & ui & net & proc & db & text & markdown & syntax & lsp & term & vcs
        \\  components[pkg/components] --> ui
        \\  ui --> base
        \\  net --> base
        \\  proc --> base
        \\  db --> base
        \\  text --> base
        \\  syntax --> text
        \\  lsp --> proc
        \\  term --> proc
        \\  vcs --> proc
    );
    try t.expect(g.nodes.len == 13 and g.edges.len == 21);
    try t.expectEqualStrings("pkg/components", g.nodes[g.edges[0].to].label);
    try t.expect(g.edges[11].from == g.edges[0].to and g.edges[11].to == g.edges[1].to);
    try t.expectEqualStrings("proc", g.nodes[g.edges[20].to].label);
}

test "Agent Chat Markdown Mermaid UI decision keeps inline labels and the cycle target" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const g = try parse(&arena,
        \\flowchart LR
        \\  E[输入 / 唤醒 / 定时] --> B["build: view(state, ctx)<br/>立即模式建树"]
        \\  B --> L[layout<br/>两遍 flexbox]
        \\  L --> I{本次有交互<br/>改了状态?}
        \\  I -- 是, 最多 3 次 --> B
        \\  I -- 否 --> P[paint<br/>树 → Instance 数组]
        \\  P --> R[Renderer]
        \\  R --> G[D3D11]
        \\  R --> C[CPU 光栅<br/>Tester / 截图 / 回退]
    );
    try t.expect(g.direction == .LR and g.nodes.len == 8 and g.edges.len == 8);
    const retry = g.edges[3];
    try t.expect(retry.to == g.edges[0].to and g.nodes[retry.from].shape == .diamond);
    try t.expectEqualStrings("是, 最多 3 次", retry.label);
    try t.expectEqualStrings("build: view(state, ctx)\n立即模式建树", g.nodes[retry.to].label);
    try t.expectEqualStrings("本次有交互\n改了状态?", g.nodes[retry.from].label);
    try t.expectEqualStrings("否", g.edges[4].label);
}

test "Agent Chat Markdown Mermaid group titles, isolated members and cross-group edges" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const g = try parse(&arena,
        \\flowchart TB
        \\  Root["组合根 · main.zig<br/>装配实现、注入资源、管理生命周期"]
        \\  subgraph Frontend["前端 · 可替换"]
        \\    Shell["表现层 · shell/<br/>布局、导航、焦点、草稿与确认"]
        \\  end
        \\  Contract["用例契约 · 不依赖 UI<br/>命令、查询、只读快照、结构化结果"]
        \\  subgraph Backend["后端 · features/&lt;功能&gt;/"]
        \\    UseCases["应用用例<br/>编排业务流程、任务、取消与事务"]
        \\    Domain["领域<br/>业务状态与不变量"]
        \\    Ports["用例声明的端口<br/>存储、凭据、网络等能力契约"]
        \\    Adapters["基础设施适配<br/>JSON / SQLite、DPAPI、HTTP、外部进程"]
        \\    UseCases --> Domain
        \\    UseCases --> Ports
        \\    Adapters -->|实现| Ports
        \\  end
        \\  Root --> Shell
        \\  Root --> UseCases
        \\  Root --> Adapters
        \\  Shell -->|只消费契约| Contract
        \\  UseCases -->|实现| Contract
    );
    try t.expect(g.groups.len == 2 and g.nodes.len == 7 and g.edges.len == 8);
    try t.expectEqualStrings("后端 · features/<功能>/", g.groups[1]);
    try t.expect(g.nodes[g.edges[6].from].group == 0 and g.nodes[g.edges[7].from].group == 1);
    try t.expect(g.nodes[g.edges[6].to].group == null and g.edges[6].to == g.edges[7].to);
    try t.expectEqualStrings("只消费契约", g.edges[6].label);

    const packages = try parse(&arena,
        \\flowchart TB
        \\  subgraph Packages["pkg · 公共能力"]
        \\    L7["7 · 集成 SDK<br/>插件接口、ABI 与版本契约 · ext_sdk"]
        \\    L6["6 · 组合组件<br/>可嵌入的完整交互 · components/model_services_view"]
        \\    L5["5 · UI 基础与原子控件<br/>窗口、布局、输入、无障碍 · ui"]
        \\    L4["4 · 专用引擎<br/>SVG 渲染、WASM 执行、3D 建模 · svg / wasm / forma"]
        \\    L3["3 · 系统能力<br/>HTTP、进程、数据库 · net / proc / db"]
        \\    L2["2 · 数据与格式<br/>文本结构、解析与编码 · text / markdown / toml"]
        \\    L1["1 · 基础<br/>日志、取消与任务协调 · base"]
        \\    L6 -->|使用原子控件| L5
        \\    L5 -->|UI 使用 SVG| L4
        \\    L5 --> L1
        \\    L3 -->|net 使用取消等能力| L1
        \\  end
    );
    try t.expect(packages.nodes.len == 7 and packages.edges.len == 4);
    for (packages.nodes) |node| try t.expect(node.group == 0);
    try t.expectEqualStrings("pkg · 公共能力", packages.groups[0]);
    try t.expectEqualStrings("net 使用取消等能力", packages.edges[3].label);
}

test "Agent Chat Markdown Mermaid quoted punctuation, entities, directions and arrow styles" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const g = try parse(&arena, "%% ignored; bad syntax\r\ngraph TD;" ++
        "a-1([\"a]; %% &amp; b<br>c\"])<-->|\"x|y\"|b((B))-. retry .->c[(C)];" ++
        "c== ok ==>d(D)---中文; %% trailing\r\n中文-.-a-1===d");
    try t.expect(g.direction == .TB and g.edges.len == 6);
    try t.expectEqualStrings("a]; %% & b\nc", g.nodes[0].label);
    try t.expectEqualStrings("x|y", g.edges[0].label);
    try t.expect(g.nodes[0].shape == .stadium and g.nodes[1].shape == .circle);
    try t.expect(g.nodes[2].shape == .cylinder and g.nodes[3].shape == .rounded);
    try t.expect(g.edges[0].arrow and g.edges[0].back);
    try t.expect(g.edges[1].dashed and g.edges[1].arrow and !g.edges[1].back);
    try t.expectEqualStrings("retry", g.edges[1].label);
    try t.expect(g.edges[2].thick and g.edges[2].arrow and !g.edges[3].arrow);
    try t.expect(!g.edges[4].arrow and g.edges[4].dashed);
    try t.expect(!g.edges[5].arrow and g.edges[5].thick);

    const reverse = try parse(&arena, "flowchart RL;A[B]-.->B==>A{#quot;&#x4e2d;&#25991;#quot;}");
    try t.expect(reverse.direction == .RL and reverse.nodes[0].shape == .diamond);
    try t.expectEqualStrings("\"中文\"", reverse.nodes[0].label);

    const long = try parse(&arena, "graph TB;A---->B-..->C====D");
    try t.expect(long.edges[0].arrow and long.edges[1].arrow and long.edges[1].dashed);
    try t.expect(!long.edges[2].arrow and long.edges[2].thick);
}

test "Agent Chat Markdown Mermaid chains expand adjacent endpoint sets, never skip a stage" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const g = try parse(&arena, "graph BT; A & B -->|build| C & D --> E --> E");
    try t.expect(g.direction == .BT and g.edges.len == 7);
    for (g.edges[0..4], 0..) |edge, i| {
        try t.expect(edge.from == i / 2 and edge.to == 2 + i % 2);
        try t.expectEqualStrings("build", edge.label);
    }
    try t.expect(g.edges[4].from == 2 and g.edges[5].from == 3);
    try t.expect(g.edges[4].to == 4 and g.edges[5].to == 4 and g.edges[6].from == g.edges[6].to);
}

test "Agent Chat Markdown Mermaid falls back for partial, active and unsupported charts" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const cases = [_][]const u8{
        "sequenceDiagram\nA->>B: hello", "graph XY;A",                                                "graph TB;",                       "graph LR\nA -->",
        "graph TD; A-->B &",             "graph LR; A[\"bad]",                                        "graph LR;A((x)",                  "graph LR;A{ok]",
        "graph LR;A-->|missing B",       "graph LR;A -- label B",                                     "graph LR;A-->B junk",             "graph LR;A --x B --> C",
        "graph TB;A --o B --> C",        "graph LR;A-.>B",                                            "graph BT;A --> B;end",            "graph BT;subgraph S;A --> B",
        "graph TB;A;subgraph S;end",     "graph LR;subgraph S;subgraph T;A;end;end",                  "graph TB;subgraph S;A;end;S-->B", "graph TB; A-->B;click A callback",
        "graph LR;A;style A fill:red",   "graph LR;A:::hot",                                          "%%{init: {}}%%\ngraph TD;A",      "graph TB;A[<img src='a'>]",
        "graph TB;A[[subroutine]]",      "graph TD;A[&#0;]",                                          "graph TD;A[&#xD800;]",            "graph TD;A[\xff]",
        "graph TD;A\x00",                "graph TB; A&B&C&D&E&F&G&H&I&J&K&L-->M&N&O&P&Q&R&S&T&U&V&W",
    };
    for (cases) |source| try t.expect(mermaid.parse(arena.allocator(), source) == null);
}

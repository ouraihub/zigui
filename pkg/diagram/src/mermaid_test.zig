//! Compatibility cases adapted from zigui/app/autocode/shell/editor/markdown_mermaid_parse_test.zig.
const std = @import("std");
const mermaid = @import("root.zig").mermaid;
const t = std.testing;

fn parse(arena: *std.heap.ArenaAllocator, source: []const u8) !mermaid.Graph {
    return mermaid.parse(arena.allocator(), source) orelse error.ExpectedFlowchart;
}

test "forward references retain indices, groups and updated shapes across cycles" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const g = try parse(&arena,
        \\flowchart LR
        \\  A --> B
        \\  subgraph frontend[前端 &amp; UI]
        \\    B{本次有交互<br/>改了状态?}
        \\    C[单独声明]
        \\  end
        \\  subgraph backend[后端]
        \\    D[结果]
        \\  end
        \\  B -- 是, 最多 3 次 --> A
        \\  B -->|否| D
    );
    try t.expect(g.direction == .LR and g.nodes.len == 4 and g.edges.len == 3);
    try t.expectEqualStrings("前端 & UI", g.groups[0]);
    try t.expectEqualStrings("后端", g.groups[1]);
    try t.expect(g.nodes[0].group == null and g.nodes[2].group == 0);
    const decision = g.nodes[g.edges[0].to];
    try t.expect(decision.shape == .diamond and decision.group == 0);
    try t.expectEqualStrings("本次有交互\n改了状态?", decision.label);
    try t.expect(g.edges[1].from == g.edges[0].to and g.edges[1].to == g.edges[0].from);
    try t.expectEqualStrings("是, 最多 3 次", g.edges[1].label);
    try t.expect(g.nodes[g.edges[2].to].group == 1);
    try t.expectEqualStrings("否", g.edges[2].label);
}

test "quoted delimiters, entities, comments, directions and link styles" {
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

test "chains expand only adjacent endpoint sets in input order" {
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

test "partial, active, malformed and unsupported charts fail as a whole" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const cases = [_][]const u8{
        "sequenceDiagram\nA->>B: hello",
        "graph XY;A",
        "graph TB;",
        "graph LR\nA -->",
        "graph TD; A-->B &",
        "graph LR; A[\"bad]",
        "graph LR;A((x)",
        "graph LR;A{ok]",
        "graph LR;A-->|missing B",
        "graph LR;A -- label B",
        "graph LR;A-->B junk",
        "graph LR;A --x B --> C",
        "graph TB;A --o B --> C",
        "graph LR;A-.>B",
        "graph BT;A --> B;end",
        "graph BT;subgraph S;A --> B",
        "graph TB;A;subgraph S;end",
        "graph LR;subgraph S;subgraph T;A;end;end",
        "graph TB;subgraph S;A;end;S-->B",
        "graph TB; A-->B;click A callback",
        "graph LR;A;style A fill:red",
        "graph LR;A:::hot",
        "%%{init: {}}%%\ngraph TD;A",
        "graph TB;A[<img src='a'>]",
        "graph TB;A[[subroutine]]",
        "graph TD;A[&#0;]",
        "graph TD;A[&#xD800;]",
        "graph TD;A[&#x110000;]",
        "graph TD;A[&#x;]",
        "graph TD;A[\xff]",
        "graph TD;A\x00",
    };
    for (cases) |source| try t.expect(mermaid.parse(arena.allocator(), source) == null);
    const valid = try parse(&arena, "graph LR;A");
    try t.expectEqualStrings("A", valid.nodes[0].label);
}

test "source, node and expanded edge limits are inclusive; allocation failure gives no graph" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const header = "graph TB;A";
    var source: [32 * 1024 + 1]u8 = @splat(' ');
    @memcpy(source[0..header.len], header);
    const g = try parse(&arena, source[0 .. source.len - 1]);
    try t.expectEqualStrings("A", g.nodes[0].label);
    try t.expect(mermaid.parse(alloc, &source) == null);

    const chain = "graph TB;00-->01-->02-->03-->04-->05-->06-->07-->08-->09-->10-->11-->12-->13" ++
        "-->14-->15-->16-->17-->18-->19-->20-->21-->22-->23-->24-->25-->26-->27-->28-->29" ++
        "-->30-->31-->32-->33-->34-->35-->36-->37-->38-->39-->40-->41-->42-->43-->44-->45" ++
        "-->46-->47-->48-->49-->50-->51-->52-->53-->54-->55-->56-->57-->58-->59-->60-->61-->62-->63";
    const full = try parse(&arena, chain);
    try t.expect(full.nodes.len == 64 and full.edges[62].to == 63);
    try t.expect(mermaid.parse(alloc, chain ++ "-->64") == null);
    const fan = "graph TB;A&B&C&D&E&F&G&H-->I&J&K&L&M&N&O&P&Q&R&S&T&U&V&W&X";
    const expanded = try parse(&arena, fan);
    try t.expect(expanded.edges.len == 128 and expanded.edges[127].to == 23);
    try t.expect(mermaid.parse(alloc, fan ++ ";X-->A") == null);
    try t.expect(mermaid.parse(alloc, fan ++ "&Y") == null);
    var empty = std.heap.FixedBufferAllocator.init(&.{});
    try t.expect(mermaid.parse(empty.allocator(), header) == null);
}

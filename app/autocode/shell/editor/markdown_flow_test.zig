//! Geometry regressions for diagrams shared by Markdown preview and chat.
const std = @import("std");
const ui = @import("zigui_ui");
const flow = @import("markdown_flow.zig");
const mermaid = @import("autocode_diagram").mermaid;
const layout = @import("autocode_diagram").layout;
const t = std.testing;

const Fixture = struct {
    source: []const u8,

    fn render(self: *@This(), c: *ui.Context) void {
        const viewport = ui.div(c).wFull().scrollX();
        defer viewport.end();
        const graph = mermaid.parse(c.alloc(), self.source) orelse unreachable;
        if (!flow.draw(c, graph, self.source, 16)) unreachable;
    }
};

fn textBox(cv: *ui.Canvas, str: []const u8) !ui.Rect {
    for (cv.shapes.items) |s| {
        if (s != .text or !std.mem.eql(u8, s.text.str, str)) continue;
        return .{
            .x = s.text.at.x,
            .y = s.text.at.y,
            .w = cv.textWidth(str, s.text.style),
            .h = cv.c.text.lineHeight(s.text.style),
        };
    }
    return error.MissingLabel;
}

test "Agent Chat Markdown LR decision loop returns above the chain with a clear label" {
    var fixture: Fixture = .{ .source =
        \\flowchart LR
        \\E[输入] --> B[build<br/>立即模式建树] --> L[layout] --> I{本次有交互<br/>改了状态?}
        \\I -- 是, 最多 3 次 --> B
        \\I -- 否 --> P[paint] --> R[Renderer] --> G[D3D11] & C[CPU 光栅]
    };
    var tester = try ui.Tester.init(t.allocator, .{
        .size = .{ .w = 320, .h = 400 },
        .theme = .dark,
    });
    defer tester.deinit();
    tester.frame(ui.View.init(&fixture, Fixture.render));
    const node = try tester.node(fixture.source);
    try t.expect(node.semantic == .text and node.content == .canvas);
    const cv = node.content.canvas;
    const build = try textBox(cv, "build");
    const second = try textBox(cv, "立即模式建树");
    const middle = try textBox(cv, "layout");
    const decision = try textBox(cv, "本次有交互");
    const yes = try textBox(cv, "是, 最多 3 次");
    const no = try textBox(cv, "否");
    const paint = try textBox(cv, "paint");
    const cpu = try textBox(cv, "CPU 光栅");
    try t.expect(second.y >= build.y + build.h and second.x < build.x);
    try t.expect(second.x + second.w < middle.x and middle.x + middle.w < decision.x);
    try t.expect(yes.y >= 0 and yes.y + yes.h < build.y and yes.y + yes.h < decision.y);
    try t.expect(yes.center().x > build.center().x and yes.center().x < decision.center().x);
    try t.expect(decision.x + decision.w < no.x and no.x + no.w < paint.x);
    try t.expect(node.rect.w > 320 and cpu.x + cpu.w < node.rect.w and cpu.y + cpu.h < node.rect.h);
    var returns_down = false;
    for (cv.shapes.items) |s| {
        if (s != .triangle) continue;
        const tri = s.triangle;
        if (tri.p.x > build.x and tri.p.x < build.x + build.w and tri.p.y < build.y and
            tri.p.y > @max(tri.a.y, tri.b.y)) returns_down = true;
    }
    try t.expect(returns_down);
}

test "Agent Chat Markdown TD branch labels clear the grouped nodes and each other" {
    var fixture: Fixture = .{ .source =
        \\flowchart TD
        \\A{继续?}
        \\subgraph Front[前端 · 可替换]
        \\B([表现层])
        \\end
        \\A -->|仅消费契约，保留实现边界| B --> D[(存储)]
        \\A -.->|使用原子控件与公共组件| C((后端)) --> D
    };
    var tester = try ui.Tester.init(t.allocator, .{ .size = .{ .w = 600, .h = 600 } });
    defer tester.deinit();
    tester.frame(ui.View.init(&fixture, Fixture.render));
    const cv = (try tester.node(fixture.source)).content.canvas;
    const a = try textBox(cv, "继续?");
    const badge = try textBox(cv, "前端 · 可替换");
    const b = try textBox(cv, "表现层");
    const c = try textBox(cv, "后端");
    const d = try textBox(cv, "存储");
    const left = try textBox(cv, "仅消费契约，保留实现边界");
    const right = try textBox(cv, "使用原子控件与公共组件");
    try t.expect(a.y + a.h < left.y and left.y + left.h < badge.y);
    try t.expect(left.x >= 0 and left.x + left.w < right.x);
    try t.expect(badge.y + badge.h < b.y and badge.x + badge.w < c.x);
    try t.expect(b.y + b.h < d.y and c.y + c.h < d.y);
    var dashed = false;
    for (cv.shapes.items) |s| {
        if (s == .segment and s.segment.stroke.dash != null) dashed = true;
    }
    try t.expect(dashed);
}

test "Agent Chat Markdown wrapped Unicode lines fit inside the decision slopes" {
    const question = "请求是否需要重新执行此步骤或返回上一阶段？";
    var fixture: Fixture = .{ .source = "graph TD\nQ{" ++ question ++ "}" };
    var tester = try ui.Tester.init(t.allocator, .{ .size = .{ .w = 640, .h = 400 } });
    defer tester.deinit();
    tester.frame(ui.View.init(&fixture, Fixture.render));
    const cv = (try tester.node(fixture.source)).content.canvas;
    var left: f32 = std.math.inf(f32);
    var top: f32 = std.math.inf(f32);
    var right: f32 = 0;
    var bottom: f32 = 0;
    for (cv.shapes.items) |s| {
        if (s != .triangle) continue;
        const tri = s.triangle;
        left = @min(left, tri.a.x, tri.b.x, tri.p.x);
        top = @min(top, tri.a.y, tri.b.y, tri.p.y);
        right = @max(right, tri.a.x, tri.b.x, tri.p.x);
        bottom = @max(bottom, tri.a.y, tri.b.y, tri.p.y);
    }
    try t.expect(left < right and top < bottom);
    var remaining: []const u8 = question;
    var lines: usize = 0;
    for (cv.shapes.items) |s| {
        if (s != .text) continue;
        const run = s.text;
        lines += 1;
        try t.expect(std.unicode.utf8ValidateSlice(run.str));
        remaining = std.mem.cutPrefix(u8, remaining, run.str) orelse return error.BadWrap;
        const w = cv.textWidth(run.str, run.style);
        const h = cv.c.text.lineHeight(run.style);
        const dx = @max(right - 2 * run.at.x + left, 2 * (run.at.x + w) - left - right);
        const dy = @max(bottom - 2 * run.at.y + top, 2 * (run.at.y + h) - top - bottom);
        try t.expect(dx / (right - left) + dy / (bottom - top) < 1);
    }
    try t.expectEqualStrings("", remaining);
    try t.expect(lines > 1);
}

test "Agent Chat Markdown reverse flow, skipped ranks and self loops stay outside boxes" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var graph = mermaid.parse(alloc,
        \\graph TB
        \\A --> B & C & D --> E
        \\A -->|skip| E
        \\C -->|retry| C
        \\E -->|again| A
    ) orelse return error.InvalidDiagram;
    const nodes = try alloc.alloc(layout.Node, graph.nodes.len);
    const routes = try alloc.alloc(layout.Route, graph.edges.len);
    for (std.enums.values(mermaid.Direction)) |direction| {
        graph.direction = direction;
        @memset(nodes, .{ .box = .{ .w = 90, .h = 45 } });
        for (graph.edges, routes) |e, *r| {
            r.* = .{ .label = if (e.label.len > 0) .{ .w = 85, .h = 28 } else .{} };
        }
        const extent = try layout.arrange(alloc, graph, nodes, routes);
        const first = nodes[0].box.center();
        const next = nodes[1].box.center();
        try t.expect(switch (direction) {
            .TB => next.y > first.y,
            .BT => next.y < first.y,
            .LR => next.x > first.x,
            .RL => next.x < first.x,
        });
        for (routes, 0..) |r, i| {
            const points = r.points[0..r.len];
            try t.expect(r.len >= 2);
            for (points) |p| {
                try t.expect(p.x > 0 and p.y > 0 and p.x < extent.w and p.y < extent.h);
            }
            for (points[1..], points[0 .. r.len - 1]) |p, q| {
                try t.expect((p.x == q.x) != (p.y == q.y));
                for (nodes) |n| {
                    const b = n.box;
                    try t.expect(@max(p.x, q.x) <= b.x or @min(p.x, q.x) >= b.x + b.w or
                        @max(p.y, q.y) <= b.y or @min(p.y, q.y) >= b.y + b.h);
                }
            }
            const label = flow.canvasRect(r.label);
            if (label.isEmpty()) continue;
            try t.expect(label.x > 0 and label.y > 0);
            try t.expect(label.x + label.w < extent.w and label.y + label.h < extent.h);
            for (nodes) |n| try t.expect(label.intersect(flow.canvasRect(n.box)).isEmpty());
            for (routes[0..i]) |other| {
                try t.expect(label.intersect(flow.canvasRect(other.label)).isEmpty());
            }
        }
    }
}

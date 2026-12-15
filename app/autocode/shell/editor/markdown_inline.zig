//! Project Markdown onto one accessible string and wrap mixed font runs in the same row.
const std = @import("std");
const ui = @import("zigui_ui");
const markdown = @import("zigui_markdown");
const TextStyle = ui.text_system.TextStyle;
const navigation = @import("markdown_actions.zig");
const footnotes = @import("markdown_notes.zig");
const math = @import("markdown_math.zig");
const oom = "Markdown preview: out of memory";

const Face = struct {
    strong: bool = false,
    code: bool = false,
    italic: bool = false,
    strike: bool = false,
    link: ?*Link = null,
    expression: ?*Expression = null,
};

const Expression = struct {
    tex: []const u8,
    box: ?math.Box = null,
};

const Link = struct {
    dest: []const u8,
    label: []const u8,
    emitted: bool = false,
    ref: ?*footnotes.Reference = null,
};

const Run = struct { end: usize, face: Face };

const Display = struct {
    arena: std.mem.Allocator,
    notes: ?*footnotes.Notes,
    buffer: std.ArrayList(u8) = .empty,
    runs: std.ArrayList(Run) = .empty,

    fn append(self: *Display, bytes: []const u8, face: Face) void {
        if (bytes.len == 0) return;
        self.buffer.appendSlice(self.arena, bytes) catch @panic(oom);
        if (self.runs.items.len != 0) {
            const last = &self.runs.items[self.runs.items.len - 1];
            if (std.meta.eql(last.face, face)) {
                last.end = self.buffer.items.len;
                return;
            }
        }
        self.runs.append(self.arena, .{ .end = self.buffer.items.len, .face = face }) catch @panic(oom);
    }

    // A label can contain strong text and vice versa. Code is always literal.
    fn project(self: *Display, it: *markdown.InlineIterator, first: ?markdown.Span, face: Face) void {
        var from: usize = 0;
        var next = first;
        while (next) |span| : (next = it.next()) {
            self.append(it.bytes[from..span.source.start], face);
            const label = span.text.slice(it.bytes);
            const begin = self.buffer.items.len;
            var nested = face;
            switch (span.kind) {
                .strong => nested.strong = true,
                .emphasis => nested.italic = true,
                .strong_emphasis => {
                    nested.italic = true;
                    nested.strong = true;
                },
                .strike => nested.strike = true,
                .code => nested.code = true,
                .math => {
                    const expr = self.arena.create(Expression) catch @panic(oom);
                    expr.* = .{ .tex = label };
                    nested.expression = expr;
                },
                .footnote => if (self.notes) |notes| {
                    if (notes.reference(label)) |ref| {
                        const link = self.arena.create(Link) catch @panic(oom);
                        link.* = .{ .dest = label, .label = ref.name, .ref = ref };
                        nested.link = link;
                        self.append(ref.number, nested);
                        from = span.source.end;
                        continue;
                    }
                },
                .link => {
                    const link = self.arena.create(Link) catch @panic(oom);
                    link.* = .{ .dest = span.destination.?.slice(it.bytes), .label = label };
                    nested.link = link;
                },
                .escape, .image => {},
            }
            if (span.kind == .math or span.kind == .footnote) {
                self.append(span.source.slice(it.bytes), nested);
            } else if (span.kind == .code or span.kind == .escape or
                (span.kind == .link and span.text.start == span.destination.?.start))
            {
                self.append(label, nested);
            } else {
                var inner = markdown.InlineIterator.init(label);
                const child = inner.next();
                self.project(&inner, child, nested);
            }
            if (span.kind == .link) nested.link.?.label = self.buffer.items[begin..];
            from = span.source.end;
        }
        self.append(it.bytes[from..], face);
    }
};

/// Draw a block or cell and return its displayed label for navigation.
/// Source slices and the returned label are borrowed for this frame only.
pub fn draw(
    c: *ui.Context,
    row: ui.Div,
    bytes: []const u8,
    prefix: []const u8,
    prose: ui.TextOptions,
    code: ui.TextOptions,
    alignment: markdown.tables.Alignment,
    actions: navigation.Actions,
) []const u8 {
    const options = Options{
        .prose = prose,
        .code = code,
        .alignment = alignment,
        .actions = actions,
    };
    var it = markdown.InlineIterator.init(bytes);
    const first = it.next();
    if (actions.resources != null and std.mem.indexOf(u8, bytes, "![") != null) {
        var scan = it;
        var next = first;
        var start: usize = 0;
        var label: ?[]const u8 = null;
        while (next) |span| : (next = scan.next()) {
            if (span.kind != .image) continue;
            const image = actions.lookup(span.destination.?.slice(bytes)) orelse continue;
            const before = std.mem.trimEnd(u8, bytes[start..span.source.start], " \t\r\n");
            const marker = if (start == 0) prefix else "";
            if (before.len != 0 or marker.len != 0) {
                const displayed = segment(c, before, marker, options);
                if (label == null) label = displayed;
            }
            const alt = span.text.slice(bytes);
            picture(c, image, alt);
            if (label == null) label = alt;
            start = span.source.end;
        }
        if (start != 0) {
            const tail = std.mem.trimStart(u8, bytes[start..], " \t\r\n");
            if (tail.len != 0) _ = segment(c, tail, "", options);
            return label.?;
        }
    }
    return layout(c, row, bytes, prefix, options, &it, first);
}

const Options = struct {
    prose: ui.TextOptions,
    code: ui.TextOptions,
    alignment: markdown.tables.Alignment,
    actions: navigation.Actions,
};

fn segment(c: *ui.Context, bytes: []const u8, prefix: []const u8, opts: Options) []const u8 {
    const row = ui.div(c).wFull();
    defer row.end();
    var it = markdown.InlineIterator.init(bytes);
    const first = it.next();
    return layout(c, row, bytes, prefix, opts, &it, first);
}

fn picture(c: *ui.Context, image: ui.Image, alt: []const u8) void {
    const box = ui.div(c).wFull().itemsStart().clip();
    defer box.end();
    const w: f32 = @floatFromInt(image.w);
    const h: f32 = @floatFromInt(image.h);
    const available = if (c.rectOf(box.id())) |r| r.w else c.size.w;
    c.node(box.index).built_width = available;
    const scale = @min(1, @max(1, available) / w, 640 / h);
    ui.image(c, image, alt, .{
        .width = .{ .px = w * scale },
        .height = .{ .px = h * scale },
    }) catch unreachable;
}

fn layout(
    c: *ui.Context,
    row: ui.Div,
    bytes: []const u8,
    prefix: []const u8,
    options: Options,
    it: *markdown.InlineIterator,
    first: ?markdown.Span,
) []const u8 {
    const prose = options.prose;
    const alignment = options.alignment;
    if (first == null) {
        const label = if (prefix.len == 0) bytes else std.fmt.allocPrint(c.alloc(), "{s}{s}", .{ prefix, bytes }) catch @panic(oom);
        if (prefix.len != 0 or alignment == .left or bytes.len == 0) {
            ui.text(c, label, prose);
        } else {
            const plain = [_]Run{.{ .end = bytes.len, .face = .{} }};
            drawRuns(c, row, bytes, &plain, options);
        }
        return label;
    }
    var display: Display = .{
        .arena = c.alloc(),
        .notes = options.actions.notes,
    };
    display.buffer.ensureTotalCapacityPrecise(c.alloc(), prefix.len + bytes.len) catch @panic(oom);
    display.append(prefix, .{});
    display.project(it, first, .{});
    const text = display.buffer.items;
    const runs = display.runs.items;
    if (runs.len == 0) {
        ui.text(c, text, prose);
        return text;
    }
    const first_face = runs[0].face;
    if (alignment == .left and runs.len == 1 and !first_face.code and first_face.expression == null and
        !first_face.italic and !first_face.strike and first_face.link == null)
    {
        var opts = prose;
        if (first_face.strong) opts.weight = bold(opts.weight orelse c.theme.font_weight);
        ui.text(c, text, opts);
    } else drawRuns(c, row, text, runs, options);
    return text;
}

// Align only after wrapping at the whole cell width. Remeasuring a centered text
// leaf at its rounded glyph width can push its final glyphs into a clipped line.
fn drawRuns(
    c: *ui.Context,
    row: ui.Div,
    text: []const u8,
    runs: []const Run,
    options: Options,
) void {
    const prose = options.prose;
    _ = row.clip();
    const index: u32 = @intCast(c.nodes.items.len);
    const canvas = ui.canvas(c, .{ .width = .fill });
    // Use the canvas's inner width (table cells have padding), not the window width.
    const width = if (canvas.size.w > 0) canvas.size.w else @min(736, c.size.w);
    c.node(index).built_width = width;
    const body = textStyle(c, prose);
    const mono = textStyle(c, options.code);
    var flow = Flow{
        .canvas = canvas,
        .width = @max(1, width),
        .ink = prose.color orelse c.theme.text,
        .alignment = options.alignment,
        .height = c.text.lineHeight(body),
    };
    for (runs) |run| {
        const style = resolve(run.face, body, mono);
        flow.height = @max(flow.height, c.text.lineHeight(style));
        if (run.face.expression) |expr| {
            if (math.layout(c, expr.tex, style, false)) |box| {
                if (box.width <= flow.width) {
                    expr.box = box;
                    flow.height = @max(flow.height, box.height + 2);
                }
            }
        }
    }
    var start: usize = 0;
    for (runs) |run| {
        flow.face = run.face;
        const style = resolve(run.face, body, mono);
        const bytes = text[start..run.end];
        if (run.face.expression) |expr| {
            if (expr.box) |box| {
                if (flow.x + box.width > flow.width) flow.newline();
                flow.trackLink(box.width);
                const ink = if (flow.face.link != null) c.theme.accent else flow.ink;
                box.paint(canvas, flow.x, flow.y + (flow.height - box.height) / 2, ink);
                flow.x += box.width;
            } else flow.write(bytes, style);
        } else if (run.face.link != null and run.face.link.?.ref != null) {
            var small = style;
            small.size *= 0.75;
            if (flow.x + c.text.width(bytes, small) > flow.width) flow.newline();
            flow.paint(bytes, small);
        } else flow.write(bytes, style);
        start = run.end;
    }
    flow.alignLine();
    c.node(index).style.height = .{ .px = flow.y + flow.height };
    c.node(row.index).name = text;
    c.node(row.index).semantic = .text;
    for (flow.links.items, 0..) |part, piece| {
        navigation.linkBox(c, options.actions, part.link.dest, part.link.label, part.rect, !part.link.emitted, piece, part.link.ref);
        part.link.emitted = true;
    }
}

fn bold(weight: ui.text_system.Weight) ui.text_system.Weight {
    return if (@backingInt(weight) < @backingInt(ui.text_system.Weight.bold)) .bold else weight;
}

fn resolve(face: Face, prose: TextStyle, code: TextStyle) TextStyle {
    var style = if (face.code) code else prose;
    if (face.strong) style.weight = bold(style.weight);
    style.italic = face.italic;
    return style;
}

fn textStyle(c: *ui.Context, opts: ui.TextOptions) TextStyle {
    var style = c.theme.textStyle(.{
        .size = opts.size,
        .weight = opts.weight,
        .font = opts.font,
        .mono = opts.mono,
    });
    style.wrap = true;
    return style;
}

const Flow = struct {
    canvas: *ui.Canvas,
    width: f32,
    ink: ui.Color,
    height: f32,
    face: Face = .{},
    alignment: markdown.tables.Alignment,
    line_start: usize = 0,
    links: std.ArrayList(struct { link: *Link, rect: ui.Rect }) = .empty,
    line_links: usize = 0,
    x: f32 = 0,
    y: f32 = 0,

    fn alignLine(self: *Flow) void {
        if (self.alignment == .left) return;
        const free = @max(0, self.width - self.x);
        const shift = if (self.alignment == .center) free / 2 else free;
        const shapes = self.canvas.shapes.items;
        for (shapes[self.line_start..]) |*shape| switch (shape.*) {
            .text => |*t| t.at.x += shift,
            .rect => |*r| r.r.x += shift,
            .segment => |*s| {
                s.a.x += shift;
                s.b.x += shift;
            },
            .triangle => |*t| {
                t.a.x += shift;
                t.b.x += shift;
                t.p.x += shift;
            },
            .ring => |*r| r.center.x += shift,
            .glyph => |*g| g.at.x += shift,
        };
        for (self.links.items[self.line_links..]) |*part| part.rect.x += shift;
        self.line_links = self.links.items.len;
        self.line_start = shapes.len;
    }

    fn newline(self: *Flow) void {
        self.alignLine();
        self.x = 0;
        self.y += self.height;
    }

    fn trackLink(self: *Flow, width: f32) void {
        const link = self.face.link orelse return;
        self.links.append(self.canvas.c.alloc(), .{
            .link = link,
            .rect = .{ .x = self.x, .y = self.y, .w = width, .h = self.height },
        }) catch @panic(oom);
    }

    fn paint(self: *Flow, bytes: []const u8, style: TextStyle) void {
        const visible = std.mem.trimEnd(u8, bytes, "\r");
        if (visible.len == 0) return;
        const raised = self.face.link != null and self.face.link.?.ref != null;
        const y = if (raised) self.y else self.y + (self.height - self.canvas.c.text.lineHeight(style)) / 2;
        const ink = if (self.face.link != null) self.canvas.c.theme.accent else self.ink;
        const w = self.canvas.c.text.width(visible, style);
        if (self.face.code) {
            const bounds: ui.Rect = .{ .x = self.x, .y = self.y, .w = w, .h = self.height };
            self.canvas.rect(bounds, ink.withAlpha(0.08), 3);
        }
        self.trackLink(w);
        self.canvas.text(.{ .x = self.x, .y = y }, visible, style, ink);
        if (self.face.strike) {
            const mid = self.y + self.height * 0.52;
            self.canvas.rect(.{ .x = self.x, .y = mid, .w = w, .h = 1 }, ink, 0);
        }
        self.x += w;
    }

    fn wrap(
        self: *Flow,
        bytes: []const u8,
        style: TextStyle,
        width: f32,
    ) []const ui.text_system.Line {
        const c = self.canvas.c;
        return c.text.wrap(c.alloc(), bytes, style, @max(1, width)) catch @panic(oom);
    }

    fn write(self: *Flow, bytes: []const u8, style: TextStyle) void {
        var lines = std.mem.splitScalar(u8, bytes, '\n');
        self.segment(lines.next().?, style);
        while (lines.next()) |line| {
            self.newline();
            self.segment(line, style);
        }
    }

    fn segment(self: *Flow, raw: []const u8, style: TextStyle) void {
        const bytes = std.mem.trimEnd(u8, raw, "\r");
        if (bytes.len == 0) return;
        const text = self.canvas.c.text;
        var rest = bytes;
        if (self.x > 0) {
            // Don't push the entire Chinese suffix to a new line as if it were one word.
            var word: usize = 0;
            while (word < bytes.len and std.ascii.isAlphanumeric(bytes[word])) word += 1;
            const room = self.width - self.x;
            if (room > 0 and (word == 0 or text.width(bytes[0..word], style) <= room)) {
                const head = self.wrap(bytes, style, room);
                if (head.len != 0 and head[0].width <= room) {
                    if (head.len == 1) return self.paint(bytes, style);
                    self.paint(bytes[0..head[0].end], style);
                    rest = bytes[head[1].start..];
                }
            }
            self.newline();
        }
        const lines = self.wrap(rest, style, self.width);
        for (lines, 0..) |line, n| {
            if (n != 0) self.newline();
            // Preserve trailing spaces before the next style even on DirectWrite.
            const end = if (n + 1 == lines.len) rest.len else line.end;
            self.paint(rest[line.start..end], style);
        }
    }
};

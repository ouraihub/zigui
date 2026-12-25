//! A window with no window: the same frame loop a real window runs, driven by calls instead of
//! the system, with the fake text system and the CPU renderer, so results are the same on
//! every machine. Find boxes by their accessible name (a button's label, a text's string).
//!
//!     var t = try Tester.init(gpa, .{ .size = .{ .w = 320, .h = 200 } });
//!     defer t.deinit();
//!     t.frame(View.init(&state, Counter.view));
//!     try t.click("Increment");
//!     try t.expectText("1");
const std = @import("std");
const Allocator = std.mem.Allocator;
const types = @import("../core/types.zig");
const context = @import("../frame/context.zig");
const input = @import("../core/input.zig");
const raster = @import("../render/raster.zig");
const png = @import("../render/png.zig");
const FakeText = @import("fake_text.zig").FakeText;
const text_mod = @import("../text/system.zig");
const intent = @import("../core/intent.zig");
const Theme = @import("../core/theme.zig").Theme;
const Context = context.Context;

pub const Options = struct {
    size: types.Size = .{ .w = 320, .h = 240 },
    scale: f32 = 1,
    theme: Theme = .light,
};

pub const Error = error{ NotFound, Ambiguous };

pub const Tester = struct {
    gpa: Allocator,
    /// The fake text system this Tester made, or null when the caller passed its own.
    fake: ?*FakeText,
    ctx: Context,
    view: ?context.View = null,
    /// What the view copied and will paste; never the system clipboard.
    clip: *intent.MemoryClipboard,

    /// With the fake text system: the same layout and pixels on every machine.
    pub fn init(gpa: Allocator, opts: Options) Allocator.Error!Tester {
        const fake = try gpa.create(FakeText);
        errdefer gpa.destroy(fake);
        fake.* = try FakeText.init(gpa);
        errdefer fake.deinit();
        var t = try initWith(gpa, fake.system(), opts);
        t.fake = fake;
        return t;
    }

    /// With a text system the caller owns and keeps alive (DirectWrite, for native tests).
    pub fn initWith(gpa: Allocator, text: text_mod.TextSystem, opts: Options) Allocator.Error!Tester {
        var ctx = Context.init(gpa, text, opts.size);
        ctx.scale = opts.scale;
        ctx.theme = opts.theme;
        const clip = try gpa.create(intent.MemoryClipboard);
        clip.* = .{ .gpa = gpa };
        ctx.clipboard = clip.clipboard();
        return .{ .gpa = gpa, .fake = null, .ctx = ctx, .clip = clip };
    }

    pub fn deinit(t: *Tester) void {
        t.ctx.deinit();
        t.clip.deinit();
        t.gpa.destroy(t.clip);
        if (t.fake) |f| {
            f.deinit();
            t.gpa.destroy(f);
        }
        t.* = undefined;
    }

    /// Runs a frame of `view`, and remembers it for the input calls below.
    pub fn frame(t: *Tester, view: context.View) void {
        t.view = view;
        t.ctx.runFrame(view);
    }

    fn again(t: *Tester) void {
        t.ctx.runFrame(t.view.?);
    }
    /// The one box named `name` in the last frame. A button and its label share a name: an
    /// interactive box wins over plain ones, and two of either kind are ambiguous.
    pub fn node(t: *Tester, name: []const u8) Error!context.Node {
        var best: ?context.Node = null;
        var ties: u32 = 0;
        for (t.ctx.nodes.items) |n| {
            const nm = n.name orelse continue;
            if (!std.mem.eql(u8, nm, name)) continue;
            if (best) |b| {
                if (b.interactive and !n.interactive) continue;
                if (b.interactive == n.interactive) ties += 1 else ties = 0;
            }
            if (best == null or (n.interactive and !best.?.interactive)) best = n;
        }
        if (ties > 0) return error.Ambiguous;
        return best orelse error.NotFound;
    }

    pub fn find(t: *Tester, name: []const u8) Error!types.Rect {
        return (try t.node(name)).rect;
    }

    pub fn has(t: *Tester, name: []const u8) bool {
        _ = t.node(name) catch return false;
        return true;
    }

    pub fn expectText(t: *Tester, str: []const u8) !void {
        if (!t.has(str)) {
            std.debug.print("no box named \"{s}\" in the last frame\n", .{str});
            return error.TestExpectedEqual;
        }
    }

    pub fn moveTo(t: *Tester, p: types.Point) void {
        t.ctx.input.pointer = p;
        t.again();
    }

    /// Presses and releases the primary button at `p`, one frame each.
    pub fn clickAt(t: *Tester, p: types.Point) void {
        const in = &t.ctx.input;
        in.pointer = p;
        in.pointer_down = true;
        in.pressed = true;
        t.again();
        in.pointer_down = false;
        in.released = true;
        t.again();
    }

    pub fn click(t: *Tester, name: []const u8) Error!void {
        t.clickAt((try t.find(name)).center());
    }

    pub fn key(t: *Tester, k: input.Key, mods: input.Mods) void {
        t.ctx.input.pushKey(.{ .key = k, .mods = mods });
        t.again();
    }

    /// Types `str` as the keyboard and input method would, in one frame.
    pub fn typeText(t: *Tester, str: []const u8) void {
        t.ctx.input.pushText(str);
        t.again();
    }

    /// Turns the wheel by `d` points (positive y scrolls down) with the pointer at `p`.
    pub fn scrollAt(t: *Tester, p: types.Point, d: types.Point) void {
        t.ctx.input.pointer = p;
        t.ctx.input.wheel = d;
        t.again();
    }

    /// Turns the wheel over the center of the box named `name`.
    pub fn scroll(t: *Tester, name: []const u8, d: types.Point) Error!void {
        t.scrollAt((try t.find(name)).center(), d);
    }

    /// The last frame drawn by the CPU renderer on `background`. Caller owns the pixmap.
    pub fn render(t: *Tester, background: types.Color) Allocator.Error!png.Pixmap {
        const s = t.ctx.scale;
        const w: u32 = @intFromFloat(@ceil(t.ctx.size.w * s));
        const h: u32 = @intFromFloat(@ceil(t.ctx.size.h * s));
        var pm = try png.Pixmap.init(t.gpa, w, h);
        pm.fill(raster.blend(0, background.premul(), 1));
        raster.draw(.{
            .pixmap = &pm,
            .atlas = t.ctx.text.atlas(),
            .images = t.ctx.images.items,
            .opaque_target = background.a == 1,
        }, t.ctx.instances.items);
        return pm;
    }
};

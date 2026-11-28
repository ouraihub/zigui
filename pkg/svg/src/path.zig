//! SVG path data and basic shapes, flattened to closed or open polylines in user units.
const std = @import("std");
const values = @import("values.zig");
const Allocator = std.mem.Allocator;
const Scanner = values.Scanner;
const Matrix = values.Matrix;

pub const Error = Allocator.Error || values.Error;

pub const Point = struct { x: f32, y: f32 };

/// One subpath: points after transformation; `closed` for `Z` or a closed shape.
pub const Contour = struct { points: []const Point, closed: bool };

/// Collects contours with a transform and a flattening tolerance in output pixels.
pub const Builder = struct {
    arena: Allocator,
    matrix: Matrix,
    tolerance: f32 = 0.2,
    contours: std.ArrayList(Contour) = .empty,
    current: std.ArrayList(Point) = .empty,
    /// Untransformed pen position and subpath start.
    pen: [2]f32 = .{ 0, 0 },
    start: [2]f32 = .{ 0, 0 },

    pub fn moveTo(b: *Builder, x: f32, y: f32) Error!void {
        try b.flush(false);
        b.pen = .{ x, y };
        b.start = b.pen;
        try b.emit(x, y);
    }

    pub fn lineTo(b: *Builder, x: f32, y: f32) Error!void {
        if (b.current.items.len == 0) try b.emit(b.pen[0], b.pen[1]);
        b.pen = .{ x, y };
        try b.emit(x, y);
    }

    pub fn cubicTo(b: *Builder, x1: f32, y1: f32, x2: f32, y2: f32, x: f32, y: f32) Error!void {
        const p0 = b.pen;
        const n = b.segments(&.{ p0, .{ x1, y1 }, .{ x2, y2 }, .{ x, y } });
        var i: usize = 1;
        while (i <= n) : (i += 1) {
            const t: f32 = @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(n));
            const u = 1 - t;
            try b.lineTo(
                u * u * u * p0[0] + 3 * u * u * t * x1 + 3 * u * t * t * x2 + t * t * t * x,
                u * u * u * p0[1] + 3 * u * u * t * y1 + 3 * u * t * t * y2 + t * t * t * y,
            );
        }
    }

    pub fn quadTo(b: *Builder, x1: f32, y1: f32, x: f32, y: f32) Error!void {
        const p0 = b.pen;
        const n = b.segments(&.{ p0, .{ x1, y1 }, .{ x, y } });
        var i: usize = 1;
        while (i <= n) : (i += 1) {
            const t: f32 = @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(n));
            const u = 1 - t;
            try b.lineTo(
                u * u * p0[0] + 2 * u * t * x1 + t * t * x,
                u * u * p0[1] + 2 * u * t * y1 + t * t * y,
            );
        }
    }

    /// Endpoint-parameterized elliptical arc (SVG 1.1 F.6.5).
    pub fn arcTo(
        b: *Builder,
        rx0: f32,
        ry0: f32,
        rotation: f32,
        large: bool,
        sweep: bool,
        x: f32,
        y: f32,
    ) Error!void {
        const x0 = b.pen[0];
        const y0 = b.pen[1];
        var rx = @abs(rx0);
        var ry = @abs(ry0);
        if (rx == 0 or ry == 0 or (x0 == x and y0 == y)) return b.lineTo(x, y);
        const phi = rotation * std.math.pi / 180;
        const cp = @cos(phi);
        const sp = @sin(phi);
        const dx = (x0 - x) / 2;
        const dy = (y0 - y) / 2;
        const x1p = cp * dx + sp * dy;
        const y1p = -sp * dx + cp * dy;
        const lambda = (x1p * x1p) / (rx * rx) + (y1p * y1p) / (ry * ry);
        if (lambda > 1) {
            rx *= @sqrt(lambda);
            ry *= @sqrt(lambda);
        }
        const num = rx * rx * ry * ry - rx * rx * y1p * y1p - ry * ry * x1p * x1p;
        const den = rx * rx * y1p * y1p + ry * ry * x1p * x1p;
        var coef = @sqrt(@max(0, num / den));
        if (large == sweep) coef = -coef;
        const cxp = coef * rx * y1p / ry;
        const cyp = -coef * ry * x1p / rx;
        const cx = cp * cxp - sp * cyp + (x0 + x) / 2;
        const cy = sp * cxp + cp * cyp + (y0 + y) / 2;
        const theta1 = angle(1, 0, (x1p - cxp) / rx, (y1p - cyp) / ry);
        var delta = angle((x1p - cxp) / rx, (y1p - cyp) / ry, (-x1p - cxp) / rx, (-y1p - cyp) / ry);
        if (!sweep and delta > 0) delta -= 2 * std.math.pi;
        if (sweep and delta < 0) delta += 2 * std.math.pi;
        const radius = @max(rx, ry) * b.matrix.scale();
        const step = 2 * std.math.acos(@max(-1, 1 - b.tolerance / @max(radius, b.tolerance)));
        const n: usize = @intFromFloat(
            std.math.clamp(@ceil(@abs(delta) / @max(step, 0.01)), 1, 256),
        );
        var i: usize = 1;
        while (i <= n) : (i += 1) {
            const t = theta1 + delta * @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(n));
            try b.lineTo(
                cx + rx * @cos(t) * cp - ry * @sin(t) * sp,
                cy + rx * @cos(t) * sp + ry * @sin(t) * cp,
            );
        }
        b.pen = .{ x, y };
    }

    pub fn close(b: *Builder) Error!void {
        try b.flush(true);
        b.pen = b.start;
    }

    /// Finishes an open subpath; returns all contours.
    pub fn finish(b: *Builder) Error![]const Contour {
        try b.flush(false);
        return b.contours.items;
    }

    fn emit(b: *Builder, x: f32, y: f32) Error!void {
        const p = b.matrix.apply(x, y);
        if (b.current.items.len > 0) {
            const last = b.current.items[b.current.items.len - 1];
            if (last.x == p[0] and last.y == p[1]) return;
        }
        if (b.current.items.len == max_points) return error.UnsupportedSvg;
        try b.current.append(b.arena, .{ .x = p[0], .y = p[1] });
    }

    pub fn flush(b: *Builder, closed: bool) Error!void {
        if (b.current.items.len >= 2 or (closed and b.current.items.len >= 1)) {
            try b.contours.append(b.arena, .{ .points = b.current.items, .closed = closed });
        }
        b.current = .empty;
    }

    /// Subdivisions for a control polygon so the chord error stays under tolerance.
    fn segments(b: *const Builder, controls: []const [2]f32) usize {
        var len: f32 = 0;
        for (
            controls[0 .. controls.len - 1],
            controls[1..],
        ) |p, q| len += std.math.hypot(q[0] - p[0], q[1] - p[1]);
        const pixels = len * b.matrix.scale();
        return @intFromFloat(std.math.clamp(@ceil(@sqrt(pixels / b.tolerance) * 0.5), 1, 64));
    }
};

const max_points = 1 << 16;

fn angle(ux: f32, uy: f32, vx: f32, vy: f32) f32 {
    return std.math.atan2(ux * vy - uy * vx, ux * vx + uy * vy);
}

/// Appends the contours of path data `d` to `b`.
pub fn data(b: *Builder, d: []const u8) Error!void {
    var s: Scanner = .{ .src = d };
    var command: u8 = 0;
    var last_control: ?[2]f32 = null;
    var last_kind: u8 = 0;
    while (true) {
        const next = s.peek() orelse break;
        if (std.ascii.isAlphabetic(next) and next != 'e' and next != 'E') {
            command = next;
            s.i += 1;
        } else if (command == 0) return error.InvalidSvg;
        const rel = std.ascii.isLower(command);
        const ox: f32 = if (rel) b.pen[0] else 0;
        const oy: f32 = if (rel) b.pen[1] else 0;
        const upper = std.ascii.toUpper(command);
        var control: ?[2]f32 = null;
        switch (upper) {
            'M' => {
                try b.moveTo(ox + try s.number(), oy + try s.number());
                command = if (rel) 'l' else 'L';
            },
            'L' => try b.lineTo(ox + try s.number(), oy + try s.number()),
            'H' => try b.lineTo(ox + try s.number(), b.pen[1]),
            'V' => try b.lineTo(b.pen[0], oy + try s.number()),
            'C' => {
                const x1 = ox + try s.number();
                const y1 = oy + try s.number();
                const x2 = ox + try s.number();
                const y2 = oy + try s.number();
                try b.cubicTo(x1, y1, x2, y2, ox + try s.number(), oy + try s.number());
                control = .{ x2, y2 };
            },
            'S' => {
                const r = reflect(b.pen, if (last_kind == 'C') last_control else null);
                const x2 = ox + try s.number();
                const y2 = oy + try s.number();
                try b.cubicTo(r[0], r[1], x2, y2, ox + try s.number(), oy + try s.number());
                control = .{ x2, y2 };
            },
            'Q' => {
                const x1 = ox + try s.number();
                const y1 = oy + try s.number();
                try b.quadTo(x1, y1, ox + try s.number(), oy + try s.number());
                control = .{ x1, y1 };
            },
            'T' => {
                const r = reflect(b.pen, if (last_kind == 'Q') last_control else null);
                try b.quadTo(r[0], r[1], ox + try s.number(), oy + try s.number());
                control = r;
            },
            'A' => {
                const rx = try s.number();
                const ry = try s.number();
                const rot = try s.number();
                const large = try s.flag();
                const sweep = try s.flag();
                try b.arcTo(rx, ry, rot, large, sweep, ox + try s.number(), oy + try s.number());
            },
            'Z' => {
                try b.close();
                // Numbers after Z continue as an implicit lineto from the subpath start.
                command = if (rel) 'l' else 'L';
            },
            else => return error.InvalidSvg,
        }
        last_kind = switch (upper) {
            'C', 'S' => 'C',
            'Q', 'T' => 'Q',
            else => 0,
        };
        last_control = control;
    }
}

fn reflect(pen: [2]f32, control: ?[2]f32) [2]f32 {
    const c = control orelse return pen;
    return .{ 2 * pen[0] - c[0], 2 * pen[1] - c[1] };
}

/// `rect`, `circle`, `ellipse`, `line`, `polyline` and `polygon` as path contours.
pub fn rect(b: *Builder, x: f32, y: f32, w: f32, h: f32, rx0: f32, ry0: f32) Error!void {
    if (w <= 0 or h <= 0) return;
    const rx = @min(rx0, w / 2);
    const ry = @min(ry0, h / 2);
    if (rx <= 0 or ry <= 0) {
        try b.moveTo(x, y);
        try b.lineTo(x + w, y);
        try b.lineTo(x + w, y + h);
        try b.lineTo(x, y + h);
        return b.close();
    }
    try b.moveTo(x + rx, y);
    try b.lineTo(x + w - rx, y);
    try b.arcTo(rx, ry, 0, false, true, x + w, y + ry);
    try b.lineTo(x + w, y + h - ry);
    try b.arcTo(rx, ry, 0, false, true, x + w - rx, y + h);
    try b.lineTo(x + rx, y + h);
    try b.arcTo(rx, ry, 0, false, true, x, y + h - ry);
    try b.lineTo(x, y + ry);
    try b.arcTo(rx, ry, 0, false, true, x + rx, y);
    try b.close();
}

pub fn ellipse(b: *Builder, cx: f32, cy: f32, rx: f32, ry: f32) Error!void {
    if (rx <= 0 or ry <= 0) return;
    try b.moveTo(cx + rx, cy);
    try b.arcTo(rx, ry, 0, false, true, cx - rx, cy);
    try b.arcTo(rx, ry, 0, false, true, cx + rx, cy);
    try b.close();
}

pub fn points(b: *Builder, list: []const u8, closed: bool) Error!void {
    var s: Scanner = .{ .src = list };
    var first = true;
    while (!s.done()) {
        const x = try s.number();
        const y = try s.number();
        if (first) try b.moveTo(x, y) else try b.lineTo(x, y);
        first = false;
    }
    if (closed) try b.close() else try b.flush(false);
}

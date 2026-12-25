//! Perceptual lightness contrast for opaque UI colors.
const std = @import("std");
const Color = @import("types.zig").Color;

fn linear(v: f32) f32 {
    return if (v <= 0.04045) v / 12.92 else std.math.pow(f32, (v + 0.055) / 1.055, 2.4);
}

pub fn luminance(c: Color) f32 {
    return 0.2126 * linear(c.r) + 0.7152 * linear(c.g) + 0.0722 * linear(c.b);
}

/// APCA lightness approximation, without regard to alpha or polarity.
pub fn apca(fg: Color, bg: Color) f32 {
    return fromLuminances(luminance(fg), luminance(bg));
}

pub fn fromLuminances(fg: f32, bg: f32) f32 {
    const norm = if (bg > fg) (std.math.pow(f32, bg, 0.56) - std.math.pow(f32, fg, 0.57)) * 1.14 else (std.math.pow(f32, bg, 0.65) - std.math.pow(f32, fg, 0.62)) * 1.14;
    return @abs(norm) * 100;
}

/// Keep adequate foregrounds; otherwise use whichever of black or white contrasts more.
pub fn ensureForeground(fg: Color, bg: Color, minimum: f32) Color {
    const target = std.math.clamp(minimum, 0, 106);
    if (target == 0 or apca(fg, bg) >= target) return fg;
    return if (apca(.white, bg) >= apca(.black, bg)) .white else .black;
}

//! Profile coordinates, sampling indices and the shared construction error set.

const Mesh = @import("zigui_forma_mesh").Mesh;

/// Planar profile coordinates, or radius and elevation for a revolution.
pub const Point = [2]f64;

/// Input validation, mesh size and allocation errors from profile construction.
pub const Error = Mesh.Error || error{
    InvalidDimension,
    TooFewControlPoints,
    TooManyControlPoints,
    NonFinitePoint,
    NonFiniteWeight,
    DegenerateProfile,
    TooFewPathPoints,
    TooManyPathPoints,
    DuplicatePathPoint,
    ReversingPath,
    InvalidArc,
    TooManyHoles,
    InvalidPolygon,
    EmptyText,
    TextTooLong,
    NoVisibleGlyphs,
    InvalidUtf8,
};

/// Convert a sample or grid index for use in coordinate calculations.
pub fn float(n: usize) f64 {
    return @floatFromInt(n);
}

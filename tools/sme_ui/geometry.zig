const std = @import("std");
pub const Point = struct { x: f32 = 0, y: f32 = 0 };
pub const Rect = struct {
    x: f32,
    y: f32,
    w: f32,
    h: f32,
    pub fn contains(r: Rect, p: Point) bool {
        return r.valid() and p.x >= r.x and p.y >= r.y and @as(f64, p.x) < @as(f64, r.x) + r.w and @as(f64, p.y) < @as(f64, r.y) + r.h;
    }
    pub fn valid(r: Rect) bool {
        return std.math.isFinite(r.x) and std.math.isFinite(r.y) and std.math.isFinite(r.w) and std.math.isFinite(r.h) and r.w >= 0 and r.h >= 0 and @abs(@as(f64, r.x) + r.w) <= std.math.floatMax(f32) and @abs(@as(f64, r.y) + r.h) <= std.math.floatMax(f32);
    }
};
pub const Metrics = struct {
    logical: Point,
    pixels: Point,
    content_scale: f32,
    pub fn init(logical: Point, pixels: Point, content_scale: f32) !Metrics {
        for ([_]f32{ logical.x, logical.y, pixels.x, pixels.y, content_scale }) |v| if (!std.math.isFinite(v) or v <= 0) return error.InvalidMetrics;
        return .{ .logical = logical, .pixels = pixels, .content_scale = content_scale };
    }
    fn transform(p: Point, scale_x: f64, scale_y: f64) !Point {
        const x = @as(f64, p.x) * scale_x;
        const y = @as(f64, p.y) * scale_y;
        if (!std.math.isFinite(x) or !std.math.isFinite(y) or @abs(x) > std.math.floatMax(f32) or @abs(y) > std.math.floatMax(f32)) return error.CoordinateOverflow;
        return .{ .x = @floatCast(x), .y = @floatCast(y) };
    }
    pub fn toPhysical(m: Metrics, p: Point) !Point {
        _ = try init(m.logical, m.pixels, m.content_scale);
        return transform(p, @as(f64, m.pixels.x) / m.logical.x, @as(f64, m.pixels.y) / m.logical.y);
    }
    pub fn toLogical(m: Metrics, p: Point) !Point {
        _ = try init(m.logical, m.pixels, m.content_scale);
        return transform(p, @as(f64, m.logical.x) / m.pixels.x, @as(f64, m.logical.y) / m.pixels.y);
    }
};

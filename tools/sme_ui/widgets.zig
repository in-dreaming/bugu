const std = @import("std");
const geo = @import("geometry.zig");
const input = @import("input.zig");
pub const Node = struct { id: input.WidgetId, rect: geo.Rect, enabled: bool = true, focusable: bool = true };
pub fn Registry(comptime capacity: usize) type {
    return struct {
        const Self = @This();
        comptime {
            if (capacity == 0 or capacity > @import("profile.zig").widgets) @compileError("widget capacity exceeds base UI profile");
        }
        nodes: [capacity]Node = undefined,
        len: usize = 0,
        pub fn clear(s: *Self) void {
            s.len = 0;
        }
        pub fn add(s: *Self, node: Node) !void {
            if (node.id == 0 or !node.rect.valid()) return error.InvalidWidget;
            for (s.nodes[0..s.len]) |n| if (n.id == node.id) return error.DuplicateWidget;
            if (s.len == capacity) return error.WidgetCapacity;
            s.nodes[s.len] = node;
            s.len += 1;
        }
        pub fn hit(s: *const Self, p: geo.Point) ?input.WidgetId {
            var i = s.len;
            while (i > 0) {
                i -= 1;
                const n = s.nodes[i];
                if (n.enabled and n.rect.contains(p)) return n.id;
            }
            return null;
        }
        pub fn nextFocus(s: *const Self, current: ?input.WidgetId, backward: bool) ?input.WidgetId {
            if (s.len == 0) return null;
            var start: usize = if (backward) 0 else s.len - 1;
            if (current) |id| {
                for (s.nodes[0..s.len], 0..) |n, i| if (n.id == id) {
                    start = i;
                    break;
                };
            }
            var step: usize = 1;
            while (step <= s.len) : (step += 1) {
                const i = if (backward) (start + s.len - step) % s.len else (start + step) % s.len;
                const n = s.nodes[i];
                if (n.enabled and n.focusable) return n.id;
            }
            return null;
        }
    };
}
pub const Button = struct {
    pressed: bool = false,
    pub fn down(s: *Button, inside: bool, enabled: bool) bool {
        s.pressed = inside and enabled;
        return s.pressed;
    }
    pub fn up(s: *Button, inside: bool, enabled: bool) bool {
        const clicked = s.pressed and inside and enabled;
        s.pressed = false;
        return clicked;
    }
    pub fn cancel(s: *Button) void {
        s.pressed = false;
    }
    pub fn keyboardActivate(enabled: bool, down_: bool, repeat: bool, composition_active: bool) bool {
        return enabled and down_ and !repeat and !composition_active;
    }
};
pub const Slider = struct {
    min: f32,
    max: f32,
    value: f32,
    dragging: bool = false,
    pub fn init(min: f32, max: f32, value: f32) !Slider {
        if (!std.math.isFinite(min) or !std.math.isFinite(max) or !std.math.isFinite(value) or max <= min or value < min or value > max) return error.InvalidSlider;
        return .{ .min = min, .max = max, .value = value };
    }
    pub fn begin(s: *Slider, capture_confirmed: bool) !void {
        if (!capture_confirmed) return error.CaptureRequired;
        s.dragging = true;
    }
    pub fn drag(s: *Slider, x: f32, track: geo.Rect) !void {
        if (!s.dragging) return error.NotDragging;
        if (!track.valid() or track.w <= 0 or !std.math.isFinite(x)) return error.InvalidSlider;
        const t = std.math.clamp((@as(f64, x) - track.x) / track.w, 0, 1);
        s.value = @floatCast(@as(f64, s.min) + (@as(f64, s.max) - s.min) * t);
    }
    pub fn adjust(s: *Slider, delta: f32, composition_active: bool) !void {
        if (composition_active) return error.CompositionActive;
        if (!std.math.isFinite(delta)) return error.InvalidSlider;
        s.value = @floatCast(std.math.clamp(@as(f64, s.value) + delta, s.min, s.max));
    }
    pub fn cancel(s: *Slider) void {
        s.dragging = false;
    }
};
pub const Scroll = struct {
    offset: geo.Point = .{},
    pub fn wheel(s: *Scroll, delta: geo.Point, content: geo.Point, viewport: geo.Point) !void {
        for ([_]f32{ delta.x, delta.y, content.x, content.y, viewport.x, viewport.y }) |v| if (!std.math.isFinite(v)) return error.InvalidScroll;
        if (content.x < 0 or content.y < 0 or viewport.x < 0 or viewport.y < 0) return error.InvalidScroll;
        s.offset.x = @floatCast(std.math.clamp(@as(f64, s.offset.x) - delta.x, 0, @max(0, @as(f64, content.x) - viewport.x)));
        s.offset.y = @floatCast(std.math.clamp(@as(f64, s.offset.y) - delta.y, 0, @max(0, @as(f64, content.y) - viewport.y)));
    }
};

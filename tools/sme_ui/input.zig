const std = @import("std");
const unicode = @import("unicode.zig");
const geo = @import("geometry.zig");
pub const version: u16 = 1;
pub const max_text_bytes = 4095;
pub const WindowId = u32;
pub const WidgetId = u64;
pub const Modifiers = packed struct(u16) { shift: bool = false, ctrl: bool = false, alt: bool = false, gui: bool = false, _reserved: u12 = 0 };
pub const Text = struct {
    bytes: [max_text_bytes]u8 = undefined,
    len: u16 = 0,
    start_codepoint: i32 = -1,
    length_codepoint: i32 = -1,
    pub fn init(value: []const u8) !Text {
        try unicode.validate(value);
        if (value.len > max_text_bytes) return error.TextTooLong;
        if (std.mem.indexOfScalar(u8, value, 0) != null) return error.EmbeddedNul;
        var t: Text = .{};
        @memcpy(t.bytes[0..value.len], value);
        t.len = @intCast(value.len);
        return t;
    }
    pub fn slice(t: *const Text) []const u8 {
        return t.bytes[0..t.len];
    }
};
pub const Event = struct {
    schema_version: u16 = version,
    window_id: WindowId,
    timestamp_ns: u64,
    sequence: u64,
    session_epoch: u64 = 0,
    payload: union(enum) {
        pointer_move: struct { point: geo.Point, delta: geo.Point, buttons: u32 },
        pointer_down: struct { point: geo.Point, button: u8, clicks: u8 },
        pointer_up: struct { point: geo.Point, button: u8 },
        wheel: struct { delta: geo.Point, mouse: geo.Point },
        key: struct { code: u32, scan: u32, modifiers: Modifiers, raw_modifiers: u32 = 0, down: bool, repeat: bool },
        commit: Text,
        composition: Text,
        focus: bool,
        close: void,
        resize: geo.Point,
        pixel_resize: geo.Point,
        display_scale: f32,
    },
    pub fn validate(e: *const Event) !void {
        if (e.schema_version != version) return error.UnsupportedVersion;
        if (e.sequence == 0) return error.InvalidSequence;
        switch (e.payload) {
            .commit, .composition => |*t| {
                if (t.len > max_text_bytes) return error.TextTooLong;
                try unicode.validate(t.slice());
                if (std.mem.indexOfScalar(u8, t.slice(), 0) != null) return error.EmbeddedNul;
            },
            .resize, .pixel_resize => |p| {
                if (!std.math.isFinite(p.x) or !std.math.isFinite(p.y) or p.x < 0 or p.y < 0) return error.InvalidCoordinates;
            },
            .pointer_move => |p| {
                for ([_]f32{ p.point.x, p.point.y, p.delta.x, p.delta.y }) |v| if (!std.math.isFinite(v)) return error.InvalidCoordinates;
            },
            .wheel => |p| {
                for ([_]f32{ p.delta.x, p.delta.y, p.mouse.x, p.mouse.y }) |v| if (!std.math.isFinite(v)) return error.InvalidCoordinates;
            },
            .pointer_down => |p| {
                if (!std.math.isFinite(p.point.x) or !std.math.isFinite(p.point.y)) return error.InvalidCoordinates;
            },
            .pointer_up => |p| {
                if (!std.math.isFinite(p.point.x) or !std.math.isFinite(p.point.y)) return error.InvalidCoordinates;
            },
            .display_scale => |s| if (!std.math.isFinite(s) or s <= 0) return error.InvalidScale,
            else => {},
        }
    }
};
/// UI-thread only. Overflow discards all queued events and latches a visible fault,
/// because losing focus-up/release/text events cannot be safely continued.
pub fn Queue(comptime capacity: usize) type {
    return struct {
        const Self = @This();
        comptime {
            if (capacity == 0 or capacity > @import("profile.zig").queue_events) @compileError("queue capacity exceeds base UI profile");
        }
        events: [capacity]Event = undefined,
        head: usize = 0,
        len: usize = 0,
        faulted: bool = false,
        overflow_count: u64 = 0,
        pub fn push(q: *Self, e: Event) !void {
            try e.validate();
            if (q.faulted) return error.InputFaulted;
            if (q.len == capacity) {
                q.faulted = true;
                q.len = 0;
                q.head = 0;
                q.overflow_count +|= 1;
                return error.QueueFull;
            }
            q.events[(q.head + q.len) % capacity] = e;
            q.len += 1;
        }
        pub fn pop(q: *Self) ?Event {
            if (q.faulted or q.len == 0) return null;
            const e = q.events[q.head];
            q.head = (q.head + 1) % capacity;
            q.len -= 1;
            return e;
        }
        /// Caller must first invalidate dispatch/focus/capture and explicitly surface fault.
        pub fn reset(q: *Self) void {
            q.head = 0;
            q.len = 0;
            q.faulted = false;
        }
    };
}

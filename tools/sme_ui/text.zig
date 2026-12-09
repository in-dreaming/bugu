//! Fixed-capacity transactional UTF-8 editor. All offsets are UTF-8 bytes at
//! extended-grapheme boundaries. No allocations, normalization or hidden truncation.
const std = @import("std");
const unicode = @import("unicode.zig");
pub const Error = unicode.Error || error{ InvalidSelection, EmbeddedNul, CompositionActive, InvalidCompositionRange };
pub const Selection = struct {
    anchor: usize = 0,
    caret: usize = 0,
    pub fn start(s: Selection) usize {
        return @min(s.anchor, s.caret);
    }
    pub fn end(s: Selection) usize {
        return @max(s.anchor, s.caret);
    }
};
pub const Direction = enum { left, right, home, end, up, down };
pub fn Buffer(comptime capacity: usize) type {
    return struct {
        const Self = @This();
        comptime {
            if (capacity == 0 or capacity > @import("profile.zig").document_bytes) @compileError("document capacity exceeds base UI profile");
        }
        storage: [capacity]u8 = undefined,
        len: usize = 0,
        selection: Selection = .{},
        pub fn bytes(self: *const Self) []const u8 {
            return self.storage[0..self.len];
        }
        pub fn selected(self: *const Self) []const u8 {
            return self.bytes()[self.selection.start()..self.selection.end()];
        }
        pub fn setSelection(self: *Self, s: Selection) Error!void {
            if (!unicode.isBoundary(self.bytes(), s.anchor) or !unicode.isBoundary(self.bytes(), s.caret)) return error.InvalidSelection;
            self.selection = s;
        }
        pub fn set(self: *Self, bytes_: []const u8) Error!void {
            try unicode.validate(bytes_);
            if (std.mem.indexOfScalar(u8, bytes_, 0) != null) return error.EmbeddedNul;
            if (bytes_.len > capacity) return error.BufferFull;
            var tmp: [capacity]u8 = undefined;
            @memcpy(tmp[0..bytes_.len], bytes_);
            self.storage = tmp;
            self.len = bytes_.len;
            self.selection = .{ .anchor = self.len, .caret = self.len };
        }
        pub fn insert(self: *Self, value: []const u8) Error!void {
            try unicode.validate(value);
            if (std.mem.indexOfScalar(u8, value, 0) != null) return error.EmbeddedNul;
            const a = self.selection.start();
            const b = self.selection.end();
            if (a > self.len or b > self.len or !unicode.isBoundary(self.bytes(), a) or !unicode.isBoundary(self.bytes(), b)) return error.InvalidSelection;
            const remain = self.len - (b - a);
            if (value.len > capacity - remain) return error.BufferFull;
            // Scratch makes aliasing, capacity failure and overlapping selection atomic.
            var tmp: [capacity]u8 = undefined;
            @memcpy(tmp[0..a], self.storage[0..a]);
            @memcpy(tmp[a..][0..value.len], value);
            @memcpy(tmp[a + value.len ..][0 .. self.len - b], self.storage[b..self.len]);
            self.storage = tmp;
            self.len = remain + value.len;
            const desired = a + value.len;
            const caret = if (unicode.isBoundary(self.bytes(), desired)) desired else unicode.nextBoundary(self.bytes(), desired);
            self.selection = .{ .anchor = caret, .caret = caret };
        }
        pub fn erase(self: *Self, backward: bool) Error!void {
            const old = self.selection;
            if (old.anchor == old.caret) {
                if (backward) self.selection.anchor = unicode.previousBoundary(self.bytes(), old.caret) else self.selection.caret = unicode.nextBoundary(self.bytes(), old.caret);
            }
            self.insert("") catch |err| {
                self.selection = old;
                return err;
            };
        }
        fn lineStart(self: *const Self, pos: usize) usize {
            var p = pos;
            while (p > 0) {
                if (self.storage[p - 1] == '\n') break;
                p -= 1;
            }
            return p;
        }
        fn lineEnd(self: *const Self, pos: usize) usize {
            var p = pos;
            while (p < self.len and self.storage[p] != '\n') p += 1;
            if (p > 0 and self.storage[p - 1] == '\r') p -= 1;
            return p;
        }
        fn vertical(self: *const Self, up: bool) usize {
            const pos = self.selection.caret;
            const start = self.lineStart(pos);
            var col: usize = 0;
            var columns = unicode.Iterator.init(self.bytes()[start..pos]) catch unreachable;
            while (columns.next()) |b| {
                if (b > 0) col += 1;
            }
            const target_start = if (up) (if (start == 0) return pos else self.lineStart(start - 1)) else blk: {
                const e = self.lineEnd(pos);
                if (e >= self.len) return pos;
                var n = e;
                if (self.storage[n] == '\r') n += 1;
                if (n < self.len and self.storage[n] == '\n') n += 1;
                break :blk n;
            };
            const target_end = self.lineEnd(target_start);
            var target = unicode.Iterator.init(self.bytes()[target_start..target_end]) catch unreachable;
            var count: usize = 0;
            while (target.next()) |b| {
                if (count == col) return target_start + b;
                count += 1;
            }
            return target_end;
        }
        pub fn move(self: *Self, direction: Direction, extend: bool) void {
            const p = self.selection.caret;
            const next = switch (direction) {
                .left => if (!extend and self.selection.anchor != p) self.selection.start() else unicode.previousBoundary(self.bytes(), p),
                .right => if (!extend and self.selection.anchor != p) self.selection.end() else unicode.nextBoundary(self.bytes(), p),
                .home => self.lineStart(p),
                .end => self.lineEnd(p),
                .up => self.vertical(true),
                .down => self.vertical(false),
            };
            self.selection.caret = next;
            if (!extend) self.selection.anchor = next;
        }
        pub fn selectAll(self: *Self) void {
            self.selection = .{ .anchor = 0, .caret = self.len };
        }
        /// Caller sends returned owned copy to platform clipboard. Cut mutates only
        /// after successful OS clipboard write through finishCut, not before it.
        pub fn copy(self: *const Self, out: []u8) Error![]const u8 {
            const s = self.selected();
            if (out.len < s.len) return error.BufferFull;
            @memcpy(out[0..s.len], s);
            return out[0..s.len];
        }
        pub fn finishCut(self: *Self, expected: Selection, expected_bytes: []const u8) Error!void {
            if (!std.meta.eql(expected, self.selection) or !std.mem.eql(u8, expected_bytes, self.selected())) return error.InvalidSelection;
            try self.insert("");
        }
    };
}
pub const Composition = struct {
    pub const capacity = 4095;
    storage: [capacity]u8 = undefined,
    len: usize = 0,
    active: bool = false,
    start_codepoint: i32 = -1,
    length_codepoint: i32 = -1,
    pub fn bytes(self: *const Composition) []const u8 {
        return self.storage[0..self.len];
    }
    pub fn update(self: *Composition, value: []const u8, start: i32, length: i32) Error!void {
        try unicode.validate(value);
        if (value.len > capacity) return error.BufferFull;
        if (std.mem.indexOfScalar(u8, value, 0) != null) return error.EmbeddedNul;
        if (start < -1 or length < -1) return error.InvalidCompositionRange;
        if (start >= 0) {
            const begin = unicode.codepointToByte(value, @intCast(start)) catch return error.InvalidCompositionRange;
            if (length >= 0) _ = unicode.codepointToByte(value[begin..], @intCast(length)) catch return error.InvalidCompositionRange;
        } else if (length >= 0) {
            _ = unicode.codepointToByte(value, @intCast(length)) catch return error.InvalidCompositionRange;
        }
        @memcpy(self.storage[0..value.len], value);
        self.len = value.len;
        self.active = value.len != 0;
        self.start_codepoint = start;
        self.length_codepoint = length;
    }
    pub fn cancel(self: *Composition) void {
        self.len = 0;
        self.active = false;
        self.start_codepoint = -1;
        self.length_codepoint = -1;
    }
};

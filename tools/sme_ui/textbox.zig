//! Reusable editor commands. Platform clipboard read/write functions are supplied
//! by the host; clipboard failure never deletes selected text or inserts a prefix.
const text = @import("text.zig");
const dispatch = @import("dispatch.zig");
pub const Command = union(enum) { move: struct { direction: text.Direction, extend: bool }, backspace, delete_forward, select_all, newline, insert: []const u8 };
pub fn TextBox(comptime capacity: usize) type {
    return struct {
        const Self = @This();
        buffer: text.Buffer(capacity) = .{},
        multiline: bool = true,
        pub fn command(self: *Self, d: *const dispatch.Dispatcher, cmd: Command) !void {
            if (!d.shortcutsAllowed()) return error.CompositionActive;
            switch (cmd) {
                .move => |m| self.buffer.move(m.direction, m.extend),
                .backspace => try self.buffer.erase(true),
                .delete_forward => try self.buffer.erase(false),
                .select_all => self.buffer.selectAll(),
                .newline => {
                    if (!self.multiline) return error.SingleLine;
                    try self.buffer.insert("\n");
                },
                .insert => |value| {
                    if (!self.multiline and @import("std").mem.indexOfAny(u8, value, "\r\n") != null) return error.SingleLine;
                    try self.buffer.insert(value);
                },
            }
        }
        pub fn copy(self: *Self, d: *const dispatch.Dispatcher, scratch: []u8, write: anytype) !void {
            if (!d.shortcutsAllowed()) return error.CompositionActive;
            const value = try self.buffer.copy(scratch);
            try write(value);
        }
        pub fn cut(self: *Self, d: *const dispatch.Dispatcher, scratch: []u8, write: anytype) !void {
            if (!d.shortcutsAllowed()) return error.CompositionActive;
            const selection = self.buffer.selection;
            const value = try self.buffer.copy(scratch);
            try write(value);
            try self.buffer.finishCut(selection, value);
        }
        pub fn paste(self: *Self, d: *const dispatch.Dispatcher, scratch: []u8, read: anytype) !void {
            if (!d.shortcutsAllowed()) return error.CompositionActive;
            const value = try read(scratch);
            try self.command(d, .{ .insert = value });
        }
    };
}

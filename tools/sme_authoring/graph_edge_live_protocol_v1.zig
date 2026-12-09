//! Bounded independent single-edge command wire. No V1 initial-live widening.
const std = @import("std");
pub const profile = "bugu.sme.ordinary-graph-edge-live/v1";
pub const Command = enum { transition, stop };
pub const Parser = struct {
    bytes: [32]u8 = undefined,
    len: usize = 0,
    transition_seen: bool = false,
    stopped: bool = false,
    pub fn push(self: *Parser, c: u8) !?Command {
        if (self.stopped) return error.InvalidCommand;
        if (c != '\n') {
            if (c < 32 or c > 126 or self.len == self.bytes.len) return error.InvalidCommand;
            self.bytes[self.len] = c;
            self.len += 1;
            return null;
        }
        const line = self.bytes[0..self.len];
        defer self.len = 0;
        if (std.mem.eql(u8, line, "stop") or std.mem.eql(u8, line, "close")) {
            self.stopped = true;
            return .stop;
        }
        if (std.mem.eql(u8, line, "transition 1") and !self.transition_seen) {
            self.transition_seen = true;
            return .transition;
        }
        return error.InvalidCommand;
    }
    pub fn eof(self: *Parser) !Command {
        if (self.len != 0) return error.InvalidCommand;
        self.stopped = true;
        return .stop;
    }
};
pub fn edgeId(text: []const u8) !u64 {
    if (text.len != 16) return error.InvalidEdgeId;
    for (text) |c| if (!((c >= '0' and c <= '9') or (c >= 'a' and c <= 'f'))) return error.InvalidEdgeId;
    const id = try std.fmt.parseInt(u64, text, 16);
    if (id == 0) return error.InvalidEdgeId;
    return id;
}
test "fragmented exact transition then stop, no replay" {
    var p: Parser = .{};
    for ("transition 1") |c| try std.testing.expectEqual(null, try p.push(c));
    try std.testing.expectEqual(Command.transition, (try p.push('\n')).?);
    for ("transition 1") |c| _ = try p.push(c);
    try std.testing.expectError(error.InvalidCommand, p.push('\n'));
    var q: Parser = .{};
    for ("stop") |c| _ = try q.push(c);
    try std.testing.expectEqual(Command.stop, (try q.push('\n')).?);
    try std.testing.expectError(error.InvalidCommand, q.push('x'));
}
test "unknown sequence, partial EOF, oversized and control characters reject" {
    for ([_][]const u8{ "transition 2", "transition 01", "transition", "", "stop 1" }) |line| {
        var p: Parser = .{};
        for (line) |c| _ = try p.push(c);
        try std.testing.expectError(error.InvalidCommand, p.push('\n'));
    }
    var p: Parser = .{};
    _ = try p.push('t');
    try std.testing.expectError(error.InvalidCommand, p.eof());
    var q: Parser = .{};
    for (0..32) |_| _ = try q.push('x');
    try std.testing.expectError(error.InvalidCommand, q.push('x'));
    var r: Parser = .{};
    try std.testing.expectError(error.InvalidCommand, r.push('\r'));
    var s: Parser = .{};
    try std.testing.expectEqual(Command.stop, try s.eof());
}
test "edge ID exact lowercase hexadecimal never JS number" {
    try std.testing.expectEqual(@as(u64, 0xffffffffffffffff), try edgeId("ffffffffffffffff"));
    for ([_][]const u8{ "0", "0000000000000000", "FFFFFFFFFFFFFFFF", "000000000000000g", "12345678901234567" }) |v| try std.testing.expectError(error.InvalidEdgeId, edgeId(v));
}

/// A read command pending before a successful native ticket, not a receipt.
pub fn commandNotSubmitted(stopping: bool, pending: bool, submitted: bool) bool {
    return stopping and pending and !submitted;
}
test "pre-ticket Stop evidence requires a genuinely read pending command" {
    try std.testing.expect(commandNotSubmitted(true, true, false));
    try std.testing.expect(!commandNotSubmitted(true, false, false));
    try std.testing.expect(!commandNotSubmitted(true, true, true));
    try std.testing.expect(!commandNotSubmitted(false, true, false));
    var p: Parser = .{};
    for ("transition 1") |c| _ = try p.push(c);
    try std.testing.expectEqual(Command.transition, (try p.push('\n')).?);
    try std.testing.expectEqual(Command.stop, try p.eof());
}

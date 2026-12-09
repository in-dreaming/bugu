//! Standalone recorder/formatter checks; no playback or timing claims.
const std = @import("std");
const diag = @import("bugu_audio").music.GraphLiveDiagnostic;
const Sink = struct {
    bytes: [100 * 1024]u8 = undefined,
    len: usize = 0,
    pub fn writeAll(self: *@This(), data: []const u8) !void {
        if (data.len > self.bytes.len - self.len) return error.NoSpaceLeft;
        @memcpy(self.bytes[self.len..][0..data.len], data);
        self.len += data.len;
    }
    fn text(self: *const @This()) []const u8 {
        return self.bytes[0..self.len];
    }
};
fn contains(s: []const u8, needle: []const u8) !void {
    try std.testing.expect(std.mem.indexOf(u8, s, needle) != null);
}
test "complete JSON records preserve all scalar fields and source sequence" {
    var r: diag.Recorder(true) = .{};
    r.recordAttempt(.{ .kind = "attempt", .render = 11, .control = 12, .tick = 13, .data = .{ 1, 2, 3, 4, 5, 6, 7, 8 }, .reason = "StreamNotReady" });
    r.recordCritical(.{ .kind = "ticket" });
    var sink: Sink = .{};
    try r.exportJsonl(&sink, 42, true);
    try contains(sink.text(), "\"pid\":42");
    try contains(sink.text(), "\"ordinal\":0,\"sequence\":1,\"kind\":\"attempt\",\"render\":11,\"control\":12,\"tick\":13,\"data\":[1,2,3,4,5,6,7,8],\"reason\":\"StreamNotReady\"");
    try contains(sink.text(), "\"ordinal\":1,\"sequence\":2");
    try contains(sink.text(), "\"record_count\":2,\"export_complete\":true,\"cleanup_complete\":true");
    try contains(sink.text(), "\"truncated\":false");
    var lines = std.mem.splitScalar(u8, sink.text(), '\n');
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, line, .{});
        defer parsed.deinit();
        try std.testing.expect(parsed.value == .object);
    }
}
test "freeze preserves preceding window and distinguishes every loss counter" {
    var r: diag.Recorder(true) = .{};
    r.setFirstCue(96000);
    for (0..130) |_| r.recordAttempt(.{ .kind = "waiting" });
    r.noteMinimum(96000);
    try std.testing.expectEqual(diag.FreezeReason.none, r.freeze_reason);
    r.noteMinimum(96001);
    for (0..33) |_| r.recordAttempt(.{ .kind = "after" });
    for (0..64) |_| r.recordCritical(.{ .kind = "critical" });
    r.recordCritical(.{ .kind = "bad\"label" });
    try std.testing.expectEqual(@as(u64, 2), r.history_overwritten);
    try std.testing.expectEqual(@as(u64, 1), r.post_window_omitted);
    try std.testing.expectEqual(@as(u64, 1), r.critical_overflow);
    var sink: Sink = .{};
    try r.exportJsonl(&sink, 42, false);
    try contains(sink.text(), "\"record_count\":224");
    try contains(sink.text(), "\"history_overwritten\":2");
    try contains(sink.text(), "\"invalid_labels\":1,\"truncated\":true");
    try contains(sink.text(), "\"freeze_reason\":\"minimum_crossed_first_cue\"");
    try std.testing.expect(sink.len < 100 * 1024);
}
test "plan crossing freezes without representing minimum as a plan" {
    var r: diag.Recorder(true) = .{};
    r.setFirstCue(96000);
    r.notePlan(480000);
    try std.testing.expectEqual(diag.FreezeReason.plan_crossed_first_cue, r.freeze_reason);
    try std.testing.expectEqual(@as(u64, 480000), r.first_plan.?);
    try std.testing.expectEqualStrings("first_plan", r.critical[0].value.kind);
    try std.testing.expectEqual(@as(u64, 480000), r.critical[0].value.data[0]);
    var minimum: diag.Recorder(true) = .{};
    minimum.setFirstCue(96000);
    minimum.noteMinimum(96001);
    try std.testing.expect(minimum.first_plan == null);
}
test "disabled recorder has no recording effects" {
    var r: diag.Recorder(false) = .{};
    r.recordCritical(.{ .kind = "ticket" });
    r.recordAttempt(.{ .kind = "attempt" });
    r.setFirstCue(1);
    r.noteMinimum(2);
    r.notePlan(3);
    try std.testing.expectEqual(@as(u64, 0), r.sequence);
    try std.testing.expect(r.first_cue == null and r.first_plan == null);
    var sink: Sink = .{};
    try r.exportJsonl(&sink, 0, false);
    try contains(sink.text(), "\"enabled\":false");
    try contains(sink.text(), "\"record_count\":0");
}

test "normal rolling history replacement is not scope truncation" {
    var r: diag.Recorder(true) = .{};
    for (0..129) |_| r.recordAttempt(.{ .kind = "waiting" });
    var sink: Sink = .{};
    try r.exportJsonl(&sink, 1, true);
    try contains(sink.text(), "\"history_overwritten\":1");
    try contains(sink.text(), "\"truncated\":false");
}
test "maximum fields and all retained slots fit below 100 KiB" {
    var r: diag.Recorder(true) = .{};
    const max = std.math.maxInt(u64);
    const value: diag.Record = .{ .kind = "abcdefghijklmnopqrstuvwxyz012345", .reason = "abcdefghijklmnopqrstuvwxyz012345", .render = max, .control = max, .tick = max, .data = @splat(max) };
    for (0..63) |_| r.recordCritical(value);
    for (0..128) |_| r.recordAttempt(value);
    r.setFirstCue(1);
    r.noteMinimum(2);
    for (0..32) |_| r.recordAttempt(value);
    var sink: Sink = .{};
    try r.exportJsonl(&sink, max, true);
    try contains(sink.text(), "\"record_count\":224");
    try std.testing.expect(sink.len < 100 * 1024);
}
test "writer failure propagates rather than claiming export completion" {
    const Failing = struct {
        pub fn writeAll(_: *@This(), _: []const u8) error{WriteFailed}!void {
            return error.WriteFailed;
        }
    };
    var r: diag.Recorder(true) = .{};
    var sink: Failing = .{};
    try std.testing.expectError(error.WriteFailed, r.exportJsonl(&sink, 1, true));
}

test "post window omission is intentional bounded retention not truncation" {
    var r: diag.Recorder(true) = .{};
    r.setFirstCue(1);
    r.noteMinimum(2);
    for (0..100) |_| r.recordAttempt(.{ .kind = "after" });
    r.recordCritical(.{ .kind = "terminal" });
    var sink: Sink = .{};
    try r.exportJsonl(&sink, 1, true);
    try contains(sink.text(), "\"post_window_limit\":32");
    try contains(sink.text(), "\"post_window_omitted\":68");
    try contains(sink.text(), "\"truncated\":false");
    try contains(sink.text(), "\"kind\":\"terminal\"");
}

test "critical only anchors exclude rolling scope and fit reserved v2 envelope" {
    var r: diag.Recorder(true) = .{};
    const max = std.math.maxInt(u64);
    const label = "abcdefghijklmnopqrstuvwxyzABCDEF";
    for (0..64) |_| r.recordCritical(.{ .kind = label, .reason = label, .render = max, .control = max, .tick = max, .data = @splat(max) });
    for (0..200) |_| r.recordAttempt(.{ .kind = "excluded" });
    var sink: Sink = .{};
    try r.exportCriticalJsonl(&sink, max, true);
    try contains(sink.text(), "\"scope\":\"critical-only\",\"post_window_limit\":0");
    try contains(sink.text(), "\"record_count\":64");
    try contains(sink.text(), "\"history_overwritten\":0,\"post_window_omitted\":0");
    try std.testing.expect(std.mem.indexOf(u8, sink.text(), "excluded") == null);
    try std.testing.expect(sink.len < 28 * 1024);
}

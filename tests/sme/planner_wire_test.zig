//! Narrow TASK009 fixed-record representation handoff only. These patterned
//! specimens are not admitted bank records. No loader, build or IR validation.
const std = @import("std");
const bank = @import("sme-bank");
const s = bank.schema;
fn check(comptime T: type, value: T, expected: []const u8) !void {
    try std.testing.expectEqual(expected.len, bank.wireSize(T));
    var bytes: [128]u8 = @splat(0xcc);
    bank.encode(T, value, bytes[0..expected.len]);
    try std.testing.expectEqualSlices(u8, expected, bytes[0..expected.len]);
    try std.testing.expectEqualDeep(value, try bank.decode(T, expected));
    try std.testing.expectError(error.TruncatedBank, bank.decode(T, expected[0 .. expected.len - 1]));
    try std.testing.expectEqual(@as(u8, 0xcc), bytes[expected.len]);
}
fn key() s.Named {
    return .{ .id = 0x0102030405060708, .name = 0x0a0b0c0d };
}
fn prefix(expected: []u8) void {
    @memcpy(expected[0..12], &[_]u8{ 8, 7, 6, 5, 4, 3, 2, 1, 13, 12, 11, 10 });
}
test "planner Cue fixed LE suffix is at byte57" {
    var row = std.mem.zeroes(s.Cue);
    row.key = key();
    row.beat_role = .offbeat;
    row.tail_frames = 0x01020304;
    row.min_lead_frames = 0x05060708;
    var expected: [66]u8 = @splat(0);
    prefix(&expected);
    @memcpy(expected[57..66], &[_]u8{ 3, 4, 3, 2, 1, 8, 7, 6, 5 });
    try check(s.Cue, row, &expected);
}
test "planner Transition fixed LE suffix is at byte91" {
    var row = std.mem.zeroes(s.Transition);
    row.key = key();
    row.sync = .authored_exit_cue;
    row.beat_role = .beat;
    row.overlap_frames = 0x01020304;
    row.paths = .{ .first = 0x05060708, .count = 0x090a0b0c };
    var expected: [104]u8 = @splat(0);
    prefix(&expected);
    expected[40] = 5;
    @memcpy(expected[91..104], &[_]u8{ 2, 4, 3, 2, 1, 8, 7, 6, 5, 12, 11, 10, 9 });
    try check(s.Transition, row, &expected);
}
test "planner FillStep fixed LE overlap suffix is at byte12" {
    const row: s.FillStep = .{ .segment = 1, .entry = 2, .exit = 3, .overlap_frames = 0x01020304 };
    try check(s.FillStep, row, &.{ 1, 0, 0, 0, 2, 0, 0, 0, 3, 0, 0, 0, 4, 3, 2, 1 });
}
test "planner TransitionPath fixed LE35 byte representation" {
    var row = std.mem.zeroes(s.TransitionPath);
    row.key = key();
    row.transition = 1;
    row.source_exit = 2;
    row.target_entry = 3;
    row.fill = 4;
    row.authored_rank = 0x01020304;
    row.sync_penalty = 0x0506;
    row.handoff = .hard_cut;
    var expected: [35]u8 = @splat(0);
    prefix(&expected);
    @memcpy(expected[12..35], &[_]u8{ 1, 0, 0, 0, 2, 0, 0, 0, 3, 0, 0, 0, 4, 0, 0, 0, 4, 3, 2, 1, 6, 5, 3 });
    try check(s.TransitionPath, row, &expected);
}
test "planner Platform fixed LE quota suffix is at byte100" {
    var row = std.mem.zeroes(s.Platform);
    row.key = key();
    row.profile_hash = @splat(0xaa);
    row.max_fill_steps = 0x0102;
    row.max_required_chunks = 0x0304;
    row.planner_minimum_window_frames = 0x05060708;
    var expected: [108]u8 = @splat(0);
    prefix(&expected);
    @memset(expected[68..100], 0xaa);
    @memcpy(expected[100..108], &[_]u8{ 2, 1, 4, 3, 8, 7, 6, 5 });
    try check(s.Platform, row, &expected);
}
test "planner new enum tags remain one byte and reject unknown codes" {
    inline for (.{ s.Sync, s.BeatRole, s.Handoff }) |T| {
        try std.testing.expectEqual(@as(usize, 1), bank.wireSize(T));
        inline for (std.meta.fields(T), 0..) |field, i| {
            const encoded = [_]u8{@intCast(i)};
            try std.testing.expectEqual(@as(T, @enumFromInt(field.value)), try bank.decode(T, &encoded));
        }
        try std.testing.expectError(error.InvalidRecord, bank.decode(T, &.{255}));
    }
    try std.testing.expectEqual(@as(u8, 4), @intFromEnum(s.Sync.segment_end));
    try std.testing.expectEqual(@as(u8, 5), @intFromEnum(s.Sync.authored_exit_cue));
}
test "planner path table appends without renumbering referenced tables" {
    // 43 planner-era tables plus 7 graph and 5 policy tables appended later.
    try std.testing.expectEqual(@as(usize, 55), s.table_count);
    inline for (.{ .{ s.Table.transitions, 9 }, .{ s.Table.cues, 11 }, .{ s.Table.platforms, 19 }, .{ s.Table.fill_steps, 24 }, .{ s.Table.tempo_tick_frames, 41 }, .{ s.Table.transition_paths, 42 } }) |pair| try std.testing.expectEqual(@as(usize, pair[1]), @intFromEnum(pair[0]));
    try std.testing.expectEqual(s.bit(.transitions), s.requiredCapability(.transition_paths));
    try std.testing.expectEqual(@as(u32, 4096), s.countLimit(.transition_paths));
}

//! Cross-branch codec regression: planner3, voice4, bus5 coexist without a second wire.
const std = @import("std");
const t = @import("sme-trace");
const a = std.testing.allocator;
fn header() t.Header {
    return .{ .compiler_version = 1, .algorithm_version = 1, .bank_content_hash = @splat(1), .profile = 1, .seed = 7, .initial_state_hash = @splat(2), .sample_rate = 48000, .quantum_frames = 256, .bank_major = 1, .bank_minor = 0, .bank_build_id = 1, .generation = 1, .capacity_profile_hash = @splat(3) };
}
fn records() [3]t.ScheduleEntry {
    return .{
        .{ .planner_candidate = .{ .context = 1, .request_id = 2, .transport_epoch = 3, .asset_generation = 4, .rule_id = 5, .path_id = 6, .source_segment = 7, .readiness_snapshot_version = 8, .sync = .next_bar, .score = .{ .sync_penalty = 0, .readiness_penalty = 1, .authored_rank = 2, .audible_frame = 48000, .source_cue_id = 9, .fill_route_id = 0, .target_cue_id = 10, .target_segment_id = 11 }, .result = .success } },
        .{ .voice_budget = .{ .context = 1, .transport_epoch = 3, .asset_generation = 4, .frame = 48000, .profile = 1, .profile_hash = @splat(5), .group = 6, .layer = 7, .from_state = .real, .to_state = .virtual, .protection = .optional, .authored_priority = 8, .audibility_q24 = 0, .drop_rank = 9, .reason = .below_threshold, .required = 0, .available = 0 } },
        .{ .bus = .{ .context = 1, .transport_epoch = 3, .asset_generation = 4, .command_id = 5, .sequence = 6, .planned_frame = 48000, .executed_frame = 48000, .graph_generation = 7, .graph_hash = @splat(8), .artifact_generation = 9, .artifact_hash = @splat(10), .operation = .target, .target = .bus_gain, .object = 0, .value_bits = @bitCast(@as(f32, 0.5)), .ramp_frames = 128, .result = .success } },
    };
}
test "integrated planner voice bus records retain numeric tags and canonical mixed wire" {
    const values = records();
    for (values, 3..) |value, tag| {
        try value.validate();
        var row: [t.schema.max_record_bytes]u8 = undefined;
        var enc: t.codec.Encoder = .{ .bytes = &row };
        try enc.put(value);
        try std.testing.expectEqual(@as(u8, @intCast(tag)), row[0]);
        try std.testing.expectEqual(@as(u8, 0), row[1]);
    }
    var buf: [4096]u8 = undefined;
    const bytes = try t.encode(t.ScheduleEntry, &buf, header(), &values);
    var decoded = try t.decode(t.ScheduleEntry, a, bytes, 3);
    defer decoded.deinit();
    try std.testing.expectEqualDeep(values, decoded.records[0..3].*);
    const json = try t.exportJson(t.ScheduleEntry, a, header(), &values, .{});
    defer a.free(json);
    var imported = try t.importJson(t.ScheduleEntry, a, json, 3);
    defer imported.deinit();
    var round: [4096]u8 = undefined;
    try std.testing.expectEqualSlices(u8, bytes, try t.encode(t.ScheduleEntry, &round, imported.header, imported.records));
}
test "integrated homogeneous APIs preserve projection and reject mixed record kinds" {
    const values = records();
    inline for (.{ .{ t.PlannerRecord, "planner_candidate" }, .{ t.VoiceBudgetRecord, "voice_budget" }, .{ t.BusEvent, "bus" } }, 0..) |entry, i| {
        const T = entry[0];
        const value = @field(values[i], entry[1]);
        var homogeneous: [2048]u8 = undefined;
        var mixed: [2048]u8 = undefined;
        const bytes = try t.encode(T, &homogeneous, header(), &.{value});
        try std.testing.expectEqualSlices(u8, bytes, try t.encode(t.ScheduleEntry, &mixed, header(), &.{values[i]}));
        var decoded = try t.decode(T, a, bytes, 1);
        defer decoded.deinit();
        try std.testing.expectEqualDeep(value, decoded.records[0]);
        var all: [4096]u8 = undefined;
        const all_bytes = try t.encode(t.ScheduleEntry, &all, header(), &values);
        try std.testing.expectError(error.UnexpectedRecordKind, t.decode(T, a, all_bytes, 3));
    }
}

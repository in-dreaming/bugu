const std = @import("std");
const trace = @import("sme-trace");
const s = trace.schema;
const a = std.testing.allocator;
fn header() trace.Header {
    return .{ .compiler_version = 1, .algorithm_version = 1, .bank_content_hash = @splat(0x11), .profile = 1, .seed = 0x1020304050607080, .initial_state_hash = @splat(0x22), .sample_rate = 48000, .quantum_frames = 256, .bank_major = 1, .bank_minor = 0, .bank_build_id = 1, .generation = 1, .capacity_profile_hash = @splat(0x33) };
}
fn row() s.PlannerRecord {
    return .{ .context = 1, .request_id = 2, .transport_epoch = 3, .asset_generation = 4, .rule_id = 5, .path_id = 6, .source_segment = 7, .readiness_snapshot_version = 8, .sync = .next_bar, .score = .{ .sync_penalty = 0, .readiness_penalty = 1, .authored_rank = 2, .audible_frame = 48000, .source_cue_id = 9, .fill_route_id = 0, .target_cue_id = 10, .target_segment_id = 11 }, .result = .success };
}
test "planner trace compact canonical binary JSON privacy and homogeneous rejection" {
    const record = row();
    var raw: [s.max_record_bytes]u8 = undefined;
    var e: trace.codec.Encoder = .{ .bytes = &raw };
    try e.put(s.ScheduleEntry{ .planner_candidate = record });
    try std.testing.expect(e.offset <= s.max_record_bytes);
    var bytes: [2048]u8 = undefined;
    const encoded = try trace.encode(s.PlannerRecord, &bytes, header(), &.{record});
    var decoded = try trace.decode(s.PlannerRecord, a, encoded, 1);
    defer decoded.deinit();
    try std.testing.expectEqualDeep(record, decoded.records[0]);
    var mixed = try trace.decode(s.ScheduleEntry, a, encoded, 1);
    defer mixed.deinit();
    try std.testing.expectEqualDeep(record, mixed.records[0].planner_candidate);
    try std.testing.expectError(error.UnexpectedRecordKind, trace.decode(s.ScheduleRecord, a, encoded, 1));
    try std.testing.expectError(error.UnexpectedRecordKind, trace.decode(s.TransactionRecord, a, encoded, 1));
    const diagnostic: s.Diagnostic = .{ .path = "private-path", .username = "private-user", .machine = "private-machine", .serial = "private-serial", .secret = "private-secret" };
    const json = try trace.exportJson(s.PlannerRecord, a, header(), &.{record}, diagnostic);
    defer a.free(json);
    const csv = try trace.exportCsv(s.PlannerRecord, a, header(), &.{record}, diagnostic);
    defer a.free(csv);
    inline for (std.meta.fields(s.Diagnostic)) |f| {
        try std.testing.expect(std.mem.indexOf(u8, json, @field(diagnostic, f.name)) == null);
        try std.testing.expect(std.mem.indexOf(u8, csv, @field(diagnostic, f.name)) == null);
    }
    var parsed = try trace.importJson(s.PlannerRecord, a, json, 1);
    defer parsed.deinit();
    try std.testing.expectEqualDeep(record, parsed.records[0]);
    try std.testing.expectError(error.InvalidLength, trace.decode(s.PlannerRecord, a, encoded, 0));
    try std.testing.expectError(error.InvalidLength, trace.decode(s.PlannerRecord, a, encoded[0 .. encoded.len - 1], 1));
}
test "planner score loss columns and malformed identity are rejected" {
    var r = row();
    r.result = .rejected;
    r.reason = .score_lost;
    for (1..9) |column| {
        r.score_loser_column = @intCast(column);
        try r.validate();
    }
    r.score_loser_column = 0;
    try std.testing.expectError(error.InvalidEvent, r.validate());
    r.score_loser_column = 9;
    try std.testing.expectError(error.InvalidEvent, r.validate());
    r = row();
    r.score = null;
    try std.testing.expectError(error.InvalidEvent, r.validate());
    inline for (.{ "context", "request_id", "transport_epoch", "asset_generation", "rule_id", "path_id" }) |field| {
        r = row();
        @field(r, field) = 0;
        try std.testing.expectError(error.InvalidEvent, r.validate());
    }
    r = row();
    r.score.?.readiness_penalty = 2;
    try std.testing.expectError(error.InvalidEvent, r.validate());
}
test "planner extension preserves existing event golden bytes" {
    const record: s.ScheduleRecord = .{ .kind = .executed, .command_id = 1, .context = 1, .plan_id = 1, .phase_id = 1, .plan_epoch = 1, .transport_epoch = 1, .asset_generation = 1, .planned_frame = 512, .executed_frame = 512 };
    var bytes: [2048]u8 = undefined;
    try std.testing.expectEqualSlices(u8, @embedFile("trace_schedule_v2.golden"), try trace.encode(s.ScheduleRecord, &bytes, header(), &.{record}));
}

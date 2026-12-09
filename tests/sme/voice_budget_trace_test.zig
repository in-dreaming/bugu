const std = @import("std");
const trace = @import("sme-trace");
const s = trace.schema;
const a = std.testing.allocator;
fn header() trace.Header {
    return .{ .compiler_version = 1, .algorithm_version = 1, .bank_content_hash = @splat(1), .profile = 1, .seed = 0, .initial_state_hash = @splat(2), .sample_rate = 48000, .quantum_frames = 256, .bank_major = 1, .bank_minor = 0, .bank_build_id = 1, .generation = 1, .capacity_profile_hash = @splat(3) };
}
fn record() trace.VoiceBudgetRecord {
    return .{ .context = 1, .transport_epoch = 2, .asset_generation = 3, .frame = 4096, .profile = 4, .profile_hash = @splat(5), .group = 6, .layer = 7, .from_state = .real, .to_state = .virtual, .protection = .optional, .authored_priority = 8, .audibility_q24 = 0, .drop_rank = 9, .reason = .below_threshold, .required = 0, .available = 0 };
}
test "voice budget canonical tag and binary JSON CSV privacy roundtrip" {
    const r = record();
    var bytes: [2048]u8 = undefined;
    var row: [512]u8 = undefined;
    var enc: trace.codec.Encoder = .{ .bytes = &row };
    try enc.put(@as(trace.ScheduleEntry, .{ .voice_budget = r }));
    try std.testing.expectEqualSlices(u8, &.{ 4, 0, 1, 0, 0, 0, 0, 0, 0, 0 }, row[0..10]);
    const encoded = try trace.encode(trace.VoiceBudgetRecord, &bytes, header(), &.{r});
    var decoded = try trace.decode(trace.VoiceBudgetRecord, a, encoded, 1);
    defer decoded.deinit();
    try std.testing.expectEqualDeep(r, decoded.records[0]);
    const diagnostic: s.Diagnostic = .{ .path = "private-path", .username = "private-user", .machine = "private-host", .serial = "private-serial", .secret = "private-secret" };
    const json = try trace.exportJson(trace.VoiceBudgetRecord, a, header(), &.{r}, diagnostic);
    defer a.free(json);
    const csv = try trace.exportCsv(trace.VoiceBudgetRecord, a, header(), &.{r}, diagnostic);
    defer a.free(csv);
    inline for (std.meta.fields(s.Diagnostic)) |field| {
        try std.testing.expect(std.mem.indexOf(u8, json, @field(diagnostic, field.name)) == null);
        try std.testing.expect(std.mem.indexOf(u8, csv, @field(diagnostic, field.name)) == null);
    }
    var imported = try trace.importJson(trace.VoiceBudgetRecord, a, json, 1);
    defer imported.deinit();
    var round: [2048]u8 = undefined;
    try std.testing.expectEqualSlices(u8, encoded, try trace.encode(trace.VoiceBudgetRecord, &round, imported.header, imported.records));
    try std.testing.expectEqual(s.Classification.public, s.fieldClassification(trace.VoiceBudgetRecord, "profile_hash"));
}
test "voice budget malformed lineage identity amplitude and capacity reject" {
    inline for (.{ "context", "transport_epoch", "asset_generation", "profile" }) |field| {
        var r = record();
        @field(r, field) = 0;
        try std.testing.expectError(error.InvalidEvent, r.validate());
    }
    var r = record();
    r.profile_hash = @splat(0);
    try std.testing.expectError(error.InvalidEvent, r.validate());
    r = record();
    r.audibility_q24 = 64 * (1 << 24);
    try r.validate();
    r.audibility_q24 += 1;
    try std.testing.expectError(error.InvalidEvent, r.validate());
    r = record();
    r.group = 0;
    try std.testing.expectError(error.InvalidEvent, r.validate());
    r.layer = 0;
    try std.testing.expectError(error.InvalidEvent, r.validate());
    r.reason = .real_capacity;
    r.required = 64;
    r.available = 64;
    try std.testing.expectError(error.InvalidEvent, r.validate());
    r.required = 65;
    try r.validate();
    r.reason = .required_minimum;
    r.required = 0;
    try r.validate();
    var bad_state: trace.codec.Decoder = .{ .bytes = &.{4} };
    try std.testing.expectError(error.InvalidEnum, bad_state.get(s.VoiceState));
    var bad_protection: trace.codec.Decoder = .{ .bytes = &.{4} };
    try std.testing.expectError(error.InvalidEnum, bad_protection.get(s.VoiceProtection));
    var bad_reason: trace.codec.Decoder = .{ .bytes = &.{ 13, 0 } };
    try std.testing.expectError(error.InvalidEnum, bad_reason.get(s.VoiceReason));
}
test "voice budget mixed projection rejects old homogeneous consumer" {
    var bytes: [2048]u8 = undefined;
    const encoded = try trace.encode(trace.ScheduleEntry, &bytes, header(), &.{.{ .voice_budget = record() }});
    try std.testing.expectError(error.UnexpectedRecordKind, trace.decode(trace.ScheduleRecord, a, encoded, 1));
    try std.testing.expectEqual(@as(u16, 1), @intFromEnum(s.ScheduleEntryTag.event));
    try std.testing.expectEqual(@as(u16, 2), @intFromEnum(s.ScheduleEntryTag.transaction));
    try std.testing.expectEqual(@as(u16, 4), @intFromEnum(s.ScheduleEntryTag.voice_budget));
}

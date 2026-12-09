//! Source-only candidate; compile/run qualification and target registration pending.
const std = @import("std");
const source = @import("sme-fixed-sidechain-source-v1");
const a = std.testing.allocator;
const fixture = "{\"schema\":\"bugu.sme.fixed-sidechain-author/v1\",\"profile\":\"v3_stinger_fixed_bus_sidechain_v1\",\"music_gain_db\":-12,\"sidechain_enabled\":true}";

fn reject(bytes: []const u8) !void {
    if (source.parse(a, bytes)) |_| return error.ExpectedRejection else |_| {}
}

fn rejectReplacement(old: []const u8, replacement: []const u8) !void {
    const bytes = try std.mem.replaceOwned(u8, a, fixture, old, replacement);
    defer a.free(bytes);
    try reject(bytes);
}

test "fixed sidechain definition owns exact scalar values and is order independent" {
    const first = try source.parse(a, fixture);
    try std.testing.expectEqual(@as(i8, -12), first.music_gain_db);
    try std.testing.expect(first.sidechain_enabled);
    const reordered = " { \"sidechain_enabled\": true, \"music_gain_db\": -12, \"profile\": \"v3_stinger_fixed_bus_sidechain_v1\", \"schema\": \"bugu.sme.fixed-sidechain-author/v1\" } \n";
    try std.testing.expectEqualDeep(first, try source.parse(a, reordered));
    try std.testing.expectEqualDeep(first, try source.parse(a, fixture));
    const disabled = try std.mem.replaceOwned(u8, a, fixture, "true", "false");
    defer a.free(disabled);
    const second = try source.parse(a, disabled);
    try std.testing.expect(!second.sidechain_enabled);
    try std.testing.expectEqual(first.music_gain_db, second.music_gain_db);
}

test "fixed sidechain music gain accepts exact integer boundaries including negative zero" {
    const cases = [_]struct { text: []const u8, gain: i8 }{
        .{ .text = "-60", .gain = -60 },
        .{ .text = "-1", .gain = -1 },
        .{ .text = "0", .gain = 0 },
        .{ .text = "-0", .gain = 0 },
    };
    for (cases) |case| {
        const bytes = try std.mem.replaceOwned(u8, a, fixture, "-12", case.text);
        defer a.free(bytes);
        try std.testing.expectEqual(case.gain, (try source.parse(a, bytes)).music_gain_db);
    }
}

test "fixed sidechain gain rejects rounding exponent fractional overflow and wrong types" {
    for ([_][]const u8{
        "-61", "1", "-128", "128", "9007199254740993", "-9007199254740993",
        "18446744073709551616", "-18446744073709551616", "-60.00000000000000001",
        "0.00000000000000001", "-12.0", "0.0", "-1e1", "0e0", "1e9999",
        "\"-12\"", "null", "true", "false", "[]", "{}", "+0", "01", "-01",
    }) |bad| try rejectReplacement("-12", bad);
}

test "fixed sidechain requires exact schema profile and boolean types" {
    for ([_][]const u8{ "null", "1", "0", "\"true\"", "[]", "{}" }) |bad| try rejectReplacement("true", bad);
    try rejectReplacement(source.schema, "bugu.sme.fixed-sidechain-author/v2");
    try rejectReplacement(source.profile, "v3_arbitrary_sidechain");
    for ([_][]const u8{ "null", "1", "true", "[]", "{}" }) |bad| {
        try rejectReplacement("\"" ++ source.schema ++ "\"", bad);
        try rejectReplacement("\"" ++ source.profile ++ "\"", bad);
    }
}

test "fixed sidechain rejects missing unknown duplicate and graph expansion fields" {
    for ([_][]const u8{
        "\"schema\":\"" ++ source.schema ++ "\",",
        "\"profile\":\"" ++ source.profile ++ "\",",
        "\"music_gain_db\":-12,",
        ",\"sidechain_enabled\":true",
    }) |field| try rejectReplacement(field, "");
    try rejectReplacement("music_gain_db", "music_bus_id");
    for ([_][]const u8{
        ",\"path\":\"audio/music.wav\"}", ",\"bus_id\":1}", ",\"edges\":[]}",
        ",\"threshold_db\":-18}", ",\"ratio\":4}", ",\"peak_window_frames\":1}",
        ",\"schema\":\"" ++ source.schema ++ "\"}",
        ",\"profile\":\"" ++ source.profile ++ "\"}",
        ",\"music_gain_db\":-12}", ",\"sidechain_enabled\":true}",
        ",\"sidechain_enabled\":false}", ",\"sidechain_\\u0065nabled\":true}",
    }) |suffix| {
        const bytes = try std.mem.concat(a, u8, &.{ fixture[0 .. fixture.len - 1], suffix });
        defer a.free(bytes);
        try reject(bytes);
    }
}

test "fixed sidechain rejects non objects malformed trailing values and oversized documents" {
    for ([_][]const u8{ "", " ", "[]", "null", "true", "1", "\"x\"", "{", "{}" }) |bad| try reject(bad);
    try reject(fixture ++ "{}");
    try reject(fixture ++ " true");
    try reject(fixture ++ "\x00");
    try reject(fixture[0 .. fixture.len - 1]);
    var bounded: [source.max_document_bytes]u8 = @splat(' ');
    @memcpy(bounded[0..fixture.len], fixture);
    try std.testing.expectEqualDeep(try source.parse(a, fixture), try source.parse(a, &bounded));
    var oversized: [source.max_document_bytes + 1]u8 = @splat(' ');
    @memcpy(oversized[0..fixture.len], fixture);
    try std.testing.expectError(error.InvalidFixedSidechainDocument, source.parse(a, &oversized));
}

test "fixed sidechain profile pins topology and detector parameters" {
    try std.testing.expectEqualStrings("bugu.fixed-sidechain.v1", source.metadata_id);
    try std.testing.expectEqual(@as(u32, 48_000), source.Fixed.sample_rate_hz);
    try std.testing.expectEqual(@as(u32, 4800), source.Fixed.meter_window_frames);
    try std.testing.expectEqual(@as(f32, 12), source.Fixed.signal_cap_db);
    try std.testing.expectEqual(@as(f32, 0), source.Fixed.automation_cap_db);
    try std.testing.expectEqual(@as(f32, 12), source.Fixed.combined_cap_db);
    try std.testing.expectEqual(@as(u8, 3), source.Fixed.bus_count);
    try std.testing.expectEqual(@as(u8, 2), source.Fixed.channels);
    try std.testing.expectEqual(@as(u8, 2), source.Fixed.edge_count);
    try std.testing.expectEqual(@as(f32, 1), source.Fixed.edge_gain);
    try std.testing.expectEqual(@as(u32, 1), source.Fixed.detector_peak_window_frames);
    try std.testing.expectEqual(@as(u32, 1), source.Fixed.detector_rms_window_frames);
    try std.testing.expectEqual(@as(f32, -18), source.Fixed.threshold_db);
    try std.testing.expectEqual(@as(f32, 4), source.Fixed.ratio);
    try std.testing.expectEqual(@as(f32, 0), source.Fixed.knee_db);
    try std.testing.expectEqual(@as(u32, 0), source.Fixed.attack_frames);
    try std.testing.expectEqual(@as(u32, 0), source.Fixed.hold_frames);
    try std.testing.expectEqual(@as(u32, 0), source.Fixed.release_frames);
    try std.testing.expectEqual(@as(u32, 0), source.Fixed.lookahead_frames);
    try std.testing.expectEqual(@as(f32, 0), source.Fixed.makeup_db);
    try std.testing.expectEqual(@as(u8, 0), source.Fixed.additional_voice_count);
}

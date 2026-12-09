const std = @import("std");
const core = @import("sme-wav-preparation-v1");
test "WAV preparation symmetric32767 explicit ties-even and limits" {
    try std.testing.expectEqual(@as(i16, 0), try core.quantize(0));
    try std.testing.expectEqual(@as(i16, 32767), try core.quantize(1));
    try std.testing.expectEqual(@as(i16, -32767), try core.quantize(-1));
    // ±0.5*32767 is exactly ±16383.5, rounding to even ±16384.
    try std.testing.expectEqual(@as(i16, 16384), try core.quantize(0.5));
    try std.testing.expectEqual(@as(i16, -16384), try core.quantize(-0.5));
    try std.testing.expectError(error.SampleOutOfRange, core.quantize(1.0001));
    try std.testing.expectError(error.InvalidSample, core.quantize(std.math.nan(f32)));
    try std.testing.expectError(error.InvalidSample, core.quantize(std.math.inf(f32)));
}
test "WAV preparation stereo mean strict f64 then f32 and phase cancellation" {
    try std.testing.expectEqual(@as(f32, 0), try core.stereoMean(1, -1));
    try std.testing.expectEqual(@as(f32, 1), try core.stereoMean(1, 1));
    try std.testing.expectEqual(@as(f32, 0.125), try core.stereoMean(0.5, -0.25));
    try std.testing.expectError(error.SampleOutOfRange, core.stereoMean(1.01, -1.01));
}
test "WAV preparation frozen SRC kernel verified" {
    try std.testing.expect(core.importer.verifyFrozenKernel());
}

const valid_request =
    \\{"schema":"bugu.sme.wav-preparation-request/v1","profile":"mono48k-eight-second/v1","filename":"source.wav","license":"Synthetic test","original_bytes":12,"original_sha256":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","start_frame_48k":0,"channel_policy":"mono_or_stereo_mean/v1","quantization":"pcm16_symmetric32767_rne/v1","acknowledged":true}
;
fn replaced(source: []const u8, before: []const u8, after: []const u8) ![]u8 {
    return std.mem.replaceOwned(u8, std.testing.allocator, source, before, after);
}
test "WAV preparation strict request types unknown duplicate and unicode" {
    var parsed = try core.parseRequest(std.testing.allocator, valid_request);
    defer parsed.deinit();
    try std.testing.expectEqual(@as(u32, 0), parsed.value.start_frame_48k);
    const pairs = [_][2][]const u8{
        .{ "\"original_bytes\":12", "\"original_bytes\":\"12\"" },
        .{ "\"original_bytes\":12", "\"original_bytes\":12.0" },
        .{ "\"original_bytes\":12", "\"original_bytes\":1.2e1" },
        .{ "\"start_frame_48k\":0", "\"start_frame_48k\":-1" },
        .{ "\"start_frame_48k\":0", "\"start_frame_48k\":384001" },
        .{ "\"start_frame_48k\":0", "\"start_frame_48k\":0,\"start_frame_48k\":0" },
        .{ "\"start_frame_48k\":0", "\"unexpected\":0" },
        .{ "\"acknowledged\":true", "\"acknowledged\":false" },
        .{ "\"acknowledged\":true", "\"acknowledged\":\"true\"" },
        .{ "source.wav", "../source.wav" },
        .{ "source.wav", "source\\u0085.wav" },
        .{ "source.wav", "source\\ud800.wav" },
        .{ "source.wav", "source\xff.wav" },
        .{ "Synthetic test", " Synthetic test" },
        .{ "Synthetic test", "Synthetic test\\u00a0" },
        .{ "Synthetic test", "Synthetic\\u009f test" },
        .{ "mono_or_stereo_mean/v1", "mono_only/v1" },
    };
    for (pairs) |pair| {
        const changed = try replaced(valid_request, pair[0], pair[1]);
        defer std.testing.allocator.free(changed);
        try std.testing.expectError(error.InvalidRequest, core.parseRequest(std.testing.allocator, changed));
    }
}

fn tempoRequest(bpm_json: []const u8) ![]u8 {
    const schema = try replaced(valid_request, "wav-preparation-request/v1", "wav-preparation-request/constant-tempo-v1");
    defer std.testing.allocator.free(schema);
    const profile = try replaced(schema, "mono48k-eight-second/v1", "mono48k-four-bar-constant-tempo/v1");
    defer std.testing.allocator.free(profile);
    return std.fmt.allocPrint(std.testing.allocator, "{s},\"bpm\":{s}}}", .{ profile[0 .. profile.len - 1], bpm_json });
}
test "WAV preparation legacy request serialization remains byte identical without bpm" {
    var parsed = try core.parseRequest(std.testing.allocator, valid_request);
    defer parsed.deinit();
    try std.testing.expect(parsed.value.bpm == null);
    try std.testing.expectEqual(@as(u32, 384000), try core.selectedFrames(parsed.value));
    const encoded = try std.json.Stringify.valueAlloc(std.testing.allocator, parsed.value, .{ .emit_null_optional_fields = false });
    defer std.testing.allocator.free(encoded);
    try std.testing.expectEqualStrings(valid_request, encoded);
}
test "WAV preparation four bar selected frames independently derived for every admitted BPM" {
    const bpms = [_]u32{ 120, 125, 128, 144, 150 };
    for (bpms) |bpm| {
        const text = try std.fmt.allocPrint(std.testing.allocator, "{d}", .{bpm});
        defer std.testing.allocator.free(text);
        const bytes = try tempoRequest(text);
        defer std.testing.allocator.free(bytes);
        var parsed = try core.parseRequest(std.testing.allocator, bytes);
        defer parsed.deinit();
        try std.testing.expectEqual(bpm, parsed.value.bpm.?);
        try std.testing.expectEqual(@as(u32, 4 * 4 * 60 * 48000 / bpm), try core.selectedFrames(parsed.value));
        const encoded = try std.json.Stringify.valueAlloc(std.testing.allocator, parsed.value, .{ .emit_null_optional_fields = false });
        defer std.testing.allocator.free(encoded);
        try std.testing.expectEqualStrings(bytes, encoded);
    }
}
test "WAV preparation tempo rejects noninteger unsupported missing duplicate and mismatched BPM" {
    for ([_][]const u8{ "null", "true", "\"128\"", "128.0", "128.5", "1.28e2", "119", "121", "151", "-1", "4294967296" }) |bpm| {
        const bytes = try tempoRequest(bpm);
        defer std.testing.allocator.free(bytes);
        try std.testing.expectError(error.InvalidRequest, core.parseRequest(std.testing.allocator, bytes));
    }
    const valid = try tempoRequest("128");
    defer std.testing.allocator.free(valid);
    const pairs = [_][2][]const u8{
        .{ ",\"bpm\":128", "" },
        .{ "\"bpm\":128", "\"bpm\":128,\"bpm\":128" },
        .{ "\"bpm\":128", "\"bpm\":128,\"extra\":0" },
        .{ "\"bpm\":128", "\"other\":128" },
        .{ "mono48k-four-bar-constant-tempo/v1", "mono48k-eight-second/v1" },
        .{ "wav-preparation-request/constant-tempo-v1", "wav-preparation-request/v1" },
        .{ "\"start_frame_48k\":0", "\"start_frame_48k\":384001" },
    };
    for (pairs) |pair| {
        const bytes = try replaced(valid, pair[0], pair[1]);
        defer std.testing.allocator.free(bytes);
        try std.testing.expectError(error.InvalidRequest, core.parseRequest(std.testing.allocator, bytes));
    }
    for ([_][]const u8{ "120", "null" }) |bpm| {
        const bytes = try std.fmt.allocPrint(std.testing.allocator, "{s},\"bpm\":{s}}}", .{ valid_request[0 .. valid_request.len - 1], bpm });
        defer std.testing.allocator.free(bytes);
        try std.testing.expectError(error.InvalidRequest, core.parseRequest(std.testing.allocator, bytes));
    }
}

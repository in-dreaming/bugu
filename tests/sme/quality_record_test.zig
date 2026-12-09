//! Focused new quality-integration tests. Not a TASK-003 bank robustness review.
const std = @import("std");
const bank = @import("sme-bank");
const s = bank.schema;
const q = @import("sme-audio-quality");
const mapping = @import("sme-quality-record");
const fixtures = @import("sme-audio-quality-fixtures");
const a = std.testing.allocator;

fn input(samples: []const f32) q.Input {
    return .{ .samples = samples, .layout = .mono, .channel_mask = 4, .source_hash = q.hashPcm(samples), .profile_hash = @splat(9) };
}
fn pcm(bytes: []const u8) ![]f32 {
    const values = try a.alloc(f32, bytes.len / 4);
    for (values, 0..) |*v, i| v.* = @bitCast(std.mem.readInt(u32, bytes[i * 4 ..][0..4], .little));
    return values;
}
fn roundtrip(report: q.Report) !s.AudioQualityReportV1 {
    const record = try mapping.fromReport(report);
    var bytes: [bank.wireSize(s.AudioQualityReportV1)]u8 = undefined;
    bank.encode(s.AudioQualityReportV1, record, &bytes);
    const decoded = try bank.decode(s.AudioQualityReportV1, &bytes);
    try std.testing.expectEqualDeep(record, decoded);
    try bank.validateQualityRecord(decoded);
    var again: [bytes.len]u8 = undefined;
    bank.encode(s.AudioQualityReportV1, decoded, &again);
    try std.testing.expectEqualSlices(u8, &bytes, &again);
    return decoded;
}

// Independent reflection compares every scanner field by name/type, including
// every policy/speaker/raw-loop value, with only the explicit wire renames.
fn expectMapped(comptime T: type, source: T, target: anytype) !void {
    switch (@typeInfo(T)) {
        .@"struct" => |info| inline for (info.fields) |field| {
            if (comptime T == q.Report and std.mem.eql(u8, field.name, "frames")) {
                try std.testing.expectEqual(@field(source, field.name), target.measurement_frames);
            } else try expectMapped(field.type, @field(source, field.name), @field(target, field.name));
        },
        .array => |info| for (source, target) |left, right| try expectMapped(info.child, left, right),
        .optional => |info| if (source) |value| {
            try expectMapped(info.child, value, target);
        },
        .bool => try std.testing.expectEqual(@intFromBool(source), target),
        .@"enum" => try std.testing.expectEqualStrings(@tagName(source), @tagName(target)),
        else => try std.testing.expectEqual(source, target),
    }
}

test "quality scanner record wire roundtrip preserves complete report and exact stride" {
    const values = try pcm(fixtures.cases[1].pcm);
    defer a.free(values);
    var in = input(values);
    in.loop = .{ .start = 0, .end = values.len };
    in.encoded_hash = @splat(17); // Optional provenance is preserved at either stage.
    const report = try q.scan(a, in, .{ .loop_severity = .report_only, .lufs_range = .{ .minimum = -80, .maximum = 10 }, .required_measurements = 0x3f });
    const record = try roundtrip(report);
    try expectMapped(q.Report, report, record);
    try std.testing.expectEqual(@as(u8, 1), record.encoded_hash_present);
    try std.testing.expectEqual(@as(u8, 1), record.loop_present);
    try std.testing.expectEqual(@as(u8, 1), record.policy.lufs_range_present);
    try std.testing.expectEqual(@as(usize, 1645), bank.wireSize(s.AudioQualityReportV1));
    try std.testing.expectEqual(@as(usize, 56), bank.wireSize(s.Codec));
    try std.testing.expectEqual(@as(usize, 68), bank.wireSize(s.Chunk));
    try std.testing.expectEqual(@as(usize, 60), bank.wireSize(s.SeekEntryV1));
}

test "quality normalized truepeak warning allowed decoded hard failure rejected" {
    const values = try pcm(fixtures.cases[4].pcm);
    defer a.free(values);
    const report = try q.scan(a, input(values), .{});
    try std.testing.expect(report.true_peak_dbtp > 0);
    const record = try roundtrip(report);
    try std.testing.expectEqual(s.Verdict.warn, record.verdict);
    try std.testing.expect(record.warnings & q.issueBit(.true_peak) != 0);
    const report_only = try q.scan(a, input(values), .{ .normalized_true_peak_severity = .report_only });
    _ = try roundtrip(report_only);
    var encoded = input(values);
    encoded.stage = .decoded_encoded;
    encoded.encoded_hash = @splat(3);
    const failed = try q.scan(a, encoded, .{ .normalized_true_peak_severity = .report_only });
    try std.testing.expectError(error.AudioQualityGateFailed, mapping.fromReport(failed));
    var forged = record;
    forged.stage = .decoded_encoded;
    forged.encoded_hash_present = 1;
    forged.encoded_hash = @splat(3);
    try std.testing.expectError(error.AudioQualityGateFailed, bank.validateQualityRecord(forged));
}

test "quality missing optional loop and short diagnostics stay unavailable mandatory rejects" {
    const values = [_]f32{ 0.25, 0.25, -0.25, -0.25 };
    const absent = try q.scan(a, input(&values), .{ .loop_severity = .fail });
    const absent_record = try roundtrip(absent);
    try std.testing.expectEqual(@as(u32, 0x1f), absent_record.completed_measurements);
    try std.testing.expectEqual(@as(u8, 0), absent_record.loop_present);
    try std.testing.expectError(error.MissingRequiredMeasurement, q.scan(a, input(&values), .{ .require_loop = true }));
    var in = input(&values);
    in.loop = .{ .start = 0, .end = 4 };
    const short = try q.scan(a, in, .{ .loop_severity = .report_only });
    const record = try roundtrip(short);
    try expectMapped(q.Report, short, record);
    try std.testing.expectEqual(s.QualityLoopState.insufficient_duration, record.channel[0].loop.state);
    try std.testing.expect(record.channel[0].loop.seam_excess > 0);
    try std.testing.expectEqual(@as(u8, 0), record.channel[0].loop.dc_anomaly);
    try std.testing.expectEqual(q.issueBit(.loop_insufficient), record.warnings);
    try std.testing.expectEqual(@as(u32, 0x1f), record.completed_measurements);
    for ([_]q.QualityPolicyV1{ .{ .require_loop = true }, .{ .loop_severity = .fail }, .{ .required_measurements = 0x3f } }) |policy| {
        const failure = try q.scan(a, in, policy);
        try std.testing.expectError(error.AudioQualityGateFailed, mapping.fromReport(failure));
    }
    var forged = record;
    forged.completed_measurements |= 0x20;
    try std.testing.expectError(error.AudioReportMismatch, bank.validateQualityRecord(forged));
}

test "quality LUFS silence and insufficient duration are explicit required loudness fails" {
    const short = [_]f32{ 0, 0 };
    const unavailable = try q.scan(a, input(&short), .{ .lufs_range = .{ .minimum = -30, .maximum = -5 }, .lufs_severity = .warn });
    const record = try roundtrip(unavailable);
    try std.testing.expectEqual(s.LoudnessState.insufficient_duration, record.loudness_state);
    try std.testing.expect(record.warnings & q.issueBit(.loudness_unavailable) != 0);
    try std.testing.expectEqual(@as(u32, 0x1f), record.completed_measurements);
    const silence = try pcm(fixtures.cases[0].pcm);
    defer a.free(silence);
    const silent = try q.scan(a, input(silence), .{});
    const silent_record = try roundtrip(silent);
    try std.testing.expectEqual(s.LoudnessState.silence, silent_record.loudness_state);
    try std.testing.expectEqual(@as(u8, 1), silent_record.peak_silence);
    for ([_][]const f32{ &short, silence }) |values| {
        const failed = try q.scan(a, input(values), .{ .lufs_range = .{ .minimum = -30, .maximum = -5 }, .require_lufs_range = true });
        try std.testing.expectError(error.AudioQualityGateFailed, mapping.fromReport(failed));
    }
}

test "quality natural periodic raw seam is preserved without fabricated loop gate" {
    const values = try pcm(fixtures.cases[6].pcm);
    defer a.free(values);
    var in = input(values);
    in.loop = .{ .start = 0, .end = values.len };
    const report = try q.scan(a, in, .{ .loop_severity = .fail, .require_loop = true });
    const record = try roundtrip(report);
    try expectMapped(q.Report, report, record);
    try std.testing.expect(@abs(record.channel[0].loop.seam_delta) > record.policy.loop_seam_excess_maximum);
    try std.testing.expect(record.channel[0].loop.seam_excess <= record.policy.loop_seam_excess_maximum);
    try std.testing.expectEqual(@as(u32, 0x3f), record.completed_measurements);
}

test "quality report-only loop retains raw diagnostics and effective custom policy" {
    var values: [512]f32 = undefined;
    @memset(values[0..256], 0.25);
    @memset(values[256..], -0.25);
    var in = input(&values);
    in.loop = .{ .start = 0, .end = values.len };
    const report = try q.scan(a, in, .{ .dc_absolute_maximum = 0.005, .dc_severity = .report_only, .normalized_true_peak_maximum_dbtp = -1, .normalized_true_peak_severity = .report_only, .loop_window_frames = 128, .loop_seam_excess_maximum = 0.004, .loop_slope_excess_maximum = 0.008, .loop_dc_difference_maximum = 0.006, .loop_severity = .report_only, .require_loop = true, .lufs_range = .{ .minimum = -90, .maximum = -1 }, .required_measurements = 0x3f });
    const record = try roundtrip(report);
    try expectMapped(q.Report, report, record);
    try std.testing.expectEqual(@as(u32, 0), record.warnings);
    try std.testing.expectEqual(@as(u8, 1), record.channel[0].loop.dc_anomaly);
    try std.testing.expect(record.channel[0].loop.dc_difference > 0);
    try std.testing.expect(record.channel[0].loop.seam_excess > 0);
    try std.testing.expectEqualSlices(u8, &report.effective_policy_hash, &record.effective_policy_hash);
}

test "quality canonical and explicit multichannel speaker metadata roundtrips" {
    const layouts = [_]struct { layout: q.Layout, mask: u32 }{ .{ .layout = .mono, .mask = 4 }, .{ .layout = .stereo, .mask = 3 }, .{ .layout = .surround_5_1, .mask = 0x3f }, .{ .layout = .surround_7_1, .mask = 0x63f }, .{ .layout = .explicit_mask, .mask = 0x21808 } };
    for (layouts) |item| {
        var values: [8 * 256]f32 = @splat(0);
        const channels: usize = @popCount(item.mask);
        for (0..256) |frame| for (0..channels) |ch| {
            values[frame * channels + ch] = @as(f32, @floatFromInt(ch + 1)) * (if (frame % 2 == 0) @as(f32, 0.01) else -0.01);
        };
        var in = input(values[0 .. channels * 256]);
        in.layout = item.layout;
        in.channel_mask = item.mask;
        in.loop = .{ .start = 0, .end = 256 };
        const report = try q.scan(a, in, .{});
        const record = try roundtrip(report);
        try expectMapped(q.Report, report, record);
    }
}

test "quality inconsistent hashes policy availability diagnostics and flags reject" {
    const samples = [_]f32{ 0.1, -0.1, 0.1, -0.1 };
    var in = input(&samples);
    in.loop = .{ .start = 0, .end = samples.len };
    const report = try q.scan(a, in, .{});
    const record = try roundtrip(report);
    var bad = record;
    bad.completed_measurements = 0;
    try std.testing.expectError(error.MissingRequiredPass, bank.validateQualityRecord(bad));
    var missing_report = report;
    missing_report.completed_measurements = 0;
    try std.testing.expectError(error.MissingRequiredPass, mapping.fromReport(missing_report));
    try std.testing.expectEqual(@as(u32, 0), (s.AudioQualityReportV1{}).completed_measurements);
    inline for (.{ "source_hash", "audio_hash", "policy_hash", "effective_policy_hash" }) |name| {
        bad = record;
        @field(bad, name) = s.zero_hash;
        try std.testing.expectError(error.AudioReportMismatch, bank.validateQualityRecord(bad));
    }
    bad = record;
    bad.policy.loop_window_frames += 1;
    try std.testing.expectError(error.AudioReportMismatch, bank.validateQualityRecord(bad));
    bad = record;
    bad.encoded_hash[0] = 1;
    try std.testing.expectError(error.AudioReportMismatch, bank.validateQualityRecord(bad));
    bad = record;
    bad.loop_present = 2;
    try std.testing.expectError(error.InvalidRecord, bank.validateQualityRecord(bad));
    bad = record;
    bad.channel[0].loop.seam_excess += 0.5;
    try std.testing.expectError(error.AudioReportMismatch, bank.validateQualityRecord(bad));
    bad = record;
    bad.channel[0].loop.dc_anomaly = 1;
    try std.testing.expectError(error.AudioReportMismatch, bank.validateQualityRecord(bad));
    bad = record;
    bad.channel[0].speaker.loudness_weight = 0;
    try std.testing.expectError(error.AudioReportMismatch, bank.validateQualityRecord(bad));
    bad = record;
    bad.channel[1].dc = 0.2;
    try std.testing.expectError(error.AudioReportMismatch, bank.validateQualityRecord(bad));
    bad = record;
    bad.sample_peak_dbfs += 1;
    try std.testing.expectError(error.AudioReportMismatch, bank.validateQualityRecord(bad));
    bad = record;
    bad.loudness_state = .measured;
    try std.testing.expectError(error.AudioReportMismatch, bank.validateQualityRecord(bad));
    bad = record;
    bad.warnings = 0;
    try std.testing.expectError(error.AudioReportMismatch, bank.validateQualityRecord(bad));
    bad = record;
    bad.verdict = .pass;
    try std.testing.expectError(error.AudioReportMismatch, bank.validateQualityRecord(bad));
    bad = record;
    bad.channel[0].rms = std.math.nan(f64);
    try std.testing.expectError(error.InvalidRecord, bank.validateQualityRecord(bad));
    var bytes: [bank.wireSize(s.AudioQualityReportV1)]u8 = undefined;
    bank.encode(s.AudioQualityReportV1, bad, &bytes);
    try std.testing.expectError(error.InvalidRecord, bank.decode(s.AudioQualityReportV1, &bytes));
}

fn wireOffset(comptime T: type, comptime name: []const u8) usize {
    var offset: usize = 0;
    inline for (std.meta.fields(T)) |field| {
        if (comptime std.mem.eql(u8, name, field.name)) return offset;
        offset += bank.wireSize(field.type);
    }
    unreachable;
}

test "quality encoded success explicit presence flags and corrupt wire reject" {
    const samples = [_]f32{ 0.1, -0.1, 0.1, -0.1 };
    var in = input(&samples);
    in.stage = .decoded_encoded;
    in.encoded_hash = @splat(3);
    const report = try q.scan(a, in, .{ .required_measurements = 0 });
    const record = try roundtrip(report);
    try expectMapped(q.Report, report, record);
    try std.testing.expectEqual(@as(u32, 0), record.policy.required_measurements);
    try std.testing.expectEqual(@as(u32, 0x1f), record.completed_measurements);
    try std.testing.expectEqual(@as(u8, 1), record.encoded_hash_present);
    try std.testing.expectEqual(@as(u8, 0), record.loop_present);
    try std.testing.expectEqual(@as(u8, 0), record.policy.lufs_range_present);
    var bad = record;
    bad.encoded_hash_present = 0;
    bad.encoded_hash = s.zero_hash;
    try std.testing.expectError(error.AudioReportMismatch, bank.validateQualityRecord(bad));
    var bytes: [bank.wireSize(s.AudioQualityReportV1)]u8 = undefined;
    bank.encode(s.AudioQualityReportV1, record, &bytes);
    bytes[wireOffset(s.AudioQualityReportV1, "stage")] = 0xff;
    try std.testing.expectError(error.InvalidRecord, bank.decode(s.AudioQualityReportV1, &bytes));
    bank.encode(s.AudioQualityReportV1, record, &bytes);
    bytes[wireOffset(s.AudioQualityReportV1, "encoded_hash_present")] = 2;
    const invalid_flag = try bank.decode(s.AudioQualityReportV1, &bytes);
    try std.testing.expectError(error.InvalidRecord, bank.validateQualityRecord(invalid_flag));
    bank.encode(s.AudioQualityReportV1, record, &bytes);
    bytes[wireOffset(s.AudioQualityReportV1, "effective_policy_hash")] ^= 1;
    const invalid_hash = try bank.decode(s.AudioQualityReportV1, &bytes);
    try std.testing.expectError(error.AudioReportMismatch, bank.validateQualityRecord(invalid_hash));
    try std.testing.expectError(error.TruncatedBank, bank.decode(s.AudioQualityReportV1, bytes[0 .. bytes.len - 1]));
}

test "quality one frame short boundary and measured loop threshold map precisely" {
    const values: [128]f32 = @splat(0);
    for ([_]usize{ 1, 2, 126, 127, 128 }) |length| {
        var in = input(values[0..length]);
        in.loop = .{ .start = 0, .end = length };
        const report = try q.scan(a, in, .{});
        const record = try roundtrip(report);
        try expectMapped(q.Report, report, record);
        try std.testing.expectEqual(@as(u32, @intCast(length / 2)), record.channel[0].loop.window_frames);
        try std.testing.expectEqual(@as(u32, if (length < 128) 0x1f else 0x3f), record.completed_measurements);
        try std.testing.expectEqual(@as(u32, if (length < 128) q.issueBit(.loop_insufficient) else 0), record.warnings);
    }
}

test "real ten-second constant statistics retain bounded summation rounding" {
    const samples = try a.alloc(f32, 480_000);
    defer a.free(samples);
    @memset(samples, 0.3);
    const report = try q.scan(a, input(samples), .{});
    try report.requirePassed();
    const record = try roundtrip(report);
    try std.testing.expectEqual(report.channel[0].rms, record.channel[0].rms);
    try std.testing.expectEqual(report.channel[0].dc, record.channel[0].dc);
    var corrupted = record;
    corrupted.channel[0].dc += 0.000001;
    try std.testing.expectError(error.AudioReportMismatch, bank.validateQualityRecord(corrupted));
}

test "strict decoded true-peak gate uses linear peak despite rounded stored dB" {
    const samples = [_]f32{1};
    var source = input(&samples);
    source.stage = .decoded_encoded;
    source.encoded_hash = @splat(3);
    var record = try mapping.fromReport(try q.scan(a, source, .{}));
    record.true_peak = 1 + 1e-14;
    record.channel[0].true_peak = record.true_peak;
    record.true_peak_dbtp = 0;
    try std.testing.expectError(error.AudioQualityGateFailed, bank.validateQualityRecord(record));
}

test "exact silence cannot have measured nonzero loudness" {
    const samples = try a.alloc(f32, 19200);
    defer a.free(samples);
    @memset(samples, 0);
    const report = try q.scan(a, input(samples), .{});
    var record = try mapping.fromReport(report);
    record.loudness_state = .measured;
    record.absolute_gated_blocks = 1;
    record.relative_gated_blocks = 1;
    record.integrated_lufs = -20;
    record.measured_relative_gate_lufs = -30;
    std.debug.print("\nmutated all-zero peak/RMS report claims measured LUFS=-20\n", .{});
    try std.testing.expectError(error.AudioReportMismatch, bank.validateQualityRecord(record));
}
test "measured local maximum must contain its boundary differences" {
    var samples: [256]f32 = @splat(0);
    samples[1] = 0.1;
    samples[254] = -0.1;
    var in = input(&samples);
    in.loop = .{ .start = 0, .end = samples.len };
    const report = try q.scan(a, in, .{ .loop_severity = .report_only });
    var record = try mapping.fromReport(report);
    // Last and first differences are +0.1, part of each measured support window.
    // A smaller maximum is impossible even without access to the original PCM.
    record.channel[0].loop.local_max_difference = 0;
    record.channel[0].loop.seam_excess = 0;
    std.debug.print("\nmutated local_max_difference=0; boundary differences={d},{d}\n", .{ record.channel[0].loop.difference_before, record.channel[0].loop.difference_after });
    try std.testing.expectError(error.AudioReportMismatch, bank.validateQualityRecord(record));
}
test "strict loop seam fail uses recomputed excess" {
    var samples: [256]f32 = undefined;
    @memset(samples[0..128], 0.25);
    @memset(samples[128..], -0.25);
    var in = input(&samples);
    in.loop = .{ .start = 0, .end = samples.len };
    var policy: q.QualityPolicyV1 = .{ .loop_seam_excess_maximum = 0.5, .loop_slope_excess_maximum = 4, .loop_dc_difference_maximum = 4, .loop_severity = .fail };
    const report = try q.scan(a, in, policy);
    var record = try mapping.fromReport(report);
    policy.loop_seam_excess_maximum = 0.5 - 1e-14;
    const failed = try q.scan(a, in, policy);
    try std.testing.expectError(error.AudioQualityGateFailed, failed.requirePassed());
    record.policy.loop_seam_excess_maximum = policy.loop_seam_excess_maximum;
    record.effective_policy_hash = failed.effective_policy_hash;
    record.channel[0].loop.seam_excess = policy.loop_seam_excess_maximum;
    std.debug.print("\nmutated seam_excess={d:.17}; raw derived excess={d}; strict fail maximum={d:.17}\n", .{ record.channel[0].loop.seam_excess, @abs(record.channel[0].loop.seam_delta) - record.channel[0].loop.local_max_difference, policy.loop_seam_excess_maximum });
    try std.testing.expectError(error.AudioQualityGateFailed, bank.validateQualityRecord(record));
}

test "independent LFE only signal cannot have measured gated loudness" {
    const samples = try a.alloc(f32, 19200);
    defer a.free(samples);
    @memset(samples, 0.25);
    var in = input(samples);
    in.layout = .explicit_mask;
    in.channel_mask = 8;
    var record = try mapping.fromReport(try q.scan(a, in, .{}));
    try std.testing.expectEqual(s.LoudnessState.silence, record.loudness_state);
    record.loudness_state = .measured;
    record.absolute_gated_blocks = 1;
    record.relative_gated_blocks = 1;
    record.integrated_lufs = -20;
    record.measured_relative_gate_lufs = -30;
    std.debug.print("\nmutated LFE-only zero loudness-weight report claims measured LUFS=-20\n", .{});
    try std.testing.expectError(error.AudioReportMismatch, bank.validateQualityRecord(record));
}

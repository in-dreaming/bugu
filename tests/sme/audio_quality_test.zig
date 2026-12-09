const std = @import("std");
const q = @import("sme-audio-quality");
const f = @import("sme-audio-quality-fixtures");
const a = std.testing.allocator;
const Oracle = struct { analytic_997_half_peak_lufs: f64, cases: []Case };
const Case = struct { name: []const u8, layout: q.Layout, mask: u32, channels: u8, frames: u64, weights: []f64, sha256: []const u8, sample_peak: f64, true_peak: f64, true_peak_dbtp: f64, rms: f64, channel_rms: []f64, dc: []f64, loudness_state: q.LoudnessState, integrated_lufs: f64, blocks: u64, absolute_gated_blocks: u64, relative_gated_blocks: u64 };
fn pcm(bytes: []const u8) ![]f32 {
    const values = try a.alloc(f32, bytes.len / 4);
    for (values, 0..) |*v, i| v.* = @bitCast(std.mem.readInt(u32, bytes[i * 4 ..][0..4], .little));
    return values;
}
fn input(samples: []const f32) q.Input {
    return .{ .samples = samples, .layout = .mono, .channel_mask = 4, .source_hash = q.hashPcm(samples) };
}
fn hasWarning(r: q.Report, i: q.Issue) bool {
    return r.warnings & q.issueBit(i) != 0;
}
fn hasFailure(r: q.Report, i: q.Issue) bool {
    return r.failures & q.issueBit(i) != 0;
}
fn tone(allocator: std.mem.Allocator, frequency: f64, amplitude: f64, frames: usize, phase: f64) ![]f32 {
    const values = try allocator.alloc(f32, frames);
    for (values, 0..) |*v, i| v.* = @floatCast(amplitude * @sin(2 * std.math.pi * frequency * @as(f64, @floatFromInt(i)) / 48000 + phase));
    return values;
}

test "independent BS1770-5 PCM oracle LUFS truepeak RMS every canonical speaker and gate" {
    const parsed = try std.json.parseFromSlice(Oracle, a, f.oracle, .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    try std.testing.expectEqual(parsed.value.cases.len, f.cases.len);
    var max_tp_error: f64 = 0;
    var max_lufs_error: f64 = 0;
    var max_rms_error: f64 = 0;
    for (f.cases, parsed.value.cases) |fixture, expected| {
        try std.testing.expectEqualStrings(expected.name, fixture.name);
        const values = try pcm(fixture.pcm);
        defer a.free(values);
        var in = input(values);
        in.layout = expected.layout;
        in.channel_mask = expected.mask;
        const report = try q.scan(a, in, .{});
        max_tp_error = @max(max_tp_error, @abs(expected.true_peak_dbtp - report.true_peak_dbtp));
        max_lufs_error = @max(max_lufs_error, @abs(expected.integrated_lufs - report.integrated_lufs));
        max_rms_error = @max(max_rms_error, @abs(expected.rms - report.rms));
        try std.testing.expectEqual(expected.channels, report.channels);
        try std.testing.expectEqual(expected.frames, report.frames);
        const hex = std.fmt.bytesToHex(report.audio_hash, .lower);
        try std.testing.expectEqualStrings(expected.sha256, &hex);
        try std.testing.expectApproxEqAbs(expected.sample_peak, report.sample_peak, 1e-9);
        try std.testing.expectApproxEqAbs(expected.true_peak_dbtp, report.true_peak_dbtp, 0.1);
        try std.testing.expectApproxEqAbs(expected.rms, report.rms, 1e-6);
        try std.testing.expectEqual(expected.loudness_state, report.loudness_state);
        try std.testing.expectApproxEqAbs(expected.integrated_lufs, report.integrated_lufs, 0.1);
        try std.testing.expectEqual(expected.blocks, report.loudness_blocks);
        try std.testing.expectEqual(expected.absolute_gated_blocks, report.absolute_gated_blocks);
        try std.testing.expectEqual(expected.relative_gated_blocks, report.relative_gated_blocks);
        for (0..expected.channels) |c| {
            try std.testing.expectEqual(expected.weights[c], report.channel[c].speaker.loudness_weight);
            try std.testing.expectApproxEqAbs(expected.channel_rms[c], report.channel[c].rms, 1e-6);
            try std.testing.expectApproxEqAbs(expected.dc[c], report.channel[c].dc, 1e-9);
        }
        try std.testing.expectEqual(q.required_base_measurements, report.completed_measurements);
        try report.requirePassed();
        if (std.mem.eql(u8, expected.name, "sine997")) try std.testing.expectApproxEqAbs(parsed.value.analytic_997_half_peak_lufs, report.integrated_lufs, 0.01);
    }
    std.debug.print("quality oracle: {d} fixtures; max TP error {e} dB, LUFS error {e} LU, RMS error {e} FS\n", .{ f.cases.len, max_tp_error, max_lufs_error, max_rms_error });
}

test "policy source hash report hashes and deterministic canonical bytes" {
    var hash: q.Hash = undefined;
    std.crypto.hash.sha2.Sha256.hash(f.policy, &hash, .{});
    try std.testing.expectEqualSlices(u8, &hash, &q.frozen_policy_hash);
    const values = try pcm(f.cases[1].pcm);
    defer a.free(values);
    const first = try q.scan(a, input(values), .{});
    const second = try q.scan(a, input(values), .{});
    const bytes1 = try first.canonicalJson(a);
    defer a.free(bytes1);
    const bytes2 = try second.canonicalJson(a);
    defer a.free(bytes2);
    try std.testing.expectEqualStrings(bytes1, bytes2);
    const changed = try q.scan(a, input(values), .{ .dc_absolute_maximum = 0.002 });
    try std.testing.expect(!std.mem.eql(u8, &first.effective_policy_hash, &changed.effective_policy_hash));
    try std.testing.expectEqualDeep(first.audio_hash, changed.audio_hash);
}

test "nonfinite out-of-range malformed layout rates loops and required hashes reject" {
    const values = [_]f32{ 0, 0, 0, 0 };
    for ([_]f32{ std.math.nan(f32), std.math.inf(f32), -std.math.inf(f32) }) |bad| {
        const v = [_]f32{ 0, bad };
        try std.testing.expectError(error.NonFiniteSample, q.scan(a, input(&v), .{}));
    }
    for ([_]f32{ 1.000001, -1.000001 }) |bad| {
        const v = [_]f32{bad};
        try std.testing.expectError(error.SampleOutOfRange, q.scan(a, input(&v), .{}));
    }
    try std.testing.expectError(error.InvalidPcm, q.scan(a, input(&.{}), .{}));
    var in = input(&values);
    in.sample_rate_hz = 44100;
    try std.testing.expectError(error.InvalidSampleRate, q.scan(a, in, .{}));
    in = input(&values);
    in.layout = .stereo;
    try std.testing.expectError(error.UnsupportedLayout, q.scan(a, in, .{}));
    for ([_]u32{ 0, 0x80000000, 0x3ffff }) |mask| {
        in = input(&values);
        in.layout = .explicit_mask;
        in.channel_mask = mask;
        try std.testing.expectError(error.UnsupportedLayout, q.scan(a, in, .{}));
    }
    in = input(&.{ 0, 0, 0 });
    in.layout = .stereo;
    in.channel_mask = 3;
    try std.testing.expectError(error.InvalidPcm, q.scan(a, in, .{}));
    for ([_]q.Loop{ .{ .start = 1, .end = 1 }, .{ .start = 3, .end = 2 }, .{ .start = 0, .end = 5 } }) |loop| {
        in = input(&values);
        in.loop = loop;
        try std.testing.expectError(error.InvalidLoop, q.scan(a, in, .{}));
    }
    in = input(&values);
    in.stage = .decoded_encoded;
    try std.testing.expectError(error.MissingEncodedHash, q.scan(a, in, .{}));
    try std.testing.expectError(error.MissingRequiredMeasurement, q.scan(a, input(&values), .{ .require_loop = true }));
    try std.testing.expectError(error.MissingRequiredMeasurement, q.scan(a, input(&values), .{ .required_measurements = 0x3f }));
}

test "malformed policy and missing range are rejected rather than bypass gates" {
    const samples = [_]f32{ 0, 0, 0, 0 };
    var p: q.QualityPolicyV1 = .{};
    p.version = 2;
    try std.testing.expectError(error.InvalidPolicy, q.scan(a, input(&samples), p));
    for ([_]f64{ std.math.nan(f64), std.math.inf(f64), -0.1, 4.1 }) |bad| {
        p = .{};
        p.dc_absolute_maximum = bad;
        try std.testing.expectError(error.InvalidPolicy, q.scan(a, input(&samples), p));
        p = .{};
        p.loop_seam_excess_maximum = bad;
        try std.testing.expectError(error.InvalidPolicy, q.scan(a, input(&samples), p));
        p = .{};
        p.loop_slope_excess_maximum = bad;
        try std.testing.expectError(error.InvalidPolicy, q.scan(a, input(&samples), p));
        p = .{};
        p.loop_dc_difference_maximum = bad;
        try std.testing.expectError(error.InvalidPolicy, q.scan(a, input(&samples), p));
    }
    for ([_]f64{ std.math.nan(f64), std.math.inf(f64), 0.01, -201 }) |bad| {
        p = .{};
        p.normalized_true_peak_maximum_dbtp = bad;
        try std.testing.expectError(error.InvalidPolicy, q.scan(a, input(&samples), p));
    }
    for ([_]u32{ 0, 48001 }) |bad| {
        p = .{};
        p.loop_window_frames = bad;
        try std.testing.expectError(error.InvalidPolicy, q.scan(a, input(&samples), p));
    }
    p = .{};
    p.required_measurements = 64;
    try std.testing.expectError(error.InvalidPolicy, q.scan(a, input(&samples), p));
    try std.testing.expectError(error.MissingRequiredMeasurement, q.scan(a, input(&samples), .{ .require_lufs_range = true }));
    try std.testing.expectError(error.MissingRequiredMeasurement, q.scan(a, input(&samples), .{ .lufs_severity = .fail }));
    for ([_]q.Range{ .{ .minimum = 1, .maximum = -1 }, .{ .minimum = std.math.nan(f64), .maximum = 0 }, .{ .minimum = -201, .maximum = 0 }, .{ .minimum = -20, .maximum = 101 } }) |bad| try std.testing.expectError(error.InvalidPolicy, q.scan(a, input(&samples), .{ .lufs_range = bad }));
}

test "intersample overs source warning configurable encoded hard error cannot be relaxed" {
    const values = try pcm(f.cases[4].pcm);
    defer a.free(values);
    const source = try q.scan(a, input(values), .{});
    try std.testing.expect(source.sample_peak < 1 and source.true_peak > 1);
    try std.testing.expect(hasWarning(source, .true_peak));
    try source.requirePassed();
    const quiet = try q.scan(a, input(values), .{ .normalized_true_peak_severity = .report_only });
    try std.testing.expectEqual(q.Verdict.pass, quiet.verdict);
    try std.testing.expect(quiet.true_peak > 1);
    const strict = try q.scan(a, input(values), .{ .normalized_true_peak_severity = .fail });
    try std.testing.expectError(error.AudioQualityGateFailed, strict.requirePassed());
    var in = input(values);
    in.stage = .decoded_encoded;
    in.encoded_hash = @splat(1);
    const decoded = try q.scan(a, in, .{ .normalized_true_peak_severity = .report_only });
    try std.testing.expect(hasFailure(decoded, .true_peak));
    try std.testing.expectError(error.AudioQualityGateFailed, decoded.requirePassed());
}

test "DC truepeak LUFS thresholds equality and plus minus epsilon severities" {
    const values = [_]f32{0.125} ** 32;
    const threshold: f64 = 0.125;
    const eq = try q.scan(a, input(&values), .{ .dc_absolute_maximum = threshold });
    try std.testing.expect(!hasWarning(eq, .dc_offset));
    const below = try q.scan(a, input(&values), .{ .dc_absolute_maximum = threshold - 1e-8 });
    try std.testing.expect(hasWarning(below, .dc_offset));
    const above = try q.scan(a, input(&values), .{ .dc_absolute_maximum = threshold + 1e-8 });
    try std.testing.expect(!hasWarning(above, .dc_offset));
    const fail = try q.scan(a, input(&values), .{ .dc_absolute_maximum = threshold - 1e-8, .dc_severity = .fail });
    try std.testing.expectError(error.AudioQualityGateFailed, fail.requirePassed());
    const reportonly = try q.scan(a, input(&values), .{ .dc_absolute_maximum = 0, .dc_severity = .report_only });
    try std.testing.expectEqual(q.Verdict.pass, reportonly.verdict);
    try std.testing.expectEqual(threshold, reportonly.channel[0].dc);
    for ([_]f64{ -1e-8, 0, 1e-8 }) |epsilon| {
        const r = try q.scan(a, input(&values), .{ .normalized_true_peak_maximum_dbtp = eq.true_peak_dbtp + epsilon });
        try std.testing.expectEqual(epsilon < 0, hasWarning(r, .true_peak));
    }
    const sine = try pcm(f.cases[1].pcm);
    defer a.free(sine);
    const base = try q.scan(a, input(sine), .{});
    const exact = try q.scan(a, input(sine), .{ .lufs_range = .{ .minimum = base.integrated_lufs, .maximum = base.integrated_lufs }, .lufs_severity = .fail });
    try exact.requirePassed();
    for ([_]f64{ -1e-6, 1e-6 }) |epsilon| {
        const r = try q.scan(a, input(sine), .{ .lufs_range = .{ .minimum = base.integrated_lufs + epsilon, .maximum = base.integrated_lufs + epsilon }, .lufs_severity = .fail });
        try std.testing.expect(hasFailure(r, .lufs_range));
    }
}

test "LUFS gates absolute relative incomplete tail silence and required measurement" {
    const silence = try a.alloc(f32, 19200);
    defer a.free(silence);
    @memset(silence, 0);
    const silent = try q.scan(a, input(silence), .{});
    try std.testing.expectEqual(q.LoudnessState.silence, silent.loudness_state);
    try std.testing.expect(silent.peak_silence);
    try std.testing.expectEqual(@as(f64, 0), silent.integrated_lufs);
    const short = try q.scan(a, input(silence[0..19199]), .{});
    try std.testing.expectEqual(q.LoudnessState.insufficient_duration, short.loudness_state);
    for ([_][]const f32{ silence, silence[0..19199] }) |xs| {
        const r = try q.scan(a, input(xs), .{ .lufs_range = .{ .minimum = -70, .maximum = 0 }, .lufs_severity = .fail, .require_lufs_range = true });
        try std.testing.expect(hasFailure(r, .loudness_unavailable));
        try std.testing.expectError(error.AudioQualityGateFailed, r.requirePassed());
    }
    const sine = try tone(a, 997, 0.1, 23999, 0);
    defer a.free(sine);
    const tail = try q.scan(a, input(sine), .{});
    const block = try q.scan(a, input(sine[0..19200]), .{});
    try std.testing.expectEqual(@as(u64, 1), tail.loudness_blocks);
    try std.testing.expectEqual(block.integrated_lufs, tail.integrated_lufs);
    // Calibrate amplitude using the same fixed-duration analytic sine. ±0.001 LU
    // straddles the actual absolute threshold; no fuzzy >= comparison is allowed.
    for ([_]f64{ -0.001, 0.001 }) |epsilon| {
        const scale = std.math.pow(f64, 10, (-70 + epsilon - block.integrated_lufs) / 20);
        const quiet = try tone(a, 997, 0.1 * scale, 19200, 0);
        defer a.free(quiet);
        const r = try q.scan(a, input(quiet), .{});
        try std.testing.expectEqual(@as(u64, if (epsilon > 0) 1 else 0), r.absolute_gated_blocks);
    }
    const gated = try pcm(f.cases[7].pcm);
    defer a.free(gated);
    const r = try q.scan(a, input(gated), .{});
    try std.testing.expect(r.absolute_gated_blocks < r.loudness_blocks);
    try std.testing.expect(r.relative_gated_blocks < r.absolute_gated_blocks);
    var missing = r;
    missing.completed_measurements &= ~q.measurementBit(.true_peak);
    try std.testing.expectError(error.MissingRequiredMeasurement, missing.requirePassed());
}

test "legitimate high-level periodic loops retain raw deltas without click false positive" {
    for ([_]f64{ 125, 1000, 8000, 12000, 16000, 20000 }) |hz| {
        const values = try tone(a, hz, 0.9, 19200, 0.3);
        defer a.free(values);
        var in = input(values);
        in.loop = .{ .start = 0, .end = values.len };
        const r = try q.scan(a, in, .{});
        try std.testing.expectEqual(q.LoopState.measured, r.channel[0].loop.state);
        try std.testing.expect(!hasWarning(r, .loop_seam) and !hasWarning(r, .loop_slope) and !hasWarning(r, .loop_dc));
        if (hz >= 8000) try std.testing.expect(@abs(r.channel[0].loop.seam_delta) > 0.1);
    }
}

test "step DC ramp boundary anomalies local baselines not unrelated transient" {
    const values = try a.alloc(f32, 2048);
    defer a.free(values);
    @memset(values[0..1024], 0.25);
    @memset(values[1024..], -0.25);
    var in = input(values);
    in.loop = .{ .start = 0, .end = values.len };
    const step = try q.scan(a, in, .{});
    try std.testing.expect(hasWarning(step, .loop_seam) and hasWarning(step, .loop_slope) and hasWarning(step, .loop_dc));
    try std.testing.expectEqual(@as(f64, 0.5), step.channel[0].loop.seam_excess);
    try std.testing.expectEqual(@as(f64, -0.25), step.channel[0].loop.dc_before);
    try std.testing.expectEqual(@as(f64, 0.25), step.channel[0].loop.dc_after);
    const error_policy = try q.scan(a, in, .{ .loop_severity = .fail });
    try std.testing.expectError(error.AudioQualityGateFailed, error_policy.requirePassed());
    const reportonly = try q.scan(a, in, .{ .loop_severity = .report_only });
    try reportonly.requirePassed();
    try std.testing.expectEqual(step.channel[0].loop, reportonly.channel[0].loop);
    values[900] = 1;
    values[901] = -1;
    const transient = try q.scan(a, in, .{});
    try std.testing.expectEqual(step.channel[0].loop, transient.channel[0].loop);
    for (values, 0..) |*v, i| v.* = @floatCast(0.5 * @as(f64, @floatFromInt(i)) / 2047 - 0.25);
    const ramp = try q.scan(a, in, .{});
    try std.testing.expect(hasWarning(ramp, .loop_seam));
    // A large raw local DC difference in a valid periodic waveform stays visible.
    const periodic = try tone(a, 25, 0.8, 19200, 0);
    defer a.free(periodic);
    in = input(periodic);
    in.loop = .{ .start = 0, .end = periodic.len };
    const r = try q.scan(a, in, .{});
    try std.testing.expect(r.channel[0].loop.dc_difference > 0.01);
    try std.testing.expect(!r.channel[0].loop.dc_anomaly and !hasWarning(r, .loop_dc));
}

test "loop thresholds epsilon exact equality and short loop state" {
    const values = [_]f32{0.25} ** 512 ++ [_]f32{-0.25} ** 512;
    var in = input(&values);
    in.loop = .{ .start = 0, .end = values.len };
    for ([_]f64{ -1e-8, 0, 1e-8 }) |epsilon| {
        const r = try q.scan(a, in, .{ .loop_seam_excess_maximum = 0.5 + epsilon, .loop_slope_excess_maximum = 0.5 + epsilon, .loop_dc_difference_maximum = 0.5 + epsilon });
        try std.testing.expectEqual(epsilon < 0, hasWarning(r, .loop_seam));
        try std.testing.expectEqual(epsilon < 0, hasWarning(r, .loop_slope));
        try std.testing.expectEqual(epsilon < 0, hasWarning(r, .loop_dc));
    }
    for (1..8) |n| {
        var short = input(values[0..n]);
        short.loop = .{ .start = 0, .end = n };
        const r = try q.scan(a, short, .{});
        try std.testing.expectEqual(@as(u32, @intCast(n / 2)), r.channel[0].loop.window_frames);
        try std.testing.expect(hasWarning(r, .loop_insufficient));
        const required = try q.scan(a, short, .{ .require_loop = true });
        try std.testing.expectError(error.AudioQualityGateFailed, required.requirePassed());
    }
}

test "explicit mask speaker angles LFE and 5.1 versus 7.1 back semantics" {
    const s51 = try q.speakers(.surround_5_1, 0x3f);
    const s71 = try q.speakers(.surround_7_1, 0x63f);
    const explicit = try q.speakers(.explicit_mask, 0x3f);
    try std.testing.expectEqual(@as(f64, 1.41), s51.values[4].loudness_weight);
    try std.testing.expectEqual(@as(f64, 1), s71.values[4].loudness_weight);
    try std.testing.expectEqual(@as(f64, 1), explicit.values[4].loudness_weight);
    try std.testing.expectEqual(@as(f64, 0), s71.values[3].loudness_weight);
    const height = try q.speakers(.explicit_mask, (1 << 11) | (1 << 15) | (1 << 9));
    try std.testing.expectEqual(@as(f64, 1.41), height.values[0].loudness_weight);
    try std.testing.expectEqual(@as(f64, 1), height.values[1].loudness_weight);
    try std.testing.expectEqual(@as(f64, 1), height.values[2].loudness_weight);
}

fn allocationProbe(allocator: std.mem.Allocator) !void {
    const samples = [_]f32{0.125} ** 16;
    const r = try q.scan(allocator, input(&samples), .{});
    const bytes = try r.canonicalJson(allocator);
    defer allocator.free(bytes);
}
test "allocation failure unwinds owned control-thread scratch and reports" {
    try std.testing.checkAllAllocationFailures(a, allocationProbe, .{});
}

test "private diagnostic errors map to established bank domain" {
    try std.testing.expectEqual(error.ResourceLimitExceeded, q.bankError(error.OutOfMemory));
    try std.testing.expectEqual(error.InvalidSampleRate, q.bankError(error.InvalidSampleRate));
    try std.testing.expectEqual(error.MissingRequiredPass, q.bankError(error.MissingRequiredMeasurement));
    try std.testing.expectEqual(error.AudioQualityGateFailed, q.bankError(error.NonFiniteSample));
}

test "short periodic odd even phase sweep is unqualified not falsely discontinuous" {
    const loop_issues = q.issueBit(.loop_seam) | q.issueBit(.loop_slope) | q.issueBit(.loop_dc);
    for ([_]usize{ 4, 5, 6, 7, 9, 11, 13, 17, 31, 32, 33, 62, 63, 64, 65, 66, 126, 127 }) |n| {
        for (1..(n + 1) / 2) |harmonic| {
            for (0..16) |phase_index| {
                const offset = if (phase_index >= 8) std.math.pi * @as(f64, @floatFromInt(harmonic)) / @as(f64, @floatFromInt(n)) else 0;
                const phase = offset + 2 * std.math.pi * @as(f64, @floatFromInt(phase_index % 8)) / 8;
                const xs = try tone(a, 48000 * @as(f64, @floatFromInt(harmonic)) / @as(f64, @floatFromInt(n)), 0.9, n, phase);
                defer a.free(xs);
                var in = input(xs);
                in.loop = .{ .start = 0, .end = n };
                const r = try q.scan(a, in, .{ .loop_severity = .fail });
                try std.testing.expectEqual(q.LoopState.insufficient_duration, r.channel[0].loop.state);
                try std.testing.expectEqual(@as(u32, 0), r.failures & loop_issues);
                try std.testing.expect(hasFailure(r, .loop_insufficient));
                try std.testing.expect(!r.channel[0].loop.dc_anomaly);
                try std.testing.expectEqual(@as(u32, 0), r.completed_measurements & q.measurementBit(.loop));
                try std.testing.expectError(error.AudioQualityGateFailed, r.requirePassed());
            }
        }
    }
    // Exact independent-review reproduction: 9.6 kHz, one period, phase pi/5.
    const exact = try tone(a, 9600, 0.9, 5, std.math.pi / 5.0);
    defer a.free(exact);
    var in = input(exact);
    in.loop = .{ .start = 0, .end = 5 };
    const r = try q.scan(a, in, .{ .loop_severity = .fail });
    try std.testing.expectEqual(q.LoopState.insufficient_duration, r.channel[0].loop.state);
    try std.testing.expect(r.channel[0].loop.seam_excess > 0.7); // raw diagnostic stays visible
    try std.testing.expect(r.channel[0].loop.slope_excess > 0.7);
    try std.testing.expectEqual(q.issueBit(.loop_insufficient), r.failures);
    // The independent review's seam-centered near-Nyquist case defeats a
    // uniform-phase-only sweep and motivates the derived 64-frame support.
    const centered = try tone(a, 23250, 0.9, 64, std.math.pi * 31.0 / 64.0);
    defer a.free(centered);
    in = input(centered);
    in.loop = .{ .start = 0, .end = centered.len };
    const cr = try q.scan(a, in, .{ .loop_severity = .fail });
    try std.testing.expectEqual(q.LoopState.insufficient_duration, cr.channel[0].loop.state);
    try std.testing.expect(cr.channel[0].loop.slope_excess > 0.03);
    try std.testing.expectEqual(q.issueBit(.loop_insufficient), cr.failures);
}

test "qualified boundary support harmonic phases and genuine step DC" {
    const loop_issues = q.issueBit(.loop_seam) | q.issueBit(.loop_slope) | q.issueBit(.loop_dc);
    for ([_]usize{ 128, 129, 130, 255, 256, 257 }) |n| {
        for (1..(n + 1) / 2) |harmonic| {
            for (0..16) |phase_index| {
                const offset = if (phase_index >= 8) std.math.pi * @as(f64, @floatFromInt(harmonic)) / @as(f64, @floatFromInt(n)) else 0;
                const phase = offset + 2 * std.math.pi * @as(f64, @floatFromInt(phase_index % 8)) / 8;
                const xs = try tone(a, 48000 * @as(f64, @floatFromInt(harmonic)) / @as(f64, @floatFromInt(n)), 0.9, n, phase);
                defer a.free(xs);
                var in = input(xs);
                in.loop = .{ .start = 0, .end = n };
                const r = try q.scan(a, in, .{ .loop_severity = .fail });
                if (r.failures & loop_issues != 0) std.debug.print("qualified sine failed: n={d}, harmonic={d}, phase={d}, loop={any}\n", .{ n, harmonic, phase_index, r.channel[0].loop });
                try std.testing.expectEqual(q.LoopState.measured, r.channel[0].loop.state);
                try std.testing.expectEqual(@as(u32, 0), r.failures & loop_issues);
            }
        }
    }
    var step: [128]f32 = undefined;
    @memset(step[0..64], 0.25);
    @memset(step[64..], -0.25);
    var in = input(&step);
    in.loop = .{ .start = 0, .end = step.len };
    const r = try q.scan(a, in, .{ .loop_severity = .fail });
    try std.testing.expectEqual(q.LoopState.measured, r.channel[0].loop.state);
    try std.testing.expectEqual(loop_issues, r.failures & loop_issues);
    // A caller-selected tiny window has the same support limitation on long PCM.
    const unsupported = try q.scan(a, in, .{ .loop_severity = .fail, .loop_window_frames = 63 });
    try std.testing.expectEqual(q.issueBit(.loop_insufficient), unsupported.failures);
    try std.testing.expectEqual(q.LoopState.insufficient_duration, unsupported.channel[0].loop.state);
}

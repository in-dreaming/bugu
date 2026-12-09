const std = @import("std");
const sc = @import("sme-sidechain");
const ch = @import("sme-channels");
const a = std.testing.allocator;
const fixtures = @import("sme-bus-fixtures");
fn near(expected: f32, actual: f32) !void {
    try std.testing.expectApproxEqAbs(expected, actual, 0.00002);
}
fn immediate() sc.SidechainPreset {
    return .{ .rms_window_frames = 1, .peak_window_frames = 1, .attack_frames = 0, .hold_frames = 0, .release_frames = 0, .lookahead_frames = 0 };
}

test "frozen default preset and invalid admission" {
    const p: sc.SidechainPreset = .{};
    try p.validate();
    try std.testing.expectEqual(@as(u32, 480), p.rms_window_frames);
    try std.testing.expectEqual(@as(u32, 48), p.peak_window_frames);
    try std.testing.expectEqual(@as(u32, 4800), p.meter_window_frames);
    try std.testing.expectEqual(@as(u32, 240), p.lookahead_frames);
    try near(-18, p.threshold_dbfs);
    try near(4, p.ratio);
    try near(6, p.knee_db);
    inline for (.{ "threshold_dbfs", "ratio", "knee_db", "makeup_db", "signal_cap_db", "automation_cap_db", "combined_cap_db" }) |field| {
        var invalid = p;
        @field(invalid, field) = std.math.nan(f32);
        try std.testing.expectError(error.InvalidParameter, invalid.validate());
    }
    var invalid = p;
    invalid.ratio = 0;
    try std.testing.expectError(error.InvalidParameter, invalid.validate());
    invalid = p;
    invalid.rms_window_frames = 0;
    try std.testing.expectError(error.InvalidParameter, invalid.validate());
    invalid = p;
    invalid.weights = @splat(0);
    try std.testing.expectError(error.InvalidParameter, sc.Detector.init(a, ch.stereo, invalid));
    invalid.weights.?[0] = std.math.inf(f32);
    try std.testing.expectError(error.InvalidParameter, sc.Detector.init(a, ch.stereo, invalid));
}

test "weighted RMS is phase independent and excludes canonical LFE" {
    var p = immediate();
    p.rms_window_frames = 4;
    p.peak_window_frames = 2;
    var d = try sc.Detector.init(a, ch.stereo, p);
    defer d.deinit(a);
    try near(0.5, d.process(&.{ 1, -1 }).rms);
    try near(@sqrt(@as(f32, 0.5)), d.process(&.{ 1, -1 }).rms);
    try near(1, d.snapshot.peak);
    _ = d.process(&.{ 0, 0 });
    _ = d.process(&.{ 0, 0 });
    try near(0, d.snapshot.peak);
    try near(@sqrt(@as(f32, 0.5)), d.snapshot.rms);
    var surround = try sc.Detector.init(a, ch.surround_5_1, immediate());
    defer surround.deinit(a);
    try near(0, surround.process(&.{ 0, 0, 0, 1, 0, 0 }).envelope);
    try near(1, surround.process(&.{ 1, -1, 1, 90, -1, 1 }).envelope);
    _ = surround.process(&.{ std.math.nan(f32), 0, 0, 0, 0, 0 });
    try std.testing.expectEqual(@as(u64, 1), surround.snapshot.invalid_samples);
}

test "peak deque matches independent trailing-window oracle across wrap" {
    var p = immediate();
    p.rms_window_frames = 7;
    p.peak_window_frames = 5;
    p.detector_mode = .peak;
    var d = try sc.Detector.init(a, ch.mono, p);
    defer d.deinit(a);
    var data: [103]f32 = undefined;
    for (&data, 0..) |*x, i| x.* = @as(f32, @floatFromInt((i * 17) % 31)) / 31 - 0.5;
    for (data, 0..) |x, i| {
        var peak: f32 = 0;
        var sum: f32 = 0;
        for (data[i - @min(i, 4) .. i + 1]) |s| peak = @max(peak, @abs(s));
        for (data[i - @min(i, 6) .. i + 1]) |s| sum += s * s;
        const snapshot = d.process(&.{x});
        try near(peak, snapshot.peak);
        try near(@sqrt(sum / 7), snapshot.rms);
        try near(peak, snapshot.envelope);
    }
}

test "soft knee and one-pole dB attack release exact-frame hold" {
    var p = immediate();
    p.signal_cap_db = 96;
    try near(0, sc.requestedReduction(-21, p));
    try near(0.5625, sc.requestedReduction(-18, p));
    try near(2.25, sc.requestedReduction(-15, p));
    try near(13.5, sc.requestedReduction(0, p));
    p.attack_frames = 2;
    p.hold_frames = 3;
    p.release_frames = 2;
    var c = try sc.Compressor.init(a, ch.mono, ch.mono, p);
    defer c.deinit(a);
    var out: [1]f32 = undefined;
    c.process(&.{1}, &.{1}, &out, 0);
    const attacked = 13.5 * (1 - @exp(@as(f32, -0.5)));
    try near(attacked, c.reduction_db);
    for (0..3) |_| {
        c.process(&.{0}, &.{1}, &out, 0);
        try near(attacked, c.reduction_db);
    }
    c.process(&.{0}, &.{1}, &out, 0);
    try near(attacked * @exp(@as(f32, -0.5)), c.reduction_db);
}

test "real PCM gain, separate clamps, makeup and lookahead preserving bypass" {
    var p = immediate();
    p.lookahead_frames = 2;
    p.makeup_db = 6;
    p.combined_cap_db = 18;
    var c = try sc.Compressor.init(a, ch.stereo, ch.mono, p);
    defer c.deinit(a);
    var out: [2]f32 = undefined;
    c.process(&.{1}, &.{ 1, -1 }, &out, 100);
    try near(0, out[0]);
    c.process(&.{1}, &.{ 0.5, -0.5 }, &out, 100);
    try near(0, out[0]);
    c.process(&.{1}, &.{ 0.25, -0.25 }, &out, 100);
    try near(sc.dbToLinear(-12), out[0]);
    try near(-out[0], out[1]);
    try near(12, c.snapshot.signal_reduction_db);
    try near(12, c.snapshot.automation_reduction_db);
    try near(18, c.snapshot.combined_reduction_db);
    c.bypass = true;
    c.process(&.{1}, &.{ 0, 0 }, &out, 100);
    try near(0.5 * sc.dbToLinear(-12), out[0]);
    try near(0, c.snapshot.applied_signal_reduction_db);
    try near(12, c.snapshot.applied_automation_reduction_db);
    try near(0, c.snapshot.applied_makeup_db);
    try std.testing.expectEqual(@as(u32, 2), c.snapshot.latency_frames);
}

test "frame-aligned meter completed and partial validity" {
    var meter = try sc.Meter.init(4);
    meter.observeFrame(&.{ 1, -1 });
    meter.observeFrame(&.{ 0, 0 });
    var snap = meter.partialSnapshot();
    try std.testing.expect(snap.partial);
    try std.testing.expectEqual(@as(u32, 2), snap.valid_frames);
    try near(@sqrt(@as(f32, 0.5)), snap.rms);
    meter.observeFrame(&.{ 0, 0 });
    meter.observeFrame(&.{ 0, 0 });
    try std.testing.expect(!meter.completed.partial);
    try near(0.5, meter.completed.rms);
    try std.testing.expectEqual(@as(u64, 4), meter.completed.end_frame);
    snap = meter.partialSnapshot();
    try std.testing.expectEqual(@as(u32, 0), snap.valid_frames);
    meter.observeFrame(&.{ 0.5, 0.5 });
    try std.testing.expectEqual(@as(u64, 4), meter.partialSnapshot().start_frame);
}

test "automation has independent exact linear stages and bounded combination" {
    var automation: sc.Automation = .{};
    try automation.begin(.{ .id = 1, .reduction_db = 8, .attack_frames = 2, .hold_frames = 2, .release_frames = 2 });
    for ([_]f32{ 4, 8, 8, 8, 4, 0, 0 }) |expected| try near(expected, automation.process());
    try std.testing.expectEqual(@as(usize, 0), automation.count());
    inline for ([_]sc.CombineMode{ .strongest, .additive, .priority }) |mode| {
        var mix: sc.Automation = .{ .mode = mode };
        try mix.begin(.{ .id = 2, .reduction_db = 10, .attack_frames = 0, .hold_frames = 10, .priority = 1 });
        try mix.begin(.{ .id = 1, .reduction_db = 4, .attack_frames = 0, .hold_frames = 10, .priority = 2 });
        try near(switch (mode) {
            .strongest => 10,
            .additive => 12,
            .priority => 4,
        }, mix.process());
        try std.testing.expectError(error.DuplicateRequest, mix.begin(.{ .id = 1, .reduction_db = 1 }));
    }
}

test "all detector and delay storage allocated before processing" {
    var buffer: [16384]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&buffer);
    var p = immediate();
    p.rms_window_frames = 8;
    p.peak_window_frames = 8;
    p.lookahead_frames = 4;
    var c = try sc.Compressor.init(fixed.allocator(), ch.surround_7_1, ch.surround_7_1, p);
    defer c.deinit(fixed.allocator());
    const used = fixed.end_index;
    var out: [8]f32 = undefined;
    for (0..1000) |_| c.process(&@as([8]f32, @splat(0.2)), &@as([8]f32, @splat(0.4)), &out, 3);
    try std.testing.expectEqual(used, fixed.end_index);
    try std.testing.expect(used >= sc.Compressor.stateBytes(p, 8));
}

test "independent frozen fixtures cover knee gain and attack hold release" {
    var p = immediate();
    p.signal_cap_db = 96;
    p.attack_frames = 2;
    p.hold_frames = 3;
    p.release_frames = 2;
    for (fixtures.knee) |v| try near(v.reduction_db, sc.requestedReduction(v.dbfs, p));
    for (fixtures.mono_gain) |v| try near(v.linear, sc.dbToLinear(v.db));
    var c = try sc.Compressor.init(a, ch.mono, ch.mono, p);
    defer c.deinit(a);
    var out: [1]f32 = undefined;
    for (fixtures.attack_2_hold_3_release_2, 0..) |reduction, i| {
        c.process(&.{if (i == 0) @as(f32, 1) else 0}, &.{1}, &out, 0);
        try near(reduction, c.reduction_db);
    }
}

test "refined peak uses independent channel maximum and scale-invariant weights" {
    var p = immediate();
    p.weights = .{ 1, 4, 0, 0, 0, 0, 0, 0 };
    var d = try sc.Detector.init(a, ch.stereo, p);
    defer d.deinit(a);
    const first = d.process(&.{ 1, 0 });
    try near(0.5, first.peak);
    try near(@sqrt(@as(f32, 0.2)), first.rms);
    p.weights = .{ 10, 40, 0, 0, 0, 0, 0, 0 };
    var d2 = try sc.Detector.init(a, ch.stereo, p);
    defer d2.deinit(a);
    const second = d2.process(&.{ 1, 0 });
    try near(first.peak, second.peak);
    try near(first.rms, second.rms);
    var canonical = try sc.Detector.init(a, ch.surround_7_1, immediate());
    defer canonical.deinit(a);
    const snap = canonical.process(&.{ 1, 0, 0, 999, 0, 0, 0, 0 });
    try near(1, snap.peak);
    try near(@sqrt(@as(f32, 1.0 / 7.0)), snap.rms);
    p.sample_rate = 44100;
    try std.testing.expectError(error.InvalidParameter, p.validate());
    p = immediate();
    p.rms_window_frames = 4801;
    try std.testing.expectError(error.InvalidParameter, p.validate());
    p = immediate();
    p.meter_window_frames = 48001;
    try std.testing.expectError(error.InvalidParameter, p.validate());
}

test "automation priority uses authored order then request ID independently of insertion" {
    var mix: sc.Automation = .{ .mode = .priority };
    try mix.begin(.{ .id = 1, .reduction_db = 10, .priority = 2, .authored_order = 2, .attack_frames = 0, .hold_frames = 10 });
    try mix.begin(.{ .id = 2, .reduction_db = 4, .priority = 2, .authored_order = 1, .attack_frames = 0, .hold_frames = 10 });
    try near(4, mix.process());
    try mix.begin(.{ .id = 0, .reduction_db = 2, .priority = 2, .authored_order = 1, .attack_frames = 0, .hold_frames = 10 });
    try near(2, mix.process());
}

test "weighted detector and program meter windows remain separate and expose completed validity" {
    var p = immediate();
    p.meter_window_frames = 2;
    var c = try sc.Compressor.init(a, ch.stereo, ch.stereo, p);
    defer c.deinit(a);
    var output: [2]f32 = undefined;
    c.process(&.{ 1, 0 }, &.{ 0.25, -0.25 }, &output, 0);
    try std.testing.expectEqual(@as(u32, 1), c.snapshot.detector.meter.valid_frames);
    try near(@sqrt(@as(f32, 0.5)), c.snapshot.detector.meter.rms);
    try near(1, c.snapshot.detector.meter.peak);
    c.process(&.{ 0, 0 }, &.{ 0.25, -0.25 }, &output, 0);
    try std.testing.expect(!c.snapshot.detector.completed_meter.partial);
    try near(0.5, c.snapshot.detector.completed_meter.rms);
    try std.testing.expectEqual(@as(u32, 0), c.snapshot.detector.meter.valid_frames);
    try std.testing.expect(!c.snapshot.completed_meter.partial);
    try std.testing.expect(c.snapshot.completed_meter.rms < c.snapshot.detector.completed_meter.rms);
}

test "duck slots release on endpoint frame and zero-duration cancellation" {
    var automation: sc.Automation = .{};
    for (0..sc.Automation.capacity) |i| try automation.begin(.{ .id = @intCast(i), .reduction_db = 1, .attack_frames = 0, .hold_frames = 0, .release_frames = 1 });
    try near(0, automation.process());
    try std.testing.expectEqual(@as(usize, 0), automation.count());
    try automation.begin(.{ .id = 0, .reduction_db = 2, .release_frames = 0 });
    try automation.end(0);
    try std.testing.expectEqual(@as(usize, 0), automation.count());
    try automation.begin(.{ .id = 0, .reduction_db = 2, .attack_frames = 0, .hold_frames = 0, .release_frames = 0 });
    try near(0, automation.process());
    try std.testing.expectEqual(@as(usize, 0), automation.count());
}

test "long silent and full-scale processing remains finite at parameter extrema" {
    var p = immediate();
    p.rms_window_frames = 4800;
    p.peak_window_frames = 4800;
    p.threshold_dbfs = -96;
    p.ratio = 100;
    p.knee_db = 24;
    p.signal_cap_db = 96;
    p.automation_cap_db = 96;
    p.combined_cap_db = 96;
    p.makeup_db = 24;
    p.lookahead_frames = 1024;
    var c = try sc.Compressor.init(a, ch.surround_7_1, ch.surround_7_1, p);
    defer c.deinit(a);
    var output: [8]f32 = undefined;
    for (0..12000) |i| {
        const level: f32 = if (i % 3 == 0) 0 else 1;
        c.process(&@as([8]f32, @splat(level)), &@as([8]f32, @splat(level)), &output, 96);
        for (output) |sample| try std.testing.expect(std.math.isFinite(sample));
        try std.testing.expect(c.snapshot.combined_reduction_db <= 96);
    }
}

test "nonfinite program PCM cannot poison future lookahead output" {
    var p = immediate();
    p.lookahead_frames = 1;
    p.makeup_db = 24;
    var c = try sc.Compressor.init(a, ch.mono, ch.mono, p);
    defer c.deinit(a);
    var out: [1]f32 = undefined;
    c.process(&.{0}, &.{std.math.nan(f32)}, &out, 0);
    try near(0, out[0]);
    c.process(&.{0}, &.{std.math.floatMax(f32)}, &out, 0);
    try near(0, out[0]);
    c.process(&.{0}, &.{0.1}, &out, 0);
    try near(0, out[0]);
    c.process(&.{0}, &.{0}, &out, 0);
    try std.testing.expect(std.math.isFinite(out[0]) and out[0] > 0);
    try std.testing.expectEqual(@as(u64, 2), c.snapshot.invalid_program_samples);
}

test "pre-render snapshots identify configured detector and program meter windows" {
    var p = immediate();
    p.meter_window_frames = 17;
    var c = try sc.Compressor.init(a, ch.stereo, ch.stereo, p);
    defer c.deinit(a);
    for ([_]sc.MeterSnapshot{ c.snapshot.meter, c.snapshot.completed_meter, c.snapshot.detector.meter, c.snapshot.detector.completed_meter, c.detector.snapshot.meter, c.detector.snapshot.completed_meter }) |meter| {
        try std.testing.expectEqual(@as(u32, 17), meter.window_frames);
        try std.testing.expectEqual(@as(u32, 0), meter.valid_frames);
        try std.testing.expect(meter.partial);
    }
}

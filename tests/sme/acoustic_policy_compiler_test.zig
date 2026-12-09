const std = @import("std");
const c = @import("sme-acoustic-policy-compiler");
const fixture = @import("sme-stinger-acoustic-fixtures");
const t = std.testing;
test "TASK015 new release defaults and every provenance are reported" {
    const report = try c.compile(48000, .{}, .{});
    try t.expectEqual(@as(u16, fixture.default_48000.max_stingers), report.max_stingers.value);
    try t.expectEqual(@as(u64, fixture.default_48000.repeat_frames), report.stinger.value.repeat_frames);
    try t.expectEqual(@as(u64, fixture.default_48000.deadline_frames), report.stinger.value.deadline_frames);
    for (report.stinger.provenance) |origin| try t.expectEqual(c.Origin.release, origin);
    for (report.inputs) |input| {
        try t.expectEqual(@as(u64, fixture.default_48000.attack_frames), input.value.attack_frames);
        try t.expectEqual(@as(u64, fixture.default_48000.release_frames), input.value.release_frames);
        try t.expectEqual(@as(u64, fixture.default_48000.stale_frames), input.value.stale_frames);
        try t.expectEqual(@as(u32, fixture.default_48000.rate_per_second_q16), input.value.rate_per_second_q16);
        try t.expectEqual(@as(u32, fixture.default_48000.quantize_intervals), input.value.quantize_intervals);
        for (input.provenance) |origin| try t.expectEqual(c.Origin.release, origin);
    }
}
test "TASK015 field precedence explicit zero false and null plus input isolation" {
    var platform: c.Overrides = .{ .max_stingers = 16, .stinger = .{ .max_polyphony = 4, .protected = true, .duck_preset = @as(?u64, 42) } };
    platform.inputs[0] = .{ .attack_frames = 800, .release_frames = 900 };
    var asset: c.Overrides = .{ .stinger = .{ .repeat_frames = 0, .protected = false, .duck_preset = @as(?u64, null) } };
    asset.inputs[0].attack_frames = 0;
    const report = try c.compile(48000, platform, asset);
    try t.expectEqual(c.Origin.platform, report.max_stingers.origin);
    try t.expectEqual(c.Origin.platform, report.stinger.origin(.max_polyphony));
    try t.expectEqual(c.Origin.asset, report.stinger.origin(.protected));
    try t.expect(!report.stinger.value.protected);
    try t.expectEqual(@as(?u64, null), report.stinger.value.duck_preset);
    try t.expectEqual(c.Origin.asset, report.stinger.origin(.duck_preset));
    try t.expectEqual(@as(u64, 0), report.inputs[0].value.attack_frames);
    try t.expectEqual(c.Origin.asset, report.inputs[0].origin(.attack_frames));
    try t.expectEqual(@as(u64, 900), report.inputs[0].value.release_frames);
    try t.expectEqual(@as(u64, 2400), report.inputs[1].value.attack_frames);
}
test "TASK015 checked milliseconds ties even sample rate bounds and overflow" {
    try t.expectEqual(@as(u64, 2205), try c.framesFromMilliseconds(50, 44100));
    try t.expectEqual(@as(u64, 8), try c.framesFromMilliseconds(1, 8500));
    try t.expectEqual(@as(u64, 10), try c.framesFromMilliseconds(1, 9500));
    try t.expectError(error.InvalidPolicy, c.compile(7999, .{}, .{}));
    try t.expectError(error.InvalidPolicy, c.compile(384001, .{}, .{}));
    try t.expectError(error.Overflow, c.framesFromMilliseconds(std.math.maxInt(u64), 48000));
}
test "TASK015 resolved policy rejects rather than clamps" {
    try t.expectError(error.InvalidPolicy, c.compile(48000, .{ .max_stingers = 65 }, .{}));
    try t.expectError(error.InvalidPolicy, c.compile(48000, .{}, .{ .stinger = .{ .max_polyphony = 9 } }));
    var asset: c.Overrides = .{};
    asset.inputs[2].minimum_q16 = 65536;
    try t.expectError(error.InvalidPolicy, c.compile(48000, .{}, asset));
    asset = .{};
    asset.inputs[1].quantize_intervals = 0;
    try t.expectError(error.InvalidPolicy, c.compile(48000, .{}, asset));
    asset = .{};
    asset.inputs[0].neutral_q16 = -1;
    try t.expectError(error.InvalidPolicy, c.compile(48000, .{}, asset));
    asset = .{};
    asset.inputs[0].rate_per_second_q16 = 0;
    try t.expectError(error.InvalidPolicy, c.compile(48000, .{}, asset));
}

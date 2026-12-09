const std = @import("std");
const a = @import("sme-acoustic-mapping");
const c = @import("sme-acoustic-policy-compiler");
const fixture = @import("sme-stinger-acoustic-fixtures");
const trace = @import("sme-trace").schema;
const t = std.testing;
const identity: a.Identity = .{ .context = 1, .parameter = 2, .asset_generation = 3 };
fn policy() !a.Policy {
    return (try c.compile(8000, .{}, .{})).inputs[0].value;
}
fn position(frame: u64, order: u64) trace.Position {
    return .{ .accepted_control_frame = frame, .control_tick = order, .input_order = 0 };
}
fn sample(value: i32, frame: u64, version: u64) a.Sample {
    return .{ .value_q16 = value, .source_version = version, .captured_frame = frame };
}
fn step(p: a.Policy, state: a.State, frame: u64, order: u64, value: i32) !a.Result {
    return a.map(p, state, 8000, position(frame, order), .{ .gpu = sample(value, frame, order) });
}
test "TASK015 acoustic first missing has neutral no source history no fabricated trace" {
    const p = try policy();
    const state = try a.init(p, identity, 0);
    const result = try a.map(p, state, 8000, position(10, 1), .{});
    try t.expectEqual(a.Source.neutral, result.source);
    try t.expectEqual(@as(i32, 32768), result.value_q16);
    try t.expectEqual(@as(?a.Sample, null), result.state.sample);
    try t.expectEqual(@as(?trace.Acoustic, null), result.acoustic);
    try t.expectEqualDeep(state, try a.init(p, identity, 0));
}
test "TASK015 linear attack exact independent endpoints and release direction" {
    var p = try policy();
    p.neutral_q16 = 0;
    p.attack_frames = 80;
    p.release_frames = 160;
    p.rate_per_second_q16 = 1000 * a.one;
    p.quantize_intervals = a.one;
    var state = try a.init(p, identity, 0);
    for (fixture.linear_attack, 1..) |oracle, order| {
        const result = try step(p, state, oracle.frame, @intCast(order), 65536);
        try t.expectEqual(oracle.q16, result.unquantized_q16);
        state = result.state;
    }
    var result = try step(p, state, 80, 6, 0);
    try t.expectEqual(@as(u64, 160), result.state.ramp_frames);
    result = try step(p, result.state, 160, 7, 0);
    try t.expectEqual(@as(u32, 32768), result.unquantized_q16);
    result = try step(p, result.state, 240, 8, 0);
    try t.expectEqual(@as(u32, 0), result.unquantized_q16);
}
fn partition(p: a.Policy, quantum: u64, end: u64) !a.Result {
    var result = try step(p, try a.init(p, identity, 0), 0, 1, 65536);
    var frame: u64 = 0;
    var order: u64 = 1;
    while (frame < end) {
        frame = @min(frame + quantum, end);
        order += 1;
        result = try step(p, result.state, frame, order, 65536);
    }
    return result;
}
test "TASK015 integer ramp and fractional slew agree for 1 7 257 whole frame partitions" {
    var p = try policy();
    p.neutral_q16 = 0;
    p.attack_frames = 8000;
    p.quantize_intervals = a.one;
    p.rate_per_second_q16 = 1000 * a.one;
    const whole = try partition(p, 4000, 4000);
    for ([_]u64{ 1, 7, 257 }) |quantum| try t.expectEqual(whole.value_q16, (try partition(p, quantum, 4000)).value_q16);
    p.attack_frames = 0;
    p.rate_per_second_q16 = 12345;
    const limited = try partition(p, 4000, 4000);
    try t.expectEqual(@as(u32, 6172), limited.unquantized_q16);
    for ([_]u64{ 1, 7, 257 }) |quantum| {
        const divided = try partition(p, quantum, 4000);
        try t.expectEqual(limited.value_q16, divided.value_q16);
        try t.expectEqual(limited.state.rate_remainder, divided.state.rate_remainder);
    }
}
test "TASK015 retarget anchors actual slew-limited state and cannot spend past time" {
    var p = try policy();
    p.neutral_q16 = 0;
    p.attack_frames = 80;
    p.release_frames = 80;
    p.rate_per_second_q16 = a.one;
    p.quantize_intervals = a.one;
    var result = try step(p, try a.init(p, identity, 0), 0, 1, 65536);
    result = try step(p, result.state, 80, 2, 0);
    try t.expectEqual(@as(u32, 655), result.unquantized_q16);
    try t.expectEqual(result.unquantized_q16, result.state.ramp_from_q16);
    try t.expectEqual(@as(u64, 80), result.state.ramp_frame);
    result = try step(p, result.state, 160, 3, 0);
    try t.expectEqual(@as(u32, 0), result.unquantized_q16);
}
test "TASK015 stale exact boundary CPU fallback old versions and capture regression" {
    var p = try policy();
    p.stale_frames = 10;
    const initial = try a.init(p, identity, 0);
    var result = try a.map(p, initial, 8000, position(20, 1), .{ .gpu = sample(65536, 9, 2), .cpu = sample(0, 10, 1) });
    try t.expectEqual(a.Rejection.stale, result.gpu);
    try t.expectEqual(a.Source.cpu, result.source);
    try t.expectEqual(@as(u64, 1), result.acoustic.?.source_version);
    result = try a.map(p, result.state, 8000, position(21, 2), .{ .gpu = sample(65536, 20, 1), .cpu = sample(0, 9, 3) });
    try t.expectEqual(a.Rejection.old_version, result.gpu);
    try t.expectEqual(a.Rejection.regressed_capture, result.cpu);
    try t.expectEqual(@as(u64, 1), result.state.sample.?.source_version);
    try t.expectEqual(@as(?trace.Acoustic, null), result.acoustic);
}
test "TASK015 GPU CPU stable newest version selection conflicting same-version rejects" {
    const p = try policy();
    const initial = try a.init(p, identity, 0);
    const result = try a.map(p, initial, 8000, position(10, 1), .{ .gpu = sample(0, 10, 1), .cpu = sample(65536, 10, 2) });
    try t.expectEqual(a.Source.cpu, result.source);
    try t.expectEqual(a.Rejection.superseded, result.gpu);
    try t.expectError(error.ConflictingSourceVersion, a.map(p, initial, 8000, position(10, 1), .{ .gpu = sample(0, 10, 1), .cpu = sample(65536, 10, 1) }));
    const identical = try a.map(p, initial, 8000, position(10, 1), .{ .gpu = sample(0, 10, 1), .cpu = sample(0, 10, 1) });
    try t.expectEqual(a.Source.gpu, identical.source);
}
test "TASK015 missing hold freezes actual mapped value ends ramp and retains old provenance" {
    var p = try policy();
    p.neutral_q16 = 0;
    var result = try step(p, try a.init(p, identity, 0), 0, 1, 65536);
    result = try step(p, result.state, 100, 2, 65536);
    const before = result.unquantized_q16;
    result = try a.map(p, result.state, 8000, position(200, 3), .{});
    try t.expectEqual(a.Source.held, result.source);
    try t.expectEqual(before, result.unquantized_q16);
    try t.expectEqual(before, result.target_q16);
    try t.expectEqual(@as(u64, 0), result.state.ramp_frames);
    try t.expectEqual(@as(u64, 2), result.state.sample.?.source_version);
    try t.expectEqual(@as(?trace.Acoustic, null), result.acoustic);
}
test "TASK015 missing neutral releases toward authored neutral without fabricated source" {
    var p = try policy();
    p.neutral_q16 = 0;
    p.missing = .neutral;
    p.attack_frames = 80;
    p.release_frames = 160;
    p.rate_per_second_q16 = 1000 * a.one;
    var result = try step(p, try a.init(p, identity, 0), 0, 1, 65536);
    result = try step(p, result.state, 80, 2, 65536);
    result = try a.map(p, result.state, 8000, position(80, 3), .{});
    try t.expectEqual(a.Source.neutral, result.source);
    try t.expectEqual(@as(u32, 0), result.target_q16);
    try t.expectEqual(@as(u64, 2), result.state.sample.?.source_version);
    result = try a.map(p, result.state, 8000, position(160, 4), .{});
    try t.expectEqual(@as(u32, 32768), result.unquantized_q16);
    try t.expectEqual(@as(?trace.Acoustic, null), result.acoustic);
}
test "TASK015 clamp normalization quantization inclusive endpoint and ties even" {
    var p = try policy();
    p.minimum_q16 = -65536;
    p.maximum_q16 = 65536;
    p.neutral_q16 = 0;
    p.attack_frames = 0;
    p.release_frames = 0;
    p.quantize_intervals = 2;
    p.rate_per_second_q16 = 1000 * a.one;
    var result = try step(p, try a.init(p, identity, 0), 0, 1, std.math.maxInt(i32));
    try t.expect(result.clamped);
    try t.expectEqual(@as(u32, 65536), result.target_q16);
    result = try step(p, result.state, 100, 2, std.math.maxInt(i32));
    try t.expectEqual(@as(i32, 65536), result.value_q16);
    // Raw -0.5 normalizes to .25, exactly halfway between grid 0 and 1: even 0.
    result = try step(p, result.state, 100, 3, -32768);
    result = try step(p, result.state, 200, 4, -32768);
    try t.expectEqual(@as(u32, 16384), result.unquantized_q16);
    try t.expectEqual(@as(i32, 0), result.value_q16);
}
test "TASK015 conversion nonfinite overflow zero future versions and acceptance order" {
    try t.expectError(error.InvalidScalar, a.scalar(std.math.nan(f64)));
    try t.expectError(error.InvalidScalar, a.scalar(std.math.inf(f64)));
    try t.expectError(error.InvalidScalar, a.scalar(32768));
    try t.expectEqual(@as(i32, 2), try a.scalar(2.5 / 65536.0));
    const p = try policy();
    const state = try a.init(p, identity, 0);
    const result = try a.map(p, state, 8000, position(10, 1), .{ .gpu = sample(0, 11, 1), .cpu = sample(0, 10, 0) });
    try t.expectEqual(a.Rejection.future_capture, result.gpu);
    try t.expectEqual(a.Rejection.zero_version, result.cpu);
    try t.expectError(error.InvalidOrder, a.map(p, result.state, 8000, position(10, 1), .{}));
    try t.expectError(error.InvalidOrder, a.map(p, result.state, 8000, position(9, 2), .{}));
    var changed = p;
    changed.attack_frames += 1;
    try t.expectError(error.InvalidPolicy, a.map(changed, result.state, 8000, position(11, 2), .{}));
}
test "TASK015 max frame difference uses bounded wide arithmetic without wrapping" {
    var p = try policy();
    p.neutral_q16 = 0;
    p.stale_frames = std.math.maxInt(u64);
    p.attack_frames = 1;
    var result = try step(p, try a.init(p, identity, 0), 0, 1, 65536);
    result = try step(p, result.state, std.math.maxInt(u64), 2, 65536);
    try t.expectEqual(@as(i32, 65536), result.value_q16);
}

fn halfUnitPolicy() !a.Policy {
    var p = try policy();
    p.neutral_q16 = 0;
    p.attack_frames = 131072;
    p.release_frames = 131072;
    p.rate_per_second_q16 = 4000;
    p.quantize_intervals = a.one;
    return p;
}
fn absent(p: a.Policy, state: a.State, frame: u64, order: u64) !a.Result {
    return a.map(p, state, 8000, position(frame, order), .{});
}

test "TASK015 F1 fractional ramp plus slew preserves fresh-observation partitions" {
    const p = try halfUnitPolicy();
    const anchor = try step(p, try a.init(p, identity, 0), 0, 1, 65536);
    const whole = try step(p, anchor.state, 2, 3, 65536);
    const middle = try step(p, anchor.state, 1, 2, 65536);
    const split = try step(p, middle.state, 2, 3, 65536);
    try t.expectEqual(@as(u32, 0), middle.unquantized_q16);
    try t.expectEqual(@as(u32, 4000), middle.state.rate_remainder);
    try t.expectEqual(@as(u32, 1), whole.unquantized_q16);
    try t.expectEqualDeep(whole, split);
}

test "TASK015 F1 identical source history missing-neutral partitions preserve one-unit release" {
    var p = try halfUnitPolicy();
    p.attack_frames = 0;
    p.missing = .neutral;
    var anchor = try step(p, try a.init(p, identity, 0), 0, 1, 65536);
    anchor = try step(p, anchor.state, 131072, 2, 65536);
    try t.expectEqual(@as(u32, 65536), anchor.unquantized_q16);
    anchor = try absent(p, anchor.state, 131072, 3);
    const whole = try absent(p, anchor.state, 131074, 5);
    const middle = try absent(p, anchor.state, 131073, 4);
    const split = try absent(p, middle.state, 131074, 5);
    try t.expectEqual(@as(u32, 4000), middle.state.rate_remainder);
    try t.expectEqual(@as(u32, 65535), whole.unquantized_q16);
    try t.expectEqualDeep(whole, split);
    try t.expectEqual(@as(u64, 2), split.state.sample.?.source_version);
    try t.expectEqual(@as(?trace.Acoustic, null), split.acoustic);
}

test "TASK015 combined ramp slew below equal above both directions and missing partitions" {
    const start: u64 = 262144;
    const end = start + 515;
    for (fixture.combined_ramp_slew) |oracle| {
        for ([_]bool{ false, true }) |up| {
            var p = try halfUnitPolicy();
            p.neutral_q16 = if (up) 65536 else 0;
            p.attack_frames = if (up) 131072 else 0;
            p.release_frames = if (up) 0 else 131072;
            p.missing = .neutral;
            p.rate_per_second_q16 = oracle.rate_q16;
            const raw: i32 = if (up) 0 else 65536;
            var anchor = try step(p, try a.init(p, identity, 0), 0, 1, raw);
            anchor = try step(p, anchor.state, start, 2, raw);
            try t.expectEqual(@as(u32, @intCast(raw)), anchor.unquantized_q16);
            anchor = try absent(p, anchor.state, start, 3);
            const whole = try absent(p, anchor.state, end, end + 10);
            const expected = if (up) oracle.distance_q16 else a.one - oracle.distance_q16;
            try t.expectEqual(expected, whole.unquantized_q16);
            for ([_]u64{ 1, 7, 257 }) |quantum| {
                var split = anchor;
                var frame = start;
                while (frame < end) {
                    frame = @min(frame + quantum, end);
                    split = try absent(p, split.state, frame, frame + 10);
                }
                try t.expectEqualDeep(whole, split);
            }
        }
    }
}

test "TASK015 same-direction retarget and reversal never inherit fractional credit" {
    var p = try halfUnitPolicy();
    p.attack_frames = 0;
    p.release_frames = 0;
    var result = try step(p, try a.init(p, identity, 0), 0, 1, 65536);
    result = try step(p, result.state, 3, 2, 32768);
    try t.expectEqual(@as(u32, 1), result.unquantized_q16);
    try t.expectEqual(@as(u32, 0), result.state.rate_remainder);
    result = try step(p, result.state, 4, 3, 32768);
    try t.expectEqual(@as(u32, 1), result.unquantized_q16);
    result = try step(p, result.state, 5, 4, 32768);
    try t.expectEqual(@as(u32, 2), result.unquantized_q16);
    result = try step(p, result.state, 6, 5, 0);
    try t.expectEqual(@as(u32, 0), result.state.rate_remainder);
    result = try step(p, result.state, 7, 6, 0);
    try t.expectEqual(@as(u32, 2), result.unquantized_q16);
    result = try step(p, result.state, 8, 7, 0);
    try t.expectEqual(@as(u32, 1), result.unquantized_q16);
}

test "TASK015 hold freezes fractional movement and genuine idle time buys no new motion" {
    var p = try halfUnitPolicy();
    p.attack_frames = 0;
    p.release_frames = 0;
    var result = try step(p, try a.init(p, identity, 0), 0, 1, 65536);
    result = try step(p, result.state, 1, 2, 65536);
    try t.expectEqual(@as(u32, 4000), result.state.rate_remainder);
    result = try absent(p, result.state, 1, 3);
    try t.expectEqual(@as(u32, 0), result.state.rate_remainder);
    result = try step(p, result.state, 100, 4, 65536);
    result = try step(p, result.state, 101, 5, 65536);
    try t.expectEqual(@as(u32, 0), result.unquantized_q16);
    result = try step(p, result.state, 102, 6, 65536);
    try t.expectEqual(@as(u32, 1), result.unquantized_q16);
    result = try step(p, result.state, 1000000, 7, 65536);
    try t.expectEqual(@as(u32, 65536), result.unquantized_q16);
    result = try step(p, result.state, 2000000, 8, 0);
    try t.expectEqual(@as(u32, 0), result.state.rate_remainder);
    result = try step(p, result.state, 2000001, 9, 0);
    try t.expectEqual(@as(u32, 65536), result.unquantized_q16);
    result = try step(p, result.state, 2000002, 10, 0);
    try t.expectEqual(@as(u32, 65535), result.unquantized_q16);
}

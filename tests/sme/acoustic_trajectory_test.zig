const std = @import("std");
const a = @import("sme-acoustic-mapping");
const c = @import("sme-acoustic-policy-compiler");
const trace = @import("sme-trace").schema;
const t = std.testing;
const identity: a.Identity = .{ .context = 1, .parameter = 2, .asset_generation = 3 };
fn policy() !a.Policy {
    var p = (try c.compile(8000, .{}, .{})).inputs[0].value;
    p.neutral_q16 = 0;
    p.attack_frames = 131072;
    p.release_frames = 131072;
    p.rate_per_second_q16 = 4000;
    p.quantize_intervals = a.one;
    p.stale_frames = 262144;
    return p;
}
fn position(frame: u64, order: u64) trace.Position {
    return .{ .accepted_control_frame = frame, .control_tick = order, .input_order = 0 };
}
fn accept(p: a.Policy, state: a.State, frame: u64, order: u64, value: i32) !a.Result {
    return a.map(p, state, 8000, position(frame, order), .{ .gpu = .{ .value_q16 = value, .source_version = order, .captured_frame = frame } });
}
fn split(p: a.Policy, state: a.State, start: u64, end: u64, quantum: u64) !a.Progress {
    var result = try a.advanceTo(p, state, 8000, start);
    var frame = start;
    while (frame < end) {
        frame += @min(quantum, end - frame);
        result = try a.advanceTo(p, result.state, 8000, frame);
    }
    return result;
}
test "TASK015 advance has no accepted Position or sample history for first missing" {
    const p = try policy();
    const initial = try a.init(p, identity, 0);
    const progress = try a.advanceTo(p, initial, 8000, 9);
    try t.expectEqual(@as(?trace.Position, null), progress.state.previous);
    try t.expectEqual(@as(?a.Sample, null), progress.state.sample);
    try t.expectEqual(a.Freshness.no_history, progress.retained_freshness);
    try t.expectEqual(@as(?u64, null), progress.retained_source_version);
    try t.expectEqual(@as(i32, 0), progress.value_q16);
    const missing = try a.map(p, progress.state, 8000, position(9, 1), .{});
    try t.expectEqual(a.Source.neutral, missing.source);
    try t.expectEqual(@as(?trace.Acoustic, null), missing.acoustic);
}
test "TASK015 advance fractional smoothing and slew are callback partition invariant" {
    const p = try policy();
    const anchor = try accept(p, try a.init(p, identity, 0), 0, 1, 65536);
    const whole = try a.advanceTo(p, anchor.state, 8000, 515);
    for ([_]u64{ 1, 7, 257 }) |quantum| try t.expectEqualDeep(whole, try split(p, anchor.state, 0, 515, quantum));
    try t.expectEqualDeep(anchor.position, whole.state.previous.?);
    try t.expectEqualDeep(anchor.state.sample, whole.state.sample);
    try t.expectEqual(@as(?u64, 1), whole.retained_source_version);
    try t.expectEqual(a.Freshness.fresh, whole.retained_freshness);
    try t.expectEqual(@as(u32, 257), whole.unquantized_q16);
}
test "TASK015 advance hold expires exactly after last fresh frame across partitions" {
    var p = try policy();
    p.stale_frames = 10;
    const anchor = try accept(p, try a.init(p, identity, 0), 0, 1, 65536);
    const edge = try a.advanceTo(p, anchor.state, 8000, 10);
    try t.expectEqual(a.Freshness.fresh, edge.retained_freshness);
    try t.expectEqual(@as(u32, 5), edge.unquantized_q16);
    const expired = try a.advanceTo(p, edge.state, 8000, 11);
    try t.expectEqual(a.Freshness.stale, expired.retained_freshness);
    try t.expectEqual(@as(u32, 5), expired.unquantized_q16);
    try t.expectEqual(@as(u64, 0), expired.state.ramp_frames);
    const whole = try a.advanceTo(p, anchor.state, 8000, 515);
    for ([_]u64{ 1, 7, 257 }) |quantum| try t.expectEqualDeep(whole, try split(p, anchor.state, 0, 515, quantum));
    try t.expectEqual(@as(u32, 5), whole.unquantized_q16);
    try t.expectEqualDeep(anchor.state.sample, whole.state.sample);
}
test "TASK015 advance neutral expiry reanchors first stale frame with no banked credit" {
    var p = try policy();
    p.attack_frames = 0;
    p.release_frames = 10;
    p.rate_per_second_q16 = 1000 * a.one;
    p.stale_frames = 10;
    p.missing = .neutral;
    const anchor = try accept(p, try a.init(p, identity, 0), 0, 1, 65536);
    const edge = try a.advanceTo(p, anchor.state, 8000, 11);
    try t.expectEqual(@as(u32, a.one), edge.unquantized_q16);
    try t.expectEqual(@as(u64, 11), edge.state.ramp_frame);
    try t.expectEqual(@as(u32, 0), edge.state.rate_remainder);
    const middle = try a.advanceTo(p, edge.state, 8000, 16);
    try t.expectEqual(@as(u32, a.one / 2), middle.unquantized_q16);
    const whole = try a.advanceTo(p, anchor.state, 8000, 21);
    for ([_]u64{ 1, 7, 257 }) |quantum| try t.expectEqualDeep(whole, try split(p, anchor.state, 0, 21, quantum));
    try t.expectEqual(@as(u32, 0), whole.unquantized_q16);
}
test "TASK015 advance rejects backward observations and repeated accepted positions" {
    const p = try policy();
    const anchor = try accept(p, try a.init(p, identity, 0), 0, 1, 65536);
    const progress = try a.advanceTo(p, anchor.state, 8000, 10);
    try t.expectError(error.InvalidOrder, a.advanceTo(p, progress.state, 8000, 9));
    try t.expectError(error.InvalidOrder, accept(p, progress.state, 9, 2, 0));
    try t.expectError(error.InvalidOrder, accept(p, progress.state, 10, 1, 0));
    try t.expectEqualDeep(progress, try a.advanceTo(p, progress.state, 8000, 10));
    _ = try accept(p, progress.state, 10, 2, 0);
}
test "TASK015 advance retarget uses actual state after exact stale transition" {
    var p = try policy();
    p.stale_frames = 10;
    const anchor = try accept(p, try a.init(p, identity, 0), 0, 1, 65536);
    const progress = try a.advanceTo(p, anchor.state, 8000, 20);
    const retarget = try accept(p, progress.state, 20, 2, 0);
    try t.expectEqual(@as(u32, 5), retarget.state.ramp_from_q16);
    try t.expectEqual(@as(u64, 20), retarget.state.ramp_frame);
    try t.expectEqual(@as(u64, 2), retarget.state.sample.?.source_version);
    try t.expectEqual(@as(u64, 2), retarget.acoustic.?.source_version);
}
test "TASK015 explicit missing terminates progressed ramp without refreshing source" {
    const p = try policy();
    const anchor = try accept(p, try a.init(p, identity, 0), 0, 1, 65536);
    const progress = try a.advanceTo(p, anchor.state, 8000, 10);
    const missing = try a.map(p, progress.state, 8000, position(10, 2), .{});
    try t.expectEqual(@as(u32, 5), missing.unquantized_q16);
    try t.expectEqual(@as(?trace.Acoustic, null), missing.acoustic);
    const later = try a.advanceTo(p, missing.state, 8000, 20);
    try t.expectEqual(@as(u32, 5), later.unquantized_q16);
    try t.expectEqual(@as(?u64, 1), later.retained_source_version);
    try t.expectEqual(a.Freshness.fresh, later.retained_freshness);
}
test "TASK015 advance u64 boundary never wraps capture age or slew product" {
    var p = try policy();
    p.stale_frames = 20;
    const start = std.math.maxInt(u64) - 10;
    const anchor = try accept(p, try a.init(p, identity, start), start, 1, 65536);
    const end = try a.advanceTo(p, anchor.state, 8000, std.math.maxInt(u64));
    try t.expectEqual(a.Freshness.fresh, end.retained_freshness);
    try t.expectEqual(@as(u32, 5), end.unquantized_q16);
    p.stale_frames = std.math.maxInt(u64);
    p.rate_per_second_q16 = std.math.maxInt(u32);
    const zero = try accept(p, try a.init(p, identity, 0), 0, 1, 65536);
    const far = try a.advanceTo(p, zero.state, 8000, std.math.maxInt(u64));
    try t.expectEqual(@as(u32, a.one), far.unquantized_q16);
    try t.expectEqual(a.Freshness.fresh, far.retained_freshness);
}
test "TASK015 advance malformed state and changed rate fail without mutation" {
    const p = try policy();
    const anchor = try accept(p, try a.init(p, identity, 0), 0, 1, 65536);
    const progress = try a.advanceTo(p, anchor.state, 8000, 10);
    try t.expectError(error.InvalidPolicy, a.advanceTo(p, progress.state, 48000, 20));
    var bad = progress.state;
    bad.advanced_frame = 0;
    bad.previous = position(10, 1);
    try t.expectError(error.InvalidState, a.advanceTo(p, bad, 8000, 20));
    try t.expectError(error.InvalidState, a.map(p, bad, 8000, position(20, 2), .{}));
    try t.expectEqual(@as(?u64, 10), progress.state.advanced_frame);
}

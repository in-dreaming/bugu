//! Actual TASK017 producer followed by a fresh compatibility-owner execution.
//! The debugger verifies inputs/schedule only, never fabricates a PCM reference.
const std = @import("std");
const preview = @import("sme-author-preview");
const debug = @import("sme-debug-recompute");
const fixture = @import("sme-early-bank-fixture");
const trace = preview.trace;
const t = std.testing;
const a = t.allocator;
const frames = 9216;
const requests: []const preview.Request = &.{
    .{ .frame = 0, .request = .{ .request_id = 1, .payload = .{ .set_state = .{ .state = fixture.state_calm } } } },
    .{ .frame = 1024, .request = .{ .request_id = 2, .payload = .{ .set_state = .{ .state = fixture.state_active } } } },
    .{ .frame = 6144, .request = .{ .request_id = 3, .payload = .pause } },
    .{ .frame = 8192, .request = .{ .request_id = 4, .payload = .@"resume" } },
};
fn clean(failure: preview.Failure) !void {
    try t.expect(failure.retained_session == null);
    try t.expect(!failure.cleanup_failed);
}
fn encoded(comptime T: type, header: trace.Header, records: []const T) ![]u8 {
    const scratch = try a.alloc(u8, preview.max_recording_bytes);
    defer a.free(scratch);
    return a.dupe(u8, try trace.encode(T, scratch, header, records));
}
test "debugger freshly recomputes real TASK017 input schedule and reports no PCM comparison" {
    const bank = try fixture.build(a);
    defer a.free(bank);
    var failure: preview.Failure = .{};
    var original = try preview.render(a, bank, .{ .frame_count = frames, .context = 77, .seed = 26 }, requests, &failure);
    defer original.deinit();
    try clean(failure);
    const outcome = try debug.run(a, bank, frames, original.capture.replay_bytes, original.capture.schedule_bytes, &failure);
    try clean(failure);
    try t.expect(outcome == .verified_inputs_and_schedule);
    const verified = outcome.verified_inputs_and_schedule;
    try t.expectEqual(.not_performed, verified.pcm_comparison);
    try t.expectEqualDeep(original.capture.header, verified.header);
    try t.expectEqualDeep(original.compiled_artifact_sha256, verified.compiled_artifact_sha256);
    try t.expect(verified.input_count > requests.len and verified.schedule_count > 0);
    try t.expectEqual(@as(u64, 0), verified.shutdown.sample_leases);
    try t.expectEqual(@as(u64, 0), verified.shutdown.live_instances);
    var inputs = try trace.decode(trace.Input, a, original.capture.replay_bytes, 4096);
    defer inputs.deinit();
    var schedule = try trace.decode(trace.ScheduleEntry, a, original.capture.schedule_bytes, 4096);
    defer schedule.deinit();

    // Malformed header is rejected before creating a fresh owner.
    const incomplete = try a.dupe(u8, original.capture.replay_bytes);
    defer a.free(incomplete);
    incomplete[8 + trace.codec.maxSize(trace.Header) - 1] = 0;
    try t.expectError(error.IncompleteTrace, debug.run(a, bank, frames, incomplete, original.capture.schedule_bytes, &failure));
    try clean(failure);
    try t.expectError(error.Truncated, debug.run(a, bank, frames, original.capture.replay_bytes[0..8], original.capture.schedule_bytes, &failure));
    try clean(failure);
    try t.expectError(error.InvalidArgument, debug.run(a, bank, 1, original.capture.replay_bytes, original.capture.schedule_bytes, &failure));
    try clean(failure);

    var bad_header = inputs.header;
    bad_header.quantum_frames = 128;
    const quantum_inputs = try encoded(trace.Input, bad_header, inputs.records);
    defer a.free(quantum_inputs);
    const quantum_schedule = try encoded(trace.ScheduleEntry, bad_header, schedule.records);
    defer a.free(quantum_schedule);
    try t.expectError(error.UnsupportedReplayScope, debug.run(a, bank, frames, quantum_inputs, quantum_schedule, &failure));
    try clean(failure);
    bad_header = inputs.header;
    bad_header.profile = if (bad_header.profile == 1) 2 else 1;
    const profile_inputs = try encoded(trace.Input, bad_header, inputs.records);
    defer a.free(profile_inputs);
    const profile_schedule = try encoded(trace.ScheduleEntry, bad_header, schedule.records);
    defer a.free(profile_schedule);
    try t.expectError(error.InvalidHeader, debug.run(a, bank, frames, profile_inputs, profile_schedule, &failure));
    try clean(failure);

    // Preserve valid syntax but remove an expected computed decision. The
    // schedule is not supplied to execution, so fresh comparison must fail.
    const changed_schedule = try encoded(trace.ScheduleEntry, schedule.header, schedule.records[0 .. schedule.records.len - 1]);
    defer a.free(changed_schedule);
    try t.expectError(error.ReplayMismatch, debug.run(a, bank, frames, original.capture.replay_bytes, changed_schedule, &failure));
    try clean(failure);

    var request_index: ?usize = null;
    for (inputs.records, 0..) |input, i| if (input.payload == .request) {
        request_index = i;
        break;
    };
    const index = request_index.?;
    const saved = inputs.records[index];
    inputs.records[index].payload.request.context = 78;
    const mixed_context = try encoded(trace.Input, inputs.header, inputs.records);
    defer a.free(mixed_context);
    inputs.records[index] = saved;
    try t.expectError(error.UnsupportedReplayScope, debug.run(a, bank, frames, mixed_context, original.capture.schedule_bytes, &failure));
    try clean(failure);
    inputs.records[index].payload.request.producer = 2;
    const foreign_producer = try encoded(trace.Input, inputs.header, inputs.records);
    defer a.free(foreign_producer);
    inputs.records[index] = saved;
    try t.expectError(error.UnsupportedReplayScope, debug.run(a, bank, frames, foreign_producer, original.capture.schedule_bytes, &failure));
    try clean(failure);

    // Complete empty recordings remain inspectable, but provide no context.
    const empty_inputs = try encoded(trace.Input, inputs.header, &.{});
    defer a.free(empty_inputs);
    const empty_schedule = try encoded(trace.ScheduleEntry, schedule.header, &.{});
    defer a.free(empty_schedule);
    const unavailable = try debug.run(a, bank, frames, empty_inputs, empty_schedule, &failure);
    try t.expect(unavailable == .unavailable and unavailable.unavailable == .no_requests);
    try clean(failure);

    // Compile a genuinely different supported bank, not a damaged byte buffer.
    const other_source = try std.mem.replaceOwned(u8, a, fixture.source, "early-calm", "other-calm");
    defer a.free(other_source);
    const other_bank = try fixture.buildSource(a, other_source);
    defer a.free(other_bank);
    try t.expect(!std.mem.eql(u8, bank, other_bank));
    try t.expectError(error.InvalidHeader, debug.run(a, other_bank, frames, original.capture.replay_bytes, original.capture.schedule_bytes, &failure));
    try clean(failure);
}

test "recompute Runner replaces verified failure and unavailable outcomes without stale success" {
    const bank = try fixture.build(a);
    defer a.free(bank);
    var failure: preview.Failure = .{};
    var original = try preview.render(a, bank, .{ .frame_count = frames, .context = 91, .seed = 37 }, requests, &failure);
    defer original.deinit();
    var runner = debug.Runner.init(a);
    defer runner.deinit() catch unreachable;
    try t.expect(runner.outcome == null and runner.last_error == null);
    try runner.run(bank, frames, original.capture.replay_bytes, original.capture.schedule_bytes);
    try t.expect(runner.outcome.? == .verified_inputs_and_schedule);
    try t.expect(runner.last_error == null and !runner.cleanupPending());
    try t.expectError(error.InvalidArgument, runner.run(bank, 1, original.capture.replay_bytes, original.capture.schedule_bytes));
    try t.expect(runner.outcome == null);
    try t.expectEqual(error.InvalidArgument, runner.last_error.?);
    try t.expect(!runner.cleanupPending());
    try runner.run(bank, frames, original.capture.replay_bytes, original.capture.schedule_bytes);
    try t.expect(runner.outcome.? == .verified_inputs_and_schedule);
    try t.expect(runner.last_error == null);
    const empty_inputs = try encoded(trace.Input, original.capture.header, &.{});
    defer a.free(empty_inputs);
    const empty_schedule = try encoded(trace.ScheduleEntry, original.capture.header, &.{});
    defer a.free(empty_schedule);
    try runner.run(bank, frames, empty_inputs, empty_schedule);
    try t.expect(runner.outcome.? == .unavailable);
    try t.expectEqual(.no_requests, runner.outcome.?.unavailable);
    try t.expect(runner.last_error == null and !runner.cleanupPending());
    try t.expectError(error.InvalidState, runner.retryCleanup());
    try t.expect(runner.outcome.? == .unavailable);
}

test "synthetic pending ownership marker prevents Runner rerun and teardown without dereference" {
    // Contract-only pointer-presence test, NOT a live Session or a cleanup pass.
    // Storage is never initialized/dereferenced; retryCleanup is deliberately NOT
    // called on this marker. Real execution/cleanup is covered by the other tests.
    const marker = try a.create(preview.Session);
    defer a.destroy(marker);
    var runner = debug.Runner.init(a);
    runner.failure.retained_session = marker;
    runner.failure.cleanup_failed = true;
    runner.last_error = error.SyntheticOriginalFailure;
    try t.expect(runner.cleanupPending());
    try t.expectError(error.RecomputeCleanupPending, runner.run(&.{}, 0, &.{}, &.{}));
    try t.expectError(error.RecomputeCleanupPending, runner.deinit());
    try t.expectEqual(marker, runner.failure.retained_session.?);
    try t.expect(runner.failure.cleanup_failed);
    try t.expectEqual(error.SyntheticOriginalFailure, runner.last_error.?);
    try t.expect(runner.outcome == null);
    // Remove only this test marker; no real runtime ownership is being cleared.
    runner.failure.retained_session = null;
    runner.failure.cleanup_failed = false;
    try runner.deinit();
}

const std = @import("std");
const bank = @import("sme-bank");
const s = bank.schema;
const director = @import("sme-director");
const selector = @import("sme-selector");
const trace = @import("sme-trace").schema;
const music = @import("music");
const a = std.testing.allocator;

const states = [_]s.State{ .{ .key = .{ .id = 10 }, .selector = 0 }, .{ .key = .{ .id = 11 }, .selector = 0 } };
const segments = [_]s.Segment{ .{ .key = .{ .id = 100 } }, .{ .key = .{ .id = 101 } }, .{ .key = .{ .id = 102 } } };
const candidates = [_]s.Candidate{ .{ .segment = 0, .weight = 1, .authored_order = 0 }, .{ .segment = 1, .weight = 1, .authored_order = 1 }, .{ .segment = 2, .weight = 1, .authored_order = 2 } };
const selectors = [_]s.Selector{.{ .key = .{ .id = 20 }, .kind = .sequence, .candidates = .{ .count = 3 }, .history_capacity = 3, .exhaustion = .reset }};
const transitions = [_]s.Transition{.{ .key = .{ .id = 30 }, .from = 0, .to = 1, .selector = 0, .fallback = .segment, .fallback_segment = 2 }};
const tables: s.Tables = .{ .states = &states, .segments = &segments, .selectors = &selectors, .candidates = &candidates, .transitions = &transitions, .contexts = &.{.{ .key = .{ .id = 50 }, .kind = .id, .initial_id = 1 }} };

fn make() !*director.Director {
    const d = try a.create(director.Director);
    errdefer a.destroy(d);
    try d.init(a, .{ .tables = tables, .bank_build_id = 1, .seed = 123, .initial_state = 10, .initial_segment = 100, .context = 1 });
    return d;
}
fn logFor(records: []trace.ScheduleRecord) selector.Trace {
    return .{ .records = records, .base = .{ .kind = .rule_candidate, .context = 1, .asset_generation = 1, .transport_epoch = 1 } };
}
fn request(id: u64, frame: u64, tick: u64, payload: trace.RequestPayload) trace.Input {
    return .{ .position = .{ .accepted_control_frame = frame, .control_tick = tick, .input_order = id }, .payload = .{ .request = .{ .request_id = id, .producer = 1, .producer_order = id, .context = 1, .payload = payload } } };
}
fn token(plan: u64, epoch: u64) music.PhaseToken {
    return .{ .context = @enumFromInt(1), .transport_epoch = @enumFromInt(epoch), .asset_generation = @enumFromInt(1), .plan_id = @enumFromInt(plan), .plan_epoch = @enumFromInt(1), .phase_id = @enumFromInt(1) };
}
fn cancelled(plan: u64) music.PhaseReceipt {
    return .{ .token = token(plan, 1), .outcome = .cancelled, .effective_frame = 1 };
}
fn prepare(d: *director.Director, log: *selector.Trace) !director.TransitionIntent {
    try d.accept(&.{request(1, 0, 1, .{ .set_state = .{ .state = 11, .priority = 7 } })}, 0, log);
    return (try d.resolve(0, 0, log)).?;
}
fn pause(d: *director.Director, log: *selector.Trace) !void {
    try d.accept(&.{request(2, 1, 2, .pause)}, 0, log);
}
fn acceptResume(d: *director.Director, log: *selector.Trace) !void {
    try d.accept(&.{request(3, 2, 3, .@"resume")}, 0, log);
    d.transport_epoch = 2;
}

test "cancelled fill target resumes its original choice only after real resume and commits once" {
    const d = try make();
    defer a.destroy(d);
    var records: [64]trace.ScheduleRecord = undefined;
    var log = logFor(&records);
    const original = try prepare(d, &log);
    try d.bindTargetEntry(original, token(1, 1));
    try pause(d, &log);
    // The production pause path clears the old public request's desire.
    d.desired = null;
    const handle = try d.suspendTargetEntry(cancelled(1));
    const selected = d.selectors[0];
    try std.testing.expectEqual(@as(usize, 0), d.pendingCount());
    try std.testing.expectError(error.InvalidState, d.targetEntryReceipt(cancelled(1), 0));
    try std.testing.expectError(error.InvalidState, d.resumeTargetEntry(handle, 2));
    try d.accept(&.{request(3, 2, 3, .@"resume")}, 0, &log);
    try std.testing.expectEqual(@as(?director.TransitionIntent, null), try d.resolve(2, 0, &log));
    try std.testing.expectError(error.InvalidState, d.resumeTargetEntry(handle, 3));
    d.transport_epoch = 2;
    const resumed = try d.resumeTargetEntry(handle, 3);
    try std.testing.expectEqual(@as(u64, 3), resumed.request_id);
    try std.testing.expectEqual(d.request_epoch, resumed.request_epoch);
    try std.testing.expectEqual(original.selector_epoch, resumed.selector_epoch);
    try std.testing.expectEqual(original.resolved_segment, resumed.resolved_segment);
    try std.testing.expectEqual(original.rule_id, resumed.rule_id);
    try std.testing.expectEqual(original.priority, resumed.priority);
    try std.testing.expectEqual(director.IntentProvenance.selector, try d.intentProvenance(resumed));
    try std.testing.expect(std.meta.eql(selected, d.selectors[0]));
    try std.testing.expectEqual(@as(u32, 0), d.committed_state);
    try std.testing.expectEqual(@as(u16, 0), d.selectors[0].history_len);
    try std.testing.expectEqual(@as(u64, 3), d.desired.?.request_id);
    try std.testing.expectError(error.InvalidState, d.resumeTargetEntry(handle, 3));
    try std.testing.expectError(error.InvalidState, d.discardSuspendedTargetEntry(handle));
    try std.testing.expectError(error.StaleAssetGeneration, d.bindTargetEntry(resumed, token(2, 1)));
    try d.bindTargetEntry(resumed, token(2, 2));
    try d.advance(3, 0);
    const receipt: music.PhaseReceipt = .{ .token = token(2, 2), .outcome = .executed, .effective_frame = 3 };
    try d.targetEntryReceipt(receipt, 0);
    try std.testing.expectEqual(@as(u32, 1), d.committed_state);
    try std.testing.expectEqual(@as(u64, 1), d.selectors[0].revision);
    try std.testing.expectEqual(@as(u16, 1), d.selectors[0].history_len);
    try std.testing.expectEqual(selected.epoch, d.selectors[0].epoch);
    try std.testing.expect(d.desired == null);
    try std.testing.expectError(error.InvalidState, d.targetEntryReceipt(receipt, 0));
}

test "suspended rule fallback retains its exact provenance without another selector attempt" {
    const d = try make();
    defer a.destroy(d);
    var records: [64]trace.ScheduleRecord = undefined;
    var log = logFor(&records);
    const original = try prepare(d, &log);
    const fallback = try d.authorizeRuleFallback(original, &log);
    try d.bindTargetEntry(fallback, token(1, 1));
    try pause(d, &log);
    const handle = try d.suspendTargetEntry(cancelled(1));
    try acceptResume(d, &log);
    const selected = d.selectors[0];
    const resumed = try d.resumeTargetEntry(handle, 3);
    try std.testing.expectEqual(director.IntentProvenance.rule_fallback, try d.intentProvenance(resumed));
    try std.testing.expectEqual(fallback.resolved_segment, resumed.resolved_segment);
    try std.testing.expectEqual(fallback.selector_epoch, resumed.selector_epoch);
    try std.testing.expect(std.meta.eql(selected, d.selectors[0]));
    try d.bindTargetEntry(resumed, token(2, 2));
    try d.advance(3, 0);
    try d.targetEntryReceipt(.{ .token = token(2, 2), .outcome = .executed, .effective_frame = 3 }, 0);
    try std.testing.expectEqual(@as(u32, 2), d.committed_segment);
    try std.testing.expectEqual(@as(u64, 1), d.selectors[0].revision);
    try std.testing.expectEqual(@as(u64, 2), d.selectors[0].epoch);
}

test "suspension requires the bound cancelled target and a fresh accepted pause" {
    const d = try make();
    defer a.destroy(d);
    var records: [64]trace.ScheduleRecord = undefined;
    var log = logFor(&records);
    const original = try prepare(d, &log);
    try d.bindTargetEntry(original, token(1, 1));
    try std.testing.expectError(error.InvalidState, d.suspendTargetEntry(cancelled(1)));
    try pause(d, &log);
    try std.testing.expectError(error.InvalidState, d.suspendTargetEntry(cancelled(2)));
    var receipt = cancelled(1);
    receipt.outcome = .executed;
    try std.testing.expectError(error.InvalidState, d.suspendTargetEntry(receipt));
    receipt = cancelled(1);
    receipt.effective_frame = 0;
    try std.testing.expectError(error.InvalidOrder, d.suspendTargetEntry(receipt));
    receipt.effective_frame = 2;
    try std.testing.expectError(error.InvalidOrder, d.suspendTargetEntry(receipt));
    receipt = cancelled(1);
    receipt.token.asset_generation = @enumFromInt(2);
    try std.testing.expectError(error.StaleAssetGeneration, d.suspendTargetEntry(receipt));
    try std.testing.expectEqual(@as(usize, 1), d.pendingCount());
    const handle = try d.suspendTargetEntry(cancelled(1));
    try std.testing.expectError(error.InvalidState, d.suspendTargetEntry(cancelled(1)));
    try d.discardSuspendedTargetEntry(handle);
    try std.testing.expect(d.desired == null);
    try std.testing.expectError(error.InvalidState, d.discardSuspendedTargetEntry(handle));
    try std.testing.expectError(error.InvalidState, d.resumeTargetEntry(handle, 3));
    try std.testing.expectEqual(@as(u64, 0), d.selectors[0].revision);
}

test "resume rejects wrong identity generation build source selector and request without consuming" {
    const d = try make();
    defer a.destroy(d);
    var records: [64]trace.ScheduleRecord = undefined;
    var log = logFor(&records);
    const original = try prepare(d, &log);
    try d.bindTargetEntry(original, token(1, 1));
    try pause(d, &log);
    const handle = try d.suspendTargetEntry(cancelled(1));
    try acceptResume(d, &log);
    var wrong = handle;
    wrong.identity[3] += 1;
    try std.testing.expectError(error.InvalidState, d.resumeTargetEntry(wrong, 3));
    try std.testing.expectError(error.InvalidState, d.discardSuspendedTargetEntry(wrong));
    d.asset_generation = 2;
    try std.testing.expectError(error.StaleAssetGeneration, d.resumeTargetEntry(handle, 3));
    d.asset_generation = 1;
    d.context = 2;
    try std.testing.expectError(error.StaleAssetGeneration, d.resumeTargetEntry(handle, 3));
    d.context = 1;
    d.bank_build_id = 2;
    try std.testing.expectError(error.StaleAssetGeneration, d.resumeTargetEntry(handle, 3));
    d.bank_build_id = 1;
    d.committed_state = 1;
    try std.testing.expectError(error.InvalidState, d.resumeTargetEntry(handle, 3));
    d.committed_state = 0;
    d.committed_segment = 1;
    try std.testing.expectError(error.InvalidState, d.resumeTargetEntry(handle, 3));
    d.committed_segment = 0;
    d.selectors[0].revision += 1;
    try std.testing.expectError(error.InvalidState, d.resumeTargetEntry(handle, 3));
    d.selectors[0].revision -= 1;
    d.selectors[0].epoch += 1;
    try std.testing.expectError(error.InvalidState, d.resumeTargetEntry(handle, 3));
    d.selectors[0].epoch -= 1;
    d.request_epoch += 1;
    try std.testing.expectError(error.InvalidState, d.resumeTargetEntry(handle, 3));
    d.request_epoch -= 1;
    try std.testing.expectError(error.InvalidState, d.resumeTargetEntry(handle, 2));
    try std.testing.expectError(error.InvalidState, d.resumeTargetEntry(handle, 4));
    try std.testing.expectEqual(@as(usize, 0), d.pendingCount());
    _ = try d.resumeTargetEntry(handle, 3);
    try std.testing.expectEqual(@as(usize, 1), d.pendingCount());
}

test "only the most recent successfully accepted resume authorizes the retained suffix" {
    const d = try make();
    defer a.destroy(d);
    var records: [64]trace.ScheduleRecord = undefined;
    var log = logFor(&records);
    const original = try prepare(d, &log);
    try d.bindTargetEntry(original, token(1, 1));
    try pause(d, &log);
    const handle = try d.suspendTargetEntry(cancelled(1));
    try d.accept(&.{request(3, 2, 2, .@"resume")}, 0, &log);
    d.transport_epoch = 2;
    try std.testing.expectError(error.InvalidState, d.resumeTargetEntry(handle, 3));
    try d.accept(&.{request(4, 3, 3, .@"resume")}, 0, &log);
    try d.accept(&.{request(5, 4, 4, .{ .context_id = .{ .key = 50, .value = 2 } })}, 0, &log);
    try std.testing.expectError(error.InvalidState, d.resumeTargetEntry(handle, 4));
    try std.testing.expectError(error.InvalidState, d.resumeTargetEntry(handle, 5));
    const before = d.selectors[0];
    try std.testing.expectEqual(@as(?director.TransitionIntent, null), try d.resolve(4, 0, &log));
    try std.testing.expectEqual(@as(?director.TransitionIntent, null), try d.resolveStart(4, &log));
    try std.testing.expect(std.meta.eql(before, d.selectors[0]));
    try d.accept(&.{request(6, 5, 5, .@"resume")}, 0, &log);
    _ = try d.resumeTargetEntry(handle, 6);
}

test "new state or stop invalidates suspended authority and discard preserves newer desire" {
    for ([_]bool{ false, true }) |stop| {
        const d = try make();
        defer a.destroy(d);
        var records: [64]trace.ScheduleRecord = undefined;
        var log = logFor(&records);
        const original = try prepare(d, &log);
        try d.bindTargetEntry(original, token(1, 1));
        try pause(d, &log);
        const handle = try d.suspendTargetEntry(cancelled(1));
        const payload: trace.RequestPayload = if (stop) .stop_boundary else .{ .set_state = .{ .state = 10, .priority = 7 } };
        try d.accept(&.{request(3, 2, 3, payload)}, 0, &log);
        try d.accept(&.{request(4, 3, 4, .@"resume")}, 0, &log);
        d.transport_epoch = 2;
        try std.testing.expectError(error.InvalidState, d.resumeTargetEntry(handle, 4));
        try d.discardSuspendedTargetEntry(handle);
        if (stop) {
            try std.testing.expect(d.desired == null);
        } else {
            try std.testing.expectEqual(@as(u64, 3), d.desired.?.request_id);
            try std.testing.expectEqual(@as(u32, 0), d.desired.?.target);
        }
        try std.testing.expectEqual(@as(u64, 0), d.selectors[0].revision);
    }
}

test "actual repeated pauses retain the same suffix across an interrupted resume" {
    const d = try make();
    defer a.destroy(d);
    var records: [64]trace.ScheduleRecord = undefined;
    var log = logFor(&records);
    const original = try prepare(d, &log);
    try d.bindTargetEntry(original, token(1, 1));
    try pause(d, &log);
    d.desired = null;
    const handle = try d.suspendTargetEntry(cancelled(1));
    const selected = d.selectors[0];
    // Initial actual pause anchors the same acceptance to its new transport.
    try std.testing.expectError(error.InvalidState, d.refreshSuspendedPause(handle));
    d.transport_epoch = 2;
    try d.refreshSuspendedPause(handle);
    try std.testing.expectError(error.InvalidState, d.refreshSuspendedPause(handle));
    try d.accept(&.{request(3, 2, 3, .@"resume")}, 0, &log);
    try d.accept(&.{request(4, 3, 4, .pause)}, 0, &log);
    // A newer pause won control before the earlier resume receipt was consumed.
    d.transport_epoch = 3;
    try std.testing.expectError(error.InvalidState, d.resumeTargetEntry(handle, 3));
    d.transport_epoch = 4;
    var wrong = handle;
    wrong.identity[3] += 1;
    try std.testing.expectError(error.InvalidState, d.refreshSuspendedPause(wrong));
    d.selectors[0].revision += 1;
    try std.testing.expectError(error.InvalidState, d.refreshSuspendedPause(handle));
    d.selectors[0].revision -= 1;
    d.committed_segment = 1;
    try std.testing.expectError(error.InvalidState, d.refreshSuspendedPause(handle));
    d.committed_segment = 0;
    try d.refreshSuspendedPause(handle);
    try std.testing.expect(std.meta.eql(selected, d.selectors[0]));
    try std.testing.expectEqual(@as(usize, 0), d.pendingCount());
    // Multiple accepted pauses can coalesce before their actual receipt drain.
    try d.accept(&.{request(5, 4, 5, .pause)}, 0, &log);
    try d.accept(&.{request(6, 5, 6, .pause)}, 0, &log);
    d.transport_epoch = 6;
    try d.refreshSuspendedPause(handle);
    try d.accept(&.{request(7, 6, 7, .@"resume")}, 0, &log);
    try std.testing.expectError(error.InvalidState, d.refreshSuspendedPause(handle));
    try std.testing.expectError(error.InvalidState, d.resumeTargetEntry(handle, 7));
    d.transport_epoch = 7;
    const resumed = try d.resumeTargetEntry(handle, 7);
    try std.testing.expectEqual(original.selector_epoch, resumed.selector_epoch);
    try std.testing.expectEqual(original.resolved_segment, resumed.resolved_segment);
    try std.testing.expect(std.meta.eql(selected, d.selectors[0]));
    try std.testing.expectError(error.InvalidState, d.refreshSuspendedPause(handle));
    try std.testing.expectError(error.InvalidState, d.resumeTargetEntry(handle, 7));
}

test "pause refresh cannot revive a suffix invalidated by a stop" {
    const d = try make();
    defer a.destroy(d);
    var records: [64]trace.ScheduleRecord = undefined;
    var log = logFor(&records);
    const original = try prepare(d, &log);
    try d.bindTargetEntry(original, token(1, 1));
    try pause(d, &log);
    d.desired = null;
    const handle = try d.suspendTargetEntry(cancelled(1));
    try d.accept(&.{request(3, 2, 3, .stop_boundary)}, 0, &log);
    try d.accept(&.{request(4, 3, 4, .pause)}, 0, &log);
    d.transport_epoch = 3;
    try std.testing.expectError(error.InvalidState, d.refreshSuspendedPause(handle));
    try d.discardSuspendedTargetEntry(handle);
    try std.testing.expectEqual(@as(u64, 0), d.selectors[0].revision);
}

test "newer pause retains confirmed unchanged paused group when pending resume is cancelled" {
    const d = try make();
    defer a.destroy(d);
    var records: [64]trace.ScheduleRecord = undefined;
    var log = logFor(&records);
    const original = try prepare(d, &log);
    try d.bindTargetEntry(original, token(1, 1));
    try pause(d, &log);
    d.desired = null;
    const handle = try d.suspendTargetEntry(cancelled(1));
    d.transport_epoch = 2;
    try d.refreshSuspendedPause(handle);
    const selected = d.selectors[0];
    try d.accept(&.{request(3, 2, 3, .@"resume")}, 0, &log);
    try d.accept(&.{request(4, 3, 4, .pause)}, 0, &log);
    // Runtime received cancellation of the unexecuted resume and confirmed
    // that the same group remains physically paused at transport epoch 2.
    d.transport_epoch = 1;
    try std.testing.expectError(error.InvalidState, d.refreshSuspendedPause(handle));
    d.transport_epoch = 2;
    try d.refreshSuspendedPause(handle);
    try std.testing.expectError(error.InvalidState, d.refreshSuspendedPause(handle));
    try std.testing.expect(std.meta.eql(selected, d.selectors[0]));
    try std.testing.expectEqual(@as(usize, 0), d.pendingCount());
    try std.testing.expectError(error.InvalidState, d.resumeTargetEntry(handle, 3));
    try d.accept(&.{request(5, 4, 5, .@"resume")}, 0, &log);
    try std.testing.expectError(error.InvalidState, d.resumeTargetEntry(handle, 5));
    d.transport_epoch = 3;
    const resumed = try d.resumeTargetEntry(handle, 5);
    try std.testing.expectEqual(original.selector_epoch, resumed.selector_epoch);
    try std.testing.expectEqual(original.resolved_segment, resumed.resolved_segment);
    try std.testing.expect(std.meta.eql(selected, d.selectors[0]));
    try std.testing.expectError(error.InvalidState, d.resumeTargetEntry(handle, 5));
}

test "suspension nonce and resume capacity failures do not consume the old authority" {
    const d = try make();
    defer a.destroy(d);
    var records: [64]trace.ScheduleRecord = undefined;
    var log = logFor(&records);
    const original = try prepare(d, &log);
    try d.bindTargetEntry(original, token(1, 1));
    try pause(d, &log);
    d.suspension_nonce = std.math.maxInt(u64);
    try std.testing.expectError(error.ResourceLimitExceeded, d.suspendTargetEntry(cancelled(1)));
    try std.testing.expectEqual(@as(usize, 1), d.pendingCount());
    d.suspension_nonce -= 1;
    const handle = try d.suspendTargetEntry(cancelled(1));
    try acceptResume(d, &log);
    // Occupy the bounded ledger without drawing or committing another choice.
    for (&d.pending) |*pending| pending.active = true;
    try std.testing.expectError(error.ResourceLimitExceeded, d.resumeTargetEntry(handle, 3));
    for (&d.pending) |*pending| pending.active = false;
    _ = try d.resumeTargetEntry(handle, 3);
    try std.testing.expectEqual(@as(u64, 1), d.selectors[0].epoch);
    try std.testing.expectEqual(@as(u64, 0), d.selectors[0].revision);
}

test "suspended choice rejects V1 V2 capture and restore without altering buffers or owner" {
    const d = try make();
    defer a.destroy(d);
    const v1 = try a.create(director.DirectorSelectorSnapshotV1);
    defer a.destroy(v1);
    const v2 = try a.create(director.DirectorSelectorSnapshotV2);
    defer a.destroy(v2);
    try d.capture(v1);
    try d.captureV2(v2);
    const v1_length = v1.length;
    const v2_length = v2.length;
    const v1_hash = std.hash.Wyhash.hash(0, &v1.payload);
    const v2_hash = std.hash.Wyhash.hash(0, &v2.payload);
    var records: [64]trace.ScheduleRecord = undefined;
    var log = logFor(&records);
    const original = try prepare(d, &log);
    try d.bindTargetEntry(original, token(1, 1));
    try pause(d, &log);
    const handle = try d.suspendTargetEntry(cancelled(1));
    try std.testing.expectError(error.UnsupportedCapability, d.capture(v1));
    try std.testing.expectError(error.UnsupportedCapability, d.captureV2(v2));
    try std.testing.expectError(error.UnsupportedCapability, d.restore(a, v1));
    try std.testing.expectError(error.UnsupportedCapability, d.restoreV2(a, v2));
    try std.testing.expectEqual(v1_length, v1.length);
    try std.testing.expectEqual(v2_length, v2.length);
    try std.testing.expectEqual(v1_hash, std.hash.Wyhash.hash(0, &v1.payload));
    try std.testing.expectEqual(v2_hash, std.hash.Wyhash.hash(0, &v2.payload));
    try acceptResume(d, &log);
    _ = try d.resumeTargetEntry(handle, 3);
    // The replacement uses the existing pending wire, including its new desire.
    try d.capture(v1);
    try d.captureV2(v2);
    const other = try make();
    defer a.destroy(other);
    other.transport_epoch = 2;
    try other.restore(a, v1);
    try std.testing.expectEqual(@as(usize, 1), other.pendingCount());
    try std.testing.expectEqual(@as(u64, 3), other.desired.?.request_id);
}

test "restore keeps suspension nonce monotonic and never restores pause resume authority" {
    const d = try make();
    defer a.destroy(d);
    const initial = try a.create(director.DirectorSelectorSnapshotV1);
    defer a.destroy(initial);
    const paused = try a.create(director.DirectorSelectorSnapshotV1);
    defer a.destroy(paused);
    try d.capture(initial);
    var records: [64]trace.ScheduleRecord = undefined;
    var log = logFor(&records);
    const original = try prepare(d, &log);
    try d.bindTargetEntry(original, token(1, 1));
    try pause(d, &log);
    try d.capture(paused);
    const handle = try d.suspendTargetEntry(cancelled(1));
    try d.discardSuspendedTargetEntry(handle);
    try d.restore(a, initial);
    try std.testing.expect(d.pause_acceptance == null);
    try std.testing.expect(d.resume_acceptance == null);
    const next = try prepare(d, &log);
    try d.bindTargetEntry(next, token(2, 1));
    try pause(d, &log);
    const newer = try d.suspendTargetEntry(cancelled(2));
    try std.testing.expect(!std.meta.eql(handle, newer));
    try std.testing.expectError(error.InvalidState, d.discardSuspendedTargetEntry(handle));
    try d.discardSuspendedTargetEntry(newer);
    const restored = try make();
    defer a.destroy(restored);
    try restored.restore(a, paused);
    try std.testing.expectError(error.InvalidState, restored.suspendTargetEntry(cancelled(1)));
    try std.testing.expectEqual(@as(usize, 1), restored.pendingCount());
}

test "live acceptance metadata does not change the existing snapshot wire" {
    const d = try make();
    defer a.destroy(d);
    const before = try a.create(director.DirectorSelectorSnapshotV2);
    defer a.destroy(before);
    const after = try a.create(director.DirectorSelectorSnapshotV2);
    defer a.destroy(after);
    var records: [8]trace.ScheduleRecord = undefined;
    var log = logFor(&records);
    try d.accept(&.{request(1, 0, 1, .@"resume")}, 0, &log);
    try std.testing.expect(d.resume_acceptance != null);
    try d.captureV2(before);
    d.suspension_nonce = 42;
    try d.restoreV2(a, before);
    try std.testing.expect(d.resume_acceptance == null);
    try std.testing.expectEqual(@as(u64, 42), d.suspension_nonce);
    try d.captureV2(after);
    try std.testing.expectEqual(before.version, after.version);
    try std.testing.expectEqual(before.length, after.length);
    try std.testing.expectEqualSlices(u8, &before.payload, &after.payload);
}

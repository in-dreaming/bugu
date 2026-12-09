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
const transitions = [_]s.Transition{ .{ .key = .{ .id = 30 }, .from = 0, .to = 1, .selector = 0 }, .{ .key = .{ .id = 31 }, .from = 1, .to = 0, .selector = 0 } };
const tables: s.Tables = .{ .states = &states, .segments = &segments, .selectors = &selectors, .candidates = &candidates, .transitions = &transitions, .contexts = &.{.{ .key = .{ .id = 50 }, .kind = .id, .initial_id = 1 }} };
fn make(context: u64) !*director.Director {
    return makeTables(tables, context);
}
fn makeTables(t: s.Tables, context: u64) !*director.Director {
    const d = try a.create(director.Director);
    errdefer a.destroy(d);
    try d.init(a, .{ .tables = t, .bank_build_id = 1, .seed = 123, .initial_state = 10, .initial_segment = 100, .context = context });
    return d;
}
fn request(context: u64, id: u64, frame: u64, payload: trace.RequestPayload) trace.Input {
    return .{ .position = .{ .accepted_control_frame = frame, .control_tick = id, .input_order = id }, .payload = .{ .request = .{ .request_id = id, .producer = 1, .producer_order = id, .context = context, .payload = payload } } };
}
fn token(context: u64, plan: u64, epoch: u64, phase: u64) music.PhaseToken {
    return .{ .context = @enumFromInt(context), .transport_epoch = @enumFromInt(epoch), .asset_generation = @enumFromInt(1), .plan_id = @enumFromInt(plan), .plan_epoch = @enumFromInt(1), .phase_id = @enumFromInt(phase) };
}
fn logFor() selector.Trace {
    return selector.Trace.disabled(.{ .kind = .selector_choice, .context = 1, .asset_generation = 1, .transport_epoch = 1 });
}
fn anchor(context: u64) director.ResidentImportAnchor {
    return .{ .request_id = 10, .position = .{ .accepted_control_frame = 100, .control_tick = 10, .input_order = 10 }, .context = context, .asset_generation = 1, .transport_epoch = 5, .plan_id = 10, .frame = 100, .bar = 10 };
}
fn installed(context: u64) music.PhaseReceipt {
    return .{ .token = token(context, 10, 5, 1), .outcome = .executed, .effective_frame = 100 };
}
fn start(d: *director.Director) !void {
    var log = logFor();
    try d.accept(&.{request(d.context, 1, 0, .{ .set_state = .{ .state = 10, .priority = 0 } })}, 0, &log);
    const intent = (try d.resolveStart(0, &log)).?;
    const t = token(d.context, 1, 1, 1);
    try d.bindTargetEntry(intent, t);
    try d.targetEntryReceipt(.{ .token = t, .outcome = .executed, .effective_frame = 0 }, 0);
}
fn transition(d: *director.Director) !director.TransitionIntent {
    var log = logFor();
    try d.accept(&.{request(d.context, 2, 1, .{ .set_state = .{ .state = 11, .priority = 7 } })}, 0, &log);
    return (try d.resolve(1, 0, &log)).?;
}
fn snapshot(d: *const director.Director) !*director.DirectorResidentSnapshotV1 {
    const out = try a.create(director.DirectorResidentSnapshotV1);
    errdefer a.destroy(out);
    try d.exportResident(out);
    return out;
}
fn expectUnchanged(d: *const director.Director, before: *const director.DirectorResidentSnapshotV1) !void {
    const after = try snapshot(d);
    defer a.destroy(after);
    try std.testing.expectEqual(before.length, after.length);
    try std.testing.expectEqualSlices(u8, before.payload[0..before.length], after.payload[0..after.length]);
}

test "resident ready is not an audible committed source and imports in a fresh context" {
    const source = try make(1);
    defer a.destroy(source);
    const target = try make(7);
    defer a.destroy(target);
    const bytes = try snapshot(source);
    defer a.destroy(bytes);
    const staged = try a.create(director.ResidentImportStaging);
    defer a.destroy(staged);
    try target.stageResidentImport(bytes, anchor(7), staged);
    try std.testing.expectEqual(director.ResidentPlaybackMode.ready, staged.result.mode);
    try std.testing.expect(staged.result.intent == null and staged.result.suspended == null);
    _ = try target.importResident(staged, anchor(7), installed(7));
    try std.testing.expect(!target.resident_started and target.pendingCount() == 0);
    try std.testing.expectEqual(@as(u64, 7), target.context);
    try std.testing.expectEqual(@as(u64, 123), target.seed);
    try std.testing.expectEqual(@as(u64, 10), target.last_request_id);
    try std.testing.expectError(error.InvalidState, target.importResident(staged, anchor(7), installed(7)));
}

test "resident initial rule zero choice survives without redraw and commits exactly once" {
    const source = try make(1);
    defer a.destroy(source);
    var log = logFor();
    try source.accept(&.{request(1, 1, 0, .{ .set_state = .{ .state = 11, .priority = 5 } })}, 0, &log);
    const reserved = (try source.resolveStart(0, &log)).?;
    try source.bindTargetEntry(reserved, token(1, 1, 1, 1));
    const bytes = try snapshot(source);
    defer a.destroy(bytes);
    const target = try make(7);
    defer a.destroy(target);
    const staged = try a.create(director.ResidentImportStaging);
    defer a.destroy(staged);
    try target.stageResidentImport(bytes, anchor(7), staged);
    const restored = staged.result.intent.?;
    try std.testing.expectEqual(@as(u64, 0), restored.rule_id);
    try std.testing.expectEqual(reserved.resolved_segment, restored.resolved_segment);
    try std.testing.expectEqual(reserved.selector_epoch, restored.selector_epoch);
    try std.testing.expectEqual(@as(u64, 10), restored.request_id);
    const fresh = token(7, 10, 5, 2);
    try staged.logical.bindTargetEntry(restored, fresh);
    _ = try target.importResident(staged, anchor(7), installed(7));
    try std.testing.expectEqual(@as(u64, 1), target.selectors[0].epoch);
    try std.testing.expectEqual(@as(u64, 0), target.selectors[0].revision);
    try std.testing.expectError(error.InvalidState, target.targetEntryReceipt(.{ .token = token(1, 1, 1, 1), .outcome = .executed, .effective_frame = 100 }, 10));
    try target.targetEntryReceipt(.{ .token = fresh, .outcome = .executed, .effective_frame = 100 }, 10);
    try std.testing.expectEqual(@as(u64, 1), target.selectors[0].revision);
    try std.testing.expect(target.resident_started);
    try std.testing.expectError(error.InvalidState, target.targetEntryReceipt(.{ .token = fresh, .outcome = .executed, .effective_frame = 100 }, 10));
}

test "resident ordered zero one two fill prefixes exclude late target collection" {
    const d = try make(1);
    defer a.destroy(d);
    try start(d);
    const intent = try transition(d);
    const target_token = token(1, 2, 1, 3);
    try d.bindTargetEntry(intent, target_token);
    const baseline = try a.alloc(director.ResidentCaptureBaseline, 4);
    defer a.free(baseline);
    for (baseline) |*b| try d.beginResidentCapture(b, .{ .phase_count = 3, .target_phase_index = 2, .target_token = target_token });
    // The live owner collects the target before it collects these fences.
    const receipt: music.PhaseReceipt = .{ .token = target_token, .outcome = .executed, .effective_frame = 30 };
    try d.advance(40, 4);
    try d.targetEntryReceipt(receipt, 3);
    for (baseline, 0..) |*b, prefix| {
        try director.Director.projectResidentCapture(b, .{ .frame = 30, .bar = 3, .mode = .playing, .executed_prefix = @intCast(prefix), .target_entry = if (prefix == 3) receipt else null, .target_entry_bar = if (prefix == 3) 3 else null });
        try std.testing.expectEqual(@as(u32, if (prefix == 3) 1 else 0), b.logical.committed_state);
        try std.testing.expectEqual(@as(u64, if (prefix == 3) 2 else 1), b.logical.selectors[0].revision);
        try std.testing.expectEqual(@as(usize, if (prefix == 3) 0 else 1), b.logical.pendingCount());
        const bytes = try snapshot(&b.logical);
        defer a.destroy(bytes);
        try std.testing.expect(bytes.length > 0);
    }
}

test "resident already collected target prefix cannot double commit" {
    const d = try make(1);
    defer a.destroy(d);
    try start(d);
    const baseline = try a.create(director.ResidentCaptureBaseline);
    defer a.destroy(baseline);
    try d.beginResidentCapture(baseline, .{ .phase_count = 1, .baseline_executed_prefix = 1, .target_phase_index = 0, .target_token = token(1, 1, 1, 1) });
    try director.Director.projectResidentCapture(baseline, .{ .frame = 10, .bar = 1, .mode = .playing, .executed_prefix = 1 });
    try std.testing.expectEqual(@as(u64, 1), baseline.logical.selectors[0].revision);
    try std.testing.expectError(error.InvalidState, director.Director.projectResidentCapture(baseline, .{ .frame = 10, .bar = 1, .mode = .playing, .executed_prefix = 1 }));
}

test "resident paused restore has explicit restore origin and requires a real later resume" {
    const d = try make(1);
    defer a.destroy(d);
    try start(d);
    const intent = try transition(d);
    const old_token = token(1, 2, 1, 3);
    try d.bindTargetEntry(intent, old_token);
    var log = logFor();
    try d.accept(&.{request(1, 3, 2, .pause)}, 0, &log);
    const old_handle = try d.suspendTargetEntry(.{ .token = old_token, .outcome = .cancelled, .effective_frame = 2 });
    const bytes = try snapshot(d);
    defer a.destroy(bytes);
    const saved_epoch = d.selectors[0].epoch;
    const staged = try a.create(director.ResidentImportStaging);
    defer a.destroy(staged);
    try d.stageResidentImport(bytes, anchor(1), staged);
    const result = try d.importResident(staged, anchor(1), installed(1));
    const handle = result.suspended.?;
    try std.testing.expect(d.pause_acceptance == null);
    try std.testing.expect(!std.meta.eql(old_handle, handle));
    try std.testing.expectError(error.InvalidState, d.resumeTargetEntry(handle, 10));
    try d.accept(&.{request(1, 11, 101, .@"resume")}, 10, &log);
    try std.testing.expectError(error.InvalidState, d.resumeTargetEntry(handle, 11));
    d.transport_epoch = 6; // The resume receipt, not acceptance, changes epoch.
    const resumed = try d.resumeTargetEntry(handle, 11);
    try std.testing.expectEqual(intent.resolved_segment, resumed.resolved_segment);
    try std.testing.expectEqual(saved_epoch, d.selectors[0].epoch);
    try std.testing.expectError(error.InvalidState, d.resumeTargetEntry(old_handle, 11));
    const fresh = token(1, 11, 6, 2);
    try d.bindTargetEntry(resumed, fresh);
    try d.advance(102, 10);
    try d.targetEntryReceipt(.{ .token = fresh, .outcome = .executed, .effective_frame = 102 }, 10);
    try std.testing.expectEqual(@as(u64, 2), d.selectors[0].revision);
    try std.testing.expectEqual(saved_epoch, d.selectors[0].epoch);
}

test "resident malformed build choice history count and bar overflow do not mutate live owner" {
    const d = try make(1);
    defer a.destroy(d);
    try start(d);
    _ = try transition(d);
    const before = try snapshot(d);
    defer a.destroy(before);
    const bad = try a.create(director.DirectorResidentSnapshotV1);
    defer a.destroy(bad);
    const staged = try a.create(director.ResidentImportStaging);
    defer a.destroy(staged);
    bad.* = before.*;
    bad.payload[12] ^= 1; // Header bank build, after magic/version/algorithm.
    try std.testing.expectError(error.UnsupportedCapability, d.stageResidentImport(bad, anchor(1), staged));
    try expectUnchanged(d, before);
    bad.* = before.*;
    std.mem.writeInt(u32, bad.payload[bad.length - 23 ..][0..4], 2, .little); // Wrong candidate for exact reserved segment.
    try std.testing.expectError(error.InvalidMusicGraph, d.stageResidentImport(bad, anchor(1), staged));
    try expectUnchanged(d, before);
    bad.* = before.*;
    std.mem.writeInt(u64, bad.payload[bad.length - 11 ..][0..8], 0, .little); // Choice history revision no longer matches.
    try std.testing.expectError(error.InvalidMusicGraph, d.stageResidentImport(bad, anchor(1), staged));
    try expectUnchanged(d, before);
    bad.* = before.*;
    bad.length = director.snapshot_capacity + 1;
    try std.testing.expectError(error.InvalidMusicGraph, d.stageResidentImport(bad, anchor(1), staged));
    try expectUnchanged(d, before);
    d.request_epoch = std.math.maxInt(u64);
    try std.testing.expectError(error.ResourceLimitExceeded, d.stageResidentImport(before, anchor(1), staged));
    try std.testing.expectEqual(std.math.maxInt(u64), d.request_epoch);
}

test "resident staging rejects later ingress selector attempts and stale target token" {
    const d = try make(1);
    defer a.destroy(d);
    try start(d);
    _ = try transition(d);
    const bytes = try snapshot(d);
    defer a.destroy(bytes);
    const staged = try a.create(director.ResidentImportStaging);
    defer a.destroy(staged);
    try d.stageResidentImport(bytes, anchor(1), staged);
    try std.testing.expectError(error.StaleAssetGeneration, staged.logical.bindTargetEntry(staged.result.intent.?, token(1, 10, 1, 2)));
    d.selectors[0].epoch += 1;
    try std.testing.expectError(error.InvalidState, d.importResident(staged, anchor(1), installed(1)));
    d.selectors[0].epoch -= 1;
    try d.stageResidentImport(bytes, anchor(1), staged);
    var log = logFor();
    try d.accept(&.{request(1, 3, 2, .{ .context_id = .{ .key = 50, .value = 2 } })}, 0, &log);
    try std.testing.expectError(error.InvalidState, d.importResident(staged, anchor(1), installed(1)));
    try std.testing.expectEqual(@as(u64, 3), d.last_request_id);
}

test "resident metadata does not change frozen V1 and V2 wire bytes" {
    const d = try make(1);
    defer a.destroy(d);
    const v1a = try a.create(director.DirectorSelectorSnapshotV1);
    defer a.destroy(v1a);
    const v1b = try a.create(director.DirectorSelectorSnapshotV1);
    defer a.destroy(v1b);
    const v2a = try a.create(director.DirectorSelectorSnapshotV2);
    defer a.destroy(v2a);
    const v2b = try a.create(director.DirectorSelectorSnapshotV2);
    defer a.destroy(v2b);
    try d.capture(v1a);
    try d.captureV2(v2a);
    d.resident_started = true;
    try d.capture(v1b);
    try d.captureV2(v2b);
    try std.testing.expectEqual(v1a.length, v1b.length);
    try std.testing.expectEqual(v2a.length, v2b.length);
    try std.testing.expectEqualSlices(u8, &v1a.payload, &v1b.payload);
    try std.testing.expectEqualSlices(u8, &v2a.payload, &v2b.payload);
}

fn selectorOffsets(bytes: *const director.DirectorResidentSnapshotV1) !struct { count: usize, history: usize } {
    var d: @import("sme-trace").codec.Decoder = .{ .bytes = bytes.payload[0..bytes.length] };
    _ = try d.get(u64);
    _ = try d.get(u16);
    _ = try d.get(u16);
    _ = try d.get(u64);
    _ = try d.get(u64);
    _ = try d.get(director.ResidentPlaybackMode);
    for (0..4) |_| _ = try d.get(u64);
    _ = try d.get(bool);
    const parameters = try d.get(u16);
    for (0..parameters) |_| {
        _ = try d.get(u64);
        _ = try d.get(i32);
    }
    const contexts = try d.get(u16);
    for (0..contexts) |_| {
        _ = try d.get(u64);
        _ = try d.get(director.logic.Value);
    }
    const state_count = try d.get(u16);
    for (0..state_count) |_| {
        _ = try d.get(u64);
        _ = try d.get(?u64);
    }
    const count = d.offset;
    _ = try d.get(u16);
    _ = try d.get(u64);
    _ = try d.get(s.SelectorKind);
    _ = try d.get(u16);
    _ = try d.get(u64);
    _ = try d.get(u64);
    _ = try d.get(u32);
    return .{ .count = count, .history = d.offset };
}

test "resident bounded counts checked bar reanchor and unsupported active smoothing fail before mutation" {
    const d = try make(1);
    defer a.destroy(d);
    try start(d);
    try d.advance(2, 2);
    const before = try snapshot(d);
    defer a.destroy(before);
    const bad = try a.create(director.DirectorResidentSnapshotV1);
    defer a.destroy(bad);
    const staged = try a.create(director.ResidentImportStaging);
    defer a.destroy(staged);
    const offsets = try selectorOffsets(before);
    bad.* = before.*;
    std.mem.writeInt(u16, bad.payload[offsets.count..][0..2], 65535, .little);
    try std.testing.expectError(error.UnsupportedCapability, d.stageResidentImport(bad, anchor(1), staged));
    try expectUnchanged(d, before);
    bad.* = before.*;
    std.mem.writeInt(u16, bad.payload[offsets.history..][0..2], 65535, .little);
    try std.testing.expectError(error.InvalidMusicGraph, d.stageResidentImport(bad, anchor(1), staged));
    try expectUnchanged(d, before);
    var low_bar = anchor(1);
    low_bar.bar = 0;
    try std.testing.expectError(error.ResourceLimitExceeded, d.stageResidentImport(before, low_bar, staged));
    try expectUnchanged(d, before);
    const moving = try a.create(director.Director);
    defer a.destroy(moving);
    var parameter_tables = tables;
    parameter_tables.parameters = &.{.{ .key = .{ .id = 40 }, .attack_frames = 100, .release_frames = 100 }};
    try moving.init(a, .{ .tables = parameter_tables, .bank_build_id = 1, .seed = 123, .initial_state = 10, .initial_segment = 100, .context = 1 });
    var log = logFor();
    try moving.accept(&.{request(1, 1, 0, .{ .set_parameter = .{ .parameter = 40, .value_q16 = 65536 } })}, 0, &log);
    bad.length = 123;
    try std.testing.expectError(error.UnsupportedCapability, moving.exportResident(bad));
    try std.testing.expectEqual(@as(u32, 123), bad.length);
    try moving.advance(100, 0);
    try moving.exportResident(bad);
}

test "resident import requires exact executed install receipt before any logical mutation" {
    const d = try make(1);
    defer a.destroy(d);
    const before = try snapshot(d);
    defer a.destroy(before);
    const staged = try a.create(director.ResidentImportStaging);
    defer a.destroy(staged);
    try d.stageResidentImport(before, anchor(1), staged);
    var receipt = installed(1);
    receipt.outcome = .cancelled;
    try std.testing.expectError(error.InvalidState, d.importResident(staged, anchor(1), receipt));
    try expectUnchanged(d, before);
    receipt = installed(1);
    receipt.effective_frame = 101;
    try std.testing.expectError(error.InvalidState, d.importResident(staged, anchor(1), receipt));
    try expectUnchanged(d, before);
    receipt = installed(1);
    receipt.token.phase_id = @enumFromInt(2);
    try std.testing.expectError(error.InvalidState, d.importResident(staged, anchor(1), receipt));
    try expectUnchanged(d, before);
    receipt = installed(1);
    receipt.token.plan_id = @enumFromInt(9);
    try std.testing.expectError(error.InvalidState, d.importResident(staged, anchor(1), receipt));
    try expectUnchanged(d, before);
    _ = try d.importResident(staged, anchor(1), installed(1));
    try std.testing.expectEqual(@as(u64, 10), d.last_request_id);
}

test "resident restore compares complete install and suffix plan epoch identities" {
    const source = try make(1);
    defer a.destroy(source);
    try start(source);
    _ = try transition(source);
    const bytes = try snapshot(source);
    defer a.destroy(bytes);
    const target = try make(7);
    defer a.destroy(target);
    const before = try snapshot(target);
    defer a.destroy(before);
    const staged = try a.create(director.ResidentImportStaging);
    defer a.destroy(staged);
    var anchored = anchor(7);
    anchored.plan_epoch = 2;
    try target.stageResidentImport(bytes, anchored, staged);
    try staged.logical.bindTargetEntry(staged.result.intent.?, token(7, 10, 5, 2));
    try std.testing.expectError(error.InvalidState, target.validateResidentImport(staged, anchored));
    try expectUnchanged(target, before);
    try target.stageResidentImport(bytes, anchored, staged);
    var suffix = token(7, 10, 5, 2);
    suffix.plan_epoch = @enumFromInt(2);
    try staged.logical.bindTargetEntry(staged.result.intent.?, suffix);
    try target.validateResidentImport(staged, anchored);
    try std.testing.expectError(error.InvalidState, target.importResident(staged, anchored, installed(7)));
    try expectUnchanged(target, before);
    var receipt = installed(7);
    receipt.token.plan_epoch = @enumFromInt(2);
    _ = try target.importResident(staged, anchored, receipt);
    try target.targetEntryReceipt(.{ .token = suffix, .outcome = .executed, .effective_frame = 100 }, 10);
    try std.testing.expectEqual(@as(u64, 2), target.selectors[0].revision);
}

test "resident pending import reserves request epoch through paused resume and target commit" {
    const source = try make(1);
    defer a.destroy(source);
    try start(source);
    const intent = try transition(source);
    const bytes = try snapshot(source);
    defer a.destroy(bytes);
    const target = try make(7);
    defer a.destroy(target);
    const staged = try a.create(director.ResidentImportStaging);
    defer a.destroy(staged);
    target.request_epoch = std.math.maxInt(u64) - 1;
    try std.testing.expectError(error.ResourceLimitExceeded, target.stageResidentImport(bytes, anchor(7), staged));
    try std.testing.expectEqual(std.math.maxInt(u64) - 1, target.request_epoch);
    try std.testing.expectEqual(@as(u64, 0), target.last_request_id);
    const old = token(1, 2, 1, 3);
    try source.bindTargetEntry(intent, old);
    var log = logFor();
    try source.accept(&.{request(1, 3, 2, .pause)}, 0, &log);
    _ = try source.suspendTargetEntry(.{ .token = old, .outcome = .cancelled, .effective_frame = 2 });
    try source.exportResident(bytes);
    try std.testing.expectError(error.ResourceLimitExceeded, target.stageResidentImport(bytes, anchor(7), staged));
    try std.testing.expectEqual(std.math.maxInt(u64) - 1, target.request_epoch);
    target.request_epoch = std.math.maxInt(u64) - 2;
    for (0..3) |dimension| {
        var exhausted = anchor(7);
        switch (dimension) {
            0 => exhausted.transport_epoch = std.math.maxInt(u64),
            1 => exhausted.plan_id = std.math.maxInt(u64),
            2 => exhausted.request_id = std.math.maxInt(u64),
            else => unreachable,
        }
        try std.testing.expectError(error.ResourceLimitExceeded, target.stageResidentImport(bytes, exhausted, staged));
        try std.testing.expectEqual(@as(u64, 0), target.last_request_id);
    }
    try target.stageResidentImport(bytes, anchor(7), staged);
    const result = try target.importResident(staged, anchor(7), installed(7));
    try std.testing.expectEqual(intent.resolved_segment, result.reservation.?.resolved_segment);
    try std.testing.expect(result.intent == null);
    try target.accept(&.{request(7, 11, 101, .@"resume")}, 10, &log);
    target.transport_epoch = 6;
    const resumed = try target.resumeTargetEntry(result.suspended.?, 11);
    const fresh = token(7, 11, 6, 2);
    try target.bindTargetEntry(resumed, fresh);
    try target.advance(102, 10);
    try target.targetEntryReceipt(.{ .token = fresh, .outcome = .executed, .effective_frame = 102 }, 10);
    try std.testing.expectEqual(std.math.maxInt(u64), target.request_epoch);
    try std.testing.expectEqual(@as(u64, 2), target.selectors[0].revision);
    try std.testing.expectEqual(@as(u32, 1), target.committed_state);
}

fn replaceReservationChoice(bytes: *director.DirectorResidentSnapshotV1, segment: u64, candidate: u32) void {
    // New resident reservation: five IDs, priority, bar, 32 eligibility bytes,
    // then candidate/epoch/revision/reset/fallback/provenance. No old wire offsets.
    std.mem.writeInt(u64, bytes.payload[bytes.length - 80 ..][0..8], segment, .little);
    std.mem.writeInt(u32, bytes.payload[bytes.length - 23 ..][0..4], candidate, .little);
}

test "resident member candidates excluded by exact saved history remain invalid" {
    inline for (.{ s.SelectorKind.sequence, s.SelectorKind.shuffle, s.SelectorKind.no_repeat, s.SelectorKind.history }) |kind| {
        var definitions = selectors;
        definitions[0].kind = kind;
        definitions[0].no_repeat_window = if (kind == .no_repeat or kind == .history) 1 else 0;
        var t = tables;
        t.selectors = &definitions;
        const d = try makeTables(t, 1);
        defer a.destroy(d);
        try start(d);
        const previous = d.committed_segment;
        _ = try transition(d);
        const before = try snapshot(d);
        defer a.destroy(before);
        const bad = try a.create(director.DirectorResidentSnapshotV1);
        defer a.destroy(bad);
        const staged = try a.create(director.ResidentImportStaging);
        defer a.destroy(staged);
        bad.* = before.*;
        replaceReservationChoice(bad, segments[previous].key.id, previous);
        try std.testing.expectError(error.InvalidMusicGraph, d.stageResidentImport(bad, anchor(1), staged));
        try expectUnchanged(d, before);
        bad.* = before.*;
        bad.payload[bad.length - 3] = 1; // Reset while ordinary eligible candidates remain.
        try std.testing.expectError(error.InvalidMusicGraph, d.stageResidentImport(bad, anchor(1), staged));
        try expectUnchanged(d, before);
    }
}

const conditional_candidates = [_]s.Candidate{ .{ .segment = 0, .authored_order = 0 }, .{ .segment = 1, .condition = 0, .authored_order = 1 }, .{ .segment = 2, .condition = 0, .authored_order = 2 } };
fn conditionalTables(definitions: []const s.Selector) s.Tables {
    var t = tables;
    t.selectors = definitions;
    t.candidates = &conditional_candidates;
    t.contexts = &.{.{ .key = .{ .id = 50 }, .kind = .boolean, .initial_integer = 0 }};
    t.logic = &.{.{ .key = .{ .id = 60 }, .instructions = .{ .count = 2 } }};
    t.instructions = &.{ .{ .op = .load_context, .reference = 0 }, .{ .op = .return_bool } };
    return t;
}

test "resident legal reset keeps original eligibility when later conditions change" {
    const d = try makeTables(conditionalTables(&selectors), 1);
    defer a.destroy(d);
    try start(d);
    const selected = try transition(d); // Only the prior sequence item can pass after reset.
    try std.testing.expectEqual(@as(u64, 100), selected.resolved_segment);
    var log = logFor();
    try d.accept(&.{request(1, 3, 2, .{ .context_boolean = .{ .key = 50, .value = true } })}, 0, &log);
    const bytes = try snapshot(d);
    defer a.destroy(bytes);
    const staged = try a.create(director.ResidentImportStaging);
    defer a.destroy(staged);
    try d.stageResidentImport(bytes, anchor(1), staged);
    try std.testing.expectEqual(selected.resolved_segment, staged.result.reservation.?.resolved_segment);
    try std.testing.expect(staged.logical.contexts[0].boolean);
    try std.testing.expectEqual(selected.selector_epoch, staged.logical.selectors[0].epoch);
    const fresh = token(1, 10, 5, 2);
    try staged.logical.bindTargetEntry(staged.result.intent.?, fresh);
    _ = try d.importResident(staged, anchor(1), installed(1));
    try d.targetEntryReceipt(.{ .token = fresh, .outcome = .executed, .effective_frame = 100 }, 10);
    try std.testing.expectEqual(@as(u16, 1), d.selectors[0].history_len);
    try std.testing.expectEqual(@as(u64, 2), d.selectors[0].revision);
}

test "resident selector fallback requires saved eligibility exhaustion" {
    var definitions = selectors;
    definitions[0].exhaustion = .fallback;
    definitions[0].fallback_segment = 2;
    const d = try makeTables(conditionalTables(&definitions), 1);
    defer a.destroy(d);
    try start(d);
    const selected = try transition(d);
    try std.testing.expectEqual(@as(u64, 102), selected.resolved_segment);
    var log = logFor();
    try d.accept(&.{request(1, 3, 2, .{ .context_boolean = .{ .key = 50, .value = true } })}, 0, &log);
    const bytes = try snapshot(d);
    defer a.destroy(bytes);
    const staged = try a.create(director.ResidentImportStaging);
    defer a.destroy(staged);
    try d.stageResidentImport(bytes, anchor(1), staged);
    try std.testing.expectEqual(@as(u64, 102), staged.result.reservation.?.resolved_segment);
    var all = tables;
    all.selectors = &definitions;
    const unexhausted = try makeTables(all, 1);
    defer a.destroy(unexhausted);
    try start(unexhausted);
    _ = try transition(unexhausted);
    const before = try snapshot(unexhausted);
    defer a.destroy(before);
    bytes.* = before.*;
    replaceReservationChoice(bytes, 102, s.none);
    bytes.payload[bytes.length - 2] = 1;
    try std.testing.expectError(error.InvalidMusicGraph, unexhausted.stageResidentImport(bytes, anchor(1), staged));
    try expectUnchanged(unexhausted, before);
}

test "resident eligibility bounds reject spare unconditional and zero weight corruption" {
    var definitions = selectors;
    definitions[0].kind = .no_repeat;
    definitions[0].no_repeat_window = 1;
    var pool = candidates;
    pool[2].weight = 0;
    var t = tables;
    t.selectors = &definitions;
    t.candidates = &pool;
    const d = try makeTables(t, 1);
    defer a.destroy(d);
    try start(d);
    _ = try transition(d);
    const before = try snapshot(d);
    defer a.destroy(before);
    const bad = try a.create(director.DirectorResidentSnapshotV1);
    defer a.destroy(bad);
    const staged = try a.create(director.ResidentImportStaging);
    defer a.destroy(staged);
    for (0..3) |mutation| {
        bad.* = before.*;
        switch (mutation) {
            0 => bad.payload[bad.length - 24] |= 0x80, // Candidate255 is outside this pool.
            1 => bad.payload[bad.length - 55] &= ~@as(u8, 1), // Unconditional candidate0 must be observed eligible.
            2 => bad.payload[bad.length - 55] |= 4, // Zero-weight candidate2 cannot be eligible.
            else => unreachable,
        }
        try std.testing.expectError(error.InvalidMusicGraph, d.stageResidentImport(bad, anchor(1), staged));
        try expectUnchanged(d, before);
    }
}

test "old codec pending playback remains usable while resident export rejects missing eligibility facts" {
    const d = try make(1);
    defer a.destroy(d);
    try start(d);
    const intent = try transition(d);
    const old = try a.create(director.DirectorSelectorSnapshotV2);
    defer a.destroy(old);
    try d.captureV2(old);
    try d.restoreV2(a, old);
    const bytes = try a.create(director.DirectorResidentSnapshotV1);
    defer a.destroy(bytes);
    bytes.length = 42;
    try std.testing.expectError(error.UnsupportedCapability, d.exportResident(bytes));
    try std.testing.expectEqual(@as(u32, 42), bytes.length);
    const fresh = token(1, 2, 1, 1);
    try d.bindTargetEntry(intent, fresh);
    try d.advance(2, 0);
    try d.targetEntryReceipt(.{ .token = fresh, .outcome = .executed, .effective_frame = 2 }, 0);
    try std.testing.expectEqual(@as(u64, 2), d.selectors[0].revision);
    try d.exportResident(bytes);
}

test "resident install phase cannot impersonate the reserved target suffix" {
    const source = try make(1);
    defer a.destroy(source);
    try start(source);
    _ = try transition(source);
    const bytes = try snapshot(source);
    defer a.destroy(bytes);
    const target = try make(7);
    defer a.destroy(target);
    const before = try snapshot(target);
    defer a.destroy(before);
    const staged = try a.create(director.ResidentImportStaging);
    defer a.destroy(staged);
    try target.stageResidentImport(bytes, anchor(7), staged);
    try staged.logical.bindTargetEntry(staged.result.intent.?, installed(7).token);
    try std.testing.expectError(error.InvalidState, target.validateResidentImport(staged, anchor(7)));
    try std.testing.expectError(error.InvalidState, target.importResident(staged, anchor(7), installed(7)));
    try expectUnchanged(target, before);
    try std.testing.expectEqual(@as(u64, 0), target.last_request_id);
    try std.testing.expectEqual(@as(u64, 0), target.selectors[0].revision);
    // A legal suffix has its own phase. The actual install receipt alone cannot
    // count that target entry, even after import has installed the saved history.
    try target.stageResidentImport(bytes, anchor(7), staged);
    const suffix = token(7, 10, 5, 2);
    try staged.logical.bindTargetEntry(staged.result.intent.?, suffix);
    _ = try target.importResident(staged, anchor(7), installed(7));
    try std.testing.expectEqual(@as(u64, 1), target.selectors[0].revision);
    try std.testing.expectError(error.InvalidState, target.targetEntryReceipt(installed(7), 10));
    try std.testing.expectEqual(@as(u64, 1), target.selectors[0].revision);
    try std.testing.expectEqual(@as(u32, 0), target.committed_state);
    try target.targetEntryReceipt(.{ .token = suffix, .outcome = .executed, .effective_frame = 100 }, 10);
    try std.testing.expectEqual(@as(u64, 2), target.selectors[0].revision);
    try std.testing.expectEqual(@as(u32, 1), target.committed_state);
}

test "resident staging exposes original saved bar independently of reanchor" {
    const source = try make(1);
    defer a.destroy(source);
    try source.advance(3, 3);
    const bytes = try snapshot(source);
    defer a.destroy(bytes);
    const target = try make(7);
    defer a.destroy(target);
    const staged = try a.create(director.ResidentImportStaging);
    defer a.destroy(staged);
    try target.stageResidentImport(bytes, anchor(7), staged);
    try std.testing.expectEqual(@as(u64, 3), staged.result.saved_bar);
    try std.testing.expectEqual(@as(u64, 10), staged.logical.current_bar);
    const result = try target.importResident(staged, anchor(7), installed(7));
    try std.testing.expectEqual(@as(u64, 3), result.saved_bar);
    try std.testing.expectEqual(@as(u64, 10), target.current_bar);
}

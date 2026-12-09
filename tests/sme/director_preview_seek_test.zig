//! Narrow same-owner audition staging, using real selection/receipt fixtures.
const std = @import("std");
const director = @import("sme-director");
const selector = @import("sme-selector");
const music = @import("music");
const s = @import("sme-bank").schema;
const trace = @import("sme-trace").schema;
const a = std.testing.allocator;
const t = std.testing;

const states = [_]s.State{
    .{ .key = .{ .id = 10 }, .selector = 0, .minimum_hold_bars = 4 },
    .{ .key = .{ .id = 11 }, .selector = 1, .cooldown_bars = 6 },
};
const segments = [_]s.Segment{ .{ .key = .{ .id = 1000 } }, .{ .key = .{ .id = 1001 } }, .{ .key = .{ .id = 1002 } } };
const selectors = [_]s.Selector{
    .{ .key = .{ .id = 20 }, .kind = .sequence, .candidates = .{ .count = 3 }, .history_capacity = 3, .exhaustion = .reset },
    .{ .key = .{ .id = 21 }, .kind = .no_repeat, .candidates = .{ .count = 3 }, .history_capacity = 3, .no_repeat_window = 2, .exhaustion = .reset },
};
const candidates = [_]s.Candidate{ .{ .segment = 0, .authored_order = 0 }, .{ .segment = 1, .authored_order = 1 }, .{ .segment = 2, .authored_order = 2 } };
const transitions = [_]s.Transition{ .{ .key = .{ .id = 30 }, .from = 0, .to = 1, .selector = 1 }, .{ .key = .{ .id = 31 }, .from = 1, .to = 0, .selector = 0 } };
const tables: s.Tables = .{
    .states = &states,
    .segments = &segments,
    .selectors = &selectors,
    .candidates = &candidates,
    .transitions = &transitions,
    .parameters = &.{.{ .key = .{ .id = 40 }, .attack_frames = 100, .release_frames = 100 }},
    .contexts = &.{.{ .key = .{ .id = 50 }, .kind = .id, .initial_id = 99 }},
};

fn make() !*director.Director {
    const d = try a.create(director.Director);
    errdefer a.destroy(d);
    try d.init(a, .{ .tables = tables, .bank_build_id = 9, .asset_generation = 3, .seed = 123, .initial_state = 10, .initial_segment = 1000, .context = 7 });
    return d;
}
fn logFor(d: *const director.Director) selector.Trace {
    return selector.Trace.disabled(.{ .kind = .selector_choice, .context = d.context, .asset_generation = d.asset_generation, .transport_epoch = d.transport_epoch });
}
fn request(id: u64, frame: u64, payload: trace.RequestPayload) trace.Input {
    return .{ .position = .{ .accepted_control_frame = frame, .control_tick = id, .input_order = id }, .payload = .{ .request = .{ .request_id = id, .producer = 1, .producer_order = id, .context = 7, .payload = payload } } };
}
fn receipt(epoch: u64, plan: u64, frame: u64) music.PhaseReceipt {
    return .{ .token = .{ .context = @enumFromInt(7), .asset_generation = @enumFromInt(3), .transport_epoch = @enumFromInt(epoch), .plan_id = @enumFromInt(plan), .plan_epoch = @enumFromInt(1), .phase_id = @enumFromInt(1) }, .outcome = .executed, .effective_frame = frame };
}
fn enter(d: *director.Director, id: u64, target: u64, frame: u64, bar: u64) !void {
    var log = logFor(d);
    try d.accept(&.{request(id, frame, .{ .set_state = .{ .state = target, .priority = 0 } })}, bar, &log);
    const intent = if (d.resident_started) (try d.resolve(frame, bar, &log)).? else (try d.resolveStart(bar, &log)).?;
    const result = receipt(d.transport_epoch, id, frame);
    try d.bindTargetEntry(intent, result.token);
    try d.targetEntryReceipt(result, bar);
}
fn playing() !*director.Director {
    const d = try make();
    errdefer a.destroy(d);
    try enter(d, 1, 10, 0, 0);
    try enter(d, 2, 11, 40, 4);
    try enter(d, 3, 10, 50, 5);
    return d;
}
fn anchor(bar: u64) director.ResidentImportAnchor {
    return .{ .request_id = 10, .position = .{ .accepted_control_frame = 50, .control_tick = 10, .input_order = 10 }, .context = 7, .asset_generation = 3, .transport_epoch = 2, .plan_id = 10, .frame = 100, .bar = bar };
}
fn copy(d: *const director.Director) !*director.Director {
    const out = try a.create(director.Director);
    out.* = d.*;
    return out;
}
fn unchanged(d: *const director.Director, before: *const director.Director) !void {
    // Inactive pending slots deliberately contain undefined choice data.
    inline for (std.meta.fields(director.Director)) |field| {
        if (comptime !std.mem.eql(u8, field.name, "pending")) {
            try t.expectEqualDeep(@field(before, field.name), @field(d, field.name));
        }
    }
    for (before.pending, d.pending) |old, current| {
        try t.expectEqual(old.active, current.active);
        if (old.active) try t.expectEqualDeep(old, current);
    }
}
fn historyPreserved(d: *const director.Director, before: *const director.Director) !void {
    try t.expectEqual(before.context, d.context);
    try t.expectEqual(before.bank_build_id, d.bank_build_id);
    try t.expectEqual(before.asset_generation, d.asset_generation);
    try t.expectEqual(before.seed, d.seed);
    try t.expectEqual(before.committed_state, d.committed_state);
    try t.expectEqual(before.committed_segment, d.committed_segment);
    try t.expectEqual(before.entered_bar, d.entered_bar);
    try t.expectEqual(before.last_commit_frame, d.last_commit_frame);
    try t.expectEqualDeep(before.last_left_bar, d.last_left_bar);
    try t.expectEqualDeep(before.selectors, d.selectors);
    try t.expectEqualDeep(before.contexts, d.contexts);
    try t.expectEqualDeep(before.parameters, d.parameters);
    try t.expectEqualDeep(before.values, d.values);
}

test "preview seek preserves same-bank logical history and advances forward dwell and cooldown" {
    const d = try playing();
    defer a.destroy(d);
    const before = try copy(d);
    defer a.destroy(before);
    const staged = try a.create(director.PreviewSeekStaging);
    defer a.destroy(staged);
    try d.stagePreviewSeek(anchor(11), staged);
    try unchanged(d, before);
    try historyPreserved(&staged.logical, before);
    try t.expectEqual(@as(u64, 11), staged.logical.current_bar);
    try t.expectEqual(before.request_epoch + 1, staged.logical.request_epoch);
    try t.expectEqual(@as(u64, 2), staged.logical.transport_epoch);
    try t.expect(staged.logical.desired == null);
    try t.expectEqual(@as(usize, 0), staged.logical.pendingCount());
    try d.validatePreviewSeek(staged);
    try d.commitPreviewSeek(staged, receipt(2, 10, 100));
    try historyPreserved(d, before);
    try t.expectEqualDeep(anchor(11).position, d.last_position.?);
    try t.expectEqual(@as(u64, 10), d.last_request_id);
    try t.expectEqual(@as(u64, 10), d.last_bound_plan_id);
    // Real later selection now satisfies hold (11-5 >= 4) and cooldown
    // (11-5 >= 6). Neither historical timestamp was age-reanchored to 11.
    try enter(d, 11, 11, 101, 11);
    try t.expectEqual(@as(u32, 1), d.committed_state);
    try t.expectEqual(@as(u64, 11), d.entered_bar);
}

test "backward physical audition retains provided logical anchor and does not grant cooldown" {
    const d = try playing();
    defer a.destroy(d);
    const before = try copy(d);
    defer a.destroy(before);
    const staged = try a.create(director.PreviewSeekStaging);
    defer a.destroy(staged);
    // Runtime may seek to physical frame zero; Director receives only the
    // monotonic install frame and max(old logical bar, new physical bar).
    try d.stagePreviewSeek(anchor(5), staged);
    try d.commitPreviewSeek(staged, receipt(2, 10, 100));
    try historyPreserved(d, before);
    try t.expectEqual(@as(u64, 5), d.current_bar);
    var log = logFor(d);
    try d.accept(&.{request(11, 101, .{ .set_state = .{ .state = 11, .priority = 0 } })}, 5, &log);
    try t.expect((try d.resolve(101, 5, &log)) == null);
    // Hold alone is now satisfied, but the original cooldown is still active.
    try t.expect((try d.resolve(140, 9, &log)) == null);
    try t.expect((try d.resolve(160, 11, &log)) != null);
}

test "preview seek rejects every mismatched or cancelled receipt atomically and commits once" {
    const d = try playing();
    defer a.destroy(d);
    const before = try copy(d);
    defer a.destroy(before);
    const staged = try a.create(director.PreviewSeekStaging);
    defer a.destroy(staged);
    try d.stagePreviewSeek(anchor(11), staged);
    for (0..8) |i| {
        var wrong = receipt(2, 10, 100);
        switch (i) {
            0 => wrong.outcome = .cancelled,
            1 => wrong.effective_frame += 1,
            2 => wrong.token.context = @enumFromInt(8),
            3 => wrong.token.asset_generation = @enumFromInt(4),
            4 => wrong.token.transport_epoch = @enumFromInt(3),
            5 => wrong.token.plan_id = @enumFromInt(11),
            6 => wrong.token.plan_epoch = @enumFromInt(2),
            7 => wrong.token.phase_id = @enumFromInt(2),
            else => unreachable,
        }
        try t.expectError(error.InvalidState, d.commitPreviewSeek(staged, wrong));
        try unchanged(d, before);
        try t.expect(staged.prepared);
    }
    try d.commitPreviewSeek(staged, receipt(2, 10, 100));
    const installed = try copy(d);
    defer a.destroy(installed);
    try t.expectError(error.InvalidState, d.commitPreviewSeek(staged, receipt(2, 10, 100)));
    try unchanged(d, installed);
}

test "preview seek requires the exact owner and frozen live and staged identities" {
    const d = try playing();
    defer a.destroy(d);
    const before = try copy(d);
    defer a.destroy(before);
    const other = try copy(d);
    defer a.destroy(other);
    const staged = try a.create(director.PreviewSeekStaging);
    defer a.destroy(staged);
    try d.stagePreviewSeek(anchor(11), staged);
    try t.expectError(error.InvalidState, other.validatePreviewSeek(staged));
    try t.expectError(error.InvalidState, other.commitPreviewSeek(staged, receipt(2, 10, 100)));
    try unchanged(other, before);
    for (0..11) |i| {
        d.* = before.*;
        try d.stagePreviewSeek(anchor(11), staged);
        switch (i) {
            0 => d.contexts[0] = .{ .id = 100 },
            1 => d.selectors[0].epoch += 1,
            2 => d.last_left_bar[1] = 4,
            3 => d.seed += 1,
            4 => d.bank_build_id += 1,
            5 => d.last_request_id += 1,
            6 => d.last_bound_plan_id += 1,
            7 => try d.advance(51, 5),
            8 => try d.advance(50, 6),
            9 => d.parameters[0].start_frame += 1,
            10 => d.values[0] += 1,
            else => unreachable,
        }
        const changed = try copy(d);
        defer a.destroy(changed);
        try t.expectError(error.InvalidState, d.validatePreviewSeek(staged));
        try t.expectError(error.InvalidState, d.commitPreviewSeek(staged, receipt(2, 10, 100)));
        try unchanged(d, changed);
    }
    d.* = before.*;
    for (0..5) |i| {
        try d.stagePreviewSeek(anchor(11), staged);
        switch (i) {
            0 => staged.logical.contexts[0] = .{ .id = 100 },
            1 => staged.logical.current_bar += 1,
            2 => staged.logical.last_request_id += 1,
            3 => staged.anchor.request_id += 1,
            4 => staged.anchor.position.input_order += 1,
            else => unreachable,
        }
        try t.expectError(error.InvalidState, d.commitPreviewSeek(staged, receipt(2, 10, 100)));
        try unchanged(d, before);
    }
}

test "preview seek stable guard rejects ready desired pending paused resumed and suspended owners" {
    const staged = try a.create(director.PreviewSeekStaging);
    defer a.destroy(staged);
    const ready = try make();
    defer a.destroy(ready);
    try t.expectError(error.UnsupportedCapability, ready.stagePreviewSeek(anchor(11), staged));
    for (0..5) |i| {
        const d = try playing();
        defer a.destroy(d);
        var log = logFor(d);
        if (i <= 1 or i == 4) {
            try d.accept(&.{request(4, 60, .{ .set_state = .{ .state = 11, .priority = 0 } })}, 11, &log);
            if (i != 0) {
                const intent = (try d.resolve(60, 11, &log)).?;
                try d.bindTargetEntry(intent, receipt(1, 4, 60).token);
            }
        }
        if (i >= 2) {
            try d.accept(&.{request(5, 61, .pause)}, 11, &log);
            if (i == 3) try d.accept(&.{request(6, 62, .@"resume")}, 11, &log);
            if (i == 4) {
                var cancelled = receipt(1, 4, 61);
                cancelled.outcome = .cancelled;
                _ = try d.suspendTargetEntry(cancelled);
                try t.expectEqual(@as(usize, 0), d.pendingCount());
            }
        }
        const before = try copy(d);
        defer a.destroy(before);
        try t.expectError(error.UnsupportedCapability, d.stagePreviewSeek(anchor(11), staged));
        try unchanged(d, before);
        try t.expect(!staged.prepared);
    }
}

test "preview seek rejects active smoothing including rounded early target" {
    const d = try playing();
    defer a.destroy(d);
    const staged = try a.create(director.PreviewSeekStaging);
    defer a.destroy(staged);
    var log = logFor(d);
    // A one-unit ramp rounds to its target well before all 100 frames elapse.
    try d.accept(&.{request(4, 50, .{ .set_parameter = .{ .parameter = 40, .value_q16 = 1 } })}, 5, &log);
    try t.expectError(error.UnsupportedCapability, d.stagePreviewSeek(anchor(11), staged));
    try d.advance(101, 5);
    try t.expectEqual(d.parameters[0].target, d.parameters[0].value);
    var install = anchor(11);
    install.frame = 200;
    try t.expectError(error.UnsupportedCapability, d.stagePreviewSeek(install, staged));
    try d.advance(150, 5);
    try d.stagePreviewSeek(install, staged);
    try d.commitPreviewSeek(staged, receipt(2, 10, 200));
}

test "preview seek anchor preflight rejects stale identities backwards time and exhausted epochs" {
    const d = try playing();
    defer a.destroy(d);
    const before = try copy(d);
    defer a.destroy(before);
    const staged = try a.create(director.PreviewSeekStaging);
    defer a.destroy(staged);
    for (0..12) |i| {
        var wrong = anchor(11);
        const expected: anyerror = switch (i) {
            0, 1 => error.StaleAssetGeneration,
            2, 3 => error.InvalidState,
            else => error.InvalidOrder,
        };
        switch (i) {
            0 => wrong.context += 1,
            1 => wrong.asset_generation += 1,
            2 => wrong.transport_epoch += 1,
            3 => wrong.plan_epoch += 1,
            4 => wrong.request_id = d.last_request_id,
            5 => wrong.plan_id = d.last_bound_plan_id,
            6 => wrong.frame = d.current_frame - 1,
            7 => wrong.bar = d.current_bar - 1,
            8 => wrong.position.accepted_control_frame = wrong.frame + 1,
            9 => wrong.position.accepted_control_frame = d.last_position.?.accepted_control_frame - 1,
            10 => wrong.position.control_tick = d.last_position.?.control_tick - 1,
            11 => wrong.position = d.last_position.?,
            else => unreachable,
        }
        try t.expectError(expected, d.stagePreviewSeek(wrong, staged));
        try unchanged(d, before);
        try t.expect(!staged.prepared);
    }
    d.request_epoch = std.math.maxInt(u64);
    try t.expectError(error.ResourceLimitExceeded, d.stagePreviewSeek(anchor(11), staged));
    d.* = before.*;
    d.transport_epoch = std.math.maxInt(u64);
    try t.expectError(error.ResourceLimitExceeded, d.stagePreviewSeek(anchor(11), staged));
}

test "preview seek overflow clears reused staging so its original owner cannot commit" {
    const d = try playing();
    defer a.destroy(d);
    const before = try copy(d);
    defer a.destroy(before);
    const exhausted = try copy(d);
    defer a.destroy(exhausted);
    exhausted.transport_epoch = std.math.maxInt(u64);
    const exhausted_before = try copy(exhausted);
    defer a.destroy(exhausted_before);
    const staged = try a.create(director.PreviewSeekStaging);
    defer a.destroy(staged);
    try d.stagePreviewSeek(anchor(11), staged);
    try t.expect(staged.prepared);
    try t.expectError(error.ResourceLimitExceeded, exhausted.stagePreviewSeek(anchor(11), staged));
    try t.expect(!staged.prepared);
    try t.expectError(error.InvalidState, d.commitPreviewSeek(staged, receipt(2, 10, 100)));
    try unchanged(d, before);
    try unchanged(exhausted, exhausted_before);
}

test "delayed preview receipt installs exact anchor before explicit new-clock advancement" {
    const d = try playing();
    defer a.destroy(d);
    const before = try copy(d);
    defer a.destroy(before);
    const staged = try a.create(director.PreviewSeekStaging);
    defer a.destroy(staged);
    try d.stagePreviewSeek(anchor(5), staged);
    // Acknowledgement can arrive on a later Control tick. The owner freezes
    // this Director rather than advancing it using the old transport clock.
    try d.validatePreviewSeek(staged);
    try d.validatePreviewSeek(staged);
    try unchanged(d, before);
    try d.commitPreviewSeek(staged, receipt(2, 10, 100));
    try t.expectEqual(@as(u64, 100), d.current_frame);
    try t.expectEqual(@as(u64, 5), d.current_bar);
    try historyPreserved(d, before);
    // Runtime computes this later logical bar from the newly installed clock.
    try d.advance(160, 6);
    try historyPreserved(d, before);
    var next = anchor(6);
    next.request_id = 11;
    next.plan_id = 11;
    next.position = .{ .accepted_control_frame = 160, .control_tick = 11, .input_order = 11 };
    next.transport_epoch = 3;
    next.frame = 170;
    try d.stagePreviewSeek(next, staged);
    try d.commitPreviewSeek(staged, receipt(3, 11, 170));
    try t.expectEqual(@as(u64, 6), d.current_bar);
    try historyPreserved(d, before);
}

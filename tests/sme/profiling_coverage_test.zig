const std = @import("std");
const p = @import("bugu_audio").music.StressProfilingV1;
const c = @import("sme-profiling-coverage");
const coverage = @import("sme-stress-coverage");
const f = @import("sme-runtime-v1-fixture");
const identity: c.ResetIdentity = .{ .immutable_profile_run = 77 };
// SYNTHETIC inputs below exercise validator mechanics, never measured evidence.
fn sample(scope: p.Scope, operation: p.Operation, sequence: u64) p.Sample {
    return .{ .run_id = 77, .scope = scope, .operation = operation, .sequence = sequence, .nanos = 10, .frame_count = 0 };
}
fn seeded() !c.ProfilingLedger {
    var ledger = try c.ProfilingLedger.init(identity);
    try ledger.ingest(sample(.render, .render, 0));
    try ledger.ingest(sample(.control, .integrated_tick, 0));
    try ledger.ingest(sample(.planner, .planner_start, 0));
    return ledger;
}
fn readings() [3]p.Reading {
    return @splat(.{ .run_id = 77, .status = .valid, .samples = 1, .total_nanos = 10, .max_nanos = 10, .lost = 0, .pending = 0 });
}
test "synthetic scope totals include shutdown while operation buckets stay separate" {
    var ledger = try seeded();
    var shutdown = sample(.render, .shutdown_render, 1);
    shutdown.nanos = 20;
    try ledger.ingest(shutdown);
    var final = readings();
    final[0].samples = 2;
    final[0].total_nanos = 30;
    final[0].max_nanos = 20;
    const prefix = try ledger.sealQuiescentPrefix(identity, final, .producers_quiescent);
    try std.testing.expectEqual(@as(u64, 2), prefix.scopes[0].count);
    try std.testing.expectEqual(@as(u64, 10), prefix.operations[@intFromEnum(p.Operation.render)].total_nanos);
    try std.testing.expectEqual(@as(u64, 20), prefix.operations[@intFromEnum(p.Operation.shutdown_render)].total_nanos);
    try std.testing.expect(!prefix.operations[@intFromEnum(p.Operation.live_tick)].observed());
    try std.testing.expectError(error.SealedLedger, ledger.ingest(sample(.render, .render, 2)));
    try std.testing.expect(ledger.invalid);
}
test "synthetic gaps duplicates foreign runs scope and duration corrupt permanently" {
    for (0..6) |kind| {
        var ledger = try seeded();
        var bad = sample(.render, .render, 1);
        switch (kind) {
            0 => bad.sequence = 2,
            1 => bad.sequence = 0,
            2 => bad.run_id = 78,
            3 => bad.operation = .planner_pcm,
            4 => bad.nanos = 0,
            5 => {
                bad.scope = .control;
                bad.operation = .live_tick;
                bad.frame_count = 1;
            },
            else => unreachable,
        }
        if (ledger.ingest(bad)) |_| return error.ExpectedRejection else |_| {}
        try std.testing.expect(ledger.invalid);
        try std.testing.expectError(error.InvalidLedger, ledger.ingest(sample(.render, .render, 1)));
        try std.testing.expectError(error.InvalidLedger, ledger.sealQuiescentPrefix(identity, readings(), .producers_quiescent));
    }
}
test "synthetic totals or operation overflow never partially commits" {
    for (0..3) |kind| {
        var ledger = try c.ProfilingLedger.init(identity);
        var next = sample(.render, .render, 0);
        switch (kind) {
            0 => {
                ledger.scopes[0].count = std.math.maxInt(u64);
                next.sequence = std.math.maxInt(u64);
            },
            1 => ledger.scopes[0].total_nanos = std.math.maxInt(u64),
            2 => ledger.operations[0].total_nanos = std.math.maxInt(u64),
            else => unreachable,
        }
        const before = ledger.scopes;
        try std.testing.expectError(error.ArithmeticOverflow, ledger.ingest(next));
        try std.testing.expectEqualDeep(before, ledger.scopes);
        try std.testing.expect(ledger.invalid);
    }
}
test "synthetic final reading checks every run status loss pending and aggregate" {
    for (0..9) |kind| {
        var ledger = try seeded();
        var final = readings();
        switch (kind) {
            0 => final[2].run_id = 78,
            1 => final[0].status = .disabled,
            2 => final[1].status = .unsupported,
            3 => final[2].status = .invalid,
            4 => final[0].lost = 1,
            5 => final[1].pending = 1,
            6 => final[0].samples = 2,
            7 => final[1].total_nanos = 11,
            8 => final[2].max_nanos = 11,
            else => unreachable,
        }
        if (coverage.requireDurationPrefix(identity, &ledger, final, .producers_quiescent)) |_| return error.ExpectedRejection else |_| {}
        try std.testing.expect(ledger.invalid);
        try std.testing.expectError(error.InvalidLedger, ledger.sealQuiescentPrefix(identity, readings(), .producers_quiescent));
    }
}
test "synthetic identity kinds and active boundary cannot become a valid prefix" {
    try std.testing.expectError(error.WrongResetKind, c.ProfilingLedger.init(.{ .counter_epoch = 77 }));
    try std.testing.expectError(error.InvalidRun, c.ProfilingLedger.init(.{ .immutable_profile_run = 0 }));
    var ledger = try seeded();
    try std.testing.expectError(error.WrongResetKind, ledger.sealQuiescentPrefix(.{ .counter_epoch = 77 }, readings(), .producers_quiescent));
    var active = try seeded();
    try std.testing.expectError(error.ActiveProducers, active.sealQuiescentPrefix(identity, readings(), .active));
    var empty = try c.ProfilingLedger.init(identity);
    try std.testing.expectError(error.AggregateMismatch, empty.sealQuiescentPrefix(identity, readings(), .producers_quiescent));
    var sealed = try seeded();
    _ = try sealed.sealQuiescentPrefix(identity, readings(), .producers_quiescent);
    try std.testing.expectError(error.SealedLedger, sealed.sealQuiescentPrefix(identity, readings(), .producers_quiescent));
}
fn realPrefix(enabled: bool, clock_failure: bool) !void {
    const run = try f.Run.create(.{ .control_driver = .integrated });
    defer run.finish() catch unreachable;
    if (enabled) try run.owner.configureProfilingStartupV1(.{ .enabled = true, .run_id = 77 });
    // Explicit test-only fault injection, NOT fabricated duration evidence.
    if (clock_failure) {
        run.owner.profiling_control.test_clock = .{ .fail = true };
        run.owner.profiling_planner.test_clock = .{ .fail = true };
        run.renderer.profiling.test_clock = .{ .fail = true };
    }
    try run.load();
    _ = try run.start();
    while (try run.owner.pollReceiptV1()) |_| {}
    const pcm = try run.render(256);
    defer std.testing.allocator.free(pcm);
    try run.pump();
    // This fixture has no background Worker or registered device callbacks;
    // all producer calls above are synchronous and now returned. No producer
    // runs during final drain/seal. finish AFTER this check starts a new suffix
    // (including shutdown), explicitly outside the certified prefix.
    var ledger = try c.ProfilingLedger.init(identity);
    var output: [7]p.Sample = undefined;
    var copied: usize = 0;
    while (true) {
        const drain = try run.owner.drainProfilingV1(&output);
        for (output[0..drain.written]) |actual| try ledger.ingest(actual);
        copied += drain.written;
        try std.testing.expect(copied <= 3 * p.capacity);
        if (drain.written != 0) continue;
        const final = [3]p.Reading{ drain.render, drain.control, drain.planner };
        if (!enabled) {
            try std.testing.expectEqual(@as(usize, 0), copied);
            try std.testing.expectEqual(p.Status.disabled, drain.render.status);
            // Disabled owners run_id=0 is not this run's measurement identity.
            try std.testing.expectError(error.ForeignRun, coverage.requireDurationPrefix(identity, &ledger, final, .producers_quiescent));
        } else if (clock_failure) {
            try std.testing.expectEqual(@as(usize, 0), copied);
            if (drain.render.status == .unsupported) return error.SkipZigTest;
            try std.testing.expectError(error.InvalidMeasurement, coverage.requireDurationPrefix(identity, &ledger, final, .producers_quiescent));
        } else {
            if (drain.render.status == .unsupported) return error.SkipZigTest;
            const prefix = try coverage.requireDurationPrefix(identity, &ledger, final, .producers_quiescent);
            try std.testing.expect(prefix.render.measured.observed());
            try std.testing.expect(prefix.control.measured.observed());
            try std.testing.expect(prefix.planner.measured.observed());
            try std.testing.expectEqual(drain.render.samples, prefix.scope_frontiers[0]);
            try std.testing.expectEqual(drain.control.total_nanos, prefix.control.measured.total_nanos);
            try std.testing.expectEqual(drain.planner.max_nanos, prefix.planner.measured.max_nanos);
            try std.testing.expectEqual(.quiescent_prefix, prefix.range);
            try std.testing.expectEqual(.nanoseconds, prefix.unit);
            try std.testing.expect(prefix.operations[@intFromEnum(p.Operation.render)].observed());
            try std.testing.expect(prefix.operations[@intFromEnum(p.Operation.integrated_tick)].observed());
            try std.testing.expect(prefix.operations[@intFromEnum(p.Operation.planner_start)].observed());
        }
        break;
    }
}
test "actual public runtime samples reconcile a drained quiescent prefix" {
    try realPrefix(true, false);
}
test "actual default-off and injected clock failure produce no valid coverage" {
    try realPrefix(false, false);
    try realPrefix(true, true);
}
test "test-clock collector actual ring loss remains invalid after draining" {
    // Collector mechanism test only: scripted clock, not production timings.
    const owner = try std.testing.allocator.create(p.Owner);
    defer std.testing.allocator.destroy(owner);
    owner.initTest(.render, .{});
    for (0..p.capacity + 1) |_| owner.end(owner.begin(.render, 256));
    const test_identity: c.ResetIdentity = .{ .immutable_profile_run = 7 };
    var ledger = try c.ProfilingLedger.init(test_identity);
    var output: [17]p.Sample = undefined;
    while (true) {
        const count = owner.drainOwned(&output);
        for (output[0..count]) |actual| try ledger.ingest(actual);
        if (count == 0) break;
    }
    const final = owner.readOwned();
    try std.testing.expectEqual(@as(u64, 1), final.lost);
    try std.testing.expectEqual(@as(u64, 0), final.pending);
    try std.testing.expectError(error.InvalidMeasurement, coverage.requireDurationPrefix(test_identity, &ledger, .{ final, final, final }, .producers_quiescent));
    try std.testing.expect(ledger.invalid);
}

test "synthetic shutdown-only render cannot substitute normal duration coverage" {
    var ledger = try c.ProfilingLedger.init(identity);
    try ledger.ingest(sample(.render, .shutdown_render, 0));
    try ledger.ingest(sample(.control, .integrated_tick, 0));
    try ledger.ingest(sample(.planner, .planner_start, 0));
    try std.testing.expectError(error.MissingDurationSamples, coverage.requireDurationPrefix(identity, &ledger, readings(), .producers_quiescent));
    try std.testing.expect(ledger.invalid);
}
test "duration bridge rejects counter identity and foreign expected immutable run" {
    var ledger = try seeded();
    try std.testing.expectError(error.WrongResetKind, coverage.requireDurationPrefix(.{ .counter_epoch = 77 }, &ledger, readings(), .producers_quiescent));
    var foreign = try seeded();
    try std.testing.expectError(error.ForeignRun, coverage.requireDurationPrefix(.{ .immutable_profile_run = 78 }, &foreign, readings(), .producers_quiescent));
}

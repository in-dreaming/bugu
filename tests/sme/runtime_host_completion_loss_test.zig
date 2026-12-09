//! Actual guarded Control readings and real host-record saturation. No Render
//! queue injection, private counter edits, capacity change or physical device.
const std = @import("std");
const f = @import("sme-runtime-v1-fixture");
const rt = f.audio.runtime;
const coverage = @import("sme-completion-coverage");
const t = std.testing;
const a = t.allocator;

fn checkReport(report: coverage.Report, count: u64) !void {
    try t.expectEqual(count, report.dropped_records);
    try t.expect(!report.exhausted and report.first_invalid_reason == null);
    try t.expect(report.verdict == if (count == 0) coverage.Verdict.no_observed_host_loss else coverage.Verdict.observed_host_loss);
    try t.expect(report.overall_release == .not_qualified);
    try t.expect(report.replay_qualification == .not_established);
}

// Same actual shutdown sequence as the existing resident fixture, but keep the
// Control allocation alive for the final guarded loss reading after teardown.
fn finishOwner(run: *f.Run, destroyed: *bool) !void {
    try run.owner.shutdown();
    for (0..10) |_| try run.pump();
    const output = try run.render(512);
    a.free(output);
    for (0..2) |_| try run.pump();
    const report = try run.owner.destroyQuiescent();
    destroyed.* = true; // no later failure may retry a freed MusicRuntime
    try t.expectEqual(@as(u64, 0), report.sample_leases);
    try t.expectEqual(@as(u64, 0), report.live_instances);
}
fn cleanupOwner(run: *f.Run, destroyed: *bool) void {
    if (!destroyed.*) finishOwner(run, destroyed) catch |err| {
        std.debug.print("host completion fixture cleanup: {s}\n", .{@errorName(err)});
        if (!destroyed.*) return; // retain all still-live backing storage
    };
    a.destroy(run.renderer);
    a.destroy(run.control);
    a.destroy(run);
}
fn cleanupControl(control: *rt.ControlRuntime, destroyed: bool) void {
    if (!destroyed) control.destroy() catch |err| {
        std.debug.print("host completion Control cleanup retained: {s}\n", .{@errorName(err)});
        return;
    };
    a.destroy(control);
}

test "real integrated music Control tick rejects recursive completion loss read without changing collector" {
    const run = try f.Run.create(.{ .kind = .offline, .control_driver = .integrated });
    var owner_destroyed = false;
    defer cleanupOwner(run, &owner_destroyed);
    try run.load();
    _ = try run.start();
    var collector = coverage.Collector.init(run.control, 21);
    const initial = try collector.capture(run.control);
    try t.expectEqual(@as(u64, 0), initial.reading.dropped_records);
    try t.expect(!initial.reading.exhausted);
    try checkReport(initial.report, 0);
    try t.expectEqual(@as(u64, 1), initial.report.capture_count);
    const Probe = struct {
        control: *rt.ControlRuntime,
        collector: *coverage.Collector,
        calls: usize = 0,
        failure: ?anyerror = null,
        fn call(raw: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.calls += 1;
            self.check() catch |err| {
                self.failure = err;
            };
        }
        fn check(self: *@This()) !void {
            const before = self.collector.report();
            // Actual withMusicTick owns control_active here; no test writes it.
            try t.expectError(error.ConcurrentControl, self.control.readHostCompletionLossV1());
            try t.expectError(error.ConcurrentControl, self.collector.capture(self.control));
            try t.expectEqualDeep(before, self.collector.report());
        }
    };
    var probe: Probe = .{ .control = run.control, .collector = &collector };
    run.control.test_before_collection_hook = .{ .context = &probe, .call = Probe.call };
    // Declared after cleanup defer: clear plain borrowed hook BEFORE any unwind
    // attempts actual shutdown ticks, including failure in the tested pump.
    defer run.control.test_before_collection_hook = null;
    try run.pump();
    run.control.test_before_collection_hook = null;
    try t.expectEqual(@as(usize, 1), probe.calls);
    try t.expect(probe.failure == null);
    try t.expectEqualDeep(initial.report, collector.report());
    const after = try collector.capture(run.control);
    try t.expectEqualDeep(initial.reading, after.reading);
    try checkReport(after.report, 0);
    try t.expectEqual(@as(u64, 2), after.report.capture_count);
    try finishOwner(run, &owner_destroyed);
    // Music owner/Control resources are torn down, but allocation still valid.
    // This is the final real source read, never a read through freed storage.
    const final = try collector.capture(run.control);
    try t.expectEqual(@as(u64, 0), final.reading.dropped_records);
    try t.expect(!final.reading.exhausted);
    try checkReport(final.report, 0);
    try t.expectEqual(@as(u64, 3), final.report.capture_count);
}

test "real public host completion saturation reports exactly four sticky lost records through cleanup" {
    const control = try rt.ControlRuntime.create(a);
    var destroyed = false;
    defer cleanupControl(control, destroyed);
    const expected = try a.alloc(rt.InstanceHandle, rt.max_instances + 4);
    defer a.free(expected);
    var collector = coverage.Collector.init(control, 22);
    const zero = try collector.capture(control);
    try t.expectEqual(@as(u64, 0), zero.reading.dropped_records);
    try checkReport(zero.report, 0);
    // Original TASK-025 public workload, unchanged. Stop a real reserved
    // instance; actual lifecycle return precedes this bounded host notification.
    for (expected) |*instance| {
        instance.* = try control.reserveInstance();
        try control.submitStop(.{ .instance = instance.*, .fade_frames = 1 });
        _ = try control.controlTick(rt.max_control_drain);
    }
    try t.expectEqual(@as(u32, 0), control.telemetry().live_instances);
    try t.expectEqual(@as(u64, 4), control.telemetry().completion_overflow);
    const overflow = try collector.capture(control);
    try t.expectEqual(@as(u64, 4), overflow.reading.dropped_records);
    try t.expect(!overflow.reading.exhausted);
    try checkReport(overflow.report, 4);
    var count: usize = 0;
    while (control.pollCompletion()) |completion| {
        try t.expect(count < rt.max_instances);
        try t.expectEqualDeep(expected[count], completion.instance);
        try t.expectEqual(rt.CompletionReason.stopped, completion.reason);
        count += 1;
    }
    try t.expectEqual(@as(usize, rt.max_instances), count);
    try t.expect(control.pollCompletion() == null);
    const polled = try collector.capture(control);
    try t.expectEqualDeep(overflow.reading, polled.reading);
    try checkReport(polled.report, 4);
    try control.destroy();
    destroyed = true;
    const final = try collector.capture(control);
    try t.expectEqualDeep(overflow.reading, final.reading);
    try checkReport(final.report, 4);
    try t.expectEqual(@as(u64, 4), final.report.capture_count);
    // This reports dropped HOST observations, not audio execution loss or
    // Render enqueue retries. Deferred free occurs only after the final read.
}

test "successful destroy discards an unread host record without inventing enqueue failure" {
    const control = try rt.ControlRuntime.create(a);
    var destroyed = false;
    defer cleanupControl(control, destroyed);
    var collector = coverage.Collector.init(control, 23);
    const instance = try control.reserveInstance();
    try control.submitStop(.{ .instance = instance, .fade_frames = 1 });
    _ = try control.controlTick(rt.max_control_drain);
    // Single-thread, host-quiescent atomic queue-position reads, no writes.
    // The ring count helper is private to runtime.zig. Do not poll the one
    // actual retained record: this test must exercise destroy's discard path.
    try t.expectEqual(@as(usize, 1), (control.reported_completions.write_position.load(.acquire) -% control.reported_completions.read_position.load(.acquire)));
    try t.expectEqual(@as(u32, 0), control.telemetry().live_instances);
    const unread = try collector.capture(control);
    try t.expectEqual(@as(u64, 0), unread.reading.dropped_records);
    try checkReport(unread.report, 0);
    try control.destroy();
    destroyed = true;
    try t.expectEqual(@as(usize, 0), (control.reported_completions.write_position.load(.acquire) -% control.reported_completions.read_position.load(.acquire)));
    const discarded = try collector.capture(control);
    try t.expectEqualDeep(unread.reading, discarded.reading);
    try checkReport(discarded.report, 0);
    try t.expectEqual(@as(u64, 2), discarded.report.capture_count);
    // Zero says ONLY no recorded failed host enqueue, not all completions
    // delivered. The unread record above was deliberately discarded by destroy.
}

test "completion coverage rejects a distinct actual Control without touching source or ledger" {
    const first = try rt.ControlRuntime.create(a);
    var first_destroyed = false;
    defer cleanupControl(first, first_destroyed);
    const second = try rt.ControlRuntime.create(a);
    var second_destroyed = false;
    defer cleanupControl(second, second_destroyed);
    var collector = coverage.Collector.init(first, 24);
    const initial = try collector.capture(first);
    try checkReport(initial.report, 0);
    const other_before = try second.readHostCompletionLossV1();
    try t.expectEqual(@as(u64, 0), other_before.dropped_records);
    try t.expect(!other_before.exhausted);
    try t.expectError(error.ForeignControl, collector.capture(second));
    try t.expectEqualDeep(initial.report, collector.report());
    try t.expectEqualDeep(other_before, try second.readHostCompletionLossV1());
    try first.destroy();
    first_destroyed = true;
    try second.destroy();
    second_destroyed = true;
    const final = try collector.capture(first);
    try checkReport(final.report, 0);
    try t.expectEqual(@as(u64, 2), final.report.capture_count);
    try t.expectEqualDeep(other_before, try second.readHostCompletionLossV1());
}

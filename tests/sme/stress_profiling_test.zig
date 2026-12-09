//! Candidate focused coverage: pure collector failures plus real public runtime
//! opt-in/no-opt-in PCM and receipts. No physical device or endurance claim.
const std = @import("std");
const audio = @import("bugu_audio");
const p = audio.music.StressProfilingV1;
const f = @import("sme-runtime-v1-fixture");
const a = std.testing.allocator;
fn owner() !*p.Owner {
    const value = try a.create(p.Owner);
    value.initDisabledInPlace();
    return value;
}
test "profiling default-off never reads clock and reports unsupported, not zero evidence" {
    const value = try owner();
    defer a.destroy(value);
    value.test_clock = .{ .fail = true };
    try std.testing.expect(value.begin(.render, 256) == null);
    value.end(null);
    try std.testing.expect(!value.invalid.load(.acquire));
    try std.testing.expectEqual(p.Status.disabled, value.readOwned().status);
    try std.testing.expectError(error.UnsupportedProducer, value.readOwned().requireValid());
}
test "profiling distinct scope records elapsed without inferred device deadline" {
    const value = try owner();
    defer a.destroy(value);
    value.initTest(.planner, .{});
    value.end(value.begin(.planner_pcm, 0));
    var out: [1]p.Sample = undefined;
    try std.testing.expectEqual(@as(usize, 1), value.drainOwned(&out));
    try std.testing.expectEqual(p.Operation.planner_pcm, out[0].operation);
    try std.testing.expectEqual(@as(u64, 10), out[0].nanos);
    try value.readOwned().requireValid();
    try std.testing.expect(value.readOwned().clock_resolution_ns == null);
}
test "profiling ring overflow and arithmetic saturation are sticky invalid" {
    const value = try owner();
    defer a.destroy(value);
    value.initTest(.render, .{});
    for (0..p.capacity + 1) |_| value.end(value.begin(.render, 256));
    try std.testing.expectEqual(@as(u64, 1), value.readOwned().lost);
    try std.testing.expectError(error.InvalidMeasurement, value.readOwned().requireValid());
    var out: [1]p.Sample = undefined;
    _ = value.drainOwned(&out);
    value.end(value.begin(.render, 256));
    try std.testing.expectError(error.InvalidMeasurement, value.readOwned().requireValid());
    value.initTest(.control, .{});
    value.total.store(std.math.maxInt(u64), .monotonic);
    value.end(value.begin(.integrated_tick, 0));
    try std.testing.expectEqual(std.math.maxInt(u64), value.readOwned().total_nanos);
    try std.testing.expectError(error.InvalidMeasurement, value.readOwned().requireValid());
}
test "profiling clock failure equal or reversed time never returns semantic errors" {
    const value = try owner();
    defer a.destroy(value);
    value.initTest(.render, .{ .fail = true });
    try std.testing.expect(value.begin(.render, 1) == null);
    try std.testing.expect(value.invalid.load(.acquire));
    value.initTest(.render, .{ .step = 0 });
    value.end(value.begin(.render, 1));
    try std.testing.expect(value.invalid.load(.acquire));
    value.initTest(.render, .{});
    const start = value.begin(.render, 1);
    value.test_clock.?.next = 1;
    value.end(start);
    try std.testing.expect(value.invalid.load(.acquire));
    value.initTest(.render, .{});
    const ending = value.begin(.render, 1);
    value.test_clock.?.fail = true;
    value.end(ending);
    try std.testing.expect(value.invalid.load(.acquire));
}
test "profiling startup rejects active callbacks and reconfiguration without half mutation" {
    const run = try f.Run.create(.{ .control_driver = .integrated });
    defer run.finish() catch unreachable;
    try std.testing.expectError(error.InvalidArgument, run.owner.configureProfilingStartupV1(.{ .enabled = true }));
    try run.renderer.registerDeviceCallbacks();
    try std.testing.expectError(error.DrainPending, run.owner.configureProfilingStartupV1(.{ .enabled = true, .run_id = 1 }));
    try std.testing.expect(!run.owner.profiling_control.configured and !run.owner.profiling_planner.configured and !run.renderer.profiling.configured);
    run.renderer.unregisterDeviceCallbacksQuiescent();
    try run.owner.configureProfilingStartupV1(.{ .enabled = true, .run_id = 1 });
    try std.testing.expectError(error.InvalidState, run.owner.configureProfilingStartupV1(.{ .enabled = true, .run_id = 2 }));
    try std.testing.expectEqual(@as(u64, 1), run.owner.profiling_control.run_id);
    try std.testing.expectEqual(3 * @sizeOf(p.Owner) + @sizeOf(u8), run.owner.profilingStorageBytesV1());
}
fn realRun(enabled: bool, failed_clock: bool) ![]f32 {
    const run = try f.Run.create(.{ .control_driver = .integrated });
    defer run.finish() catch unreachable;
    if (enabled) try run.owner.configureProfilingStartupV1(.{ .enabled = true, .run_id = 22 });
    if (failed_clock) {
        run.owner.profiling_control.test_clock = .{ .fail = true };
        run.owner.profiling_planner.test_clock = .{ .fail = true };
        run.renderer.profiling.test_clock = .{ .fail = true };
    }
    try run.load();
    try std.testing.expectError(error.InvalidState, run.owner.configureProfilingStartupV1(.{ .enabled = true, .run_id = 23 }));
    const request = try run.start();
    var accepted: usize = 0;
    var executed: usize = 0;
    while (try run.owner.pollReceiptV1()) |receipt| {
        try std.testing.expectEqualDeep(request, receipt.ticket);
        if (receipt.event == .accepted) accepted += 1 else {
            try std.testing.expect(receipt.event.terminal == .executed);
            executed += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, 1), accepted);
    try std.testing.expectEqual(@as(usize, 1), executed);
    try std.testing.expectEqual(.playing, (try run.owner.snapshotV1()).state);
    // Cross an authored bar with a genuine state request. This reaches the
    // real solver plan and verifyPcm sites, not only the initial planStart.
    const transition = try run.owner.submitV1(run.bank.?, .{ .set_state = .{ .state = f.source.state_active } });
    try run.pump();
    const blocks = 24;
    const pcm = try a.alloc(f32, blocks * 256 * 2);
    errdefer a.free(pcm);
    for (0..blocks) |block| {
        const actual = try run.render(256);
        defer a.free(actual);
        @memcpy(pcm[block * 512 ..][0..512], actual);
        for (actual) |value| try std.testing.expect(std.math.isFinite(value));
        try run.pump();
    }
    var transition_accepted: usize = 0;
    var transition_executed: usize = 0;
    while (try run.owner.pollReceiptV1()) |receipt| {
        try std.testing.expectEqualDeep(transition, receipt.ticket);
        if (receipt.event == .accepted) transition_accepted += 1 else {
            try std.testing.expect(receipt.event.terminal == .executed);
            transition_executed += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, 1), transition_accepted);
    try std.testing.expectEqual(@as(usize, 1), transition_executed);
    try std.testing.expectEqual(f.source.state_active, (try run.owner.snapshotV1()).committed_state);
    var sample: [1]p.Sample = undefined;
    var seen = [_]bool{false} ** 3;
    var planner_operations = [_]bool{false} ** 3;
    var count: usize = 0;
    while (true) {
        const read = try run.owner.drainProfilingV1(&sample);
        if (read.written == 0) {
            if (enabled and !failed_clock) {
                if (read.render.status == .unsupported) return error.SkipZigTest;
                try read.render.requireValid();
                try read.control.requireValid();
                try read.planner.requireValid();
                try std.testing.expect(seen[0] and seen[1] and seen[2]);
                try std.testing.expect(planner_operations[0] and planner_operations[1] and planner_operations[2]);
            }
            if (enabled and failed_clock) try std.testing.expectEqual(p.Status.invalid, read.render.status);
            break;
        }
        seen[@intFromEnum(sample[0].scope)] = true;
        switch (sample[0].operation) {
            .planner_start => planner_operations[0] = true,
            .planner_transition => planner_operations[1] = true,
            .planner_pcm => planner_operations[2] = true,
            else => {},
        }
        count += 1;
        try std.testing.expect(count <= 3 * p.capacity);
    }
    return pcm;
}
test "actual public runtime profiling on/off and clock failure preserve PCM and receipts" {
    const baseline = try realRun(false, false);
    defer a.free(baseline);
    const observed = try realRun(true, false);
    defer a.free(observed);
    const failed = try realRun(true, true);
    defer a.free(failed);
    try std.testing.expectEqualSlices(u8, std.mem.sliceAsBytes(baseline), std.mem.sliceAsBytes(observed));
    try std.testing.expectEqualSlices(u8, std.mem.sliceAsBytes(baseline), std.mem.sliceAsBytes(failed));
}

test "profiling unsupported and failed initialization remain distinct" {
    const value = try owner();
    defer a.destroy(value);
    value.configureOwned(.{ .enabled = true, .run_id = 1 }, .render, null, false);
    try std.testing.expectEqual(p.Status.unsupported, value.readOwned().status);
    value.initDisabledInPlace();
    value.configureOwned(.{ .enabled = true, .run_id = 1 }, .render, null, true);
    try std.testing.expectEqual(p.Status.invalid, value.readOwned().status);
}
test "shutdown render category remains distinct from nominal render" {
    const value = try owner();
    defer a.destroy(value);
    value.initTest(.render, .{});
    value.end(value.begin(.render, 256));
    value.end(value.begin(.shutdown_render, 256));
    var out: [2]p.Sample = undefined;
    try std.testing.expectEqual(@as(usize, 2), value.drainOwned(&out));
    try std.testing.expectEqual(p.Operation.render, out[0].operation);
    try std.testing.expectEqual(p.Operation.shutdown_render, out[1].operation);
}

test "profiling mismatched immutable binding rejects before consuming real samples" {
    const run = try f.Run.create(.{ .control_driver = .integrated });
    defer run.finish() catch unreachable;
    try run.owner.configureProfilingStartupV1(.{ .enabled = true, .run_id = 31 });
    try run.load();
    _ = try run.start();
    while (try run.owner.pollReceiptV1()) |_| {}
    var output: [1]p.Sample = undefined;
    const render_tail = run.renderer.profiling.tail.load(.acquire);
    const control_tail = run.owner.profiling_control.tail.load(.acquire);
    const planner_tail = run.owner.profiling_planner.tail.load(.acquire);
    // Deliberately corrupt only binding metadata to exercise the new fail-closed
    // check. This is not claimed to be a reachable ordinary destroy/recreate path,
    // and does not inject elapsed samples or audio/solver results.
    run.renderer.profiling.run_id = 32;
    try std.testing.expectError(error.InvalidState, run.owner.drainProfilingV1(&output));
    run.renderer.profiling.run_id = 31;
    run.renderer.profiling.configured = false;
    try std.testing.expectError(error.InvalidState, run.owner.drainProfilingV1(&output));
    run.renderer.profiling.configured = true;
    run.renderer.profiling.enabled = false;
    try std.testing.expectError(error.InvalidState, run.owner.drainProfilingV1(&output));
    run.renderer.profiling.enabled = true;
    run.renderer.profiling.scope = .planner;
    try std.testing.expectError(error.InvalidState, run.owner.drainProfilingV1(&output));
    run.renderer.profiling.scope = .render;
    try std.testing.expectEqual(render_tail, run.renderer.profiling.tail.load(.acquire));
    try std.testing.expectEqual(control_tail, run.owner.profiling_control.tail.load(.acquire));
    try std.testing.expectEqual(planner_tail, run.owner.profiling_planner.tail.load(.acquire));
    const valid = try run.owner.drainProfilingV1(&output);
    if (valid.render.status != .unsupported) try std.testing.expectEqual(@as(usize, 1), valid.written);
}

//! Actual late Worker completion ownership after host-quiescent Control teardown.
const std = @import("std");
const f = @import("sme-runtime-provider-drain-fixture");
const t = f.t;
const a = f.a;

fn startStreaming(host: *f.Host, provider: *f.Provider, bytes: []const u8) !void {
    const load = try host.owner.loadBankWithSources(bytes, provider.api());
    try host.completeLoad(load);
    const start = try host.owner.start(host.bank_ref.?, f.base.state_calm);
    var phase: ?f.Terminal = null;
    for (0..80) |_| {
        for (0..4) |_| _ = try host.owner.workerOneV1();
        try host.pump();
        phase = try host.terminal(start);
        if (phase != null) break;
        try host.advance(64);
    }
    try t.expect(phase != null and phase.? == .executed);
    try t.expect(provider.reads > 0);
    const begin = try host.begin(901);
    const sfx = try host.sfx();
    for (0..4) |_| _ = try host.owner.workerOneV1();
    try host.pump();
    const pcm = try host.render(600);
    defer a.free(pcm);
    try t.expect(f.peak(pcm) > 0);
    try host.expectSfx(sfx);
    try t.expect((try host.owner.duckLifetimeV1(begin)).begin_phase != null);
}

test "public policy streaming shutdown accepts a real late cancelled job after Control detach" {
    var built = try f.build(.{ .streaming = true });
    defer built.deinit();
    const host = try f.Host.create();
    var provider = try f.Provider.init(host, built.bytes);
    defer {
        host.dispose();
        provider.deinit();
    }
    try startStreaming(host, &provider, built.bytes);
    try host.owner.shutdown();
    try host.pump();
    _ = try host.owner.workerOneV1();
    try host.advance(64);
    try host.pump();
    try t.expectError(error.DrainPending, host.owner.destroyQuiescent());
    try t.expect(host.owner.control_torn_down);
    const generation = host.owner.generation.?;
    const service = generation.service.?;
    try t.expect(!service.runtime_attached);
    try t.expectEqual(@as(u32, 0), provider.closes);
    const frame = host.renderer.renderFrame();
    const calls = host.renderer.callObservation().sequence;
    var pending: usize = 0;
    var late: [4]struct { index: u16, handle: f.rt.streaming.Handle, id: u64 } = undefined;
    for (service.slots) |*slot| if (slot.occupied) {
        try t.expect(slot.cancel.load(.acquire));
        try t.expectEqual(@as(u32, 0), slot.pcm_ring.references.load(.acquire));
        try t.expectEqual(@as(u32, 0), slot.visibility_refs);
        if (slot.pending_job) |index| {
            try t.expect(pending < late.len);
            const job = &service.jobs[index];
            late[pending] = .{ .index = index, .handle = job.handle, .id = job.descriptor.job };
            pending += 1;
        }
    };
    try t.expect(pending > 0);
    // Worker acknowledges cancellation itself; neither a close nor a Control
    // teardown is sufficient to clear the real pending-job owner.
    const reads_before_ack = provider.reads;
    for (0..pending) |_| try t.expect(try host.owner.workerOneV1());
    try t.expectEqual(reads_before_ack, provider.reads);
    for (late[0..pending]) |entry| {
        const job = &service.jobs[entry.index];
        try t.expectEqual(entry.handle, job.handle);
        try t.expectEqual(entry.id, job.descriptor.job);
        try t.expectEqual(.completed, job.state.load(.acquire));
        try t.expectEqual(@as(?u16, entry.index), service.slots[entry.handle.index].pending_job);
    }
    var completed: usize = 0;
    for (service.jobs) |*job| if (job.state.load(.acquire) == .completed) {
        completed += 1;
    };
    try t.expectEqual(pending, completed);
    const inputs_before = host.owner.replayInputs().len;
    const accepted_before = service.accepted_count;
    const cancelled_before = service.stale_completions;
    const order_before = host.owner.input_order;
    try t.expectError(error.DrainPending, host.owner.destroyQuiescent());
    try t.expectEqual(@as(u64, completed), service.accepted_count - accepted_before);
    try t.expectEqual(@as(u64, completed), service.stale_completions - cancelled_before);
    // Destruction is a real Control-owner operation outside TickV1. It accepts
    // the actual completions but must not pretend they belonged to a prior tick.
    try t.expectEqual(inputs_before, host.owner.replayInputs().len);
    try t.expect(host.owner.incomplete);
    try t.expect(!host.owner.recordingHeader().complete);
    try t.expectEqual(frame, host.owner.control_frame);
    try t.expect(host.owner.input_order > order_before);
    std.debug.print("detached retirement: actual_frame={d} retained_jobs={d} accepted_cancelled={d} new_render_calls=0 capture_complete=false\n", .{ frame, pending, service.accepted_count - accepted_before });
    try t.expectEqual(@as(u32, 0), generation.windowCount());
    for (service.jobs) |*job| try t.expectEqual(.free, job.state.load(.acquire));
    try t.expectEqual(@as(u32, 0), provider.closes);
    // A genuine provider close failure keeps every successful/failed token's
    // exact ownership. The next Worker retry, not Control, performs the close.
    provider.fail_close_once = true;
    try t.expectError(error.SourceCloseFailed, host.owner.workerOneV1());
    try t.expectEqual(@as(u32, 0), provider.closes);
    try t.expectError(error.DrainPending, host.owner.destroyQuiescent());
    for (0..4) |_| try t.expect(try host.owner.workerOneV1());
    try t.expectEqual(@as(u32, 4), provider.closes);
    try t.expectEqual(@as(u32, 5), provider.close_attempts);
    try t.expectEqual(frame, host.renderer.renderFrame());
    try t.expectEqual(calls, host.renderer.callObservation().sequence);
    const report = try host.owner.destroyQuiescent();
    host.live = false;
    try t.expectEqual(@as(u64, 0), report.sample_leases);
    try t.expectEqual(@as(u64, 0), report.live_instances);
    for (provider.open_slots) |open| try t.expect(!open);
}

test "public streaming policy original shutdown driver closes each provider exactly once" {
    var built = try f.build(.{ .streaming = true });
    defer built.deinit();
    const host = try f.Host.create();
    var provider = try f.Provider.init(host, built.bytes);
    defer {
        host.dispose();
        provider.deinit();
    }
    try startStreaming(host, &provider, built.bytes);
    try host.finish();
    try t.expectEqual(@as(u32, 4), provider.opens);
    try t.expectEqual(provider.opens, provider.closes);
    try t.expectEqual(provider.closes, provider.close_attempts);
}

//! Legacy API compatibility witness on an isolated, callback-free offline rig.
//! The live-null race matrix is in author_live_owner_test.zig. This fixture's
//! explicit render advances real PCM/frontier state; it never patches counters.
const std = @import("std");
const f = @import("sme-stream-reload-fixture");
const source_provider = @import("sme-author-preview-v1").source;
const t = std.testing;
const a = t.allocator;

const LegacyFrameCut = struct {
    renderer: *f.runtime.audio.RuntimeRenderer,
    reached: bool = false,
    fn hook(raw: *anyopaque, stage: f.music.MusicRuntime.TickStage) void {
        const self: *LegacyFrameCut = @ptrCast(@alignCast(raw));
        if (stage != .before_stream_supply or self.reached) return;
        self.reached = true;
        var output: [64]f32 = undefined;
        self.renderer.render(&output, 32, 2);
    }
};

test "legacy control tick still rejects the original ticket on a real supply frame mismatch" {
    const source = try std.mem.replaceOwned(u8, a, f.authored_source, "max_chunk_bytes=262144", "max_chunk_bytes=65536");
    defer a.free(source);
    const bytes = try f.buildSource(.a, source, null);
    defer a.free(bytes);
    const rig = try authoringRig(bytes);
    defer rig.finish() catch @panic("legacy fixture retained actual custody");
    var cut: LegacyFrameCut = .{ .renderer = rig.run.renderer };
    rig.run.owner.test_tick_hook = .{ .context = &cut, .call = LegacyFrameCut.hook };
    defer rig.run.owner.test_tick_hook = null;
    const original = try rig.run.owner.start(rig.run.bank.?, f.state);
    try t.expectError(error.InvalidState, rig.run.owner.controlTickV1(f.rt.max_control_drain));
    try t.expect(cut.reached);
    var terminals: usize = 0;
    while (try rig.run.owner.pollReceiptV1()) |receipt| {
        try t.expectEqualDeep(original, receipt.ticket);
        if (receipt.event != .terminal) continue;
        terminals += 1;
        try t.expect(receipt.event.terminal == .rejected);
        try t.expectEqual(.invalid_state, receipt.event.terminal.rejected);
    }
    try t.expectEqual(@as(usize, 1), terminals);
    try t.expect(rig.run.owner.active_group == null);
    const before = rig.run.control.stream_control_tick;
    try t.expectError(error.InvalidMode, rig.run.owner.controlTickLiveV1(f.rt.max_control_drain));
    try t.expectEqual(before, rig.run.control.stream_control_tick);
}

test "live API rejects unsupported queued requests and refuses interleaved legacy ticks" {
    const source = try std.mem.replaceOwned(u8, a, f.authored_source, "max_chunk_bytes=262144", "max_chunk_bytes=65536");
    defer a.free(source);
    const bytes = try f.buildSource(.a, source, null);
    defer a.free(bytes);
    const rig = try authoringRig(bytes);
    defer rig.finish() catch @panic("live gate fixture retained actual custody");
    _ = try rig.run.owner.controlTickLiveV1(f.rt.max_control_drain);
    const original = try rig.run.owner.submitV1(rig.run.bank.?, .pause);
    _ = try rig.run.owner.controlTickLiveV1(f.rt.max_control_drain);
    var terminals: usize = 0;
    while (try rig.run.owner.pollReceiptV1()) |receipt| {
        try t.expectEqualDeep(original, receipt.ticket);
        if (receipt.event != .terminal) continue;
        terminals += 1;
        try t.expect(receipt.event.terminal == .rejected);
        try t.expectEqual(.unsupported_capability, receipt.event.terminal.rejected);
    }
    try t.expectEqual(@as(usize, 1), terminals);
    try t.expectEqual(.ready, rig.run.owner.state);
    try t.expect(rig.run.owner.active_group == null);
    _ = try rig.run.owner.controlTickV1(f.rt.max_control_drain);
    const before = rig.run.control.stream_control_tick;
    try t.expectError(error.InvalidMode, rig.run.owner.controlTickLiveV1(f.rt.max_control_drain));
    try t.expectEqual(before, rig.run.control.stream_control_tick);
}

const AuthoringRig = struct {
    rig: *f.Rig,
    run: *f.runtime.Run,
    provider: *source_provider.Provider,
    fn workers(self: *AuthoringRig) !void {
        try self.rig.workers();
    }
    fn finishChronology(self: *AuthoringRig) !void {
        try self.rig.finishChronology();
        try self.provider.destroy();
        a.destroy(self);
    }
    fn finish(self: *AuthoringRig) !void {
        try self.rig.finish();
        try self.provider.destroy();
        a.destroy(self);
    }
};
fn authoringRig(bytes: []const u8) !*AuthoringRig {
    // The initial-bank-only live profile uses the same real V1 source provider
    // as the author owner; the reusable reload fixture's V2 load is not valid.
    const provider = try source_provider.Provider.create(a, bytes, .{});
    errdefer provider.destroy() catch @panic("source provider retained custody");
    const rig = try f.Rig.createWithConfig(.{ .kind = .authoring, .control_driver = .integrated, .quantum_frames = 256 });
    errdefer rig.finish() catch @panic("authoring fixture retained actual custody");
    try rig.enableWorkerThread();
    try loadAuthoringRig(rig, provider, bytes);
    const result = try a.create(AuthoringRig);
    result.* = .{ .rig = rig, .run = rig.run, .provider = provider };
    return result;
}
/// Allocate every fallible fixture carrier/backend before the real native
/// owner. After createV1 succeeds, only infallible assignments remain. The
/// provider stays with the caller on error; success returns the existing
/// AuthoringRig carrier, with no load, registration, thread or collector span.
/// R7 journals these pre-registration calls in Host-owned packets. It must not
/// begin/reset capture_order lanes before the existing pristine registration.
fn unstartedControlledAuthoringRig(provider: *source_provider.Provider, owner_allocator: std.mem.Allocator) !*AuthoringRig {
    const result = try a.create(AuthoringRig);
    errdefer a.destroy(result);
    const rig = try a.create(f.Rig);
    errdefer a.destroy(rig);
    const run = try a.create(f.runtime.Run);
    errdefer a.destroy(run);
    const control = try f.runtime.audio.ControlRuntime.create(a);
    errdefer a.destroy(control);
    const renderer = try a.create(f.runtime.audio.RuntimeRenderer);
    errdefer a.destroy(renderer);
    renderer.* = f.runtime.audio.RuntimeRenderer.init(control, 48000);
    const config: f.music.MusicRuntimeConfigV1 = .{ .kind = .authoring, .control_driver = .integrated, .quantum_frames = 256 };
    const backend = try f.runtime.audio.RuntimeOfflineBackend.init(renderer, config.quantum_frames, 2);
    const owner = try f.music.MusicRuntime.createV1(owner_allocator, control, renderer, config);
    // No try, callback, allocator or assertion is permitted after this actual
    // owner return before its custody is published in the returned carrier.
    run.* = .{ .control = control, .renderer = renderer, .owner = owner, .backend = backend };
    rig.* = .{ .run = run };
    result.* = .{ .rig = rig, .run = run, .provider = provider };
    return result;
}
fn authoringRigWithGate(bytes: []const u8) !*AuthoringRig {
    const provider = try source_provider.Provider.create(a, bytes, .{});
    errdefer provider.destroy() catch @panic("unstarted Gate provider retained custody");
    const result = try unstartedControlledAuthoringRig(provider, a);
    errdefer a.destroy(result);
    const rig = result.rig;
    errdefer rig.finish() catch @panic("unstarted Gate fixture retained custody");
    // Register the real session/Gate on the actual new owner before the first
    // load, rather than manufacturing an attachment history after publication.
    try rig.enableGateWorker();
    // A running never-loaded owner has no staged Service boundary. Unexpected
    // constructor failure retains pinned storage; no ordinary free/unwind.
    loadAuthoringRig(rig, provider, bytes) catch @panic("Gate authoring load failed; actual Worker custody retained");
    return result;
}
fn loadAuthoringRig(rig: *f.Rig, provider: *source_provider.Provider, bytes: []const u8) !void {
    const ticket = try rig.run.owner.loadBankWithSources(bytes, provider.provider());
    for (0..128) |_| {
        _ = try rig.workerOne();
        switch (try rig.run.owner.pollLoad(ticket)) {
            .pending => {},
            .failed => return error.LoadFailed,
            .ready => |ready| {
                rig.run.bank = ready.bank;
                try rig.run.owner.acknowledgeLoad(ticket);
                return;
            },
        }
    }
    return error.LoadDidNotFinish;
}

fn buildStreamBank() ![]u8 {
    const source = try std.mem.replaceOwned(u8, a, f.authored_source, "max_chunk_bytes=262144", "max_chunk_bytes=65536");
    defer a.free(source);
    return f.buildSource(.a, source, null);
}

test "live deferral never hides a later real snapshot publication failure" {
    const bytes = try buildStreamBank();
    defer a.free(bytes);
    const rig = try authoringRig(bytes);
    defer rig.finish() catch @panic("snapshot failure fixture retained actual custody");
    _ = try rig.run.owner.controlTickLiveV1(f.rt.max_control_drain);
    const first = rig.run.control.acquireSnapshot();
    var first_held = true;
    defer if (first_held) first.release();
    _ = try rig.run.owner.controlTickLiveV1(f.rt.max_control_drain);
    const second = rig.run.control.acquireSnapshot();
    var second_held = true;
    defer if (second_held) second.release();
    _ = try rig.run.owner.controlTickLiveV1(f.rt.max_control_drain);
    var cut: LegacyFrameCut = .{ .renderer = rig.run.renderer };
    rig.run.owner.test_tick_hook = .{ .context = &cut, .call = LegacyFrameCut.hook };
    defer rig.run.owner.test_tick_hook = null;
    const original = try rig.run.owner.start(rig.run.bank.?, f.state);
    try t.expectError(error.SnapshotBusy, rig.run.owner.controlTickLiveV1(f.rt.max_control_drain));
    try t.expect(cut.reached);
    try t.expect(rig.run.owner.preparing != null);
    try t.expectEqual(original.request_id, rig.run.owner.preparing.?.intent.request_id);
    while (try rig.run.owner.pollReceiptV1()) |receipt| {
        try t.expectEqualDeep(original, receipt.ticket);
        try t.expect(receipt.event != .terminal);
    }
    first.release();
    first_held = false;
    second.release();
    second_held = false;
    rig.run.owner.test_tick_hook = null;
    var executed = false;
    for (0..256) |_| {
        _ = try rig.run.owner.controlTickLiveV1(f.rt.max_control_drain);
        try rig.workers();
        const pcm = try rig.run.render(256);
        a.free(pcm);
        _ = try rig.run.owner.controlTickLiveV1(f.rt.max_control_drain);
        while (try rig.run.owner.pollReceiptV1()) |receipt| {
            try t.expectEqualDeep(original, receipt.ticket);
            if (receipt.event != .terminal) continue;
            try t.expect(!executed);
            try t.expect(receipt.event.terminal == .executed);
            executed = true;
        }
        if (executed) break;
    }
    try t.expect(executed);
}

test "isolated corrupted ring counters remain fatal in all supply APIs" {
    // Deliberate white-box corruption of a separate callback-free Service.
    // This is only an invariant rejection test, never legitimate audio evidence.
    const bytes = try buildStreamBank();
    defer a.free(bytes);
    const rig = try authoringRig(bytes);
    defer rig.finish() catch @panic("ring invariant fixture retained actual custody");
    const service = try f.rt.streaming.Service.create(a, f.rt.streaming.release_profile);
    defer service.destroy() catch @panic("isolated service retained custody");
    try service.attachRuntime();
    defer service.detachRuntimeQuiescent() catch unreachable;
    const handle = try service.open(try rig.run.owner.generation.?.streamAsset(0), .{
        .generation = 1,
        .transport_epoch = 1,
        .group = 1,
        .layer = 1,
        .deadline_frame = 0,
    });
    defer service.close(handle) catch unreachable;
    const ring = try service.ringFor(handle);
    for (0..2) |case| {
        const next_job = service.next_job;
        const free_jobs = service.free_job_count;
        const pending_job = service.slots[handle.index].pending_job;
        ring.control_consumed.store(if (case == 0) 1 else 0, .release);
        ring.produced.store(if (case == 0) 0 else @as(u64, ring.capacity_frames) + 1, .release);
        const legacy = service.prefetch(handle, 0);
        const live_result = service.prefetchLiveV1(handle, 0);
        const active_result = service.prefetchActiveLiveV1(handle, 0);
        // Restore the untouched actual balance before any fallible assertion.
        ring.control_consumed.store(0, .release);
        ring.produced.store(0, .release);
        try t.expectError(error.InvalidState, legacy);
        try t.expectError(error.InvalidState, live_result);
        try t.expectError(error.InvalidState, active_result);
        try t.expectEqual(next_job, service.next_job);
        try t.expectEqual(free_jobs, service.free_job_count);
        try t.expectEqual(pending_job, service.slots[handle.index].pending_job);
        for (service.jobs) |*job| try t.expectEqual(.free, job.state.load(.acquire));
    }
}

const StopCut = struct {
    renderer: *f.runtime.audio.RuntimeRenderer,
    before: bool,
    visits: usize = 0,
    fn hook(raw: *anyopaque, stage: f.music.MusicRuntime.TickStage) void {
        const self: *StopCut = @ptrCast(@alignCast(raw));
        const target: f.music.MusicRuntime.TickStage = if (self.before) .before_operation_schedule_prepare else .after_operation_schedule_prepare;
        if (stage != target) return;
        self.visits += 1;
        if (!self.before or self.visits != 1) return;
        var output: [512]f32 = undefined;
        self.renderer.render(&output, 256, 2);
    }
};
fn driveLiveTicket(rig: *AuthoringRig, ticket: f.music.MusicRequestTicketV1) !void {
    var terminal = false;
    for (0..256) |_| {
        _ = try rig.run.owner.controlTickLiveV1(f.rt.max_control_drain);
        try rig.workers();
        const pcm = try rig.run.render(256);
        a.free(pcm);
        _ = try rig.run.owner.controlTickLiveV1(f.rt.max_control_drain);
        while (try rig.run.owner.pollReceiptV1()) |receipt| {
            try t.expectEqualDeep(ticket, receipt.ticket);
            if (receipt.event != .terminal) continue;
            try t.expect(!terminal);
            try t.expect(receipt.event.terminal == .executed);
            terminal = true;
        }
        if (terminal) return;
    }
    return error.TicketDidNotExecute;
}

test "legacy Stop preparation keeps LateCommand and original-ticket rejection" {
    const bytes = try buildStreamBank();
    defer a.free(bytes);
    const rig = try authoringRig(bytes);
    defer rig.finish() catch @panic("legacy Stop fixture retained custody");
    try rig.rig.start();
    const pending_before = rig.run.owner.generation.?.pending_plan_leases;
    var cut: StopCut = .{ .renderer = rig.run.renderer, .before = true };
    rig.run.owner.test_tick_hook = .{ .context = &cut, .call = StopCut.hook };
    defer rig.run.owner.test_tick_hook = null;
    const ticket = try rig.run.owner.submitV1(rig.run.bank.?, .{ .stop = .emergency_ramp });
    try t.expectError(error.LateCommand, rig.run.owner.controlTickV1(f.rt.max_control_drain));
    try t.expectEqual(@as(usize, 1), cut.visits);
    try t.expectEqual(pending_before, rig.run.owner.generation.?.pending_plan_leases);
    var terminals: usize = 0;
    while (try rig.run.owner.pollReceiptV1()) |receipt| {
        try t.expectEqualDeep(ticket, receipt.ticket);
        if (receipt.event != .terminal) continue;
        terminals += 1;
        try t.expect(receipt.event.terminal == .rejected);
        // Preserve the existing public failure mapping for LateCommand.
        try t.expectEqual(.invalid_bank, receipt.event.terminal.rejected);
    }
    try t.expectEqual(@as(usize, 1), terminals);
}

test "live Stop successful preparation followed by SnapshotBusy never reschedules the request" {
    const bytes = try buildStreamBank();
    defer a.free(bytes);
    const rig = try authoringRig(bytes);
    defer rig.finish() catch @panic("late publication fixture retained custody");
    const start = try rig.run.owner.start(rig.run.bank.?, f.state);
    try driveLiveTicket(rig, start);
    _ = try rig.run.owner.controlTickLiveV1(f.rt.max_control_drain);
    const first = rig.run.control.acquireSnapshot();
    var first_held = true;
    defer if (first_held) first.release();
    _ = try rig.run.owner.controlTickLiveV1(f.rt.max_control_drain);
    const second = rig.run.control.acquireSnapshot();
    var second_held = true;
    defer if (second_held) second.release();
    _ = try rig.run.owner.controlTickLiveV1(f.rt.max_control_drain);
    var cut: StopCut = .{ .renderer = rig.run.renderer, .before = false };
    rig.run.owner.test_tick_hook = .{ .context = &cut, .call = StopCut.hook };
    defer rig.run.owner.test_tick_hook = null;
    const ticket = try rig.run.owner.submitV1(rig.run.bank.?, .{ .stop = .emergency_ramp });
    try t.expectError(error.SnapshotBusy, rig.run.owner.controlTickLiveV1(f.rt.max_control_drain));
    try t.expectEqual(@as(usize, 1), cut.visits);
    try t.expect(rig.run.owner.pending != null and rig.run.owner.action == null);
    try t.expectEqual(.stop, rig.run.owner.pending.?.operation);
    try t.expectEqualDeep(ticket, rig.run.owner.pending.?.request_ticket.?);
    first.release();
    first_held = false;
    second.release();
    second_held = false;
    try driveLiveTicket(rig, ticket);
    try t.expectEqual(@as(usize, 1), cut.visits);
}

const LegacyWorkerClaim = struct {
    rig: *AuthoringRig,
    fired: bool = false,
    failure: ?anyerror = null,
    scans: std.atomic.Value(u64) = .init(0),
    fn checkpoint(raw: *anyopaque, point: f.rt.streaming.stream.OfflineCheckpoint) void {
        const self: *LegacyWorkerClaim = @ptrCast(@alignCast(raw));
        if (point.site == .worker_scan) _ = self.scans.fetchAdd(1, .monotonic);
        if (point.site != .stream_close_claim or point.edge != .after or point.value != 0 or self.fired) return;
        self.fired = true;
        _ = self.rig.rig.workerOne() catch |err| {
            self.failure = err;
            return;
        };
    }
    fn clock(_: *anyopaque, _: f.rt.streaming.stream.WorkerClockStage, _: u64) f.rt.streaming.stream.OfflineClockSample {
        return .{ .value = 0, .available = false };
    }
};

test "ordinary registered runtime Worker retains WorkerBusy failure latch under actual Control close claim" {
    const bytes = try buildStreamBank();
    defer a.free(bytes);
    const rig = try authoringRig(bytes);
    defer rig.finish() catch @panic("legacy Worker claim fixture retained actual custody");
    try rig.rig.start();
    const service = rig.run.owner.owned_streaming.?;
    const generation = rig.run.owner.generation.?;
    const handle = for (generation.windows) |entry| {
        if (entry) |window| break window.binding.handle;
    } else return error.MissingLiveWindow;
    var probe: LegacyWorkerClaim = .{ .rig = rig };
    service.offline_causal_replay = .{ .context = &probe, .checkpoint = LegacyWorkerClaim.checkpoint, .clock = LegacyWorkerClaim.clock };
    const result = service.close(handle);
    service.offline_causal_replay = null;
    try t.expectError(error.DrainPending, result);
    try t.expect(probe.fired);
    try t.expectEqual(@as(anyerror, error.WorkerBusy), probe.failure.?);
    try t.expectEqual(@as(u64, 0), probe.scans.load(.acquire));
    try t.expect(rig.run.owner.worker_failure.load(.acquire) != 0);
    // No clearing of the failure latch. Real subsequent Worker/shutdown drains
    // run under the original contract and preserve the failure observation.
}

const RecordingWorkerScan = struct {
    scans: std.atomic.Value(u64) = .init(0),
    fn checkpoint(raw: *anyopaque, point: f.rt.streaming.stream.OfflineCheckpoint) void {
        const self: *RecordingWorkerScan = @ptrCast(@alignCast(raw));
        if (point.site == .worker_scan) _ = self.scans.fetchAdd(1, .monotonic);
    }
    fn clock(_: *anyopaque, _: f.rt.streaming.stream.WorkerClockStage, _: u64) f.rt.streaming.stream.OfflineClockSample {
        return .{ .value = 0, .available = false };
    }
};

test "live Worker rejects legally begun serial recording on the same registered Worker before Service scan" {
    const bytes = try buildStreamBank();
    defer a.free(bytes);
    const rig = try authoringRig(bytes);
    defer rig.finish() catch @panic("recording Worker guard fixture retained actual custody");
    const owner = rig.run.owner;
    const service = owner.owned_streaming.?;
    const worker_thread = owner.worker_thread.?;
    try owner.beginRecordingV1(.stream_serial_v1);
    const before_job = service.next_job;
    const before_inputs = owner.replayInputs().len;
    var scan: RecordingWorkerScan = .{};
    service.offline_causal_replay = .{ .context = &scan, .checkpoint = RecordingWorkerScan.checkpoint, .clock = RecordingWorkerScan.clock };
    const result = rig.rig.workerOneLive();
    service.offline_causal_replay = null;
    try t.expectError(error.InvalidMode, result);
    try t.expectEqual(worker_thread, owner.worker_thread.?);
    try t.expectEqual(@as(u64, 0), scan.scans.load(.acquire));
    try t.expectEqual(before_job, service.next_job);
    try t.expectEqual(before_inputs, owner.replayInputs().len);
    try owner.endRecordingV1();
}

const LegacyColdPlayLate = struct {
    renderer: *f.runtime.audio.RuntimeRenderer,
    reached: bool = false,
    fn hook(raw: *anyopaque, stage: f.music.MusicRuntime.TickStage) void {
        const self: *LegacyColdPlayLate = @ptrCast(@alignCast(raw));
        if (stage != .before_schedule_prepare or self.reached) return;
        self.reached = true;
        var output: [4096]f32 = undefined;
        self.renderer.render(&output, 2048, 2);
    }
};

test "ordinary cold Play retains real preblock LateCommand and original ticket rejection" {
    const bytes = try buildStreamBank();
    defer a.free(bytes);
    const rig = try authoringRig(bytes);
    defer rig.finish() catch @panic("ordinary cold Play fixture retained custody");
    var cut: LegacyColdPlayLate = .{ .renderer = rig.run.renderer };
    rig.run.owner.test_tick_hook = .{ .context = &cut, .call = LegacyColdPlayLate.hook };
    defer rig.run.owner.test_tick_hook = null;
    const ticket = try rig.run.owner.start(rig.run.bank.?, f.state);
    var actual_error: ?anyerror = null;
    for (0..256) |_| {
        _ = rig.run.owner.controlTickV1(f.rt.max_control_drain) catch |err| {
            actual_error = err;
            break;
        };
        try rig.workers();
        const pcm = try rig.run.render(256);
        a.free(pcm);
    }
    try t.expect(cut.reached);
    try t.expectEqual(error.LateCommand, actual_error.?);
    try t.expect(rig.run.owner.pending == null and rig.run.owner.active_group == null);
    var accepted: usize = 0;
    var terminals: usize = 0;
    while (try rig.run.owner.pollReceiptV1()) |receipt| {
        try t.expectEqualDeep(ticket, receipt.ticket);
        switch (receipt.event) {
            .accepted => accepted += 1,
            .terminal => |terminal| {
                terminals += 1;
                try t.expect(terminal == .rejected);
                try t.expectEqual(.invalid_bank, terminal.rejected);
            },
        }
    }
    try t.expectEqual(@as(usize, 1), accepted);
    try t.expectEqual(@as(usize, 1), terminals);
}

const ColdPlayPublicationCut = struct {
    renderer: *f.runtime.audio.RuntimeRenderer,
    force_late: bool = true,
    schedule_visits: usize = 0,
    publications: usize = 0,
    published: ?f.rt.scheduler.Handle = null,
    fn hook(raw: *anyopaque, stage: f.music.MusicRuntime.TickStage) void {
        const self: *ColdPlayPublicationCut = @ptrCast(@alignCast(raw));
        if (stage != .before_schedule_prepare) return;
        self.schedule_visits += 1;
        if (!self.force_late) return;
        var output: [4096]f32 = undefined;
        self.renderer.render(&output, 2048, 2);
    }
    fn publication(raw: *anyopaque, stage: f.rt.scheduler.PublicationStage, handle: f.rt.scheduler.Handle) void {
        const self: *ColdPlayPublicationCut = @ptrCast(@alignCast(raw));
        if (stage != .after_release) return;
        self.publications += 1;
        self.published = handle;
    }
};

test "live cold Play published schedule survives later actual SnapshotBusy without retry" {
    const bytes = try buildStreamBank();
    defer a.free(bytes);
    const rig = try authoringRig(bytes);
    defer rig.finish() catch @panic("cold Play publication fixture retained custody");
    var cut: ColdPlayPublicationCut = .{ .renderer = rig.run.renderer };
    rig.run.owner.test_tick_hook = .{ .context = &cut, .call = ColdPlayPublicationCut.hook };
    defer rig.run.owner.test_tick_hook = null;
    rig.run.control.scheduled.test_publication_hook = .{ .context = &cut, .call = ColdPlayPublicationCut.publication };
    defer rig.run.control.scheduled.test_publication_hook = null;
    const ticket = try rig.run.owner.start(rig.run.bank.?, f.state);
    var ready = false;
    for (0..256) |_| {
        const outcome = try rig.run.owner.controlTickLiveV1(f.rt.max_control_drain);
        if (outcome.cold_start_deferred) |deferred| {
            try t.expectEqualDeep(ticket, deferred.ticket);
            ready = true;
            break;
        }
        try rig.workers();
        const pcm = try rig.run.render(256);
        a.free(pcm);
    }
    try t.expect(ready);
    // Actual late deferrals retain a ready unpublished candidate while the
    // three genuine snapshot slots rotate into the established reader cut.
    const first = rig.run.control.acquireSnapshot();
    var first_held = true;
    defer if (first_held) first.release();
    try t.expect((try rig.run.owner.controlTickLiveV1(f.rt.max_control_drain)).cold_start_deferred != null);
    const second = rig.run.control.acquireSnapshot();
    var second_held = true;
    defer if (second_held) second.release();
    try t.expect((try rig.run.owner.controlTickLiveV1(f.rt.max_control_drain)).cold_start_deferred != null);
    try t.expectEqual(@as(usize, 0), cut.publications);
    const attempts = cut.schedule_visits;
    cut.force_late = false;
    try t.expectError(error.SnapshotBusy, rig.run.owner.controlTickLiveV1(f.rt.max_control_drain));
    const pending = rig.run.owner.pending orelse return error.MissingPublishedColdPlay;
    try t.expectEqual(@as(usize, 1), cut.publications);
    try t.expectEqualDeep(cut.published.?, pending.block);
    try t.expectEqual(attempts + 1, cut.schedule_visits);
    try t.expectEqual(.transition, pending.operation);
    try t.expectEqualDeep(ticket, pending.request_ticket.?);
    try t.expect(rig.run.owner.preparing == null);
    first.release();
    first_held = false;
    second.release();
    second_held = false;
    // No earlier step drained receipts, including the original acceptance.
    var accepted: usize = 0;
    var terminals: usize = 0;
    for (0..256) |_| {
        if (rig.run.owner.pending) |same| {
            try t.expectEqualDeep(pending.block, same.block);
            try t.expectEqualDeep(pending.plan, same.plan);
            try t.expectEqualDeep(pending.token, same.token);
            try t.expectEqualDeep(ticket, same.request_ticket.?);
        }
        _ = try rig.run.owner.controlTickLiveV1(f.rt.max_control_drain);
        try rig.workers();
        const pcm = try rig.run.render(256);
        a.free(pcm);
        _ = try rig.run.owner.controlTickLiveV1(f.rt.max_control_drain);
        while (try rig.run.owner.pollReceiptV1()) |receipt| {
            try t.expectEqualDeep(ticket, receipt.ticket);
            switch (receipt.event) {
                .accepted => accepted += 1,
                .terminal => |terminal| {
                    terminals += 1;
                    try t.expect(terminal == .executed);
                },
            }
        }
        if (terminals != 0) break;
    }
    try t.expectEqual(@as(usize, 1), accepted);
    try t.expectEqual(@as(usize, 1), terminals);
    try t.expectEqual(attempts + 1, cut.schedule_visits);
    try t.expectEqual(@as(usize, 1), cut.publications);
    // Later genuine errors propagate unchanged; no error is relabelled as the
    // deliberately observed SnapshotBusy. Observe delayed duplicates too.
    _ = try rig.run.owner.controlTickLiveV1(f.rt.max_control_drain);
    try rig.workers();
    const tail = try rig.run.render(256);
    a.free(tail);
    _ = try rig.run.owner.controlTickLiveV1(f.rt.max_control_drain);
    try t.expect((try rig.run.owner.pollReceiptV1()) == null);
    try t.expectEqual(attempts + 1, cut.schedule_visits);
    try t.expectEqual(@as(usize, 1), cut.publications);
}

// A callback-free causal cut: real Render advances after the accepted Control
// frontier and before background supply. Neither PCM nor a frontier is forged.
// One render per tick also bounds this hook if supply is retried within a tick.
const ActiveSupplyFrameCut = struct {
    owner: *f.music.MusicRuntime,
    renderer: *f.runtime.audio.RuntimeRenderer,
    repeated: bool,
    last_tick: ?u64 = null,
    renders: usize = 0,
    fn hook(raw: *anyopaque, stage: f.music.MusicRuntime.TickStage) void {
        const self: *ActiveSupplyFrameCut = @ptrCast(@alignCast(raw));
        if (stage != .before_background_supply or self.owner.state != .playing) return;
        if (!self.repeated and self.renders != 0) return;
        if (self.last_tick == self.owner.tick) return;
        self.last_tick = self.owner.tick;
        var output: [512]f32 = undefined;
        self.renderer.render(&output, 256, 2);
        self.renders += 1;
    }
};

fn activeSupplyFrameProgress(repeated: bool) !void {
    const bytes = try buildStreamBank();
    defer a.free(bytes);
    const rig = try authoringRig(bytes);
    defer rig.finish() catch @panic("active supply fixture retained actual custody");
    const ticket = try rig.run.owner.start(rig.run.bank.?, f.state);
    var executed = false;
    for (0..256) |_| {
        _ = try rig.run.owner.controlTickLiveV1(f.rt.max_control_drain);
        try rig.workers();
        const pcm = try rig.run.render(256);
        a.free(pcm);
        _ = try rig.run.owner.controlTickLiveV1(f.rt.max_control_drain);
        while (try rig.run.owner.pollReceiptV1()) |receipt| {
            try t.expectEqualDeep(ticket, receipt.ticket);
            if (receipt.event != .terminal) continue;
            try t.expect(!executed);
            try t.expect(receipt.event.terminal == .executed);
            executed = true;
        }
        if (executed) break;
    }
    try t.expect(executed);
    try t.expectEqual(.playing, rig.run.owner.state);
    const group = rig.run.owner.active_group orelse return error.MissingActiveSupplyGroup;
    const before = try rig.run.owner.snapshotV1();
    try t.expectEqual(@as(u64, 0), before.stream_fault_count);
    var cut: ActiveSupplyFrameCut = .{ .owner = rig.run.owner, .renderer = rig.run.renderer, .repeated = repeated };
    rig.run.owner.test_tick_hook = .{ .context = &cut, .call = ActiveSupplyFrameCut.hook };
    // Registered after fixture cleanup: remove the borrowed hook before shutdown.
    defer rig.run.owner.test_tick_hook = null;
    var deferred_count: usize = 0;
    var last_defer: ?f.music.MusicRuntime.LiveTickDeferV1 = null;
    // 32768 frames exceeds the entire 8192-frame ring, so surviving on initial
    // readiness alone cannot pass. Every turn drains real serialized Worker jobs.
    for (0..128) |turn| {
        if (!repeated and turn != 0) {
            const pcm = try rig.run.render(256);
            a.free(pcm);
        }
        const outcome = try rig.run.owner.controlTickLiveV1(f.rt.max_control_drain);
        if (outcome.deferred) |value| {
            deferred_count += 1;
            last_defer = value;
            try t.expectEqual(.background_supply, value.stage);
            try t.expectEqual(.frame_mismatch, value.observation.reason);
        }
        try rig.workers();
        const snapshot = try rig.run.owner.snapshotV1();
        if (snapshot.stream_fault_count != 0) {
            std.debug.print("active supply frame progress: repeated={} renders={d} defers={d} last_defer={any} fault={any}\n", .{ repeated, cut.renders, deferred_count, last_defer, snapshot.stream_fault });
            try t.expectEqual(@as(u64, 0), snapshot.stream_fault_count);
        }
        try t.expectEqual(.playing, rig.run.owner.state);
        try t.expectEqualDeep(group, rig.run.owner.active_group.?);
    }
    const after = try rig.run.owner.snapshotV1();
    try t.expect(after.render_frame >= before.render_frame + 32768);
    try t.expectEqual(@as(usize, if (repeated) 128 else 1), cut.renders);
    try t.expectEqual(@as(u64, 0), after.stream_fault_count);
    try t.expect((try rig.run.owner.pollReceiptV1()) == null);
}

test "live active supply survives repeated real render frontier advancement" {
    try activeSupplyFrameProgress(true);
}

test "live active supply recovers after one real render frontier advancement" {
    try activeSupplyFrameProgress(false);
}

// A real completed job is selected before this cut; Render advances only after
// the tick accepted its frame and before Service checks acceptance availability.
const ActiveAcceptanceFrameCut = struct {
    owner: *f.music.MusicRuntime,
    renderer: *f.runtime.audio.RuntimeRenderer,
    last_tick: ?u64 = null,
    renders: usize = 0,
    first_ordinal: ?u64 = null,
    first_completed: usize = 0,
    first_accepted_frame: u64 = 0,
    first_observed_frame: u64 = 0,
    fn hook(raw: *anyopaque, stage: f.rt.streaming.stream.AcceptanceStage, _: usize) void {
        const self: *ActiveAcceptanceFrameCut = @ptrCast(@alignCast(raw));
        if (stage != .after_scan or self.owner.state != .playing or self.last_tick == self.owner.tick or self.renders != 0) return;
        const service = self.owner.owned_streaming.?;
        var completed: usize = 0;
        var first_id: u64 = std.math.maxInt(u64);
        var ordinal: u64 = 0;
        for (service.jobs) |*job| {
            if (job.state.load(.acquire) != .completed) continue;
            completed += 1;
            if (job.descriptor.job < first_id) {
                first_id = job.descriptor.job;
                ordinal = job.ordinal;
            }
        }
        if (completed == 0) return;
        self.last_tick = self.owner.tick;
        const accepted_frame = self.owner.control.tick_v1.frame;
        var output: [512]f32 = undefined;
        self.renderer.render(&output, 256, 2);
        if (self.renders == 0) {
            self.first_ordinal = ordinal;
            self.first_completed = completed;
            self.first_accepted_frame = accepted_frame;
            self.first_observed_frame = service.observation_frame.load(.acquire);
        }
        self.renders += 1;
    }
};

test "legacy fixed-frame acceptance rejects one real crossing then recovers without losing completed jobs" {
    const bytes = try buildStreamBank();
    defer a.free(bytes);
    const rig = try authoringRig(bytes);
    defer rig.finish() catch @panic("active acceptance fixture retained actual custody");
    const service = rig.run.owner.owned_streaming.?;
    const ticket = try rig.run.owner.start(rig.run.bank.?, f.state);
    // Queue and complete exactly the initial decode round. No more Worker work
    // runs until the start receipt, so queued second chunks cannot be accepted.
    _ = try rig.run.owner.controlTickLiveV1(f.rt.max_control_drain);
    try rig.workers();
    var start_frame: ?u64 = null;
    var accepted_receipts: usize = 0;
    for (0..256) |_| {
        _ = try rig.run.owner.controlTickLiveV1(f.rt.max_control_drain);
        while (try rig.run.owner.pollReceiptV1()) |receipt| {
            try t.expectEqualDeep(ticket, receipt.ticket);
            switch (receipt.event) {
                .accepted => accepted_receipts += 1,
                .terminal => |terminal| {
                    try t.expect(start_frame == null);
                    try t.expect(terminal == .executed);
                    start_frame = terminal.executed.effective_frame;
                },
            }
        }
        if (start_frame != null) break;
        const pcm = try rig.run.render(256);
        a.free(pcm);
    }
    try t.expect(start_frame != null);
    try t.expectEqual(@as(usize, 1), accepted_receipts);
    try t.expectEqual(.playing, rig.run.owner.state);
    const group = rig.run.owner.active_group.?;
    const bindings = rig.run.owner.generation.?.requestBindings(ticket.request_id);
    try t.expectEqual(@as(usize, 4), bindings.len);
    var initial_visible: [4]u64 = undefined;
    for (bindings, 0..) |binding, i| {
        const ring = try service.ringFor(binding.handle);
        initial_visible[i] = ring.renderProduced();
        try t.expectEqual(@as(u64, 1024), ring.produced.load(.acquire));
        try t.expectEqual(@as(u64, 1024), initial_visible[i]);
    }
    const before = try rig.run.owner.snapshotV1();
    try t.expectEqual(@as(u64, 0), before.stream_fault_count);
    const initial_accepted = service.accepted_count;
    try rig.workers(); // Real second chunks are now completed, not published PCM.
    var cut: ActiveAcceptanceFrameCut = .{ .owner = rig.run.owner, .renderer = rig.run.renderer };
    service.test_acceptance_hook = .{ .context = &cut, .call = ActiveAcceptanceFrameCut.hook };
    defer service.test_acceptance_hook = null;
    var stalled_ticks: usize = 0;
    for (0..128) |_| {
        const previous_renders = cut.renders;
        const previous_accepted = service.accepted_count;
        _ = try rig.run.owner.controlTickLiveV1(f.rt.max_control_drain);
        if (cut.renders != previous_renders and service.accepted_count == previous_accepted) stalled_ticks += 1;
        if (previous_renders == 0 and cut.renders != 0) {
            try t.expectEqual(@as(usize, 4), cut.first_completed);
            try t.expectEqual(@as(u64, 1024), cut.first_ordinal.?);
            try t.expectEqual(cut.first_accepted_frame + 256, cut.first_observed_frame);
            // Fixed-frame legacy admission must reject this real crossing.
            // Completed jobs and their already visible prefix are not retired
            // or credited at a different frame. The next uncut tick retries.
            try t.expectEqual(previous_accepted, service.accepted_count);
            var retained_completed: usize = 0;
            for (service.jobs) |*job| if (job.state.load(.acquire) == .completed) {
                retained_completed += 1;
                try t.expectEqual(@as(u64, 1024), job.ordinal);
            };
            try t.expectEqual(@as(usize, 4), retained_completed);
            for (bindings, 0..) |binding, i| {
                try t.expectEqual(initial_visible[i], (try service.ringFor(binding.handle)).renderProduced());
            }
        }
        // Exactly one real 256-frame advance per turn, even when the current
        // acceptance pass has no completed job. No synthetic clock/PCM writes.
        if (cut.renders == previous_renders) {
            const pcm = try rig.run.render(256);
            a.free(pcm);
        }
        try rig.workers();
        const snapshot = try rig.run.owner.snapshotV1();
        if (snapshot.stream_fault_count != 0) {
            std.debug.print("active acceptance: start={d} visible={any} completed={d} ordinal={any} accepted_frame={d} observed_frame={d} renders={d} stalled={d} accepted_before={d} accepted_now={d} fault={any}\n", .{ start_frame.?, initial_visible, cut.first_completed, cut.first_ordinal, cut.first_accepted_frame, cut.first_observed_frame, cut.renders, stalled_ticks, initial_accepted, service.accepted_count, snapshot.stream_fault });
            try t.expectEqual(@as(u64, 0), snapshot.stream_fault_count);
        }
        try t.expectEqual(.playing, rig.run.owner.state);
        try t.expectEqualDeep(group, rig.run.owner.active_group.?);
    }
    // Collect any fault from the final real Render without another injected cut.
    service.test_acceptance_hook = null;
    _ = try rig.run.owner.controlTickLiveV1(f.rt.max_control_drain);
    const after = try rig.run.owner.snapshotV1();
    try t.expectEqual(@as(usize, 1), cut.renders);
    try t.expectEqual(@as(usize, 1), stalled_ticks);
    try t.expectEqual(@as(usize, 4), cut.first_completed);
    try t.expectEqual(@as(u64, 1024), cut.first_ordinal.?);
    try t.expectEqual(cut.first_accepted_frame + 256, cut.first_observed_frame);
    try t.expect(service.accepted_count > initial_accepted);
    try t.expect(after.render_frame >= before.render_frame + 32768);
    try t.expectEqual(@as(u64, 0), after.stream_fault_count);
    try t.expect((try rig.run.owner.pollReceiptV1()) == null);
}

const ChronologyAcceptanceFrameCut = struct {
    owner: *f.music.MusicRuntime,
    renderer: *f.runtime.audio.RuntimeRenderer,
    last_tick: ?u64 = null,
    renders: usize = 0,
    audible: bool = false,
    first_ordinal: ?u64 = null,
    first_completed: usize = 0,
    first_accepted_frame: u64 = 0,
    first_observed_frame: u64 = 0,
    fn hook(raw: *anyopaque, stage: f.rt.streaming.stream.AcceptanceStage, _: usize) void {
        const self: *ChronologyAcceptanceFrameCut = @ptrCast(@alignCast(raw));
        if (stage != .after_scan or self.owner.state != .playing or self.last_tick == self.owner.tick) return;
        const service = self.owner.owned_streaming.?;
        var completed: usize = 0;
        var first_id: u64 = std.math.maxInt(u64);
        var ordinal: u64 = 0;
        for (service.jobs) |*job| {
            if (job.state.load(.acquire) != .completed) continue;
            completed += 1;
            if (job.descriptor.job < first_id) {
                first_id = job.descriptor.job;
                ordinal = job.ordinal;
            }
        }
        if (completed == 0) return;
        self.last_tick = self.owner.tick;
        const accepted_frame = self.owner.control.tick_v1.frame;
        var output: [512]f32 = undefined;
        self.renderer.render(&output, 256, 2);
        if (self.renders == 0) {
            self.first_ordinal = ordinal;
            self.first_completed = completed;
            self.first_accepted_frame = accepted_frame;
            self.first_observed_frame = service.observation_frame.load(.acquire);
        }
        for (output) |sample| if (@abs(sample) > 0.000001) {
            self.audible = true;
        };
        self.renders += 1;
    }
};

test "chronology acceptance survives the unchanged after_scan race with real refill and Stop" {
    const bytes = try buildStreamBank();
    defer a.free(bytes);
    const rig = try authoringRig(bytes);
    defer rig.finishChronology() catch @panic("active acceptance fixture retained actual custody");
    const service = rig.run.owner.owned_streaming.?;
    const ticket = try rig.run.owner.start(rig.run.bank.?, f.state);
    // Chronology requires the real configured high-water lead before initial
    // Play. Keep pumping the sole Worker and admitting its actual results;
    // one decoded chunk is deliberately insufficient for this contract.
    _ = try rig.run.owner.controlTickLiveChronologyV1(f.rt.max_control_drain, null);
    try rig.workers();
    var start_frame: ?u64 = null;
    var accepted_receipts: usize = 0;
    for (0..256) |_| {
        _ = try rig.run.owner.controlTickLiveChronologyV1(f.rt.max_control_drain, null);
        while (try rig.run.owner.pollReceiptV1()) |receipt| {
            try t.expectEqualDeep(ticket, receipt.ticket);
            switch (receipt.event) {
                .accepted => accepted_receipts += 1,
                .terminal => |terminal| {
                    try t.expect(start_frame == null);
                    try t.expect(terminal == .executed);
                    start_frame = terminal.executed.effective_frame;
                },
            }
        }
        if (start_frame != null) break;
        try rig.workers();
        const pcm = try rig.run.render(256);
        a.free(pcm);
    }
    try t.expect(start_frame != null);
    try t.expectEqual(@as(usize, 1), accepted_receipts);
    try t.expectEqual(.playing, rig.run.owner.state);
    const group = rig.run.owner.active_group.?;
    const bindings = rig.run.owner.generation.?.requestBindings(ticket.request_id);
    try t.expectEqual(@as(usize, 4), bindings.len);
    var initial_visible: [4]u64 = undefined;
    for (bindings, 0..) |binding, i| {
        const ring = try service.ringFor(binding.handle);
        initial_visible[i] = ring.renderProduced();
        try t.expect(initial_visible[i] >= service.profile.high_frames);
        try t.expectEqual(initial_visible[i], ring.produced.load(.acquire));
        try t.expectEqual(initial_visible[0], initial_visible[i]);
    }
    const before = try rig.run.owner.snapshotV1();
    try t.expectEqual(@as(u64, 0), before.stream_fault_count);
    const initial_accepted = service.accepted_count;
    try rig.workers(); // Real next chunks complete without fabricating visibility.
    var cut: ChronologyAcceptanceFrameCut = .{ .owner = rig.run.owner, .renderer = rig.run.renderer };
    service.test_acceptance_hook = .{ .context = &cut, .call = ChronologyAcceptanceFrameCut.hook };
    defer service.test_acceptance_hook = null;
    var stalled_ticks: usize = 0;
    for (0..128) |_| {
        const previous_renders = cut.renders;
        const previous_accepted = service.accepted_count;
        _ = try rig.run.owner.controlTickLiveChronologyV1(f.rt.max_control_drain, null);
        if (cut.renders != previous_renders and service.accepted_count == previous_accepted) stalled_ticks += 1;
        if (previous_renders == 0 and cut.renders != 0) {
            try t.expectEqual(@as(usize, 4), cut.first_completed);
            try t.expectEqual(initial_visible[0], cut.first_ordinal.?);
            try t.expectEqual(cut.first_accepted_frame + 256, cut.first_observed_frame);
        }
        // Exactly one real 256-frame advance per turn, even when the current
        // acceptance pass has no completed job. No synthetic clock/PCM writes.
        if (cut.renders == previous_renders) {
            const pcm = try rig.run.render(256);
            a.free(pcm);
        }
        try rig.workers();
        const snapshot = try rig.run.owner.snapshotV1();
        if (snapshot.stream_fault_count != 0) {
            std.debug.print("active acceptance: start={d} visible={any} completed={d} ordinal={any} accepted_frame={d} observed_frame={d} renders={d} stalled={d} accepted_before={d} accepted_now={d} fault={any}\n", .{ start_frame.?, initial_visible, cut.first_completed, cut.first_ordinal, cut.first_accepted_frame, cut.first_observed_frame, cut.renders, stalled_ticks, initial_accepted, service.accepted_count, snapshot.stream_fault });
            try t.expectEqual(@as(u64, 0), snapshot.stream_fault_count);
        }
        try t.expectEqual(.playing, rig.run.owner.state);
        try t.expectEqualDeep(group, rig.run.owner.active_group.?);
    }
    // Collect any fault from the final real Render without another injected cut.
    service.test_acceptance_hook = null;
    _ = try rig.run.owner.controlTickLiveChronologyV1(f.rt.max_control_drain, null);
    const after = try rig.run.owner.snapshotV1();
    try t.expect(cut.renders > 1);
    try t.expect(cut.audible);
    try t.expectEqual(@as(usize, 4), cut.first_completed);
    try t.expectEqual(initial_visible[0], cut.first_ordinal.?);
    try t.expectEqual(cut.first_accepted_frame + 256, cut.first_observed_frame);
    try t.expect(service.accepted_count > initial_accepted);
    try t.expect(after.render_frame >= before.render_frame + 32768);
    try t.expectEqual(@as(u64, 0), after.stream_fault_count);
    try t.expect((try rig.run.owner.pollReceiptV1()) == null);

    try t.expectEqual(@as(usize, 0), stalled_ticks);
    for (bindings, 0..) |binding, i| {
        const ring = try service.ringFor(binding.handle);
        try t.expect(ring.renderProduced() > initial_visible[i] + ring.capacity_frames);
    }
    const stop = try rig.run.owner.submitV1(rig.run.bank.?, .{ .stop = .emergency_ramp });
    var stop_accepted: usize = 0;
    var stop_terminal: usize = 0;
    for (0..256) |_| {
        _ = try rig.run.owner.controlTickLiveChronologyV1(f.rt.max_control_drain, null);
        try rig.workers();
        const pcm = try rig.run.render(256);
        a.free(pcm);
        _ = try rig.run.owner.controlTickLiveChronologyV1(f.rt.max_control_drain, null);
        while (try rig.run.owner.pollReceiptV1()) |receipt| {
            try t.expectEqualDeep(stop, receipt.ticket);
            switch (receipt.event) {
                .accepted => stop_accepted += 1,
                .terminal => |terminal| {
                    stop_terminal += 1;
                    try t.expect(terminal == .executed);
                },
            }
        }
        if (stop_terminal != 0) break;
    }
    try t.expectEqual(@as(usize, 1), stop_accepted);
    try t.expectEqual(@as(usize, 1), stop_terminal);
    try t.expect(rig.run.owner.active_group == null);
    try t.expectEqual(@as(u64, 0), (try rig.run.owner.snapshotV1()).stream_fault_count);
}

// Existing actual after_even publication hook: Control executes on its owning
// thread while this offline Render call is suspended before runtime_frame.
// Neither frontier nor PCM is patched. No nested Render occurs in the hook.
const ChronologyAcrossTicks = struct {
    owner: *f.music.MusicRuntime,
    fired: bool = false,
    failure: ?anyerror = null,
    raw: u64 = 0,
    actual: u64 = 0,
    first_owner: u64 = 0,
    second_owner: u64 = 0,
    second_control: u64 = 0,
    accepted_before: u64 = 0,
    accepted_after: u64 = 0,
    frontier_count: usize = 0,
    raw_frames: [4]u64 = @splat(0),
    effective_frames: [4]u64 = @splat(0),
    fn emit(_: *anyopaque, _: *const f.rt.streaming.stream.LiveAcceptanceAttemptV1, _: u64) void {}
    fn frontier(raw: *anyopaque, _: f.rt.ControlRuntime.TickPhaseV1, observed: u64, effective: u64) void {
        const self: *ChronologyAcrossTicks = @ptrCast(@alignCast(raw));
        if (self.frontier_count < self.raw_frames.len) {
            self.raw_frames[self.frontier_count] = observed;
            self.effective_frames[self.frontier_count] = effective;
        }
        self.frontier_count += 1;
    }
    fn hook(raw: *anyopaque, stage: f.rt.streaming.stream.readiness_observation.FrontierStage, _: u64) void {
        const self: *ChronologyAcrossTicks = @ptrCast(@alignCast(raw));
        if (stage != .after_even or self.fired) return;
        self.fired = true;
        self.run() catch |err| {
            self.failure = err;
        };
    }
    fn run(self: *ChronologyAcrossTicks) !void {
        const service = self.owner.owned_streaming.?;
        self.raw = self.owner.control.scheduled.render_frame.load(.acquire);
        self.actual = service.observation_frame.load(.acquire);
        self.accepted_before = service.accepted_count;
        _ = try self.owner.controlTickLiveChronologyV1(f.rt.max_control_drain, .{ .context = self, .emit = emit, .frontier = frontier });
        self.first_owner = self.owner.control_frame;
        self.accepted_after = service.accepted_count;
        // Worker has not run between ticks: the second scan has no completed
        // job, so retaining the frontier cannot rely on another acceptance.
        _ = try self.owner.controlTickLiveChronologyV1(f.rt.max_control_drain, .{ .context = self, .emit = emit, .frontier = frontier });
        self.second_owner = self.owner.control_frame;
        self.second_control = self.owner.control.tick_v1.frame;
        try t.expectEqual(self.raw, self.owner.control.scheduled.render_frame.load(.acquire));
        try t.expectEqual(self.accepted_after, service.accepted_count);
    }
};

test "chronology retains a real accepted frontier across a second empty tick before runtime publication" {
    const bytes = try buildStreamBank();
    defer a.free(bytes);
    const rig = try authoringRig(bytes);
    defer rig.finishChronology() catch @panic("chronology two-tick fixture retained custody");
    _ = try rig.run.owner.start(rig.run.bank.?, f.state);
    _ = try rig.run.owner.controlTickLiveChronologyV1(f.rt.max_control_drain, null);
    try rig.workers();
    const service = rig.run.owner.owned_streaming.?;
    var probe: ChronologyAcrossTicks = .{ .owner = rig.run.owner };
    service.test_frontier_hook = .{ .context = &probe, .call = ChronologyAcrossTicks.hook };
    defer service.test_frontier_hook = null;
    var output: [512]f32 = undefined;
    rig.run.renderer.render(&output, 256, 2);
    service.test_frontier_hook = null;
    if (probe.failure) |err| return err;
    try t.expect(probe.fired);
    try t.expect(probe.actual > probe.raw);
    try t.expect(probe.accepted_after > probe.accepted_before);
    try t.expectEqual(probe.actual, probe.first_owner);
    try t.expectEqual(probe.actual, probe.second_owner);
    try t.expectEqual(probe.actual, probe.second_control);
    try t.expectEqual(@as(usize, 4), probe.frontier_count);
    for (probe.raw_frames) |raw| try t.expectEqual(probe.raw, raw);
    try t.expectEqual(probe.actual, probe.effective_frames[2]);
    try t.expectEqual(probe.actual, probe.effective_frames[3]);
    const tick = rig.run.control.stream_control_tick;
    try t.expectError(error.InvalidMode, rig.run.owner.controlTickLiveV1(f.rt.max_control_drain));
    try t.expectError(error.InvalidMode, rig.run.owner.controlTickV1(f.rt.max_control_drain));
    try t.expectEqual(tick, rig.run.control.stream_control_tick);
}

test "chronology acceptance rejects corrupt cuts and unknown errors before retirement" {
    const bytes = try buildStreamBank();
    defer a.free(bytes);
    const rig = try authoringRig(bytes);
    defer rig.finishChronology() catch @panic("chronology negative fixture retained custody");
    _ = try rig.run.owner.start(rig.run.bank.?, f.state);
    _ = try rig.run.owner.controlTickLiveChronologyV1(f.rt.max_control_drain, null);
    try rig.workers();
    const service = rig.run.owner.owned_streaming.?;
    var selected: ?usize = null;
    for (service.jobs, 0..) |*job, i| {
        if (job.state.load(.acquire) != .completed) continue;
        if (selected == null or job.descriptor.job < service.jobs[selected.?].descriptor.job) selected = i;
    }
    const job = &service.jobs[selected orelse return error.MissingCompletedJob];
    const ring = try service.ringFor(job.handle);
    const before_accepted = service.accepted_count;
    const before_publications = service.publication_head.load(.acquire);
    const before_snapshot = service.next_snapshot;
    const before_consumed = ring.control_consumed.load(.acquire);
    const before_produced = ring.produced.load(.acquire);
    const position: f.music.trace.schema.Position = .{
        .accepted_control_frame = service.observation_frame.load(.acquire),
        .control_tick = rig.run.control.stream_control_tick,
        .input_order = rig.run.control.stream_input_order,
    };
    var attempt: f.rt.streaming.stream.LiveAcceptanceAttemptV1 = undefined;
    // Explicit isolated corruption negative; restore before any assertion.
    ring.control_consumed.store(before_produced + 1, .release);
    const corrupt = service.acceptCompletedLiveV1(position, rig.run.control.scheduled.next_batch_id, &attempt);
    ring.control_consumed.store(before_consumed, .release);
    try t.expectError(error.InvalidState, corrupt);
    try t.expectEqual(error.InvalidState, attempt.returned_error.?);
    try t.expect(attempt.cut == null and attempt.deferred == null);
    // A later invariant failure has a valid cut, but is not odd/changed defer.
    service.next_snapshot = std.math.maxInt(u64);
    const unknown = service.acceptCompletedLiveV1(position, rig.run.control.scheduled.next_batch_id, &attempt);
    service.next_snapshot = before_snapshot;
    try t.expectError(error.InvalidState, unknown);
    try t.expectEqual(error.InvalidState, attempt.returned_error.?);
    try t.expect(attempt.cut != null and attempt.deferred == null);
    var regressed = position;
    regressed.accepted_control_frame += 1;
    try t.expectError(error.InvalidState, service.acceptCompletedLiveV1(regressed, rig.run.control.scheduled.next_batch_id, &attempt));
    try t.expect(attempt.cut != null and attempt.deferred == null);
    try t.expectEqual(before_accepted, service.accepted_count);
    try t.expectEqual(before_publications, service.publication_head.load(.acquire));
    try t.expectEqual(before_produced, ring.produced.load(.acquire));
    try t.expectEqual(before_snapshot, service.next_snapshot);
    try t.expectEqual(.completed, job.state.load(.acquire));
}

const HistoryProvenanceGuardProbe = struct {
    owner: *f.music.MusicRuntime,
    callbacks: usize = 0,
    failure: ?anyerror = null,
    fn emit(_: *anyopaque, _: *const f.rt.streaming.stream.LiveAcceptanceAttemptV1, _: u64) void {}
    fn frontier(raw: *anyopaque, _: f.rt.ControlRuntime.TickPhaseV1, _: u64, _: u64) void {
        const self: *@This() = @ptrCast(@alignCast(raw));
        self.callbacks += 1;
        self.check() catch |err| {
            self.failure = err;
        };
    }
    fn check(self: *@This()) !void {
        var inputs: [0]f.music.trace.Input = .{};
        var schedule: [0]f.music.trace.ScheduleEntry = .{};
        try t.expectError(error.ConcurrentControl, self.owner.historyRequirementsV1());
        try t.expectError(error.ConcurrentControl, self.owner.copyAndDrainTraceWithProvenanceV1(&inputs, &schedule));
    }
};

test "chronology history provenance is sticky without claiming capture or diagnostic loss" {
    const bytes = try buildStreamBank();
    defer a.free(bytes);
    const rig = try authoringRig(bytes);
    defer rig.finishChronology() catch @panic("provenance fixture retained custody");
    const owner = rig.run.owner;
    const ordinary = try owner.historyRequirementsV1();
    try t.expectEqual(.existing_contract, ordinary.replay_contract);
    try t.expectEqual(.not_applicable, ordinary.live_capture);
    const before = try owner.snapshotV1();
    const incomplete = owner.incomplete;
    const unsupported = owner.replay_unsupported;
    _ = try owner.start(rig.run.bank.?, f.state);
    var probe: HistoryProvenanceGuardProbe = .{ .owner = owner };
    _ = try owner.controlTickLiveChronologyV1(f.rt.max_control_drain, .{ .context = &probe, .emit = HistoryProvenanceGuardProbe.emit, .frontier = HistoryProvenanceGuardProbe.frontier });
    try t.expect(probe.callbacks >= 2);
    if (probe.failure) |err| return err;
    const required = try owner.historyRequirementsV1();
    try t.expectEqual(.live_chronology_v1, required.replay_contract);
    try t.expectEqual(.unavailable, required.live_capture);
    const snapshot = try owner.snapshotV1();
    try t.expect(!snapshot.complete);
    try t.expectEqual(before.diagnostics_complete, snapshot.diagnostics_complete);
    try t.expectEqual(incomplete, owner.incomplete);
    try t.expectEqual(unsupported, owner.replay_unsupported);
    try t.expect(!owner.recordingHeader().complete);
    var encoded: [0]u8 = .{};
    try t.expectError(error.LiveChronologyRequired, owner.exportReplayV1(&encoded));

    const original_inputs = try a.dupe(f.music.trace.Input, owner.replayInputs());
    defer a.free(original_inputs);
    const original_schedule = try a.dupe(f.music.trace.ScheduleEntry, owner.scheduleRecords());
    defer a.free(original_schedule);
    try t.expect(original_inputs.len > 0);
    const inputs = try a.alloc(f.music.trace.Input, original_inputs.len);
    defer a.free(inputs);
    const schedule = try a.alloc(f.music.trace.ScheduleEntry, original_schedule.len);
    defer a.free(schedule);
    @memset(std.mem.sliceAsBytes(inputs), 0xa5);
    @memset(std.mem.sliceAsBytes(schedule), 0xa5);
    const input_base = owner.input_base;
    const schedule_base = owner.observation_base;
    try t.expectError(error.BufferTooSmall, owner.copyAndDrainTraceWithProvenanceV1(inputs[0 .. inputs.len - 1], schedule));
    try t.expect(std.mem.allEqual(u8, std.mem.sliceAsBytes(inputs), 0xa5));
    try t.expect(std.mem.allEqual(u8, std.mem.sliceAsBytes(schedule), 0xa5));
    try t.expectEqualDeep(original_inputs, owner.replayInputs());
    try t.expectEqualDeep(original_schedule, owner.scheduleRecords());
    try t.expectEqualDeep(required, try owner.historyRequirementsV1());
    const copied = try owner.copyAndDrainTraceWithProvenanceV1(inputs, schedule);
    try t.expectEqualDeep(required, copied.requirements);
    try t.expectEqual(input_base, copied.batch.input_begin);
    try t.expectEqual(schedule_base, copied.batch.schedule_begin);
    try t.expectEqual(original_inputs.len, copied.batch.input_count);
    try t.expectEqual(original_schedule.len, copied.batch.schedule_count);
    try t.expectEqualDeep(original_inputs, inputs);
    try t.expectEqualDeep(original_schedule, schedule);
    try t.expectEqualDeep(snapshot, try owner.snapshotV1());
    const empty = try owner.copyAndDrainTraceWithProvenanceV1(inputs, schedule);
    try t.expectEqual(@as(usize, 0), empty.batch.input_count);
    try t.expectEqual(@as(usize, 0), empty.batch.schedule_count);
    try t.expectEqualDeep(required, empty.requirements);
    // Legacy diagnostic callers still drain and do not erase provenance.
    const old_empty = try owner.copyAndDrainTraceV1(inputs, schedule);
    try t.expectEqual(@as(usize, 0), old_empty.input_count);
    try t.expectEqualDeep(required, try owner.historyRequirementsV1());
}

test "ordinary diagnostic provenance retains the existing history contract" {
    const bytes = try buildStreamBank();
    defer a.free(bytes);
    const rig = try authoringRig(bytes);
    defer rig.finish() catch @panic("ordinary provenance fixture retained custody");
    const owner = rig.run.owner;
    _ = try owner.controlTickLiveV1(f.rt.max_control_drain);
    const before = try owner.snapshotV1();
    const requirements = try owner.historyRequirementsV1();
    try t.expectEqual(.existing_contract, requirements.replay_contract);
    try t.expectEqual(.not_applicable, requirements.live_capture);
    const inputs = try a.alloc(f.music.trace.Input, owner.replayInputs().len);
    defer a.free(inputs);
    const schedule = try a.alloc(f.music.trace.ScheduleEntry, owner.scheduleRecords().len);
    defer a.free(schedule);
    const copied = try owner.copyAndDrainTraceWithProvenanceV1(inputs, schedule);
    try t.expectEqualDeep(requirements, copied.requirements);
    try t.expectEqualDeep(before, try owner.snapshotV1());
}

// Real production owner callback capture, deliberately Control-only. Fixture
// identities are opaque framing inputs, not authenticated source provenance.
const live_capture = f.music.live_tick_capture;
const TickCaptureFixture = struct {
    records: []live_capture.grammar.Record,
    arena: []u8,
    bytes: []u8,
    capture: live_capture.Capture,
    fn init() !TickCaptureFixture {
        const records = try a.alloc(live_capture.grammar.Record, 4096);
        errdefer a.free(records);
        const arena = try a.alloc(u8, 128 * 1024);
        errdefer a.free(arena);
        const bytes = try a.alloc(u8, 1024 * 1024);
        errdefer a.free(bytes);
        const identity: live_capture.grammar.Identity = .{ .session = @splat(1), .bank = @splat(2), .build = @splat(3), .sources = .{ @splat(4), @splat(5), @splat(6), @splat(7) } };
        return .{
            .records = records,
            .arena = arena,
            .bytes = bytes,
            .capture = try live_capture.Capture.init(.{ .chronology = .{ .identity = identity, .max_records = records.len, .max_operations_per_role = 128, .max_points_per_operation = 1024 }, .max_bytes = bytes.len }, records, arena),
        };
    }
    fn deinit(self: *TickCaptureFixture) void {
        a.free(self.bytes);
        a.free(self.arena);
        a.free(self.records);
    }
};
fn runCapturedTicks(rig: *AuthoringRig, fixture: *TickCaptureFixture) !void {
    _ = try rig.run.owner.start(rig.run.bank.?, f.state);
    for (0..4) |_| {
        _ = try rig.run.owner.controlTickLiveChronologyV1(f.rt.max_control_drain, fixture.capture.sink());
        try rig.workers();
        var pcm: [512]f32 = undefined;
        rig.run.renderer.render(&pcm, 256, 2);
    }
    if (fixture.capture.failure) |err| return err;
}

test "actual Live tick capture retains worker visibility and every owner Input before diagnostic storage" {
    const bank = try buildStreamBank();
    defer a.free(bank);
    const rig = try authoringRig(bank);
    defer rig.finishChronology() catch @panic("real capture fixture retained custody");
    var fixture = try TickCaptureFixture.init();
    defer fixture.deinit();
    const first_tick = rig.run.control.stream_control_tick + 1;
    try runCapturedTicks(rig, &fixture);
    const last_tick = rig.run.control.stream_control_tick;
    try t.expectEqual(@as(u64, 4), fixture.capture.operations);
    var input_count: usize = 0;
    var worker_count: usize = 0;
    var visibility_count: usize = 0;
    var finals: usize = 0;
    var ends: usize = 0;
    const diagnostic = rig.run.owner.replayInputs();
    var expected_index: usize = 0;
    while (expected_index < diagnostic.len and diagnostic[expected_index].position.control_tick < first_tick) expected_index += 1;
    for (fixture.capture.retained()) |record| switch (record.payload) {
        .retained_input => |retained| {
            const actual = try live_capture.grammar.decodeInput(retained.bytes);
            try t.expect(expected_index < diagnostic.len);
            try t.expectEqualDeep(diagnostic[expected_index], actual);
            expected_index += 1;
            input_count += 1;
            if (actual.payload == .worker) worker_count += 1;
            if (actual.payload == .admission and actual.payload.admission.kind == .stream_visibility) visibility_count += 1;
        },
        .final_publish => finals += 1,
        .end => ends += 1,
        else => {},
    };
    try t.expect(input_count != 0 and worker_count >= 4 and visibility_count != 0);
    while (expected_index < diagnostic.len) : (expected_index += 1) try t.expect(diagnostic[expected_index].position.control_tick > last_tick);
    try t.expectEqual(@as(usize, 4), finals);
    try t.expectEqual(@as(usize, 4), ends);
    // The owner and its callback stack can move on; canonical Input bytes stay
    // owned by this fixed arena. No borrowed trace.Input survives a callback.
    const saved = try a.dupe(u8, fixture.arena[0..fixture.capture.used]);
    defer a.free(saved);
    _ = try rig.run.owner.controlTickLiveChronologyV1(f.rt.max_control_drain, null);
    try t.expectEqualSlices(u8, saved, fixture.arena[0..fixture.capture.used]);
    const encoded = try fixture.capture.encodeStructural(fixture.bytes);
    try t.expect(encoded.len == fixture.capture.wire_bytes);
    _ = try live_capture.format.preflightCapture(encoded, fixture.capture.header.chronology.identity, .{ .max_bytes = fixture.bytes.len, .max_records = fixture.records.len });
    try t.expectError(error.Closed, fixture.capture.encodeStructural(fixture.bytes));
    // This partial Control stream grants no full replay/publication capability.
    try t.expect(!live_capture.grammar.publication_enabled);
    try t.expectEqual(.unavailable, (try rig.run.owner.historyRequirementsV1()).live_capture);
}

test "zero record or Input arena capacity poisons only capture and leaves actual ticks and PCM unchanged" {
    const bank = try buildStreamBank();
    defer a.free(bank);
    for (0..2) |zero_kind| {
        const plain = try authoringRig(bank);
        defer plain.finishChronology() catch @panic("plain loss comparison retained custody");
        const observed = try authoringRig(bank);
        defer observed.finishChronology() catch @panic("observed loss comparison retained custody");
        var fixture = try TickCaptureFixture.init();
        defer fixture.deinit();
        if (zero_kind == 0) fixture.capture.records = fixture.records[0..0] else fixture.capture.input_bytes = fixture.arena[0..0];
        _ = try plain.run.owner.start(plain.run.bank.?, f.state);
        _ = try observed.run.owner.start(observed.run.bank.?, f.state);
        for (0..4) |_| {
            const expected = try plain.run.owner.controlTickLiveChronologyV1(f.rt.max_control_drain, null);
            const actual = try observed.run.owner.controlTickLiveChronologyV1(f.rt.max_control_drain, fixture.capture.sink());
            try t.expectEqualDeep(expected, actual);
            try plain.workers();
            try observed.workers();
            var left: [512]f32 = undefined;
            var right: [512]f32 = undefined;
            plain.run.renderer.render(&left, 256, 2);
            observed.run.renderer.render(&right, 256, 2);
            try t.expectEqualSlices(f32, &left, &right);
            // These independent workers have different real wall-clock samples.
            // This isolates call outcomes/PCM and real teardown only; it makes
            // no cross-run Input or schedule-equivalence claim.
        }
        try t.expectEqual(error.Overflow, fixture.capture.failure.?);
        try t.expectError(error.Poisoned, fixture.capture.encodeStructural(fixture.bytes));
        // Giving back space cannot repair a lost callback prefix.
        fixture.capture.records = fixture.records;
        fixture.capture.input_bytes = fixture.arena;
        _ = try observed.run.owner.controlTickLiveChronologyV1(f.rt.max_control_drain, fixture.capture.sink());
        try t.expectError(error.Poisoned, fixture.capture.encodeStructural(fixture.bytes));
    }
}

fn rehashCapturedFrame(frame: []u8) void {
    var hash: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(frame[0 .. frame.len - 32], &hash, .{});
    @memcpy(frame[frame.len - 32 ..], &hash);
}

test "actual capture byte codec rejects forged Input tag length position and accepted worker link" {
    const bank = try buildStreamBank();
    defer a.free(bank);
    const rig = try authoringRig(bank);
    defer rig.finishChronology() catch @panic("capture codec mutation fixture retained custody");
    var fixture = try TickCaptureFixture.init();
    defer fixture.deinit();
    try runCapturedTicks(rig, &fixture);
    const encoded = try fixture.capture.encodeStructural(fixture.bytes);
    const original = try a.dupe(u8, encoded);
    defer a.free(original);
    const identity = fixture.capture.header.chronology.identity;
    const limits: live_capture.format.Limits = .{ .max_bytes = fixture.bytes.len, .max_records = fixture.records.len };
    for (0..4) |mutation| {
        @memcpy(fixture.bytes[0..original.len], original);
        var decoder = try live_capture.format.Decoder.init(fixture.bytes[0..live_capture.format.header_size], identity, limits);
        var offset: usize = live_capture.format.header_size;
        var exercised = false;
        while (offset < original.len) {
            const length = std.mem.readInt(u32, fixture.bytes[offset..][0..4], .little);
            const frame = fixture.bytes[offset..][0..length];
            const tag = frame[4];
            if ((mutation < 3 and tag == 10) or (mutation == 3 and tag == 5 and frame[81] == 1)) {
                switch (mutation) {
                    0 => {
                        frame[75 + 24] = 255;
                        frame[75 + 25] = 255;
                    }, // Input tag
                    1 => frame[73] ^= 1, // explicit canonical Input byte length
                    2 => frame[75 + 16] ^= 1, // actual Input order
                    3 => frame[64 + 84] ^= 1, // accepted worker_job link
                    else => unreachable,
                }
                rehashCapturedFrame(frame);
                if (decoder.next(frame)) |_| return error.ExpectedCaptureMutationFailure else |_| {}
                try t.expectError(error.Poisoned, decoder.next(frame));
                exercised = true;
                break;
            }
            _ = try decoder.next(frame);
            offset += length;
        }
        try t.expect(exercised);
    }
}

test "unknown callback failure reason is not assigned a guessed protocol code" {
    var fixture = try TickCaptureFixture.init();
    defer fixture.deinit();
    const sink = fixture.capture.sink();
    sink.event.?(sink.context, .{ .begin = .{ .tick = 6, .entry_frame = 10 } });
    sink.event.?(sink.context, .{ .phase = .collect });
    sink.event.?(sink.context, .{ .failure = .{ .origin = .collect_owner, .reason = error.ThisReasonHasNoWireCode } });
    try t.expectEqual(error.Unsupported, fixture.capture.failure.?);
    try t.expectError(error.Poisoned, fixture.capture.encodeStructural(fixture.bytes));
}

test "actual captured preparation frame mismatch retains exact detail and rejects rehashed impossible witnesses" {
    const bank = try buildStreamBank();
    defer a.free(bank);
    const rig = try authoringRig(bank);
    defer rig.finishChronology() catch @panic("captured frame defer fixture retained custody");
    var fixture = try TickCaptureFixture.init();
    defer fixture.deinit();
    _ = try rig.run.owner.start(rig.run.bank.?, f.state);
    var cut: LegacyFrameCut = .{ .renderer = rig.run.renderer };
    rig.run.owner.test_tick_hook = .{ .context = &cut, .call = LegacyFrameCut.hook };
    defer rig.run.owner.test_tick_hook = null;
    const outcome = try rig.run.owner.controlTickLiveChronologyV1(f.rt.max_control_drain, fixture.capture.sink());
    rig.run.owner.test_tick_hook = null;
    try t.expect(cut.reached and outcome.deferred != null);
    try t.expect(fixture.capture.failure == null);
    var found = false;
    for (fixture.capture.retained()) |record| if (record.payload == .preparation_defer) {
        const value = record.payload.preparation_defer;
        try t.expectEqual(@as(u32, 100), value.reason);
        try t.expectEqual(outcome.deferred.?.control_tick, value.tick);
        try t.expectEqual(outcome.deferred.?.accepted_control_frame, value.frame);
        try t.expect(value.detail == .availability);
        try t.expectEqual(@as(u8, 2), value.detail.availability.reason);
        try t.expectEqual(outcome.deferred.?.observation.requested_frame, value.detail.availability.requested_frame);
        try t.expectEqual(outcome.deferred.?.observation.observed_frame, value.detail.availability.observed_frame);
        try t.expectEqual(outcome.deferred.?.observation.sequence_before, value.detail.availability.sequence_before);
        try t.expectEqual(outcome.deferred.?.observation.sequence_after, value.detail.availability.sequence_after);
        found = true;
    };
    try t.expect(found);
    const encoded = try fixture.capture.encodeStructural(fixture.bytes);
    const original = try a.dupe(u8, encoded);
    defer a.free(original);
    for (0..5) |mutation| {
        @memcpy(fixture.bytes[0..original.len], original);
        var decoder = try live_capture.format.Decoder.init(fixture.bytes[0..live_capture.format.header_size], fixture.capture.header.chronology.identity, .{ .max_bytes = fixture.bytes.len, .max_records = fixture.records.len });
        var offset: usize = live_capture.format.header_size;
        var mutated = false;
        while (offset < original.len) {
            const length = std.mem.readInt(u32, fixture.bytes[offset..][0..4], .little);
            const frame = fixture.bytes[offset..][0..length];
            if (frame[4] == 11) {
                var payload_decoder: f.music.trace.codec.Decoder = .{ .bytes = frame[64 .. length - 32] };
                var value = try payload_decoder.get(live_capture.grammar.PreparationDefer);
                try payload_decoder.finish();
                switch (mutation) {
                    0 => value.reason = 101,
                    1 => value.detail.availability.sequence_before = 1,
                    2 => value.detail.availability.observed_frame = value.detail.availability.requested_frame,
                    3 => value.detail.availability.reason = 1,
                    4 => value.detail.availability.stage = 2,
                    else => unreachable,
                }
                var payload_encoder: f.music.trace.codec.Encoder = .{ .bytes = frame[64 .. length - 32] };
                try payload_encoder.put(value);
                try t.expectEqual(payload_encoder.bytes.len, payload_encoder.offset);
                rehashCapturedFrame(frame);
                try t.expectError(error.InvalidOutcome, decoder.next(frame));
                mutated = true;
                break;
            }
            _ = try decoder.next(frame);
            offset += length;
        }
        try t.expect(mutated);
    }
}

test "actual captured snapshot failure overrides deferred end while retaining both reached causes" {
    const bank = try buildStreamBank();
    defer a.free(bank);
    const rig = try authoringRig(bank);
    defer rig.finishChronology() catch @panic("captured snapshot failure retained custody");
    var fixture = try TickCaptureFixture.init();
    defer fixture.deinit();
    _ = try rig.run.owner.controlTickLiveChronologyV1(f.rt.max_control_drain, fixture.capture.sink());
    const first = rig.run.control.acquireSnapshot();
    var first_held = true;
    defer if (first_held) first.release();
    _ = try rig.run.owner.controlTickLiveChronologyV1(f.rt.max_control_drain, fixture.capture.sink());
    const second = rig.run.control.acquireSnapshot();
    var second_held = true;
    defer if (second_held) second.release();
    _ = try rig.run.owner.controlTickLiveChronologyV1(f.rt.max_control_drain, fixture.capture.sink());
    var cut: LegacyFrameCut = .{ .renderer = rig.run.renderer };
    rig.run.owner.test_tick_hook = .{ .context = &cut, .call = LegacyFrameCut.hook };
    defer rig.run.owner.test_tick_hook = null;
    _ = try rig.run.owner.start(rig.run.bank.?, f.state);
    try t.expectError(error.SnapshotBusy, rig.run.owner.controlTickLiveChronologyV1(f.rt.max_control_drain, fixture.capture.sink()));
    rig.run.owner.test_tick_hook = null;
    first.release();
    first_held = false;
    second.release();
    second_held = false;
    try t.expect(cut.reached and fixture.capture.failure == null);
    var deferrals: usize = 0;
    var failures: usize = 0;
    for (fixture.capture.retained()) |record| switch (record.payload) {
        .preparation_defer => deferrals += 1,
        .failure => |failure| {
            try t.expectEqual(.snapshot, failure.origin);
            try t.expectEqual(@intFromEnum(live_capture.Reason.snapshot_busy), failure.reason);
            failures += 1;
        },
        else => {},
    };
    try t.expectEqual(@as(usize, 1), deferrals);
    try t.expectEqual(@as(usize, 1), failures);
    const last = fixture.capture.retained()[fixture.capture.count - 1].payload.end;
    try t.expectEqual(.failed, last.outcome);
    try t.expectEqual(@intFromEnum(live_capture.Reason.snapshot_busy), last.reason);
    _ = try fixture.capture.encodeStructural(fixture.bytes);
}

test "captured Input acceptance decoder survives reuse and overwrite of one frame buffer" {
    const bank = try buildStreamBank();
    defer a.free(bank);
    const rig = try authoringRig(bank);
    defer rig.finishChronology() catch @panic("reusable decoder fixture retained custody");
    var fixture = try TickCaptureFixture.init();
    defer fixture.deinit();
    try runCapturedTicks(rig, &fixture);
    const encoded = try fixture.capture.encodeStructural(fixture.bytes);
    var decoder = try live_capture.format.Decoder.init(encoded[0..live_capture.format.header_size], fixture.capture.header.chronology.identity, .{ .max_bytes = fixture.bytes.len, .max_records = fixture.records.len });
    var scratch: [live_capture.format.max_input_frame_size]u8 = undefined;
    var offset: usize = live_capture.format.header_size;
    var workers: usize = 0;
    while (offset < encoded.len) {
        const length = std.mem.readInt(u32, encoded[offset..][0..4], .little);
        @memcpy(scratch[0..length], encoded[offset..][0..length]);
        const event = try decoder.next(scratch[0..length]);
        if (event == .record and event.record.payload == .retained_input) {
            const input = try live_capture.grammar.decodeInput(event.record.payload.retained_input.bytes);
            if (input.payload == .worker) workers += 1;
        }
        // The next decoder call must rely only on copied pending numeric keys.
        @memset(&scratch, 0xa5);
        offset += length;
    }
    try t.expect(workers >= 4);
    try decoder.eof();
}
// Same-build, test-only controlled-overlap baseline. This records a constrained
// host recipe, not an arbitrary concurrent Host tape or a public replay profile.
// Exactly one role executes at a time. Control may be suspended at after_scan
// while a direct Render256 call completes; the persistent Worker stays parked.
const ControlledReplay = ControlledReplayFor(false);
const LifecycleReplay = ControlledReplayFor(true);
fn ControlledReplayFor(comptime lifecycle: bool) type {
    return struct {
        const Self = @This();
        const C = if (lifecycle) @import("controlled_packet.zig").Lifecycle else @import("controlled_packet.zig");
        const CR = if (lifecycle) @import("controlled_packet_reader.zig").Lifecycle else @import("controlled_packet_reader.zig");
        const CS = if (lifecycle) @import("controlled_comparison.zig").Lifecycle else @import("controlled_comparison.zig");
        const CA = @import("controlled_comparison_adapter.zig");
        const stream = f.rt.streaming.stream;
        const trace = f.music.trace;
        const sha = std.crypto.hash.sha2.Sha256;
        const packet_capacity = 1024 * 1024;
        const operation_limit = 32768;
        const file_limit = 512 * 1024 * 1024;
        const Kind = enum(u8) { start = 1, worker = 2, tick = 3, render = 4, stop = 5, terminal = 255 };
        const Role = enum(u8) { control, render, worker };
        const Clock = struct {
            operation: u64 = 0,
            stage: stream.WorkerClockStage = .begin,
            job: u64 = 0,
            sample: stream.OfflineClockSample = .{ .value = 0, .available = false },
        };
        const Bootstrap = C.Bootstrap;
        fn bootstrap(rig: *AuthoringRig) Bootstrap {
            const service = rig.run.owner.owned_streaming.?;
            return .{
                .owner_tick = rig.run.owner.tick,
                .control_frame = rig.run.owner.control_frame,
                .stream_control_tick = rig.run.control.stream_control_tick,
                .scheduled_frame = rig.run.control.scheduled.render_frame.load(.acquire),
                .renderer_frame = rig.run.renderer.renderFrame(),
                .observation_sequence = service.observation_sequence.load(.acquire),
                .observation_frame = service.observation_frame.load(.acquire),
                .next_job = service.next_job,
                .next_snapshot = service.next_snapshot,
                .throughput_available = service.throughput.frames_per_second != null,
                .throughput_value = service.throughput.frames_per_second orelse 0,
                .throughput_version = service.throughput.version,
            };
        }
        const Header = struct {
            magic: [8]u8 = "SMECTR01".*,
            version: u16 = 2,
            max_cuts_per_tick: u8 = 1,
            source_hash: [32]u8,
            bank: f.music.MusicBankRefV1,
            bootstrap: Bootstrap,
            sample_rate: u32 = 48000,
            quantum: u32 = 256,
            channels: u16 = 2,
        };
        const Operation = struct {
            sequence: u64 = 0,
            kind: Kind,
            argument: u64 = 0,
            allow_cut: bool = false,
            cut_limit: u8 = 0,
            cut_count: u8 = 0,
            cuts: [2]u64 = .{ 0, 0 },
            accepted_tick: u64 = 0,
            accepted_frame_count: u16 = 0,
            accepted_first_frame: u64 = 0,
            accepted_last_frame: u64 = 0,
            clock_count: u8 = 0,
            clocks: [2]Clock = @splat(.{}),
            checkpoints: u64 = 0,
            after_scans: u64 = 0,
            frame_before: u64 = 0,
            frame_after: u64 = 0,
            payload_bytes: u32 = 0,
            has_ticket: bool = false,
            ticket: f.music.MusicRequestTicketV1 = std.mem.zeroes(f.music.MusicRequestTicketV1),
        };
        rig: *AuthoringRig = undefined,
        header: Header = undefined,
        actual: [packet_capacity]u8 = undefined,
        expected: [packet_capacity]u8 = undefined,
        trace_inputs: [4096]trace.Input = undefined,
        trace_schedule: [4096]trace.ScheduleEntry = undefined,
        used: usize = 0,
        current: Operation = .{ .kind = .terminal },
        role: Role = .control,
        active: bool = false,
        replaying: bool = false,
        worker_end_attached: bool = false,
        worker_end_attempts: u64 = 0,
        worker_end_thread: ?std.Thread.Id = null,
        consumed_clocks: usize = 0,
        actual_clocks: [2]Clock = @splat(.{}),
        actual_clock_count: usize = 0,
        observed_cuts: [2]u64 = .{ 0, 0 },
        observed_cut_count: u8 = 0,
        accepted_tick: u64 = 0,
        accepted_frame_count: u16 = 0,
        accepted_first_frame: u64 = 0,
        accepted_last_frame: u64 = 0,
        multi_frame_ticks: u64 = 0,
        first_multi_tick: u64 = 0,
        first_multi_frame: u64 = 0,
        last_multi_frame: u64 = 0,
        observed_checkpoints: u64 = 0,
        readiness_outer_points: u64 = 0,
        initial_readiness_inputs: usize = 0,
        initial_readiness_assets: [4]u64 = @splat(0),
        initial_readiness_high: [4]bool = @splat(false),
        after_scans: u64 = 0,
        failure: ?anyerror = null,
        start_ticket: ?f.music.MusicRequestTicketV1 = null,
        stop_ticket: ?f.music.MusicRequestTicketV1 = null,
        canonical_start_ticket: ?f.music.MusicRequestTicketV1 = null,
        canonical_stop_ticket: ?f.music.MusicRequestTicketV1 = null,
        start_terminal: bool = false,
        stop_terminal: bool = false,
        stop_accepted: usize = 0,
        stop_terminal_count: usize = 0,
        cut_count: u64 = 0,
        pcm_frames: u64 = 0,
        pcm_digest: sha = sha.init(.{}),
        input_digest: sha = sha.init(.{}),
        schedule_digest: sha = sha.init(.{}),
        audible: bool = false,
        input_count: u64 = 0,
        schedule_count: u64 = 0,
        operations: u64 = 0,
        offset: u64 = 0,
        file_bytes: u64 = 0,
        oracle_source_bytes: u64 = 0,
        digest: sha = sha.init(.{}),
        last_worker_result: bool = false,
        last_snapshot_faults: ?u64 = null,
        compact_actual: [C.block_capacity]u8 = undefined,
        compact_expected: [C.block_capacity]u8 = undefined,
        compact_buffer: C.Buffer = undefined,
        compact_header: C.Header = undefined,
        compact_decoder: CR.Decoder = undefined,
        compact_guide: CR.Guide = undefined,
        compact_call_cursor: usize = 0,
        compact_enabled: bool = false,
        compact_file: ?std.Io.File = null,
        control_file: ?std.Io.File = null,
        control_fixture: ?*TickCaptureFixture = null,
        compact_bytes: u64 = 0,
        compact_offset: u64 = 0,
        compact_digest: sha = sha.init(.{}),
        compact_read_digest: sha = sha.init(.{}),
        compact_block_length: usize = 0,
        control_bytes: u64 = 0,
        control_chunks: u64 = 0,
        control_digest: sha = sha.init(.{}),
        peak_compact_block: usize = 0,
        peak_operation_points: u32 = 0,
        peak_operation_calls: u32 = 0,
        compact_main_serial: u64 = 0,
        expected_compact_terminal: ?C.Terminal = null,

        comparison_file: ?std.Io.File = null,
        comparison_buffer: CS.Buffer = undefined,
        comparison_bytes: u64 = 0,
        comparison_offset: u64 = 0,
        comparison_source_bytes: u64 = 0,
        comparison_digest: sha = sha.init(.{}),
        comparison_read_digest: sha = sha.init(.{}),
        comparison_block_length: usize = 0,
        comparison_expected_terminal: ?ComparisonTerminal = null,
        comparison_peak_bytes: usize = 0,
        comparison_peak_records: u64 = 0,
        comparison_block_literals: u64 = 0,
        process_owner_created: bool = false,
        process_teardown_completed: bool = false,
        process_failure_operation: ?u64 = null,
        process_failure_host_serial: ?u64 = null,

        life: LifecycleState = if (lifecycle) .{} else {},

        lifecycle_compiled: if (lifecycle) []const u8 else void = if (lifecycle) &.{} else {},

        const ComparisonHeader = struct {
            magic: [8]u8 = if (lifecycle) "SMECMP02".* else "SMECMP01".*,
            version: u16 = if (lifecycle) 2 else 1,
            comparison_only: bool = true,
            compact_header_hash: [32]u8,
            max_bytes: u64 = file_limit,
            max_record: u32 = 4096,
            max_block: u32 = packet_capacity,
        };
        const comparison_header_bytes = C.codec.maxSize(ComparisonHeader) + 32;
        const ComparisonTerminal = struct {
            marker: [8]u8 = if (lifecycle) "SMECMPE2".* else "SMECMPE1".*,
            blocks: u64,
            append_sequence: u64,
            covered_sequence: u64,
            literal_sequence: u64,
            total_bytes: u64,
            body_hash: [32]u8,
            compact_hash: [32]u8,
            control_hash: [32]u8,
            pcm_hash: [32]u8,
            input_hash: [32]u8,
            schedule_hash: [32]u8,
            pcm_frames: u64,
            inputs: u64,
            schedule: u64,
            owner_destroyed: bool = true,
            worker_joined: bool = true,
            never_started: if (lifecycle) bool else void = if (lifecycle) false else {},
            provider_closed: bool = true,
        };
        const comparison_terminal_bytes = C.codec.maxSize(ComparisonTerminal) + 32;
        fn comparisonHeader(self: *Self) !ComparisonHeader {
            var compact: [C.header_bytes]u8 = undefined;
            try C.encodeHeader(self.compact_header, &compact);
            return .{ .compact_header_hash = C.hash(&compact) };
        }
        fn comparisonEncode(comptime T: type, value: T, bytes: []u8) ![]const u8 {
            const size = C.codec.maxSize(T);
            if (bytes.len < size + 32) return error.ComparisonBudget;
            var encoder: C.codec.Encoder = .{ .bytes = bytes[0..size] };
            try encoder.put(value);
            if (encoder.offset != size) return error.ComparisonNoncanonical;
            @memcpy(bytes[size..][0..32], &C.hash(bytes[0..size]));
            return bytes[0 .. size + 32];
        }
        fn comparisonDecode(comptime T: type, bytes: []const u8) !T {
            const size = C.codec.maxSize(T);
            if (bytes.len != size + 32 or !std.mem.eql(u8, bytes[size..], &C.hash(bytes[0..size]))) return error.ComparisonHash;
            var decoder: C.codec.Decoder = .{ .bytes = bytes[0..size] };
            const result = try decoder.get(T);
            try decoder.finish();
            return result;
        }
        fn startComparison(self: *Self) !void {
            if (self.comparison_file == null) return;
            self.comparison_buffer = CS.Buffer.init(&self.actual);
            self.comparison_digest = sha.init(.{});
            self.comparison_read_digest = sha.init(.{});
            self.comparison_bytes = 0;
            self.comparison_offset = comparison_header_bytes;
            self.comparison_peak_bytes = 0;
            self.comparison_peak_records = 0;
            var storage: [comparison_header_bytes]u8 = undefined;
            const bytes = try comparisonEncode(ComparisonHeader, try self.comparisonHeader(), &storage);
            self.comparison_read_digest.update(bytes);
            try self.writeComparison(bytes);
        }
        fn comparisonBudget(parts: [4]u64) !void {
            var remaining: u64 = file_limit;
            for (parts) |part| {
                if (part > remaining) return error.ComparisonFileBudget;
                remaining -= part;
            }
        }
        fn writeComparison(self: *Self, bytes: []const u8) !void {
            if (self.comparison_bytes > file_limit or bytes.len > file_limit - self.comparison_bytes)
                return error.ComparisonFileBudget;
            try comparisonBudget(.{ self.comparison_bytes + bytes.len, self.compact_bytes, self.control_bytes, self.file_bytes });
            if (!self.replaying) try self.comparison_file.?.writeStreamingAll(t.io, bytes);
            self.comparison_digest.update(bytes);
            self.comparison_bytes += bytes.len;
        }
        fn beginComparison(self: *Self, expected: ?[]const u8) !void {
            if (self.comparison_file == null) return;
            self.comparison_block_literals = self.comparison_buffer.state.literal_sequence;
            try self.comparison_buffer.begin(self.operations + 1, self.compact_buffer.state.host_serial + 1, expected);
        }
        fn finishComparisonBlock(self: *Self, actual: Operation) !void {
            if (self.comparison_file == null) return;
            const bytes = try self.comparison_buffer.finish(CA.summary(actual));
            self.comparison_peak_records = @max(self.comparison_peak_records, self.comparison_buffer.state.literal_sequence - self.comparison_block_literals);
            self.comparison_peak_bytes = @max(self.comparison_peak_bytes, bytes.len);
            try self.writeComparison(bytes);
        }
        fn comparisonValidate(captured_record: CS.Record) anyerror!void {
            if (lifecycle) return lifecycleValidateLiteral(captured_record);
            try CA.validate(captured_record.tag, captured_record.payload);
        }
        fn readComparisonBlock(self: *Self) ![]const u8 {
            const file = self.comparison_file.?;
            if (self.comparison_offset > file_limit - 4 or
                try file.readPositionalAll(t.io, self.expected[0..4], self.comparison_offset) != 4)
                return error.ComparisonTruncated;
            const length = std.mem.readInt(u32, self.expected[0..4], .little);
            if (length < 32 or length > self.expected.len or length > file_limit - self.comparison_offset)
                return error.ComparisonBlockBudget;
            if (try file.readPositionalAll(t.io, self.expected[4..length], self.comparison_offset + 4) != length - 4)
                return error.ComparisonTruncated;
            self.comparison_offset += length;
            self.comparison_block_length = length;
            self.comparison_read_digest.update(self.expected[0..length]);
            return self.expected[0..length];
        }
        fn readComparisonTerminal(self: *Self) !ComparisonTerminal {
            var storage: [comparison_terminal_bytes]u8 = undefined;
            if (self.comparison_offset > file_limit - storage.len or
                try self.comparison_file.?.readPositionalAll(t.io, &storage, self.comparison_offset) != storage.len)
                return error.ComparisonTruncated;
            const terminal = try comparisonDecode(ComparisonTerminal, &storage);
            self.comparison_offset += storage.len;
            self.comparison_read_digest.update(&storage);
            return terminal;
        }
        fn preflightComparison(self: *Self, expected_hash: [32]u8, expected_bytes: u64) !void {
            if (self.comparison_file == null) return;
            try t.expect(self.operations == 0 and !self.active and self.start_ticket == null and self.stop_ticket == null);
            var header_bytes: [comparison_header_bytes]u8 = undefined;
            if (try self.comparison_file.?.readPositionalAll(t.io, &header_bytes, 0) != header_bytes.len)
                return error.ComparisonTruncated;
            const header = try comparisonDecode(ComparisonHeader, &header_bytes);
            if (!std.meta.eql(header, try self.comparisonHeader())) return error.ComparisonIdentity;
            self.comparison_offset = header_bytes.len;
            self.comparison_read_digest = sha.init(.{});
            self.comparison_read_digest.update(&header_bytes);
            self.compact_offset = C.header_bytes;
            self.compact_read_digest = sha.init(.{});
            var compact_header: [C.header_bytes]u8 = undefined;
            try C.encodeHeader(self.compact_header, &compact_header);
            self.compact_read_digest.update(&compact_header);
            var compact_decoder: CR.Decoder = .{ .header = self.compact_header };
            var decoder: CS.Decoder = .{};
            var native_preflight: LifecycleNativePreflight = if (lifecycle) .{} else {};
            var checked_control_bytes: u64 = 0;
            while (true) {
                const compact = try self.readCompactBlock();
                const guide = try compact_decoder.decodeBlock(compact);
                if (guide.terminal) |closed| {
                    checked_control_bytes = closed.control_bytes;
                    const body_hash = digestValue(self.comparison_read_digest);
                    const terminal = try self.readComparisonTerminal();
                    if (!std.mem.eql(u8, &terminal.marker, if (lifecycle) "SMECMPE2" else "SMECMPE1") or
                        terminal.blocks != decoder.state.blocks or terminal.append_sequence != decoder.state.append_sequence or
                        terminal.covered_sequence != decoder.state.covered_sequence or terminal.literal_sequence != decoder.state.literal_sequence or
                        terminal.total_bytes != self.comparison_offset or !std.mem.eql(u8, &terminal.body_hash, &body_hash) or
                        !std.mem.eql(u8, &terminal.compact_hash, &digestValue(self.compact_read_digest)) or
                        !std.mem.eql(u8, &terminal.control_hash, &closed.control_hash) or
                        !terminal.owner_destroyed or !(if (lifecycle) terminal.worker_joined == closed.worker_joined and terminal.never_started == closed.never_started else terminal.worker_joined) or !terminal.provider_closed)
                        return error.ComparisonTerminal;
                    self.comparison_expected_terminal = terminal;
                    break;
                }
                const block = try self.readComparisonBlock();
                _ = try decoder.decodeBlock(block, compact, &guide, comparisonValidate);
                if (lifecycle) try lifecycleValidateNativeBlock(&native_preflight, block, compact, &guide);
            }
            var extra: [1]u8 = undefined;
            if (try self.comparison_file.?.readPositionalAll(t.io, &extra, self.comparison_offset) != 0)
                return error.ComparisonExtraBytes;
            if (self.comparison_offset != expected_bytes or !std.mem.eql(u8, &expected_hash, &digestValue(self.comparison_read_digest)))
                return error.ComparisonSourceHash;
            try comparisonBudget(.{ self.comparison_offset, self.compact_offset, checked_control_bytes, self.oracle_source_bytes });
            try t.expect(self.operations == 0 and !self.active and self.start_ticket == null and self.stop_ticket == null);
        }
        fn finishComparison(self: *Self) !void {
            if (self.comparison_file == null) return;
            const state = self.comparison_buffer.state;
            const terminal: ComparisonTerminal = .{
                .blocks = state.blocks,
                .append_sequence = state.append_sequence,
                .covered_sequence = state.covered_sequence,
                .literal_sequence = state.literal_sequence,
                .total_bytes = self.comparison_bytes + comparison_terminal_bytes,
                .body_hash = digestValue(self.comparison_digest),
                .compact_hash = digestValue(self.compact_digest),
                .control_hash = digestValue(self.control_digest),
                .pcm_hash = digestValue(self.pcm_digest),
                .input_hash = digestValue(self.input_digest),
                .schedule_hash = digestValue(self.schedule_digest),
                .pcm_frames = self.pcm_frames,
                .inputs = self.input_count,
                .schedule = self.schedule_count,
                .worker_joined = if (lifecycle) self.life.worker_joined else true,
                .never_started = if (lifecycle) self.life.never_started else {},
            };
            if (self.replaying) try t.expectEqualDeep(self.comparison_expected_terminal.?, terminal);
            var storage: [comparison_terminal_bytes]u8 = undefined;
            try self.writeComparison(try comparisonEncode(ComparisonTerminal, terminal, &storage));
        }

        const PM = if (lifecycle) @import("controlled_process_manifest.zig").Lifecycle else @import("controlled_process_manifest.zig");
        const ProcessBundle = struct {
            directory: std.Io.Dir,
            manifest: PM.Manifest,
            bank: std.Io.File,
            compact: std.Io.File,
            control: std.Io.File,
            comparison: std.Io.File,
            compiled: []u8,
            fn close(self: *ProcessBundle) void {
                a.free(self.compiled);
                self.comparison.close(t.io);
                self.control.close(t.io);
                self.compact.close(t.io);
                self.bank.close(t.io);
                self.directory.close(t.io);
            }
        };
        fn processId() u64 {
            return @intCast(std.os.linux.getpid());
        }
        fn processManifest(self: *Self, compiled: []const u8) !PM.Manifest {
            var header: [C.header_bytes]u8 = undefined;
            try C.encodeHeader(self.compact_header, &header);
            const manifest: PM.Manifest = .{
                .original_pid = processId(),
                .compact_header_sha256 = C.hash(&header),
                .executable_sha256 = self.compact_header.identity.build,
                .compiled_bank = .{ .bytes = compiled.len, .sha256 = C.hash(compiled) },
                .compact = .{ .bytes = self.compact_bytes, .sha256 = digestValue(self.compact_digest) },
                .control = .{ .bytes = self.control_bytes, .sha256 = digestValue(self.control_digest) },
                .comparison = .{ .bytes = self.comparison_bytes, .sha256 = digestValue(self.comparison_digest) },
                .operations = self.operations,
                .pcm_frames = self.pcm_frames,
                .input_count = self.input_count,
                .schedule_count = self.schedule_count,
                .pcm_sha256 = digestValue(self.pcm_digest),
                .input_sha256 = digestValue(self.input_digest),
                .schedule_sha256 = digestValue(self.schedule_digest),
                .two_cut_mode = self.header.max_cuts_per_tick == 2,
                .cuts = self.cut_count,
                .multi_frame_ticks = self.multi_frame_ticks,
                .first_multi_tick = self.first_multi_tick,
                .accepted_first = self.first_multi_frame,
                .accepted_last = self.last_multi_frame,
            };
            try PM.validate(manifest);
            return manifest;
        }
        fn writeProcessManifest(self: *Self, directory: std.Io.Dir, manifest: PM.Manifest) !void {
            var bytes: [PM.manifest_bytes]u8 = undefined;
            try PM.encode(manifest, &bytes);
            const file = try directory.createFile(t.io, "recording.partial", .{ .read = true, .exclusive = true });
            {
                defer file.close(t.io);
                try file.writeStreamingAll(t.io, &bytes);
                try file.sync(t.io);
                try self.verifyExport(file, bytes.len, C.hash(&bytes));
            }
            // This is a completed recording, never a replay-success marker.
            try directory.renamePreserve("recording.partial", directory, "recording.bin", t.io);
        }
        fn exportProcessRecording(self: *Self, output: []const u8, compiled: []const u8) !void {
            if (!std.fs.path.isAbsolute(output)) return error.ControlledExportAbsoluteRequired;
            if (lifecycle) try self.requireLifecycleProcessComplete();
            const manifest = try self.processManifest(compiled);
            var base = try std.Io.Dir.openDirAbsolute(t.io, output, .{ .follow_symlinks = false });
            defer base.close(t.io);
            const child = if (lifecycle) "lifecycle-two-cut-recording" else if (manifest.two_cut_mode) "two-cut-recording" else "single-cut-recording";
            try base.createDir(t.io, child, .default_dir);
            var directory = try base.openDir(t.io, child, .{ .follow_symlinks = false });
            defer directory.close(t.io);
            try self.copyExport(directory, "compact.bin", self.compact_file.?, manifest.compact.bytes, manifest.compact.sha256);
            try self.copyExport(directory, "control.bin", self.control_file.?, manifest.control.bytes, manifest.control.sha256);
            try self.copyExport(directory, "comparison.bin", self.comparison_file.?, manifest.comparison.bytes, manifest.comparison.sha256);
            const bank = try directory.createFile(t.io, "compiled-bank.sme", .{ .read = true, .exclusive = true });
            {
                defer bank.close(t.io);
                try bank.writeStreamingAll(t.io, compiled);
                try bank.sync(t.io);
                try self.verifyExport(bank, manifest.compiled_bank.bytes, manifest.compiled_bank.sha256);
            }
            try self.writeProcessManifest(directory, manifest);
            try requireNoSuccess(directory);
            std.debug.print("controlled-process-recording: path={s}/{s} pid={d} executable={s} compact={d} control={d} comparison={d} bank={d} manifest={d} fresh_owners=0 replay_success=false\n", .{
                output,                 child,                  manifest.original_pid,     std.fmt.bytesToHex(manifest.executable_sha256, .lower),
                manifest.compact.bytes, manifest.control.bytes, manifest.comparison.bytes, manifest.compiled_bank.bytes,
                PM.manifest_bytes,
            });
        }
        fn requireNoSuccess(directory: std.Io.Dir) !void {
            const file = directory.openFile(t.io, "proof.json", .{ .mode = .read_only }) catch |err| {
                if (err == error.FileNotFound) return;
                return err;
            };
            file.close(t.io);
            return error.UnexpectedProcessSuccessMarker;
        }
        fn openProcessBundle(self: *Self, path: []const u8) !ProcessBundle {
            if (!std.fs.path.isAbsolute(path)) return error.ControlledExportAbsoluteRequired;
            var directory = try std.Io.Dir.openDirAbsolute(t.io, path, .{ .follow_symlinks = false });
            errdefer directory.close(t.io);
            return self.openProcessDirectory(directory);
        }
        /// Takes directory custody on success only; caller retains it on error.
        fn openProcessDirectory(self: *Self, directory: std.Io.Dir) !ProcessBundle {
            const manifest_file = try directory.openFile(t.io, "recording.bin", .{ .mode = .read_only });
            const manifest = blk: {
                defer manifest_file.close(t.io);
                var bytes: [PM.manifest_bytes]u8 = undefined;
                if ((try manifest_file.stat(t.io)).size != bytes.len or try manifest_file.readPositionalAll(t.io, &bytes, 0) != bytes.len)
                    return error.ProcessManifestLength;
                break :blk try PM.decode(&bytes);
            };
            if (manifest.original_pid == processId()) return error.ProcessMustBeIndependent;
            if (!std.mem.eql(u8, &manifest.executable_sha256, &try executableHash())) return error.ProcessExecutableIdentity;
            const bank = try directory.openFile(t.io, "compiled-bank.sme", .{ .mode = .read_only });
            errdefer bank.close(t.io);
            const compact = try directory.openFile(t.io, "compact.bin", .{ .mode = .read_only });
            errdefer compact.close(t.io);
            const control = try directory.openFile(t.io, "control.bin", .{ .mode = .read_only });
            errdefer control.close(t.io);
            const comparison = try directory.openFile(t.io, "comparison.bin", .{ .mode = .read_only });
            errdefer comparison.close(t.io);
            try self.verifyExport(bank, manifest.compiled_bank.bytes, manifest.compiled_bank.sha256);
            try self.verifyExport(compact, manifest.compact.bytes, manifest.compact.sha256);
            try self.verifyExport(control, manifest.control.bytes, manifest.control.sha256);
            try self.verifyExport(comparison, manifest.comparison.bytes, manifest.comparison.sha256);
            const compiled = try a.alloc(u8, @intCast(manifest.compiled_bank.bytes));
            errdefer a.free(compiled);
            if (try bank.readPositionalAll(t.io, compiled, 0) != compiled.len or !std.mem.eql(u8, &C.hash(compiled), &manifest.compiled_bank.sha256))
                return error.ProcessBankIdentity;
            return .{ .directory = directory, .manifest = manifest, .bank = bank, .compact = compact, .control = control, .comparison = comparison, .compiled = compiled };
        }
        fn preflightProcess(self: *Self, bundle: *const ProcessBundle, control_fixture: *TickCaptureFixture) !void {
            if (lifecycle) return self.preflightLifecycleProcess(bundle, control_fixture);
            const manifest = bundle.manifest;
            self.* = .{};
            var header_bytes: [C.header_bytes]u8 = undefined;
            if (try bundle.compact.readPositionalAll(t.io, &header_bytes, 0) != header_bytes.len) return error.CompactTruncated;
            const header = try C.decodeHeader(&header_bytes);
            if (!std.mem.eql(u8, &C.hash(&header_bytes), &manifest.compact_header_sha256) or
                !std.mem.eql(u8, &header.identity.build, &manifest.executable_sha256) or
                !std.mem.eql(u8, &header.compiled_bank_hash, &manifest.compiled_bank.sha256) or
                header.max_cuts != @as(u8, if (manifest.two_cut_mode) 2 else 1)) return error.ProcessHeaderIdentity;
            self.compact_header = header;
            self.header = .{ .source_hash = manifest.compiled_bank.sha256, .bank = header.bank.toPublic(), .bootstrap = header.bootstrap, .max_cuts_per_tick = header.max_cuts };
            self.compact_file = bundle.compact;
            self.control_file = bundle.control;
            self.comparison_file = bundle.comparison;
            self.comparison_source_bytes = manifest.comparison.bytes;
            self.control_fixture = control_fixture;
            try self.preflightCompact(manifest.compact.sha256, manifest.compact.bytes);
            try self.preflightComparison(manifest.comparison.sha256, manifest.comparison.bytes);
            const terminal = self.comparison_expected_terminal orelse return error.ComparisonTerminal;
            if (terminal.blocks != manifest.operations or terminal.pcm_frames != manifest.pcm_frames or
                terminal.inputs != manifest.input_count or terminal.schedule != manifest.schedule_count or
                !std.mem.eql(u8, &terminal.pcm_hash, &manifest.pcm_sha256) or
                !std.mem.eql(u8, &terminal.input_hash, &manifest.input_sha256) or
                !std.mem.eql(u8, &terminal.schedule_hash, &manifest.schedule_sha256)) return error.ProcessReferenceIdentity;
            // Parse and bind the actual owned bank before any runtime owner exists.
            const provider = try source_provider.Provider.create(a, bundle.compiled, .{});
            defer provider.destroy() catch @panic("unopened preflight provider retained custody");
            try t.expectEqualSlices(u8, &header.identity.bank, &provider.loaded.content_hash);
            try t.expectEqual(@as(usize, f.resource_count), provider.stream_count);
            for (try orderedStemIndices(provider), 0..) |sound_index, index| {
                const sound = provider.loaded.tables.sounds[sound_index];
                try t.expectEqual(header.source_ids[index], sound.key.id);
                try t.expectEqualSlices(u8, &header.identity.sources[index], &sound.audio_hash);
            }
            try t.expect(!self.process_owner_created and self.operations == 0 and self.start_ticket == null and self.stop_ticket == null);
        }
        fn freshProcess(self: *Self, bundle: *const ProcessBundle) !void {
            if (lifecycle) return self.freshLifecycleProcess(bundle);
            const manifest = bundle.manifest;
            const fresh = try authoringRigWithGate(bundle.compiled);
            self.process_owner_created = true;
            var alive = true;
            var attached = false;
            defer if (alive) {
                if (attached) self.detach();
                fresh.finishChronology() catch @panic("process replay failed while actual custody remains");
                self.process_teardown_completed = true;
            };
            // All expected fields are checked against genuinely initialized state.
            attached = true;
            try self.attach(fresh, true);
            try t.expectEqualDeep(self.compact_header.bootstrap, bootstrap(fresh));
            try t.expectEqualSlices(u8, &self.compact_header.identity.bank, &fresh.provider.loaded.content_hash);
            try t.expectEqualSlices(u8, &self.compact_header.service_profile_hash, &fresh.run.owner.owned_streaming.?.profile.hash());
            try t.expectEqual(self.compact_header.seed, fresh.run.owner.config_v1.seed);
            try t.expectEqual(self.compact_header.context, fresh.run.owner.config_v1.context);
            try t.expectEqual(@as(usize, f.resource_count), fresh.provider.stream_count);
            for (try orderedStemIndices(fresh.provider), 0..) |sound_index, index| {
                const sound = fresh.provider.loaded.tables.sounds[sound_index];
                try t.expectEqual(self.compact_header.source_ids[index], sound.key.id);
                try t.expectEqualSlices(u8, &self.compact_header.identity.sources[index], &sound.audio_hash);
            }
            try self.startCompact();
            try self.startComparison();
            try self.replayRecipe(null);
            self.detach();
            attached = false;
            fresh.finishChronology() catch @panic("process replay final free retained actual custody");
            alive = false;
            self.process_teardown_completed = true;
            try self.finishCompact();
            try self.finishComparison();
            try t.expectEqual(manifest.operations, self.operations);
            try t.expectEqual(manifest.pcm_frames, self.pcm_frames);
            try t.expectEqual(manifest.input_count, self.input_count);
            try t.expectEqual(manifest.schedule_count, self.schedule_count);
            try t.expectEqual(manifest.cuts, self.cut_count);
            try t.expectEqual(manifest.multi_frame_ticks, self.multi_frame_ticks);
            try t.expectEqual(manifest.first_multi_tick, self.first_multi_tick);
            try t.expectEqual(manifest.accepted_first, self.first_multi_frame);
            try t.expectEqual(manifest.accepted_last, self.last_multi_frame);
            try t.expectEqual(manifest.compact.bytes, self.compact_bytes);
            try t.expectEqual(manifest.control.bytes, self.control_bytes);
            try t.expectEqual(manifest.comparison.bytes, self.comparison_bytes);
            try t.expectEqualSlices(u8, &manifest.compact.sha256, &digestValue(self.compact_digest));
            try t.expectEqualSlices(u8, &manifest.control.sha256, &digestValue(self.control_digest));
            try t.expectEqualSlices(u8, &manifest.comparison.sha256, &digestValue(self.comparison_digest));
            try t.expectEqualSlices(u8, &manifest.pcm_sha256, &digestValue(self.pcm_digest));
            try t.expectEqualSlices(u8, &manifest.input_sha256, &digestValue(self.input_digest));
            try t.expectEqualSlices(u8, &manifest.schedule_sha256, &digestValue(self.schedule_digest));
        }
        fn processProof(self: *Self, directory: std.Io.Dir, manifest: PM.Manifest) !void {
            try self.check();
            if (lifecycle) try self.requireLifecycleProcessComplete();
            if (!self.process_owner_created or !self.process_teardown_completed or manifest.original_pid == processId()) return error.ProcessProofIncomplete;
            try requireNoSuccess(directory);
            var manifest_bytes: [PM.manifest_bytes]u8 = undefined;
            try PM.encode(manifest, &manifest_bytes);
            const manifest_hex = std.fmt.bytesToHex(C.hash(&manifest_bytes), .lower);
            const executable_hex = std.fmt.bytesToHex(manifest.executable_sha256, .lower);
            const pcm_hex = std.fmt.bytesToHex(digestValue(self.pcm_digest), .lower);
            const input_hex = std.fmt.bytesToHex(digestValue(self.input_digest), .lower);
            const schedule_hex = std.fmt.bytesToHex(digestValue(self.schedule_digest), .lower);
            var storage: [PM.completion_allowance]u8 = undefined;
            var writer = std.Io.Writer.fixed(&storage);
            try std.json.Stringify.value(.{
                .schema = if (lifecycle) "sme-controlled-independent-process-proof-v2" else "sme-controlled-independent-process-proof-v1",
                .test_only = true,
                .public_profile = false,
                .publication_enabled = false,
                .scope = if (lifecycle) "same-build serially interleaved full controlled lifecycle; actual Provider/owner creation, gated load, four-required-stem two-cut Play/Stop, shutdown, owner destruction, Worker join and provider release" else "same-build serially interleaved post-load four-required-stem Play/Stop; real Gate Worker and captured after_scan Render256",
                .independent_concurrent_host = false,
                .full_lifecycle_captured = lifecycle,
                .public_replay_command = false,
                .recording_manifest_sha256 = manifest_hex[0..],
                .executable_sha256 = executable_hex[0..],
                .original_pid = manifest.original_pid,
                .fresh_pid = processId(),
                .separate_process_ids = true,
                .recording_process_exit_requires_runner_evidence = true,
                .actual_fresh_owner_teardown_completed = true,
                .strict_compact_control_and_all_comparison_bytes = true,
                .strict_pcm_sample_bits = true,
                .strict_canonical_inputs_and_schedule = true,
                .operations = self.operations,
                .pcm_frames = self.pcm_frames,
                .inputs = self.input_count,
                .schedule = self.schedule_count,
                .cuts = self.cut_count,
                .multi_frame_ticks = self.multi_frame_ticks,
                .first_multi_tick = self.first_multi_tick,
                .accepted_first = self.first_multi_frame,
                .accepted_last = self.last_multi_frame,
                .compact_bytes = self.compact_bytes,
                .control_bytes = self.control_bytes,
                .comparison_bytes = self.comparison_bytes,
                .pcm_sha256 = pcm_hex[0..],
                .input_sha256 = input_hex[0..],
                .schedule_sha256 = schedule_hex[0..],
                .digest_encodings = "PCM=u32LE actual f32 bits, interleaved; Input/Schedule=u32LE payload byte length + canonical trace.codec v2 payload, drain order",
                .preflight_comparison_mutants = 5,
                .actual_reframed_comparison_mutants = 2,
                .hashes_replace_literal_comparison = false,
                .custody = "runner-retained input files and exact executable; hashes establish consistency, not authenticity or immutable public-source authority",
                .directory_crash_durability_claimed = false,
            }, .{ .whitespace = .indent_2 }, &writer);
            try writer.writeByte('\n');
            const bytes = writer.buffered();
            const file = try directory.createFile(t.io, "proof.partial", .{ .read = true, .exclusive = true });
            {
                defer file.close(t.io);
                try file.writeStreamingAll(t.io, bytes);
                try file.sync(t.io);
                try self.verifyExport(file, bytes.len, C.hash(bytes));
            }
            try directory.renamePreserve("proof.partial", directory, "proof.json", t.io);
            std.debug.print("controlled-process-replay: pid={d} original_pid={d} operations={d} pcm_frames={d} inputs={d} schedule={d} first_multi_tick={d} accepted={d},{d} comparison_bytes={d} proof_sha256={s} strict_literal=true publication=false\n", .{
                processId(),           manifest.original_pid,  self.operations,       self.pcm_frames,       self.input_count,                          self.schedule_count,
                self.first_multi_tick, self.first_multi_frame, self.last_multi_frame, self.comparison_bytes, std.fmt.bytesToHex(C.hash(bytes), .lower),
            });
        }
        const ProcessMutation = enum { missing, duplicate, reordered, truncated, trailing, pcm, acceptance };
        fn fileBlob(self: *Self, file: std.Io.File) !PM.Blob {
            const length = (try file.stat(t.io)).size;
            if (length == 0 or length > file_limit) return error.ProcessManifestBudget;
            var digest = sha.init(.{});
            var offset: u64 = 0;
            while (offset < length) {
                const count: usize = @intCast(@min(@as(u64, 64 * 1024), length - offset));
                if (try file.readPositionalAll(t.io, self.expected[0..count], offset) != count) return error.ComparisonTruncated;
                digest.update(self.expected[0..count]);
                offset += count;
            }
            return .{ .bytes = length, .sha256 = digestValue(digest) };
        }
        fn mutateComparison(self: *Self, original: *const ProcessBundle, destination: std.Io.File, mutation: ProcessMutation) !void {
            self.comparison_file = original.comparison;
            self.comparison_offset = comparison_header_bytes;
            self.comparison_read_digest = sha.init(.{});
            _ = try self.readComparisonBlock();
            const first_end = self.comparison_offset;
            _ = try self.readComparisonBlock();
            const second_end = self.comparison_offset;
            const length = original.manifest.comparison.bytes;
            switch (mutation) {
                .missing => {
                    try self.copyRange(original.comparison, destination, 0, comparison_header_bytes);
                    try self.copyRange(original.comparison, destination, first_end, length - first_end);
                },
                .duplicate => {
                    try self.copyRange(original.comparison, destination, 0, first_end);
                    try self.copyRange(original.comparison, destination, comparison_header_bytes, length - comparison_header_bytes);
                },
                .reordered => {
                    try self.copyRange(original.comparison, destination, 0, comparison_header_bytes);
                    try self.copyRange(original.comparison, destination, first_end, second_end - first_end);
                    try self.copyRange(original.comparison, destination, comparison_header_bytes, first_end - comparison_header_bytes);
                    try self.copyRange(original.comparison, destination, second_end, length - second_end);
                },
                .truncated => try self.copyRange(original.comparison, destination, 0, length - 1),
                .trailing => {
                    try self.copyRange(original.comparison, destination, 0, length);
                    try destination.writeStreamingAll(t.io, &.{0});
                },
                .pcm, .acceptance => {
                    var header_bytes: [comparison_header_bytes]u8 = undefined;
                    if (try original.comparison.readPositionalAll(t.io, &header_bytes, 0) != header_bytes.len) return error.ComparisonTruncated;
                    try destination.writeStreamingAll(t.io, &header_bytes);
                    var body = sha.init(.{});
                    body.update(&header_bytes);
                    self.comparison_offset = comparison_header_bytes;
                    var changed = false;
                    for (0..original.manifest.operations) |_| {
                        _ = try self.readComparisonBlock();
                        const block = self.expected[0..self.comparison_block_length];
                        var offset: usize = CS.block_prefix;
                        const end = block.len - CS.trailer_bytes;
                        while (offset < end) {
                            const record_length = std.mem.readInt(u16, block[offset..][0..2], .little);
                            const captured_record = try CS.decodeRecord(block[offset..][0..record_length]);
                            if (!changed and ((mutation == .pcm and captured_record.tag == .pcm_f32le_v1_bits) or
                                (mutation == .acceptance and captured_record.tag == .acceptance)))
                            {
                                // Both mutations retain canonical shape and all input packets.
                                // PCM flips one actual sample bit; Acceptance flips the actual
                                // copied callback's effective_frame, its final u64 field.
                                const location = if (mutation == .pcm) offset + CS.record_prefix + 1 else offset + record_length - 8;
                                block[location] ^= 1;
                                try comparisonValidate(try CS.decodeRecord(block[offset..][0..record_length]));
                                @memcpy(block[block.len - 32 ..], &C.hash(block[0 .. block.len - 32]));
                                changed = true;
                            }
                            offset += record_length;
                        }
                        try destination.writeStreamingAll(t.io, block);
                        body.update(block);
                    }
                    if (!changed) return error.ProcessMutationNotReached;
                    var terminal = try self.readComparisonTerminal();
                    terminal.body_hash = digestValue(body);
                    var terminal_bytes: [comparison_terminal_bytes]u8 = undefined;
                    try destination.writeStreamingAll(t.io, try comparisonEncode(ComparisonTerminal, terminal, &terminal_bytes));
                    if (self.comparison_offset != length) return error.ComparisonExtraBytes;
                },
            }
        }
        fn makeProcessMutant(self: *Self, original: *const ProcessBundle, directory: std.Io.Dir, mutation: ProcessMutation) !void {
            try requireNoSuccess(directory);
            if (try PM.aggregateBytes(original.manifest) > file_limit - CS.block_capacity) return error.ProcessMutationBudget;
            try self.copyExport(directory, "compiled-bank.sme", original.bank, original.manifest.compiled_bank.bytes, original.manifest.compiled_bank.sha256);
            try self.copyExport(directory, "compact.bin", original.compact, original.manifest.compact.bytes, original.manifest.compact.sha256);
            try self.copyExport(directory, "control.bin", original.control, original.manifest.control.bytes, original.manifest.control.sha256);
            const comparison = try directory.createFile(t.io, "comparison.bin", .{ .read = true, .exclusive = true });
            defer comparison.close(t.io);
            try self.mutateComparison(original, comparison, mutation);
            try comparison.sync(t.io);
            var manifest = original.manifest;
            manifest.comparison = try self.fileBlob(comparison);
            // Updating the full manifest removes the source-hash shortcut. For the
            // two semantic mutants, block + terminal + whole-file hashes are also
            // valid. Original PCM/Input/Schedule summaries remain original evidence.
            try self.writeProcessManifest(directory, manifest);
        }
        fn processNegatives(self: *Self, original: *const ProcessBundle, control_fixture: *TickCaptureFixture) !void {
            inline for (std.meta.fields(ProcessMutation)) |field| {
                const mutation: ProcessMutation = @enumFromInt(field.value);
                var temporary = t.tmpDir(.{});
                defer temporary.cleanup();
                try self.makeProcessMutant(original, temporary.dir, mutation);
                var directory = try temporary.dir.openDir(t.io, ".", .{ .follow_symlinks = false });
                var owned = false;
                defer if (!owned) directory.close(t.io);
                var bundle = try self.openProcessDirectory(directory);
                owned = true;
                defer bundle.close();
                switch (mutation) {
                    .missing, .duplicate, .reordered => try t.expectError(error.ComparisonOrder, self.preflightProcess(&bundle, control_fixture)),
                    .truncated => try t.expectError(error.ComparisonTruncated, self.preflightProcess(&bundle, control_fixture)),
                    .trailing => try t.expectError(error.ComparisonExtraBytes, self.preflightProcess(&bundle, control_fixture)),
                    .pcm, .acceptance => {
                        try self.preflightProcess(&bundle, control_fixture);
                        try t.expectError(error.ComparisonActualMismatch, self.freshProcess(&bundle));
                        try t.expect(self.process_owner_created and self.process_teardown_completed);
                        const failed_operation = self.process_failure_operation orelse return error.ProcessFailureUnwitnessed;
                        const failed_serial = self.process_failure_host_serial orelse return error.ProcessFailureUnwitnessed;
                        try t.expect(failed_operation != 0);
                        try t.expectEqual(failed_operation, self.current.sequence);
                        try t.expectEqual(failed_operation - 1, self.operations);
                        try t.expectEqual(failed_serial, self.compact_buffer.state.host_serial);
                        try t.expectError(error.ComparisonActualMismatch, self.check());
                        if (lifecycle) {
                            std.debug.print("controlled-lifecycle-abort-clocks: total={d} prefix={d} diagnostic_overflow={} successful_comparison=false\n", .{ self.life.aborted_native_clocks, self.life.abort_clock_prefix_count, self.life.abort_clock_diagnostic_overflow });
                            for (self.life.abort_clock_prefix[0..self.life.abort_clock_prefix_count]) |clock_value|
                                std.debug.print("controlled-lifecycle-abort-clock: stage={s} job={d} value={d} available={} error_code={d}\n", .{ @tagName(clock_value.stage), clock_value.job, clock_value.value, clock_value.available, clock_value.error_code });
                        }
                        std.debug.print("controlled-process-negative: kind={s} preflight_passed=true actual_comparison_failed=true operation={d} host_serial={d} later_playback_calls=0 actual_teardown=true success_marker=false\n", .{ field.name, failed_operation, failed_serial });
                    },
                }
                if (mutation != .pcm and mutation != .acceptance) {
                    try t.expect(!self.process_owner_created and self.operations == 0 and self.start_ticket == null and self.stop_ticket == null);
                    std.debug.print("controlled-process-negative: kind={s} preflight_rejected=true owners_created=0 success_marker=false\n", .{field.name});
                }
                try requireNoSuccess(bundle.directory);
            }
            // The original directory and its retained files are never mutated.
            try self.verifyExport(original.compact, original.manifest.compact.bytes, original.manifest.compact.sha256);
            try self.verifyExport(original.control, original.manifest.control.bytes, original.manifest.control.sha256);
            try self.verifyExport(original.comparison, original.manifest.comparison.bytes, original.manifest.comparison.sha256);
            try requireNoSuccess(original.directory);
        }

        fn hashCanonical(digest: *sha, value: anytype) !void {
            var bytes: [trace.codec.maxSize(@TypeOf(value))]u8 = undefined;
            var encoder: trace.codec.Encoder = .{ .bytes = &bytes };
            try encoder.put(value);
            var length: [4]u8 = undefined;
            std.mem.writeInt(u32, &length, @intCast(encoder.offset), .little);
            digest.update(&length);
            digest.update(bytes[0..encoder.offset]);
        }
        fn verifyExport(self: *Self, file: std.Io.File, length: u64, expected_hash: [32]u8) !void {
            if (length > file_limit or (try file.stat(t.io)).size != length) return error.ControlledExportLength;
            var offset: u64 = 0;
            var digest = sha.init(.{});
            while (offset < length) {
                const count: usize = @intCast(@min(@as(u64, 64 * 1024), length - offset));
                const bytes = self.expected[0..count];
                if (try file.readPositionalAll(t.io, bytes, offset) != count) return error.ControlledExportLength;
                digest.update(bytes);
                offset += count;
            }
            var extra: [1]u8 = undefined;
            if (try file.readPositionalAll(t.io, &extra, length) != 0 or
                !std.mem.eql(u8, &expected_hash, &digestValue(digest))) return error.ControlledExportHash;
        }
        fn copyExport(self: *Self, directory: std.Io.Dir, name: []const u8, source: std.Io.File, length: u64, expected_hash: [32]u8) !void {
            if (length > file_limit or (try source.stat(t.io)).size != length) return error.ControlledExportLength;
            const destination = try directory.createFile(t.io, name, .{ .read = true, .exclusive = true });
            defer destination.close(t.io);
            var offset: u64 = 0;
            var digest = sha.init(.{});
            while (offset < length) {
                const count: usize = @intCast(@min(@as(u64, 64 * 1024), length - offset));
                const bytes = self.expected[0..count];
                if (try source.readPositionalAll(t.io, bytes, offset) != count) return error.ControlledExportLength;
                digest.update(bytes);
                try destination.writeStreamingAll(t.io, bytes);
                offset += count;
            }
            var extra: [1]u8 = undefined;
            if (try source.readPositionalAll(t.io, &extra, length) != 0 or
                !std.mem.eql(u8, &expected_hash, &digestValue(digest))) return error.ControlledExportHash;
            try destination.sync(t.io);
            try self.verifyExport(destination, length, expected_hash);
        }
        fn exportArtifacts(self: *Self, two_cuts: bool, compiled: []const u8, oracle_hash: [32]u8, oracle_bytes: u64) !void {
            const path = std.process.Environ.getPosix(t.environ, "SME_CONTROLLED_PROOF_DIR") orelse return;
            if (!std.fs.path.isAbsolute(path)) return error.ControlledExportAbsoluteRequired;
            const proof_limit = 8 * 1024;
            const bank_limit = 32 * 1024 * 1024;
            if (compiled.len > bank_limit or self.compact_bytes > file_limit - self.control_bytes or
                self.comparison_bytes > file_limit - self.compact_bytes - self.control_bytes or
                compiled.len + proof_limit > file_limit - self.compact_bytes - self.control_bytes - self.comparison_bytes) return error.ControlledExportBudget;
            if (!std.mem.eql(u8, &C.hash(compiled), &self.compact_header.compiled_bank_hash)) return error.ControlledExportHash;
            var base = try std.Io.Dir.openDirAbsolute(t.io, path, .{ .follow_symlinks = false });
            defer base.close(t.io);
            const child = if (self.comparison_file != null)
                (if (two_cuts) "two-cut-comparison" else "single-cut-comparison")
            else if (two_cuts) "two-cut" else "single-cut";
            // Existing output means failure, never overwrite or merge another run.
            try base.createDir(t.io, child, .default_dir);
            var directory = try base.openDir(t.io, child, .{ .follow_symlinks = false });
            defer directory.close(t.io);
            const compact_hash = digestValue(self.compact_digest);
            const control_hash = digestValue(self.control_digest);
            try self.copyExport(directory, "compact.bin", self.compact_file.?, self.compact_bytes, compact_hash);
            try self.copyExport(directory, "control.bin", self.control_file.?, self.control_bytes, control_hash);
            const comparison_hash = digestValue(self.comparison_digest);
            if (self.comparison_file) |file| try self.copyExport(directory, "comparison.bin", file, self.comparison_bytes, comparison_hash);
            {
                const bank = try directory.createFile(t.io, "compiled-bank.sme", .{ .read = true, .exclusive = true });
                defer bank.close(t.io);
                var offset: usize = 0;
                while (offset < compiled.len) {
                    const count = @min(@as(usize, 64 * 1024), compiled.len - offset);
                    try bank.writeStreamingAll(t.io, compiled[offset..][0..count]);
                    offset += count;
                }
                try bank.sync(t.io);
                try self.verifyExport(bank, compiled.len, self.compact_header.compiled_bank_hash);
            }
            const comparison_hex = std.fmt.bytesToHex(comparison_hash, .lower);
            const compact_hex = std.fmt.bytesToHex(compact_hash, .lower);
            const control_hex = std.fmt.bytesToHex(control_hash, .lower);
            const bank_hex = std.fmt.bytesToHex(self.compact_header.compiled_bank_hash, .lower);
            const content_hex = std.fmt.bytesToHex(self.compact_header.identity.bank, .lower);
            const build_hex = std.fmt.bytesToHex(self.compact_header.identity.build, .lower);
            const session_hex = std.fmt.bytesToHex(self.compact_header.identity.session, .lower);
            const oracle_hex = std.fmt.bytesToHex(oracle_hash, .lower);
            const pcm_hex = std.fmt.bytesToHex(digestValue(self.pcm_digest), .lower);
            const input_hex = std.fmt.bytesToHex(digestValue(self.input_digest), .lower);
            const schedule_hex = std.fmt.bytesToHex(digestValue(self.schedule_digest), .lower);
            var source_hex: [4][64]u8 = undefined;
            var sources: [4]struct { id: u64, sha256: []const u8 } = undefined;
            for (self.compact_header.identity.sources, 0..) |hash, index| {
                source_hex[index] = std.fmt.bytesToHex(hash, .lower);
                sources[index] = .{ .id = self.compact_header.source_ids[index], .sha256 = &source_hex[index] };
            }
            var proof_storage: [proof_limit]u8 = undefined;
            var writer = std.Io.Writer.fixed(&proof_storage);
            try std.json.Stringify.value(.{
                .schema = "sme-controlled-overlap-proof-v1",
                .test_only = true,
                .public_profile = false,
                .publication_enabled = false,
                .scope = "same-build serially interleaved post-load four-required-stem Play/Stop; direct nested Render256 at captured after_scan cuts",
                .independent_concurrent_host = false,
                .full_lifecycle_captured = false,
                .public_replay_command = false,
                .strict_pcm_bits_compared = true,
                .strict_canonical_schedule_compared = true,
                .strict_inputs_and_observations_compared = true,
                .original_destroyed_before_fresh = true,
                .both_workers_joined_and_providers_closed = true,
                .session = session_hex[0..],
                .executable_sha256 = build_hex[0..],
                .compiled_bank_sha256 = bank_hex[0..],
                .bank_content_hash = content_hex[0..],
                .replay_requirements = "compiled-bank.sme retains all 16 encoded sources; exact executable SHA256 and private controlled test driver required; source rebuild does not promise cross-build bit identity",
                .required_sources_in_compiled_layer_order = sources,
                .compact = .{ .file = "compact.bin", .bytes = self.compact_bytes, .sha256 = compact_hex[0..] },
                .control = .{ .file = "control.bin", .bytes = self.control_bytes, .sha256 = control_hex[0..], .chunks = self.control_chunks },
                .compiled_bank = .{ .file = "compiled-bank.sme", .bytes = compiled.len, .sha256 = bank_hex[0..] },
                .comparison = if (self.comparison_file != null) @as(?struct { file: []const u8, bytes: u64, sha256: []const u8, comparison_only: bool, literal_pcm_input_schedule_and_events: bool }, .{
                    .file = "comparison.bin",
                    .bytes = self.comparison_bytes,
                    .sha256 = comparison_hex[0..],
                    .comparison_only = true,
                    .literal_pcm_input_schedule_and_events = true,
                }) else null,
                .oracle_not_copied = .{ .bytes = oracle_bytes, .sha256 = oracle_hex[0..] },
                .pcm = .{ .frames = self.pcm_frames, .channels = 2, .encoding = "concatenated actual sample u32 bits in little-endian order, no framing", .sha256 = pcm_hex[0..] },
                .inputs = .{ .count = self.input_count, .encoding = "u32LE byte length followed by canonical trace.codec v2 Input bytes, drain order", .sha256 = input_hex[0..] },
                .schedule = .{ .count = self.schedule_count, .encoding = "u32LE byte length followed by canonical trace.codec v2 ScheduleEntry bytes, drain order", .sha256 = schedule_hex[0..] },
                .hash_evidence = "content identity and successful copy read-back checks; not source authenticity and not a substitute for the strict comparisons already executed",
                .operations = self.operations,
                .host_calls = self.compact_buffer.state.host_serial,
                .wire_frames = self.compact_buffer.state.wire_sequence,
                .cuts = self.cut_count,
                .two_cut_mode = two_cuts,
                .multi_frame_ticks = self.multi_frame_ticks,
                .first_multi_tick = self.first_multi_tick,
                .accepted_first = self.first_multi_frame,
                .accepted_last = self.last_multi_frame,
                .peak_block = self.peak_compact_block,
                .peak_points = self.peak_operation_points,
                .peak_calls = self.peak_operation_calls,
                .export_cap_bytes = file_limit,
                .proof_cap_bytes = proof_limit,
                .files_synced_and_readback_verified = true,
                .directory_crash_durability_claimed = false,
            }, .{ .whitespace = .indent_2 }, &writer);
            try writer.writeByte('\n');
            const proof = writer.buffered();
            {
                const file = try directory.createFile(t.io, "proof.partial", .{ .read = true, .exclusive = true });
                defer file.close(t.io);
                try file.writeStreamingAll(t.io, proof);
                try file.sync(t.io);
                try self.verifyExport(file, proof.len, C.hash(proof));
            }
            // Proof is the last no-replace completion marker. Portable std.Io.Dir
            // has no sync operation here; do not claim crash-durable directory state.
            try directory.renamePreserve("proof.partial", directory, "proof.json", t.io);
            std.debug.print("controlled-artifacts: path={s}/{s} bytes={d} compact_sha256={s} control_sha256={s} proof_sha256={s} oracle_copied=false\n", .{
                path, child, self.compact_bytes + self.control_bytes + self.comparison_bytes + compiled.len + proof.len, compact_hex, control_hex, std.fmt.bytesToHex(C.hash(proof), .lower),
            });
        }

        fn compactRole(self: *Self) C.Role {
            // Native fixture lanes are C/R/W; compact/profile-8 lanes are C/W/R.
            return switch (self.role) {
                .control => .control,
                .render => .render,
                .worker => .worker,
            };
        }
        fn compactNextKind(self: *Self) ?C.Kind {
            if (self.compact_call_cursor == self.compact_guide.call_count) return null;
            return std.meta.activeTag(self.compact_guide.calls[self.compact_call_cursor].value);
        }
        fn compactCall(self: *Self, call: C.Call) !u64 {
            try self.check();
            try C.validateCall(call, self.compact_header);
            if (self.replaying) {
                if (self.compact_call_cursor >= self.compact_guide.call_count) return error.CompactExtraCall;
                const expected = self.compact_guide.calls[self.compact_call_cursor];
                if (!std.meta.eql(expected.value, call) or expected.serial != self.compact_buffer.state.host_serial + 1) return error.CompactCallMismatch;
                self.compact_call_cursor += 1;
            }
            return self.compact_buffer.beginCall(call);
        }
        fn compactFailure(self: *Self, kind: C.Kind, original: anyerror) void {
            if (!self.compact_enabled) return;
            const reason = (if (lifecycle) C.Reason else C.values.Reason).fromError(original) catch |err| {
                self.fail(err);
                return;
            };
            const role: C.Role = switch (kind) {
                .worker => .worker,
                .render => .render,
                else => .control,
            };
            self.compact_buffer.result(role, .{ .failed = .{ .kind = kind, .reason = reason } }) catch |err| self.fail(err);
            // The caller returns the original error exactly once. Capture failure
            // never substitutes an engine result or retries a completed side effect.
        }
        fn commandCall(self: *Self, command: Operation) C.Call {
            return switch (command.kind) {
                .start => .{ .start = .{ .bank = self.compact_header.bank, .state = command.argument } },
                .worker => .{ .worker = .{} },
                .tick => .{ .tick = .{ .drain = @intCast(command.argument), .allow_cut = command.allow_cut, .cut_limit = command.cut_limit } },
                .render => .{ .render = .{ .frames = @intCast(command.argument), .channels = 2, .path = 1, .anchor = 0, .parent = 0, .occurrence = 0 } },
                .stop => .{ .stop = .{ .bank = self.compact_header.bank } },
                .terminal => unreachable,
            };
        }
        fn guideCommand(self: *Self) !Operation {
            const guide = &self.compact_guide;
            if (guide.terminal != null or guide.main_failure != null) return error.CompactUnsupportedRecipe;
            var command: Operation = switch (guide.main) {
                .start => |v| .{ .kind = .start, .argument = v.state },
                .worker => .{ .kind = .worker },
                .tick => |v| .{ .kind = .tick, .argument = v.drain, .allow_cut = v.allow_cut, .cut_limit = v.cut_limit },
                .render => |v| .{ .kind = .render, .argument = v.frames },
                .stop => .{ .kind = .stop },
                else => return error.CompactUnsupportedRecipe,
            };
            command.sequence = self.operations + 1;
            command.cut_count = guide.cut_count;
            command.cuts = guide.cuts;
            command.clock_count = @intCast(guide.clock_count);
            for (guide.raw_clocks[0..guide.clock_count], 0..) |clock, i| command.clocks[i] = .{
                .operation = command.sequence,
                .stage = switch (clock.stage) {
                    .begin => .begin,
                    .end => .end,
                },
                .job = clock.job,
                .sample = .{ .value = clock.value, .available = clock.available, .error_code = clock.error_code },
            };
            if (guide.ticket) |ticket| {
                command.has_ticket = true;
                command.ticket = ticket.toPublic();
            }
            return command;
        }
        fn beginControlChunk(self: *Self) !void {
            const fixture = self.control_fixture.?;
            // Independent, bounded, one-tick structural Control chunk. Its operation
            // starts at 1; chunk ordinal, host call and semantic operation differ.
            fixture.capture = try live_capture.Capture.init(.{
                .chronology = .{ .identity = self.compact_header.identity, .max_records = fixture.records.len, .max_operations_per_role = 1, .max_points_per_operation = 1024 },
                .max_bytes = fixture.bytes.len,
            }, fixture.records, fixture.arena);
        }
        fn finishControlChunk(self: *Self) !void {
            const fixture = self.control_fixture.?;
            if (fixture.capture.failure) |err| return err;
            const bytes = try fixture.capture.encodeStructural(fixture.bytes);
            if (bytes.len > file_limit - self.control_bytes or (!self.replaying and bytes.len > file_limit - self.control_bytes - self.compact_bytes - self.file_bytes - self.comparison_bytes)) return error.CompactControlBudget;
            if (self.replaying) {
                var expected: [4096]u8 = undefined;
                var offset: usize = 0;
                while (offset < bytes.len) {
                    const count = @min(expected.len, bytes.len - offset);
                    if (try self.control_file.?.readPositionalAll(t.io, expected[0..count], self.control_bytes + offset) != count) return error.CompactControlTruncated;
                    if (!std.mem.eql(u8, bytes[offset..][0..count], expected[0..count])) return error.CompactControlMismatch;
                    offset += count;
                }
            } else try self.control_file.?.writeStreamingAll(t.io, bytes);
            self.control_chunks += 1;
            try self.compact_buffer.emit(.control_binding, .control, C.ControlBinding{
                .chunk = self.control_chunks,
                .operation = 1,
                .tick = self.rig.run.control.stream_control_tick,
                .first_record = 1,
                .records = fixture.capture.count,
                .offset = self.control_bytes,
                .bytes = @intCast(bytes.len),
                .digest = C.hash(bytes),
            });
            self.control_bytes += bytes.len;
            self.control_digest.update(bytes);
        }
        fn digestValue(value: sha) [32]u8 {
            var copy = value;
            var result: [32]u8 = undefined;
            copy.final(&result);
            return result;
        }
        fn startCompact(self: *Self) !void {
            self.compact_enabled = true;
            self.compact_buffer = .{ .bytes = &self.compact_actual };
            self.compact_decoder = .{ .header = self.compact_header };
            self.compact_digest = sha.init(.{});
            self.compact_read_digest = sha.init(.{});
            self.compact_bytes = 0;
            self.compact_offset = C.header_bytes;
            self.control_bytes = 0;
            self.control_chunks = 0;
            self.control_digest = sha.init(.{});
            var bytes: [C.header_bytes]u8 = undefined;
            try C.encodeHeader(self.compact_header, &bytes);
            if (!self.replaying) try self.compact_file.?.writeStreamingAll(t.io, &bytes);
            self.compact_digest.update(&bytes);
            self.compact_bytes = bytes.len;
        }
        fn writeCompactBlock(self: *Self, bytes: []const u8) !void {
            if (bytes.len > file_limit - self.compact_bytes or (!self.replaying and bytes.len > file_limit - self.control_bytes - self.compact_bytes - self.file_bytes - self.comparison_bytes)) return error.CompactFileBudget;
            if (!self.replaying) try self.compact_file.?.writeStreamingAll(t.io, bytes);
            self.compact_bytes += bytes.len;
            self.compact_digest.update(bytes);
            self.peak_compact_block = @max(self.peak_compact_block, bytes.len);
            self.peak_operation_points = @max(self.peak_operation_points, self.compact_buffer.block_points);
            self.peak_operation_calls = @max(self.peak_operation_calls, self.compact_buffer.block_calls);
        }
        fn finishCompact(self: *Self) !void {
            if (lifecycle) return self.finishLifecycleCompact();
            // Invoked only after genuine finishChronology returned: Worker joined,
            // owner destroyed and provider.close/destroy checked. The cleanup calls
            // themselves are outside this explicitly post-load/playback tape.
            const terminal: C.Terminal = .{
                .wire_frames = self.compact_buffer.state.wire_frames,
                .calls = self.compact_buffer.state.calls,
                .points = self.compact_buffer.state.points,
                .total_bytes = self.compact_bytes + C.block_prefix + C.frame_overhead + C.codec.maxSize(C.Terminal) + 32,
                .body_hash = digestValue(self.compact_digest),
                .control_bytes = self.control_bytes,
                .control_chunks = self.control_chunks,
                .control_hash = digestValue(self.control_digest),
                .owner_destroyed = true,
                .worker_joined = true,
                .provider_closed = true,
            };
            if (self.replaying) {
                try t.expectEqualDeep(self.expected_compact_terminal.?, terminal);
                try self.compact_buffer.begin(self.compact_expected[0..self.compact_block_length]);
            } else try self.compact_buffer.begin(null);
            try self.compact_buffer.terminal(terminal);
            try self.writeCompactBlock(try self.compact_buffer.finish());
        }
        fn readCompactBlock(self: *Self) ![]const u8 {
            const file = self.compact_file.?;
            if (self.compact_offset > file_limit - C.block_prefix or try file.readPositionalAll(t.io, self.compact_expected[0..C.block_prefix], self.compact_offset) != C.block_prefix) return error.CompactTruncated;
            const length = std.mem.readInt(u32, self.compact_expected[0..4], .little);
            if (length < C.block_prefix + C.frame_overhead + 32 or length > self.compact_expected.len or length > file_limit - self.compact_offset) return error.CompactBlockBudget;
            const rest = self.compact_expected[C.block_prefix..length];
            if (try file.readPositionalAll(t.io, rest, self.compact_offset + C.block_prefix) != rest.len) return error.CompactTruncated;
            self.compact_offset += length;
            self.compact_block_length = length;
            self.compact_read_digest.update(self.compact_expected[0..length]);
            return self.compact_expected[0..length];
        }
        fn preflightCompact(self: *Self, expected_hash: [32]u8, expected_bytes: u64) !void {
            try t.expect(self.operations == 0 and !self.active and self.start_ticket == null and self.stop_ticket == null);
            var header_bytes: [C.header_bytes]u8 = undefined;
            if (try self.compact_file.?.readPositionalAll(t.io, &header_bytes, 0) != header_bytes.len) return error.CompactTruncated;
            const header = try C.decodeHeader(&header_bytes);
            if (!std.meta.eql(header, self.compact_header)) return error.CompactIdentity;
            self.compact_offset = header_bytes.len;
            self.compact_read_digest = sha.init(.{});
            self.compact_read_digest.update(&header_bytes);
            var decoder: CR.Decoder = .{ .header = header };
            var control_bytes: u64 = 0;
            var control_chunks: u64 = 0;
            var control_digest = sha.init(.{});
            while (true) {
                const before = digestValue(self.compact_read_digest);
                const block = try self.readCompactBlock();
                const guide = try decoder.decodeBlock(block);
                if (guide.binding) |binding| {
                    if (binding.offset != control_bytes or binding.chunk != control_chunks + 1 or binding.operation != 1 or binding.first_record != 1 or
                        binding.bytes > self.control_fixture.?.bytes.len or binding.bytes > file_limit - control_bytes) return error.CompactControlBinding;
                    const bytes = self.control_fixture.?.bytes[0..binding.bytes];
                    if (try self.control_file.?.readPositionalAll(t.io, bytes, control_bytes) != bytes.len) return error.CompactControlTruncated;
                    if (!std.mem.eql(u8, &C.hash(bytes), &binding.digest)) return error.CompactControlBinding;
                    _ = try live_capture.format.preflightCapture(bytes, header.identity, .{ .max_bytes = self.control_fixture.?.bytes.len, .max_records = self.control_fixture.?.records.len });
                    var chronology = try live_capture.format.Decoder.init(bytes[0..live_capture.format.header_size], header.identity, .{ .max_bytes = self.control_fixture.?.bytes.len, .max_records = self.control_fixture.?.records.len });
                    var position: usize = live_capture.format.header_size;
                    var records: u64 = 0;
                    var saw_tick = false;
                    while (position < bytes.len) {
                        const length = std.mem.readInt(u32, bytes[position..][0..4], .little);
                        const event = try chronology.next(bytes[position..][0..length]);
                        switch (event) {
                            .record => |captured_record| {
                                records += 1;
                                if (captured_record.role != .control or captured_record.operation != 1 or captured_record.sequence != records) return error.CompactControlBinding;
                                if (captured_record.payload == .begin) {
                                    if (saw_tick or captured_record.payload.begin.tick != binding.tick) return error.CompactControlBinding;
                                    saw_tick = true;
                                }
                            },
                            .terminal => |terminal| if (terminal.records != binding.records) return error.CompactControlBinding,
                        }
                        position += length;
                    }
                    try chronology.eof();
                    if (!saw_tick or records != binding.records) return error.CompactControlBinding;
                    control_digest.update(bytes);
                    control_bytes += bytes.len;
                    control_chunks += 1;
                }
                if (guide.terminal) |terminal| {
                    if (control_bytes > file_limit - self.compact_offset or self.oracle_source_bytes > file_limit - self.compact_offset - control_bytes)
                        return error.CompactFileBudget;
                    if (terminal.total_bytes != self.compact_offset or !std.mem.eql(u8, &terminal.body_hash, &before) or
                        terminal.control_bytes != control_bytes or terminal.control_chunks != control_chunks or
                        !std.mem.eql(u8, &terminal.control_hash, &digestValue(control_digest))) return error.CompactTerminal;
                    if (lifecycle) self.expected_compact_terminal = terminal;
                    break;
                }
            }
            var extra: [1]u8 = undefined;
            if (try self.compact_file.?.readPositionalAll(t.io, &extra, self.compact_offset) != 0 or
                try self.control_file.?.readPositionalAll(t.io, &extra, control_bytes) != 0) return error.CompactExtraBytes;
            if (self.compact_offset != expected_bytes or !std.mem.eql(u8, &expected_hash, &digestValue(self.compact_read_digest))) return error.CompactSourceHash;
            try t.expect(self.operations == 0 and !self.active and self.start_ticket == null and self.stop_ticket == null);
        }
        fn compactPreflightNegatives(self: *Self, directory: std.Io.Dir, original_hash: [32]u8, original_bytes: u64) !void {
            const original = self.compact_file.?;
            defer self.compact_file = original;
            self.compact_offset = C.header_bytes;
            const first_start: u64 = C.header_bytes;
            _ = try self.readCompactBlock();
            const first_end = self.compact_offset;
            _ = try self.readCompactBlock();
            const second_end = self.compact_offset;
            if (original_bytes > file_limit - @max(first_end - first_start, 1)) return error.CompactFileBudget;
            var clock_block: u64 = 0;
            var clock_frame: usize = 0;
            var point_block: u64 = 0;
            var point_frame: usize = 0;
            self.compact_offset = C.header_bytes;
            while (clock_block == 0 or point_block == 0) {
                const start = self.compact_offset;
                const block = try self.readCompactBlock();
                var offset: usize = C.block_prefix;
                while (offset < block.len - 32) {
                    const length = std.mem.readInt(u16, block[offset..][0..2], .little);
                    if (length < C.frame_overhead or length > block.len - 32 - offset) return error.CompactFrameLength;
                    const frame = try C.decodeFrame(block[offset..][0..length]);
                    if (frame.tag == .terminal) return error.CompactNegativeFixture;
                    if (frame.tag == .raw_clock and clock_block == 0) {
                        clock_block = start;
                        clock_frame = offset;
                    }
                    if ((frame.tag == .point or frame.tag == .scan) and point_block == 0) {
                        point_block = start;
                        point_frame = offset;
                    }
                    offset += length;
                }
            }
            for (0..8) |mutation| {
                const writer = try directory.createFile(t.io, "controlled-compact-corrupt.bin", .{ .truncate = true });
                {
                    defer writer.close(t.io);
                    switch (mutation) {
                        0 => { // Missing actual main call block.
                            try self.copyRange(original, writer, 0, C.header_bytes);
                            try self.copyRange(original, writer, first_end, original_bytes - first_end);
                        },
                        1 => {
                            try self.copyRange(original, writer, 0, first_end);
                            try self.copyRange(original, writer, first_start, original_bytes - first_start);
                        },
                        2 => {
                            try self.copyRange(original, writer, 0, C.header_bytes);
                            try self.copyRange(original, writer, first_end, second_end - first_end);
                            try self.copyRange(original, writer, first_start, first_end - first_start);
                            try self.copyRange(original, writer, second_end, original_bytes - second_end);
                        },
                        3, 7 => {
                            const start = if (mutation == 3) clock_block else point_block;
                            const frame_offset = if (mutation == 3) clock_frame else point_frame;
                            self.compact_file = original;
                            self.compact_offset = start;
                            _ = try self.readCompactBlock();
                            const block = self.compact_expected[0..self.compact_block_length];
                            const frame_len = std.mem.readInt(u16, block[frame_offset..][0..2], .little);
                            const frame = block[frame_offset..][0..frame_len];
                            // Raw clock value, or expanded checkpoint sequence. The
                            // frame and block checksums are both deliberately resealed.
                            const changed = C.frame_prefix + (if (mutation == 3) @as(usize, 9) else 0);
                            frame[changed] ^= 1;
                            @memcpy(frame[frame.len - 32 ..], &C.hash(frame[0 .. frame.len - 32]));
                            @memcpy(block[block.len - 32 ..], &C.hash(block[0 .. block.len - 32]));
                            try self.copyRange(original, writer, 0, start);
                            try writer.writeStreamingAll(t.io, block);
                            try self.copyRange(original, writer, start + block.len, original_bytes - start - block.len);
                        },
                        4 => try self.copyRange(original, writer, 0, original_bytes - 1),
                        5 => {
                            try self.copyRange(original, writer, 0, original_bytes);
                            try writer.writeStreamingAll(t.io, &.{0});
                        },
                        6 => {
                            var bytes: [C.header_bytes]u8 = undefined;
                            if (try original.readPositionalAll(t.io, &bytes, 0) != bytes.len) return error.CompactTruncated;
                            std.mem.writeInt(u16, bytes[10..12], 7, .little);
                            @memcpy(bytes[bytes.len - 32 ..], &C.hash(bytes[0 .. bytes.len - 32]));
                            try writer.writeStreamingAll(t.io, &bytes);
                            try self.copyRange(original, writer, bytes.len, original_bytes - bytes.len);
                        },
                        else => unreachable,
                    }
                }
                const reader = try directory.openFile(t.io, "controlled-compact-corrupt.bin", .{ .mode = .read_only });
                defer reader.close(t.io);
                self.compact_file = reader;
                const expected: anyerror = switch (mutation) {
                    0, 1, 2 => error.CompactOrder,
                    3 => error.CompactTerminal,
                    4 => error.CompactTruncated,
                    5 => error.CompactExtraBytes,
                    6 => error.CompactUnsupported,
                    7 => error.CompactPoint,
                    else => unreachable,
                };
                try t.expectError(expected, self.preflightCompact(original_hash, original_bytes));
                try t.expect(self.operations == 0 and !self.active and self.start_ticket == null and self.stop_ticket == null);
            }
            self.compact_file = original;
            try self.preflightCompact(original_hash, original_bytes);
        }

        fn executableHash() ![32]u8 {
            var path: [std.fs.max_path_bytes]u8 = undefined;
            const length = try std.process.executablePath(t.io, &path);
            const file = try std.Io.Dir.openFileAbsolute(t.io, path[0..length], .{ .mode = .read_only });
            defer file.close(t.io);
            var bytes: [64 * 1024]u8 = undefined;
            var offset: u64 = 0;
            var digest = sha.init(.{});
            while (true) {
                const count = try file.readPositionalAll(t.io, &bytes, offset);
                if (count == 0) break;
                if (count > file_limit - offset) return error.CompactBuildBudget;
                offset += count;
                digest.update(bytes[0..count]);
            }
            if (offset == 0) return error.CompactIdentity;
            return digestValue(digest);
        }
        fn orderedStemIndices(provider: *source_provider.Provider) ![4]u32 {
            // The real loaded bank has 16 sources. Bind exactly the four required
            // explore-loop layers reached through the actual compiled fixed selector.
            const tables = provider.loaded.tables;
            const state = for (tables.states) |state| {
                if (state.key.id == f.state.value()) break state;
            } else return error.CompactSourceCount;
            const selector = tables.selectors[state.selector];
            if (selector.kind != .fixed or selector.candidates.count != 1) return error.CompactSourceCount;
            const candidate = tables.candidates[selector.candidates.first];
            const segment = tables.segments[candidate.segment];
            if (segment.key.id != f.segment_id or segment.storage != .streaming or segment.layers.count != 4 or
                segment.loop_start != 0 or segment.loop_end != f.loop_frames) return error.CompactSourceCount;
            var indices: [4]u32 = undefined;
            for (tables.layers[segment.layers.first..][0..4], 0..) |layer, index| {
                if (layer.segment != candidate.segment or layer.required != 1 or tables.sounds[layer.sound].storage != .streaming)
                    return error.CompactSourceCount;
                var present = false;
                for (provider.sounds[0..provider.stream_count]) |sound| if (sound == layer.sound) {
                    present = true;
                    break;
                };
                if (!present) return error.CompactSourceCount;
                for (indices[0..index]) |previous| if (previous == layer.sound) return error.CompactSourceCount;
                indices[index] = layer.sound;
            }
            return indices;
        }
        fn makeCompactHeader(rig: *AuthoringRig, header: Header) !C.Header {
            const provider = rig.provider;
            if (provider.stream_count != f.resource_count) return error.CompactSourceCount;
            const ordered = try orderedStemIndices(provider);
            var identity: C.grammar.Identity = .{ .session = undefined, .bank = provider.loaded.content_hash, .build = try executableHash(), .sources = undefined };
            try std.Io.randomSecure(t.io, &identity.session);
            var ids: [4]u64 = undefined;
            for (ordered, 0..) |sound_index, index| {
                const sound = provider.loaded.tables.sounds[sound_index];
                identity.sources[index] = sound.audio_hash;
                ids[index] = sound.key.id;
            }
            if (rig.run.owner.config_v1.kind != .authoring or rig.run.owner.config_v1.control_driver != .integrated) return error.CompactUnsupportedRecipe;
            return .{ .max_cuts = header.max_cuts_per_tick, .identity = identity, .compiled_bank_hash = header.source_hash, .source_ids = ids, .sample_rate = header.sample_rate, .quantum = header.quantum, .channels = header.channels, .seed = rig.run.owner.config_v1.seed, .context = rig.run.owner.config_v1.context, .context_kind = 1, .control_driver = 1, .service_profile_hash = rig.run.owner.owned_streaming.?.profile.hash(), .bank = C.values.BankRef.fromPublic(header.bank), .bootstrap = header.bootstrap };
        }

        fn fail(self: *Self, err: anyerror) void {
            if (self.failure == null) {
                self.failure = err;
                self.process_failure_operation = self.current.sequence;
                self.process_failure_host_serial = if (self.compact_enabled) self.compact_buffer.state.host_serial else 0;
            }
        }
        fn check(self: *Self) !void {
            if (self.failure) |err| return err;
        }
        fn putBytes(self: *Self, bytes: []const u8) !void {
            if (bytes.len > self.actual.len - self.used) return error.ControlledPacketBudget;
            @memcpy(self.actual[self.used..][0..bytes.len], bytes);
            self.used += bytes.len;
        }
        // Same-build, fieldwise packet encoding: never hashes or dumps padding.
        // Floating-point fields are encoded as raw bits, including signed zero/NaN.
        fn put(self: *Self, value: anytype) anyerror!void {
            const T = @TypeOf(value);
            switch (@typeInfo(T)) {
                .int => |info| {
                    var bytes: [16]u8 = undefined;
                    if (info.signedness == .signed)
                        std.mem.writeInt(i128, &bytes, @intCast(value), .little)
                    else
                        std.mem.writeInt(u128, &bytes, @intCast(value), .little);
                    try self.putBytes(&bytes);
                },
                .comptime_int => try self.put(@as(i128, value)),
                .float => |info| {
                    const Bits = std.meta.Int(.unsigned, info.bits);
                    try self.put(@as(Bits, @bitCast(value)));
                },
                .bool => try self.putBytes(&.{if (value) 1 else 0}),
                .@"enum" => try self.put(@intFromEnum(value)),
                .error_set => try self.put(@errorName(value)),
                .array => |info| {
                    try self.put(@as(u64, info.len));
                    for (value) |item| try self.put(item);
                },
                .pointer => |info| switch (info.size) {
                    .one => try self.put(value.*),
                    .slice => {
                        try self.put(@as(u64, value.len));
                        for (value) |item| try self.put(item);
                    },
                    else => @compileError("unbounded pointer in controlled packet"),
                },
                .@"struct" => |info| inline for (info.fields) |field| try self.put(@field(value, field.name)),
                .optional => {
                    try self.put(value != null);
                    if (value) |item| try self.put(item);
                },
                .@"union" => |info| {
                    const tag = std.meta.activeTag(value);
                    try self.put(tag);
                    inline for (info.fields) |field| if (std.mem.eql(u8, @tagName(tag), field.name)) try self.put(@field(value, field.name));
                },
                .void, .null => {},
                else => @compileError("unsupported controlled packet field: " ++ @typeName(T)),
            }
        }
        fn legacyComparisonTag(comptime tag: CS.Tag) @import("controlled_comparison.zig").Tag {
            return @field(@import("controlled_comparison.zig").Tag, @tagName(tag));
        }
        fn append(self: *Self, comptime tag: CS.Tag, value: anytype) void {
            if (self.failure != null) return;
            if (!self.active) return self.fail(error.UnattributedControlledObservation);
            if (self.comparison_file != null) {
                const role = self.compactRole();
                // This is the actual append-time active lane, including zero after
                // result. The enclosing main operation is separately block-bound.
                const active_call = self.compact_buffer.state.active[@intFromEnum(role)];
                if (comptime tag == .raw_clock or tag == .service_checkpoint or tag == .runtime_readiness_checkpoint) {
                    comptime CA.coveredShape(legacyComparisonTag(tag), @TypeOf(value));
                    self.comparison_buffer.observeCovered(tag, role, active_call) catch |err| self.fail(err);
                } else {
                    var storage: [4096 - 28]u8 = undefined;
                    const bytes = CA.encode(legacyComparisonTag(tag), value, &storage) catch |err| {
                        self.fail(err);
                        return;
                    };
                    self.comparison_buffer.emitBytes(tag, role, active_call, bytes) catch |err| self.fail(err);
                }
                return;
            }
            self.put(value) catch |err| self.fail(err);
        }
        fn nativeClock(raw: *anyopaque, stage: stream.WorkerClockStage, job: u64, sample: stream.OfflineClockSample) void {
            const self: *Self = @ptrCast(@alignCast(raw));
            if (!self.active or self.current.kind != .worker or self.role != .worker or
                self.actual_clock_count == self.actual_clocks.len) return self.fail(error.ControlledClockShape);
            const value: Clock = .{ .operation = self.current.sequence, .stage = stage, .job = job, .sample = sample };
            self.actual_clocks[self.actual_clock_count] = value;
            self.actual_clock_count += 1;
            if (self.compact_enabled) self.compact_buffer.emit(.raw_clock, .worker, C.RawClock{
                .stage = switch (stage) {
                    .begin => .begin,
                    .end => .end,
                },
                .job = job,
                .value = sample.value,
                .available = sample.available,
                .error_code = sample.error_code,
            }) catch |err| self.fail(err);
            self.append(.raw_clock, .{ .kind = "raw_clock", .value = value });
        }
        fn takeClock(self: *Self, stage: stream.WorkerClockStage, job: u64) !stream.OfflineClockSample {
            try self.check();
            errdefer |err| self.fail(err);
            if (!self.active or !self.replaying or self.current.kind != .worker or self.role != .worker)
                return error.UnexpectedControlledClock;
            if (self.consumed_clocks >= self.current.clock_count) return error.MissingControlledClock;
            const value = self.current.clocks[self.consumed_clocks];
            if (value.operation != self.current.sequence or value.stage != stage or value.job != job)
                return error.ControlledClockIdentity;
            self.consumed_clocks += 1;
            return value.sample;
        }
        fn finishClocks(self: *Self) !void {
            try self.check();
            errdefer |err| self.fail(err);
            if (self.replaying and self.consumed_clocks != self.current.clock_count) return error.ExtraControlledClock;
        }
        fn replayClock(raw: *anyopaque, stage: stream.WorkerClockStage, job: u64) stream.OfflineClockSample {
            const self: *Self = @ptrCast(@alignCast(raw));
            // workerClock cannot throw. This value is only an unwind path: takeClock
            // has latched failure and execute rejects before any next host command.
            return self.takeClock(stage, job) catch .{ .value = 0, .available = false, .error_code = @intFromEnum(stream.WorkerExternalError.clock_failure) };
        }
        fn point(raw: *anyopaque, value: stream.OfflineCheckpoint) void {
            const self: *Self = @ptrCast(@alignCast(raw));
            if (lifecycle and !self.life.registered) return self.fail(error.LifecyclePreregistrationPoint);
            self.observed_checkpoints += 1;
            if (self.compact_enabled) self.compact_buffer.point(self.compactRole(), .service, C.serviceSite(value.site), switch (value.edge) {
                .before => .before,
                .after => .after,
            }, value.index, value.generation, value.value) catch |err| self.fail(err);
            self.append(.service_checkpoint, .{ .kind = "service_checkpoint", .role = self.role, .ordinal = self.observed_checkpoints, .value = value });
        }
        fn readinessPoint(raw: *anyopaque, value: f.rt.CausalReplayPoint) void {
            const self: *Self = @ptrCast(@alignCast(raw));
            if (self.role != .control or self.current.kind != .tick or
                (value.site != .readiness_outer_before and value.site != .readiness_outer_after))
                return self.fail(error.UnattributedReadinessEndpoint);
            self.observed_checkpoints += 1;
            self.readiness_outer_points += 1;
            if (self.compact_enabled) {
                const site = C.runtimeSite(value.site) catch |err| {
                    self.fail(err);
                    return;
                };
                self.compact_buffer.point(.control, .runtime, site, switch (value.edge) {
                    .before => .before,
                    .after => .after,
                }, value.index, value.generation, value.value) catch |err| self.fail(err);
            }
            self.append(.runtime_readiness_checkpoint, .{ .kind = "runtime_readiness_checkpoint", .role = self.role, .ordinal = self.observed_checkpoints, .value = value });
        }
        fn acceptance(raw: *anyopaque, attempt: *const stream.LiveAcceptanceAttemptV1, frame: u64) void {
            const self: *Self = @ptrCast(@alignCast(raw));
            if (self.compact_enabled) {
                const sink = self.control_fixture.?.capture.sink();
                sink.emit(sink.context, attempt, frame);
                if (!attempt.evidence.representation_complete or attempt.evidence.scanned > attempt.evidence.states.len) self.fail(error.CompactIncompleteAcceptance) else {
                    for (attempt.evidence.states[0..attempt.evidence.scanned], 0..) |state, slot| if (state == .completed) {
                        const id = attempt.evidence.completed[slot];
                        self.compact_buffer.emit(.completed_identity, .control, C.CompletedIdentity{
                            .attempt = self.after_scans,
                            .slot = @intCast(slot),
                            .job = id.job,
                            .handle_index = id.handle.index,
                            .handle_generation = id.handle.generation,
                            .asset_generation = id.generation,
                            .transport_epoch = id.transport_epoch,
                        }) catch |err| self.fail(err);
                    };
                }
            }
            self.append(.acceptance, .{ .kind = "acceptance", .incoming = attempt.incoming, .cut = attempt.cut, .deferred = attempt.deferred, .evidence = attempt.evidence, .returned_error = if (attempt.returned_error) |err| @errorName(err) else "", .effective_frame = frame });
        }
        fn tickEvent(raw: *anyopaque, value: f.rt.ControlRuntime.LiveTickEventV1) void {
            const self: *Self = @ptrCast(@alignCast(raw));
            if (self.compact_enabled) {
                const sink = self.control_fixture.?.capture.sink();
                sink.event.?(sink.context, value);
            }
            self.append(.live_tick_event, .{ .kind = "live_tick_event", .value = value });
        }
        fn liveInput(raw: *anyopaque, value: trace.Input) void {
            const self: *Self = @ptrCast(@alignCast(raw));
            if (self.compact_enabled) {
                const sink = self.control_fixture.?.capture.sink();
                sink.input.?(sink.context, value);
            }
            self.append(.live_tick_input, .{ .kind = "live_tick_input", .value = value });
            // Initial chronology uses source-only readiness, not frame-relative
            // Control outer reads. Retain evidence from real emitted Inputs;
            // never query or mutate the Planner's borrowed binding scratch here.
            if (value.payload == .readiness_snapshot and !self.start_terminal) {
                const observation = value.payload.readiness_snapshot;
                const facts = observation.facts;
                const owner = self.rig.run.owner;
                if (self.current.kind != .tick or owner.active_group != null or
                    facts.context != owner.config.context or facts.generation != owner.generation.?.runtime_generation or
                    facts.transport_epoch != owner.generation.?.transport.transport_epoch or facts.pcm_start != 0)
                    return self.fail(error.ControlledInitialReadinessIdentity);
                if (value.position.control_tick != owner.control.stream_control_tick or
                    facts.control_epoch != owner.preparing.?.intent.request_epoch)
                    return self.fail(error.ControlledInitialReadinessIdentity);
                if (self.compact_enabled) {
                    var bound = false;
                    for (self.compact_header.source_ids) |id| if (id == facts.asset) {
                        bound = true;
                        break;
                    };
                    if (!bound) return self.fail(error.ControlledInitialReadinessIdentity);
                }
                var slot: ?usize = null;
                for (self.initial_readiness_assets, 0..) |asset, i| {
                    if (asset == facts.asset) {
                        slot = i;
                        break;
                    }
                }
                if (slot == null) for (&self.initial_readiness_assets, 0..) |*asset, i| {
                    if (asset.* == 0) {
                        asset.* = facts.asset;
                        slot = i;
                        break;
                    }
                };
                const index = slot orelse return self.fail(error.ControlledInitialReadinessIdentity);
                self.initial_readiness_inputs += 1;
                if (observation.expected.ready and facts.available_frames >= owner.owned_streaming.?.profile.high_frames)
                    self.initial_readiness_high[index] = true;
            }
            if (value.payload != .worker) return;
            if (self.compact_enabled) {
                var bound = false;
                for (self.compact_header.source_ids) |id| if (id == value.payload.worker.asset) {
                    bound = true;
                    break;
                };
                if (!bound) return self.fail(error.CompactSourceIdentity);
            }
            if (self.current.kind != .tick or value.position.control_tick != self.rig.run.control.stream_control_tick)
                return self.fail(error.ControlledAcceptanceTickMismatch);
            const frame = value.position.accepted_control_frame;
            if (self.accepted_frame_count == 0) {
                self.accepted_tick = value.position.control_tick;
                self.accepted_first_frame = frame;
                self.accepted_frame_count = 1;
            } else {
                if (value.position.control_tick != self.accepted_tick or frame < self.accepted_last_frame)
                    return self.fail(error.ControlledAcceptanceTickMismatch);
                if (frame != self.accepted_last_frame) self.accepted_frame_count += 1;
            }
            self.accepted_last_frame = frame;
        }
        fn frontier(raw: *anyopaque, phase: f.rt.ControlRuntime.TickPhaseV1, observed: u64, effective: u64) void {
            const self: *Self = @ptrCast(@alignCast(raw));
            if (self.compact_enabled) {
                const sink = self.control_fixture.?.capture.sink();
                sink.frontier.?(sink.context, phase, observed, effective);
            }
            self.append(.frontier, .{ .kind = "frontier", .phase = phase, .observed = observed, .effective = effective });
        }
        fn observePcm(self: *Self, pcm: []const f32, nested: bool) void {
            if (pcm.len != 512) return self.fail(error.ControlledPcmLength);
            var bits: [512]u32 = undefined;
            for (pcm, 0..) |sample, i| {
                bits[i] = @bitCast(sample);
                if (@abs(sample) > 0.000001) self.audible = true;
            }
            self.pcm_frames += 256;
            var pcm_bytes: [512 * 4]u8 = undefined;
            for (bits, 0..) |value, index| std.mem.writeInt(u32, pcm_bytes[index * 4 ..][0..4], value, .little);
            self.pcm_digest.update(&pcm_bytes);
            // Exact u32 bit patterns, including sign of zero; no tolerance, rounded
            // floating-point text, or hash-only comparison replaces PCM equality.
            self.append(.pcm_f32le_v1_bits, .{ .kind = "pcm_f32le_v1_bits", .nested_direct_render = nested, .bits = bits });
        }
        fn twoCutHeadroom(self: *Self) bool {
            const ticket = self.start_ticket orelse return false;
            const bindings = self.rig.run.owner.generation.?.requestBindings(ticket.request_id);
            if (bindings.len != 4) return false;
            const Headroom = struct { index: u16, generation: u64, visible: u64, consumed: u64, stopped: bool };
            var facts: [4]Headroom = undefined;
            var ready = true;
            for (bindings, 0..) |binding, index| {
                const ring = self.rig.run.owner.owned_streaming.?.ringFor(binding.handle) catch |err| {
                    self.fail(err);
                    return false;
                };
                const visible = ring.renderProduced();
                const consumed = ring.consumed.load(.acquire);
                const stopped = ring.stopped.load(.acquire);
                facts[index] = .{ .index = binding.handle.index, .generation = binding.handle.generation, .visible = visible, .consumed = consumed, .stopped = stopped };
                if (stopped or visible < consumed or visible - consumed < 256) ready = false;
            }
            self.append(.two_cut_real_visible_headroom, .{ .kind = "two_cut_real_visible_headroom", .facts = facts, .ready = ready });
            return ready;
        }
        fn atAcceptance(raw: *anyopaque, stage: stream.AcceptanceStage, index: usize) void {
            const self: *Self = @ptrCast(@alignCast(raw));
            self.append(.acceptance_hook, .{ .kind = "acceptance_hook", .stage = stage, .index = index });
            if (stage != .after_scan) return;
            self.after_scans += 1;
            if (self.current.kind != .tick) return self.fail(error.UnattributedAfterScan);
            const service = self.rig.run.owner.owned_streaming.?;
            var completed: usize = 0;
            var first_job: u64 = std.math.maxInt(u64);
            var first_ordinal: u64 = 0;
            // Same safe completed-descriptor observation used by the original race.
            // Worker is parked throughout this entire Control/nested-Render call.
            for (service.jobs) |*job| {
                if (job.state.load(.acquire) != .completed) continue;
                completed += 1;
                if (job.descriptor.job < first_job) {
                    first_job = job.descriptor.job;
                    first_ordinal = job.ordinal;
                }
            }
            self.append(.after_scan, .{ .kind = "after_scan", .occurrence = self.after_scans, .completed = completed, .first_job = first_job, .first_ordinal = first_ordinal, .state = self.rig.run.owner.state });
            const eligible = self.current.allow_cut and self.observed_cut_count < self.current.cut_limit and self.rig.run.owner.state == .playing and completed != 0;
            const run_render = if (self.replaying)
                self.observed_cut_count < self.current.cut_count and self.after_scans == self.current.cuts[self.observed_cut_count]
            else
                eligible;
            if (!run_render or self.failure != null) return;
            if (!eligible) return self.fail(error.ControlledCutNotReached);
            // Only the new two-cut mode adds this guard. The existing single-cut
            // recipe is unchanged. All four actual visible rings must cover Render.
            if (self.current.cut_limit == 2 and !self.twoCutHeadroom()) return self.fail(error.ControlledTwoCutHeadroom);
            self.observed_cuts[self.observed_cut_count] = self.after_scans;
            self.observed_cut_count += 1;
            self.cut_count += 1;
            self.append(.nested_render_begin, .{ .kind = "nested_render_begin", .frames = @as(u32, 256), .channels = @as(u16, 2) });
            self.role = .render;
            if (self.compact_enabled) _ = self.compactCall(.{ .render = .{ .frames = 256, .channels = 2, .path = 2, .anchor = 1, .parent = self.compact_main_serial, .occurrence = self.after_scans } }) catch |err| {
                self.fail(err);
                self.role = .control;
                return;
            };
            const native_mapping = if (lifecycle) self.lifecycleDriver().beginRender(self.life.current_main) catch |err| {
                self.fail(err);
                self.role = .control;
                return;
            } else {};
            const native_call = self.compact_buffer.state.active[@intFromEnum(C.Role.render)];
            var pcm: [512]f32 = undefined;
            self.rig.run.renderer.render(&pcm, 256, 2);
            self.observePcm(&pcm, true);
            if (self.compact_enabled) self.compact_buffer.result(.render, .{ .returned = .{ .render = 512 } }) catch |err| self.fail(err);
            if (lifecycle) self.lifecycleEnd(native_mapping, native_call, false);
            self.role = .control;
            self.append(.nested_render_end, .{ .kind = "nested_render_end", .frame = self.rig.run.renderer.renderFrame() });
        }
        fn workerEnded(raw: *anyopaque, result: anyerror!bool) void {
            const self: *Self = @ptrCast(@alignCast(raw));
            self.worker_end_attempts += 1;
            self.worker_end_thread = std.Thread.getCurrentId();
            if (lifecycle) {
                if (self.life.aborting) return;
                const d = self.lifecycleDriver();
                const mapping = d.workerMapping() orelse return self.fail(error.LifecycleWorkerMapping);
                if (mapping.driver != d or mapping.session != &d.session or mapping.main != self.life.current_main or mapping.role != .worker or
                    !d.bootstrap.worker_active or d.begin_attempts.load(.acquire) != d.end_attempts.load(.acquire) + 1)
                    return self.fail(error.LifecycleWorkerBoundary);
                if (self.life.source.proofFailure() != null) self.fail(error.LifecycleSourceProvenance);
            }
            if (!self.active or self.current.kind != .worker or self.role != .worker) {
                self.fail(error.UnattributedWorkerEnd);
                return;
            }
            // Control pre-read all expected blocks before it requested this call.
            // This real Worker callback writes bounded capture storage only. An
            // earlier poisoned recorder still gets its independent end attempt.
            const worked = result catch |err| {
                self.compactFailure(.worker, err);
                return;
            };
            if (self.compact_enabled) self.compact_buffer.result(.worker, .{ .returned = .{ .worker = worked } }) catch |err| self.fail(err);
        }
        fn workerEndObserver(self: *Self) f.FinalizationDriver.EndObserver {
            return .{ .context = self, .emit = workerEnded };
        }
        fn attach(self: *Self, rig: *AuthoringRig, replaying: bool) !void {
            self.rig = rig;
            self.replaying = replaying;
            const service = rig.run.owner.owned_streaming.?;
            try t.expect(service.offline_causal_replay == null and !service.replay_mode);
            try t.expect(service.test_checkpoint_hook == null and service.test_acceptance_hook == null and service.test_worker_clock_hook == null);
            try t.expect(rig.run.control.test_live_readiness_checkpoint_hook == null and !self.worker_end_attached);
            try rig.rig.attachWorkerEnd(self.workerEndObserver());
            self.worker_end_attached = true;
            rig.run.control.test_live_readiness_checkpoint_hook = .{ .context = self, .checkpoint = readinessPoint };
            service.test_checkpoint_hook = .{ .context = self, .call = point };
            service.test_acceptance_hook = .{ .context = self, .call = atAcceptance };
            service.test_worker_clock_hook = .{ .context = self, .observe = nativeClock, .replay = if (replaying) replayClock else null };
        }
        fn detach(self: *Self) void {
            // Every explicit Worker request has returned before the host gets here.
            // This playback interval is closed before teardown performs real source
            // closes. Full-lifecycle capture will need a later exact-borrow detach.
            if (!self.worker_end_attached) return;
            self.rig.rig.detachWorkerEnd(self.workerEndObserver()) catch @panic("controlled Worker end observer retained custody");
            self.worker_end_attached = false;
            const service = self.rig.run.owner.owned_streaming.?;
            service.test_worker_clock_hook = null;
            service.test_acceptance_hook = null;
            service.test_checkpoint_hook = null;
            self.rig.run.control.test_live_readiness_checkpoint_hook = null;
        }
        fn bindTicket(self: *Self, actual: f.music.MusicRequestTicketV1, expected: f.music.MusicRequestTicketV1) !void {
            try t.expectEqualDeep(self.rig.run.bank.?, actual.bank);
            try t.expectEqual(actual.bank.context, actual.context);
            try t.expectEqualDeep(self.header.bank, expected.bank);
            try t.expectEqual(expected.bank.context, expected.context);
            try t.expect(actual.request_id != 0 and expected.request_id != 0);
            if (self.current.kind == .start) {
                self.canonical_start_ticket = expected;
            } else {
                try t.expect(self.current.kind == .stop);
                try t.expect(!std.meta.eql(self.start_ticket.?, actual));
                try t.expect(!std.meta.eql(self.canonical_start_ticket.?, expected));
                self.canonical_stop_ticket = expected;
            }
            self.current.has_ticket = true;
            self.current.ticket = expected;
        }
        fn normalizeTicket(self: *Self, ticket: *f.music.MusicRequestTicketV1) !void {
            // Full actual ticket identity must match a corresponding real submission.
            // No incarnation is ignored and no ticket is created by the replay tape.
            if (self.start_ticket) |actual| if (std.meta.eql(actual, ticket.*)) {
                ticket.* = self.canonical_start_ticket.?;
                return;
            };
            if (self.stop_ticket) |actual| if (std.meta.eql(actual, ticket.*)) {
                ticket.* = self.canonical_stop_ticket.?;
                return;
            };
            return error.UnmappedControlledTicket;
        }
        fn maintenance(self: *Self) !void {
            if (self.compact_enabled) _ = try self.compactCall(.{ .trace_drain = .{ .inputs = self.trace_inputs.len, .schedule = self.trace_schedule.len } });
            const batch = self.rig.run.owner.copyAndDrainTraceWithProvenanceV1(&self.trace_inputs, &self.trace_schedule) catch |err| {
                self.compactFailure(.trace_drain, err);
                return err;
            };
            if (self.compact_enabled) try self.compact_buffer.result(.control, .{ .returned = .{ .trace_drain = try C.values.TraceDrain.fromPublic(batch) } });
            try t.expect(batch.batch.inputs_dropped == 0 and batch.batch.schedule_dropped == 0 and !batch.batch.counter_exhausted);
            self.append(.trace_batch, .{ .kind = "trace_batch", .value = batch });
            for (self.trace_inputs[0..batch.batch.input_count]) |value| {
                try hashCanonical(&self.input_digest, value);
                self.append(.actual_input, .{ .kind = "actual_input", .value = value });
            }
            for (self.trace_schedule[0..batch.batch.schedule_count]) |value| {
                try hashCanonical(&self.schedule_digest, value);
                self.append(.actual_canonical_schedule, .{ .kind = "actual_canonical_schedule", .value = value });
            }
            self.input_count += batch.batch.input_count;
            self.schedule_count += batch.batch.schedule_count;
            if (self.current.kind == .tick) {
                while (true) {
                    // Replay count comes from explicit captured calls, including null.
                    if (self.compact_enabled and self.replaying and self.compactNextKind() != .receipt_poll) break;
                    if (self.compact_enabled) _ = try self.compactCall(.receipt_poll);
                    const receipt = self.rig.run.owner.pollReceiptV1() catch |err| {
                        self.compactFailure(.receipt_poll, err);
                        return err;
                    };
                    if (receipt) |value| {
                        var normalized = value;
                        try self.normalizeTicket(&normalized.ticket);
                        if (self.compact_enabled) try self.compact_buffer.result(.control, .{ .returned = .{ .receipt_poll = C.values.Receipt.fromPublic(normalized) } });
                        self.append(.receipt_poll, .{ .kind = "receipt_poll", .value = @as(?f.music.MusicRuntimeReceiptV1, normalized) });
                        if (self.start_ticket) |ticket| if (value.ticket.request_id == ticket.request_id and value.event == .terminal) {
                            try t.expect(!self.start_terminal and value.event.terminal == .executed);
                            self.start_terminal = true;
                        };
                        if (self.stop_ticket) |ticket| if (value.ticket.request_id == ticket.request_id) {
                            if (value.event == .accepted) self.stop_accepted += 1 else {
                                try t.expect(value.event.terminal == .executed);
                                self.stop_terminal = true;
                                self.stop_terminal_count += 1;
                            }
                        };
                    } else {
                        if (self.compact_enabled) try self.compact_buffer.result(.control, .{ .returned = .{ .receipt_poll = null } });
                        self.append(.receipt_poll, .{ .kind = "receipt_poll", .value = @as(?f.music.MusicRuntimeReceiptV1, null) });
                        if (!self.compact_enabled or !self.replaying) break;
                    }
                }
            }
            if (self.compact_enabled) _ = try self.compactCall(.snapshot);
            var status = self.rig.run.owner.snapshotV1() catch |err| {
                self.compactFailure(.snapshot, err);
                return err;
            };
            try t.expectEqual(@as(u64, 0), status.stream_fault_count);
            try t.expectEqual(self.rig.run.bank.?.context, status.context);
            status.context = self.header.bank.context;
            if (status.bank) |bank| {
                try t.expectEqualDeep(self.rig.run.bank.?, bank);
                status.bank = self.header.bank;
            }
            if (self.compact_enabled) try self.compact_buffer.result(.control, .{ .returned = .{ .snapshot = C.values.Status.fromPublic(status) } });
            self.last_snapshot_faults = status.stream_fault_count;
            self.append(.actual_status_snapshot, .{ .kind = "actual_status_snapshot", .value = status });
        }
        fn validateOperation(value: Operation, expected_sequence: u64) !void {
            if (value.sequence != expected_sequence or value.sequence > operation_limit + 1 or value.payload_bytes > packet_capacity or value.clock_count > 2)
                return error.InvalidControlledOperation;
            if (value.has_ticket != (value.kind == .start or value.kind == .stop)) return error.InvalidControlledOperation;
            if (value.kind != .worker and value.clock_count != 0) return error.InvalidControlledOperation;
            if (value.cut_limit > 2 or value.cut_count > value.cut_limit or value.allow_cut != (value.cut_limit != 0)) return error.InvalidControlledOperation;
            if (value.kind != .tick and (value.allow_cut or value.cut_count != 0 or value.accepted_frame_count != 0)) return error.InvalidControlledOperation;
            for (value.cuts, 0..) |cut, index| {
                if (index < value.cut_count) {
                    if (cut == 0 or cut > value.after_scans or (index != 0 and cut <= value.cuts[index - 1])) return error.InvalidControlledOperation;
                } else if (cut != 0) return error.InvalidControlledOperation;
            }
            if (value.cut_limit == 2 and (value.cut_count != 2 or value.accepted_frame_count < 2)) return error.MissingControlledCut;
            if (value.accepted_frame_count != 0 and (value.accepted_tick == 0 or value.accepted_last_frame < value.accepted_first_frame)) return error.InvalidControlledOperation;
            switch (value.kind) {
                .start => if (value.argument != @intFromEnum(f.state)) return error.InvalidControlledOperation,
                .tick => if (value.argument != f.rt.max_control_drain) return error.InvalidControlledOperation,
                .render => if (value.argument != 256) return error.InvalidControlledOperation,
                .worker, .stop, .terminal => if (value.argument != 0) return error.InvalidControlledOperation,
            }
            for (value.clocks[0..value.clock_count], 0..) |clock, i| {
                if (clock.operation != value.sequence or clock.job == 0 or clock.stage != (if (i == 0) stream.WorkerClockStage.begin else .end))
                    return error.ControlledClockIdentity;
                if (i == 1 and clock.job != value.clocks[0].job) return error.ControlledClockIdentity;
            }
            if (value.clock_count == 1) return error.MissingControlledClock;
            if (value.kind == .terminal and (value.payload_bytes != 0 or value.checkpoints != 0 or value.after_scans != 0))
                return error.InvalidControlledOperation;
        }
        fn execute(self: *Self, command: Operation) !Operation {
            try self.check();
            if (self.active or command.kind == .terminal or self.operations == operation_limit) return error.InvalidControlledOperation;
            self.current = command;
            self.current.sequence = self.operations + 1;
            self.used = 0;
            self.observed_cuts = .{ 0, 0 };
            self.observed_cut_count = 0;
            self.accepted_tick = 0;
            self.accepted_frame_count = 0;
            self.accepted_first_frame = 0;
            self.accepted_last_frame = 0;
            self.after_scans = 0;
            self.observed_checkpoints = 0;
            self.actual_clock_count = 0;
            self.actual_clocks = @splat(.{});
            self.consumed_clocks = 0;
            self.active = true;
            defer self.active = false;
            self.role = .control;
            const before = self.rig.run.renderer.renderFrame();
            if (self.compact_enabled) {
                self.compact_main_serial = try self.compactCall(self.commandCall(command));
                if (command.kind == .tick) try self.beginControlChunk();
            }
            self.append(.host_begin, .{ .kind = "host_begin", .sequence = self.current.sequence, .operation = command.kind, .argument = command.argument, .frame = before });
            switch (command.kind) {
                .start => {
                    try t.expect(self.start_ticket == null and self.stop_ticket == null);
                    self.start_ticket = self.rig.run.owner.start(self.rig.run.bank.?, @enumFromInt(command.argument)) catch |err| {
                        self.compactFailure(.start, err);
                        return err;
                    };
                    try self.bindTicket(self.start_ticket.?, if (self.replaying) command.ticket else self.start_ticket.?);
                    var ticket = self.start_ticket.?;
                    try self.normalizeTicket(&ticket);
                    if (self.compact_enabled) try self.compact_buffer.result(.control, .{ .returned = .{ .start = C.values.Ticket.fromPublic(ticket) } });
                    self.append(.start_return, .{ .kind = "start_return", .ticket = ticket });
                },
                .stop => {
                    try t.expect(self.start_terminal and self.stop_ticket == null);
                    self.stop_ticket = self.rig.run.owner.submitV1(self.rig.run.bank.?, .{ .stop = .emergency_ramp }) catch |err| {
                        self.compactFailure(.stop, err);
                        return err;
                    };
                    try self.bindTicket(self.stop_ticket.?, if (self.replaying) command.ticket else self.stop_ticket.?);
                    var ticket = self.stop_ticket.?;
                    try self.normalizeTicket(&ticket);
                    if (self.compact_enabled) try self.compact_buffer.result(.control, .{ .returned = .{ .stop = C.values.Ticket.fromPublic(ticket) } });
                    self.append(.stop_return, .{ .kind = "stop_return", .ticket = ticket });
                },
                .worker => {
                    self.role = .worker;
                    const before_end = self.worker_end_attempts;
                    // Driver reports the actual typed result/end on the Worker
                    // before workerCompleted/ACK; this return remains Control work.
                    const worked = try self.rig.rig.workerOne();
                    self.role = .control;
                    try t.expectEqual(before_end + 1, self.worker_end_attempts);
                    try t.expectEqual(self.rig.run.owner.worker_thread.?, self.worker_end_thread.?);
                    try t.expect(self.worker_end_thread.? != std.Thread.getCurrentId());
                    self.append(.worker_return, .{ .kind = "worker_return", .worked = worked });
                    // The capture driver alone uses this actual result to choose
                    // later commands; replay consumes its already recorded commands.
                    self.last_worker_result = worked;
                },
                .tick => {
                    var outcome = self.rig.run.owner.controlTickLiveChronologyV1(@intCast(command.argument), .{ .context = self, .emit = acceptance, .frontier = frontier, .event = tickEvent, .input = liveInput }) catch |err| {
                        self.compactFailure(.tick, err);
                        return err;
                    };
                    if (outcome.stop_deferred) |*value| try self.normalizeTicket(&value.ticket);
                    if (outcome.cold_start_deferred) |*value| try self.normalizeTicket(&value.ticket);
                    if (self.compact_enabled) {
                        try self.finishControlChunk();
                        try self.compact_buffer.result(.control, .{ .returned = .{ .tick = try C.values.TickOutcome.fromPublic(outcome) } });
                    }
                    self.append(.tick_return, .{ .kind = "tick_return", .value = outcome });
                },
                .render => {
                    self.role = .render;
                    const pcm = self.rig.run.render(@intCast(command.argument)) catch |err| {
                        self.compactFailure(.render, err);
                        return err;
                    };
                    defer a.free(pcm);
                    self.observePcm(pcm, false);
                    if (self.compact_enabled) try self.compact_buffer.result(.render, .{ .returned = .{ .render = try C.values.countU32(pcm.len) } });
                    self.role = .control;
                },
                .terminal => unreachable,
            }
            try self.check();
            try self.finishClocks();
            if (self.replaying and (self.observed_cut_count != command.cut_count or !std.meta.eql(self.observed_cuts, command.cuts))) return error.MissingControlledCut;
            if (command.cut_limit == 2 and (self.observed_cut_count != 2 or self.accepted_frame_count < 2)) return error.MissingControlledCut;
            try self.maintenance();
            self.append(.host_end, .{ .kind = "host_end", .frame = self.rig.run.renderer.renderFrame() });
            try self.check();
            self.operations += 1;
            var actual = self.current;
            actual.cuts = self.observed_cuts;
            actual.cut_count = self.observed_cut_count;
            actual.accepted_tick = self.accepted_tick;
            actual.accepted_frame_count = self.accepted_frame_count;
            actual.accepted_first_frame = self.accepted_first_frame;
            actual.accepted_last_frame = self.accepted_last_frame;
            if (self.accepted_frame_count >= 2) {
                self.multi_frame_ticks += 1;
                if (self.first_multi_tick == 0) {
                    self.first_multi_tick = self.accepted_tick;
                    self.first_multi_frame = self.accepted_first_frame;
                    self.last_multi_frame = self.accepted_last_frame;
                }
            }
            actual.clock_count = @intCast(self.actual_clock_count);
            actual.clocks = self.actual_clocks;
            actual.checkpoints = self.observed_checkpoints;
            actual.after_scans = self.after_scans;
            actual.frame_before = before;
            actual.frame_after = self.rig.run.renderer.renderFrame();
            actual.payload_bytes = @intCast(self.used);
            try validateOperation(actual, self.operations);
            return actual;
        }
        fn write(self: *Self, file: std.Io.File, bytes: []const u8) !void {
            if (bytes.len > file_limit - self.file_bytes or (self.compact_enabled and bytes.len > file_limit - self.control_bytes - self.compact_bytes - self.file_bytes - self.comparison_bytes)) return error.ControlledFileBudget;
            try file.writeStreamingAll(t.io, bytes);
            self.digest.update(bytes);
            self.file_bytes += bytes.len;
        }
        fn writeValue(self: *Self, file: std.Io.File, value: anytype) !void {
            var buffer: [trace.codec.maxSize(@TypeOf(value))]u8 = undefined;
            var encoder: trace.codec.Encoder = .{ .bytes = &buffer };
            try encoder.put(value);
            try self.write(file, buffer[0..encoder.offset]);
        }
        fn record(self: *Self, file: ?std.Io.File, kind: Kind, argument: u64, allow_cut: bool) !void {
            const cut_limit: u8 = if (!allow_cut) 0 else if (self.header.max_cuts_per_tick == 2 and self.cut_count == 0) 2 else 1;
            if (self.compact_enabled) try self.compact_buffer.begin(null);
            try self.beginComparison(null);
            const value = try self.execute(.{ .kind = kind, .argument = argument, .allow_cut = allow_cut, .cut_limit = cut_limit });
            if (self.compact_enabled) try self.writeCompactBlock(try self.compact_buffer.finish());
            try self.finishComparisonBlock(value);
            if (file) |oracle| {
                try self.writeValue(oracle, value);
                try self.write(oracle, self.actual[0..self.used]);
            }
        }
        fn workers(self: *Self, file: ?std.Io.File) !void {
            for (0..f.rt.streaming.release_profile.job_capacity + f.resource_count * 3 + 8) |_| {
                try self.record(file, .worker, 0, false);
                if (!self.last_worker_result) return;
            }
            return error.WorkerDidNotDrain;
        }
        fn captureRecipe(self: *Self, file: ?std.Io.File) !void {
            errdefer |err| std.debug.print("controlled recipe failure {s}: operation={d} kind={s} start={} stop={} latched={any}\n", .{ @errorName(err), self.operations, @tagName(self.current.kind), self.start_terminal, self.stop_terminal, self.failure });
            if (file) |oracle| try self.writeValue(oracle, self.header);
            try self.record(file, .start, @intFromEnum(f.state), false);
            try self.record(file, .tick, f.rt.max_control_drain, false);
            try self.workers(file);
            for (0..256) |_| {
                try self.record(file, .tick, f.rt.max_control_drain, false);
                if (self.start_terminal) break;
                // Record every real Worker call needed for the configured
                // initial high-water lead, including its actual source events.
                try self.workers(file);
                try self.record(file, .render, 256, false);
            }
            try t.expect(self.start_terminal);
            try self.workers(file);
            for (0..128) |_| {
                try self.record(file, .tick, f.rt.max_control_drain, true);
                if (self.observed_cut_count == 0) try self.record(file, .render, 256, false);
                try self.workers(file);
            }
            try self.record(file, .tick, f.rt.max_control_drain, false);
            try self.record(file, .stop, 0, false);
            for (0..256) |_| {
                try self.record(file, .tick, f.rt.max_control_drain, false);
                try self.workers(file);
                try self.record(file, .render, 256, false);
                try self.record(file, .tick, f.rt.max_control_drain, false);
                if (self.stop_terminal) break;
            }
            try self.requireResult();
            if (file) |oracle| try self.writeValue(oracle, Operation{ .kind = .terminal, .sequence = self.operations + 1 });
        }
        fn initialReadinessQualified(self: *const Self) bool {
            if (self.readiness_outer_points != 0 or self.initial_readiness_inputs < 4) return false;
            for (self.initial_readiness_assets, self.initial_readiness_high) |asset, high| {
                if (asset == 0 or !high) return false;
            }
            return true;
        }

        fn requireResult(self: *Self) !void {
            errdefer |err| std.debug.print("controlled result failure {s}: start={} stop={} accepted={d} terminals={d} cuts={d} frames={d} audible={} multi={d} inputs={d} schedule={d} outer={d} group={} faults={any}\n", .{ @errorName(err), self.start_terminal, self.stop_terminal, self.stop_accepted, self.stop_terminal_count, self.cut_count, self.pcm_frames, self.audible, self.multi_frame_ticks, self.input_count, self.schedule_count, self.readiness_outer_points, self.rig.run.owner.active_group != null, self.last_snapshot_faults });
            try self.check();
            try t.expect(self.start_terminal and self.stop_terminal and self.stop_accepted == 1 and self.stop_terminal_count == 1);
            try t.expect(self.cut_count > 1 and self.pcm_frames >= 32768 and self.audible);
            if (self.header.max_cuts_per_tick == 2) {
                try t.expect(self.multi_frame_ticks != 0 and self.first_multi_tick != 0);
                try t.expect(self.last_multi_frame >= self.first_multi_frame + 256);
            }
            try t.expect(self.input_count != 0 and self.schedule_count != 0);
            try t.expect(self.initialReadinessQualified());
            try t.expect(self.rig.run.owner.active_group == null);
            // Use the last explicitly recorded actual snapshot; do not add an
            // unrecorded postcondition API query outside the compact call sequence.
            try t.expectEqual(@as(u64, 0), self.last_snapshot_faults.?);
        }
        fn readExact(self: *Self, file: std.Io.File, buffer: []u8) !void {
            if (buffer.len > file_limit - self.offset) return error.ControlledFileBudget;
            if (try file.readPositionalAll(t.io, buffer, self.offset) != buffer.len) return error.TruncatedControlledRecipe;
            self.offset += buffer.len;
            self.digest.update(buffer);
        }
        fn readValue(self: *Self, file: std.Io.File, comptime T: type) !T {
            var buffer: [trace.codec.maxSize(T)]u8 = undefined;
            try self.readExact(file, &buffer);
            var decoder: trace.codec.Decoder = .{ .bytes = &buffer };
            const value = try decoder.get(T);
            try decoder.finish();
            return value;
        }
        fn readOperation(self: *Self, file: std.Io.File, sequence: u64) !Operation {
            const value = try self.readValue(file, Operation);
            try validateOperation(value, sequence);
            if (value.cut_limit > self.header.max_cuts_per_tick) return error.InvalidControlledOperation;
            try self.readExact(file, self.expected[0..value.payload_bytes]);
            return value;
        }
        fn hashValue(self: *Self) [32]u8 {
            var copy = self.digest;
            var result: [32]u8 = undefined;
            copy.final(&result);
            return result;
        }
        fn preflight(self: *Self, file: std.Io.File, expected: Header, expected_hash: [32]u8, expected_bytes: u64) !void {
            self.offset = 0;
            self.digest = sha.init(.{});
            const header = try self.readValue(file, Header);
            if (!std.meta.eql(expected, header)) return error.ControlledSourceIdentity;
            var sequence: u64 = 1;
            while (true) : (sequence += 1) {
                const op = try self.readOperation(file, sequence);
                if (op.kind == .terminal) break;
            }
            var extra: [1]u8 = undefined;
            if (try file.readPositionalAll(t.io, &extra, self.offset) != 0) return error.ExtraControlledBytes;
            const actual_hash = self.hashValue();
            if (self.offset != expected_bytes or !std.mem.eql(u8, &actual_hash, &expected_hash)) return error.ControlledSourceHash;
            self.offset = trace.codec.maxSize(Header);
            self.digest = sha.init(.{});
            self.oracle_source_bytes = expected_bytes;
        }
        fn copyRange(self: *Self, source: std.Io.File, destination: std.Io.File, start: u64, length: u64) !void {
            if (start > file_limit or length > file_limit - start) return error.ControlledFileBudget;
            var offset = start;
            const end = start + length;
            while (offset < end) {
                const count: usize = @intCast(@min(@as(u64, 64 * 1024), end - offset));
                const buffer = self.expected[0..count];
                if (try source.readPositionalAll(t.io, buffer, offset) != count) return error.TruncatedControlledRecipe;
                try destination.writeStreamingAll(t.io, buffer);
                offset += count;
            }
        }
        fn preflightNegatives(self: *Self, directory: std.Io.Dir, source: std.Io.File, original_hash: [32]u8, original_bytes: u64) !void {
            // Called only after original destruction and before fresh construction.
            // No engine pointer is used here; corrupt tapes cannot issue host calls.
            try t.expect(self.operations == 0 and !self.active and self.start_ticket == null and self.stop_ticket == null);
            const header_bytes = trace.codec.maxSize(Header);
            const operation_bytes = comptime trace.codec.maxSize(Operation);
            self.offset = header_bytes;
            const first = try self.readValue(source, Operation);
            const first_end = self.offset + first.payload_bytes;
            // Even the deliberately duplicated/extended test files stay in budget.
            const largest_extra = @max(first_end - header_bytes, 1);
            if (original_bytes > file_limit - largest_extra) return error.ControlledFileBudget;
            self.offset = first_end;
            const second = try self.readValue(source, Operation);
            const second_end = self.offset + second.payload_bytes;
            self.offset = header_bytes;
            var clock_offset: u64 = 0;
            var clock_operation: Operation = undefined;
            while (true) {
                const before = self.offset;
                const op = try self.readValue(source, Operation);
                if (op.kind == .terminal) return error.MissingControlledClockFixture;
                if (op.clock_count == 2) {
                    clock_offset = before;
                    clock_operation = op;
                    break;
                }
                self.offset += op.payload_bytes;
            }
            for (0..6) |mutation| {
                const writer = try directory.createFile(t.io, "controlled-corrupt.bin", .{ .truncate = true });
                {
                    defer writer.close(t.io);
                    switch (mutation) {
                        0 => { // Remove the entire first actual operation.
                            try self.copyRange(source, writer, 0, header_bytes);
                            try self.copyRange(source, writer, first_end, original_bytes - first_end);
                        },
                        1 => { // Duplicate the first actual operation.
                            try self.copyRange(source, writer, 0, first_end);
                            try self.copyRange(source, writer, header_bytes, original_bytes - header_bytes);
                        },
                        2 => { // Swap the first two whole actual operation packets.
                            try self.copyRange(source, writer, 0, header_bytes);
                            try self.copyRange(source, writer, first_end, second_end - first_end);
                            try self.copyRange(source, writer, header_bytes, first_end - header_bytes);
                            try self.copyRange(source, writer, second_end, original_bytes - second_end);
                        },
                        3 => { // Structurally valid native clock-value corruption.
                            try self.copyRange(source, writer, 0, clock_offset);
                            var changed = clock_operation;
                            changed.clocks[0].sample.value ^= 1;
                            var bytes: [operation_bytes]u8 = undefined;
                            var encoder: trace.codec.Encoder = .{ .bytes = &bytes };
                            try encoder.put(changed);
                            try t.expectEqual(bytes.len, encoder.offset);
                            try writer.writeStreamingAll(t.io, &bytes);
                            const rest = clock_offset + operation_bytes;
                            try self.copyRange(source, writer, rest, original_bytes - rest);
                        },
                        4 => try self.copyRange(source, writer, 0, original_bytes - 1),
                        5 => {
                            try self.copyRange(source, writer, 0, original_bytes);
                            try writer.writeStreamingAll(t.io, &.{0});
                        },
                        else => unreachable,
                    }
                }
                const reader = try directory.openFile(t.io, "controlled-corrupt.bin", .{ .mode = .read_only });
                defer reader.close(t.io);
                const expected: anyerror = switch (mutation) {
                    0, 1, 2 => error.InvalidControlledOperation,
                    3 => error.ControlledSourceHash,
                    4 => error.TruncatedControlledRecipe,
                    5 => error.ExtraControlledBytes,
                    else => unreachable,
                };
                try t.expectError(expected, self.preflight(reader, self.header, original_hash, original_bytes));
                try t.expect(self.operations == 0 and !self.active and self.start_ticket == null and self.stop_ticket == null);
            }
            // Revalidate the untouched, retained original handle before use.
            try self.preflight(source, self.header, original_hash, original_bytes);
        }
        fn replayRecipe(self: *Self, file: ?std.Io.File) !void {
            while (true) {
                // Input execution is selected solely by compact calls/clocks/anchors.
                const block = try self.readCompactBlock();
                self.compact_guide = try self.compact_decoder.decodeBlock(block);
                if (self.compact_guide.terminal) |terminal| {
                    self.expected_compact_terminal = terminal;
                    if (self.comparison_file != null) {
                        self.comparison_expected_terminal = try self.readComparisonTerminal();
                        if (self.comparison_offset != self.comparison_source_bytes) return error.ComparisonExtraBytes;
                    }
                    if (file) |oracle| {
                        const oracle_terminal = try self.readOperation(oracle, self.operations + 1);
                        if (oracle_terminal.kind != .terminal) return error.CompactOracleBoundary;
                    }
                    break;
                }
                self.compact_call_cursor = 0;
                const command = try self.guideCommand();
                // The optional oracle is only an output checker. Removing it does
                // not select any command, raw clock, cut or maintenance call.
                const expected: ?Operation = if (file) |oracle| try self.readOperation(oracle, self.operations + 1) else null;
                const reference = if (self.comparison_file != null) try self.readComparisonBlock() else null;
                try self.compact_buffer.begin(block);
                try self.beginComparison(reference);
                const actual = try self.execute(command);
                if (self.compact_call_cursor != self.compact_guide.call_count) return error.CompactMissingCall;
                try self.writeCompactBlock(try self.compact_buffer.finish());
                try self.finishComparisonBlock(actual);
                if (expected) |oracle| {
                    try t.expectEqualDeep(oracle, actual);
                    try t.expectEqualSlices(u8, self.expected[0..oracle.payload_bytes], self.actual[0..self.used]);
                }
            }
            try self.requireResult();
        }
        const NativeLane = @import("controlled_native_lane.zig");
        const SourceCallbacks = @import("controlled_source_callbacks.zig");
        const Driver = f.FinalizationDriver;
        const Binding = f.music.MusicRuntime.FinalizationTests;
        const NativeOrder = f.rt.capture_order;
        const Quiescence = f.runtime.audio.RuntimeRenderer.DeviceQuiescence;
        const LifecycleState = if (lifecycle) struct {
            // Actual custody is committed at the native return, before any
            // fallible output conversion. History is a separate pure checker.
            provider: ?*source_provider.Provider = null,
            owner_created: bool = false,
            registered: bool = false,
            owner_destroyed: bool = false,
            host_released: bool = false,
            provider_released: bool = false,
            worker_started: bool = false,
            worker_joined: bool = false,
            never_started: bool = false,
            startup: ?Quiescence = null,
            final_token: ?Quiescence = null,
            load: ?f.music.MusicLoadTicketV1 = null,
            original_load: ?C.values.Lifecycle.LoadTicket = null,
            actual_bank: ?f.music.MusicBankRefV1 = null,
            service: ?*stream.Service = null,
            park: ?Binding.Park = null,
            capability: ?Binding.Capability = null,
            report: ?Binding.Report = null,
            provider_ref: C.Ref = 0,
            owner_ref: C.Ref = 0,
            session_ref: C.Ref = 0,
            load_ref: C.Ref = 0,
            bank_ref: C.Ref = 0,
            service_ref: C.Ref = 0,
            startup_ref: C.Ref = 0,
            final_ref: C.Ref = 0,
            park_ref: C.Ref = 0,
            capability_ref: C.Ref = 0,
            destroyed_ref: C.Ref = 0,
            history: C.History = .{},
            call: C.Call = .{ .provider_create = .{} },
            before: C.History = .{},
            actual_result: ?C.Result = null,
            native_error: ?anyerror = null,
            tick_entered: bool = false,
            playback_cuts: u8 = 0,
            ordinary_ack_lag_observed: bool = false,
            parked_ack_equal_observed: bool = false,
            active_mapping: ?Driver.Mapping = null,
            current_main: u64 = 0,
            current_call: u64 = 0,
            abort_main: u64 = 0,
            aborting: bool = false,
            control_lane: NativeOrder.Storage(C.max_points_per_operation + 2) = .{},
            render_lane: NativeOrder.Storage(C.max_points_per_operation + 2) = .{},
            worker_lane: NativeOrder.Storage(C.max_points_per_operation + 2) = .{},
            lane_states: [3]NativeLane.LaneState = @splat(.{}),
            native_records: u64 = 0,
            native_operations: u64 = 0,
            native_block_records: usize = 0,
            native_block_points: usize = 0,
            trace_batch: ?@typeInfo(@typeInfo(@TypeOf(f.music.MusicRuntime.copyAndDrainTraceWithProvenanceV1)).@"fn".return_type.?).error_union.payload = null,
            join_receipt: ?C.Join = null,
            last_receipt: ?LifecycleReceipt = null,
            clock: Binding.JoinedClock = .{},
            source: SourceCallbacks.Wrapper = .{},
            source_table: ?f.music.MusicSourceProviderV1 = null,
            final_counts: ?C.Counts = null,
            final_source_error: ?C.values.Lifecycle.SourceError = null,
            aborted_native_clocks: u64 = 0,
            abort_clock_prefix: [2]C.RawClock = undefined,
            abort_clock_prefix_count: u8 = 0,
            abort_clock_diagnostic_overflow: bool = false,
        } else void;

        fn lifecycleDriver(self: *Self) *Driver {
            return &self.rig.rig.gate_worker.?;
        }
        fn lifecycleRoles(self: *Self) NativeOrder.Roles {
            return .{ .control = &self.life.control_lane.collector, .render = &self.life.render_lane.collector, .worker = &self.life.worker_lane.collector };
        }
        fn initializeLifecycle(self: *Self, compiled: []const u8) !void {
            try self.life.control_lane.initInPlace(.control);
            try self.life.render_lane.initInPlace(.render);
            try self.life.worker_lane.initInPlace(.worker);
            try self.life.clock.init(self, if (self.replaying) lifecycleNextClock else null);
            self.lifecycle_compiled = compiled;
        }
        fn lifecycleHooks(self: *Self) Binding.Hooks {
            return .{
                .checkpoint = .{ .context = self, .call = point },
                .acceptance = .{ .context = self, .call = atAcceptance },
                .worker_clock = .{ .context = self, .observe = lifecycleObservedClock, .joined = &self.life.clock },
                .control_readiness = .{ .context = self, .checkpoint = readinessPoint },
            };
        }
        fn lifecycleSource(raw: *anyopaque, event: SourceCallbacks.Event) bool {
            const self: *Self = @ptrCast(@alignCast(raw));
            // A wrapper provenance failure can precede its genuine success
            // result. Latch it now, not at the later Host return/next command.
            if (self.life.source.proofFailure() != null) self.fail(error.LifecycleSourceProvenance);
            if (self.failure != null) return false;
            if (!self.life.registered or !self.active or self.role != .worker or self.current.kind != .worker)
                self.fail(error.LifecycleSourceAttribution);
            if (self.failure != null) return false;
            self.lifecycleLiteral(.source_callback, .worker, event);
            return self.failure == null;
        }
        fn lifecycleNextClock(raw: *anyopaque, stage: stream.WorkerClockStage, job: u64) ?stream.OfflineClockSample {
            const self: *Self = @ptrCast(@alignCast(raw));
            if (self.life.source.proofFailure() != null) self.fail(error.LifecycleSourceProvenance);
            // No Guide state is touched after the first failure, including
            // failures earlier in the same actual Worker call.
            if (self.failure != null or self.life.aborting) return null;
            return self.takeClock(stage, job) catch null;
        }
        fn lifecycleObservedClock(raw: *anyopaque, stage: stream.WorkerClockStage, job: u64, sample: stream.OfflineClockSample) void {
            const self: *Self = @ptrCast(@alignCast(raw));
            if (self.life.clock.source == .abort_native) {
                self.life.aborted_native_clocks +|= 1;
                if (self.life.abort_clock_prefix_count < self.life.abort_clock_prefix.len) {
                    self.life.abort_clock_prefix[self.life.abort_clock_prefix_count] = .{
                        .stage = switch (stage) {
                            .begin => .begin,
                            .end => .end,
                        },
                        .job = job,
                        .value = sample.value,
                        .available = sample.available,
                        .error_code = sample.error_code,
                    };
                    self.life.abort_clock_prefix_count += 1;
                } else self.life.abort_clock_diagnostic_overflow = true;
                self.fail(error.LifecycleNativeAbortClock);
                // This is genuine cleanup evidence only. A poisoned recording
                // cannot emit a successful terminal or comparison marker.
                return;
            }
            if (self.life.clock.source != @as(@TypeOf(self.life.clock.source), if (self.replaying) .replay_input else .capture_native))
                return self.fail(error.LifecycleClockProvenance);
            nativeClock(raw, stage, job, sample);
        }
        fn lifecycleLiteral(self: *Self, comptime tag: CS.Tag, role: C.Role, value: anytype) void {
            if (self.failure != null) return;
            if (!self.active) return self.fail(error.LifecycleLiteralAttribution);
            self.comparison_buffer.emit(tag, role, self.compact_buffer.state.active[@intFromEnum(role)], value) catch |err| self.fail(err);
        }
        fn lifecycleChunk(self: *Self, mapping: NativeLane.Mapping, records: []const NativeOrder.Record, operation: *NativeLane.Operation) !void {
            var bytes: [NativeLane.max_payload]u8 = undefined;
            const encoded = try NativeLane.encode(mapping, records, &bytes);
            const decoded = try NativeLane.decode(encoded);
            try operation.accept(&decoded);
            if (self.failure == null) try self.comparison_buffer.emitBytes(.native_role_chunk, mapping.role, self.compact_buffer.state.active[@intFromEnum(mapping.role)], encoded);
        }
        fn lifecycleDrain(self: *Self, mapping: Driver.Mapping, call: u64, failed: bool) void {
            const d = self.lifecycleDriver();
            if (mapping.driver != d or mapping.session != &d.session or mapping.main != self.life.current_main)
                self.fail(error.LifecycleNativeMapping);
            const lane = self.lifecycleRoles().get(mapping.role);
            const role = NativeLane.roleFromNative(mapping.role);
            const index = @intFromEnum(role); // explicit named C/R/W conversion above
            const wire: NativeLane.Mapping = .{ .role = role, .main = mapping.main, .call = call, .native_operation = mapping.role_operation };
            var operation = NativeLane.Operation.init(wire, self.life.lane_states[index]) catch |err| {
                self.fail(err);
                while (lane.pop() != null) {}
                return;
            };
            var records: [NativeLane.max_records]NativeOrder.Record = undefined;
            var count: usize = 0;
            var total: usize = 0;
            while (lane.pop()) |record_value| {
                records[count] = record_value;
                count += 1;
                total += 1;
                if (count == records.len) {
                    self.lifecycleChunk(wire, &records, &operation) catch |err| self.fail(err);
                    count = 0;
                }
            }
            if (count != 0) self.lifecycleChunk(wire, records[0..count], &operation) catch |err| self.fail(err);
            const state = operation.finish() catch |err| return self.fail(err);
            if (operation.result_code.? != @intFromBool(failed) or total > C.max_points_per_operation + 2 or
                lane.incomplete() or d.mapping_incomplete) self.fail(error.LifecycleIncompleteLane);
            self.life.lane_states[index] = state;
            self.life.native_records += total;
            self.life.native_operations += 1;
            self.life.native_block_records += total;
            self.life.native_block_points += total - 2;
            if (self.life.native_block_points > C.max_points_per_operation or self.life.native_block_records > C.max_points_per_operation + 2 * C.max_block_calls)
                self.fail(error.LifecycleNativeBlockBudget);
        }
        fn lifecycleEnd(self: *Self, mapping: Driver.Mapping, call: u64, failed: bool) void {
            const d = self.lifecycleDriver();
            switch (mapping.role) {
                .control => d.endControl(mapping, failed) catch @panic("lifecycle Control end retained custody"),
                .render => d.endRender(mapping, failed) catch @panic("lifecycle Render end retained custody"),
                .worker => {}, // already ended on the genuine Worker before ACK
            }
            self.lifecycleDrain(mapping, call, failed);
        }
        fn lifecycleBegin(self: *Self, call: C.Call, serial: u64) !?Driver.Mapping {
            if (!self.life.registered or self.life.host_released) return null;
            const d = self.lifecycleDriver();
            return switch (call) {
                .load_submit, .load_poll, .load_ack, .post_load_milestone, .shutdown, .initial_cleanup_tick, .start, .stop, .trace_drain, .receipt_poll, .snapshot => try d.beginControl(self.life.current_main, .ordinary),
                .prepare_final, .finalize, .destroy_empty => try d.beginControl(self.life.current_main, .finalization),
                .tick => |v| try d.beginTick(self.life.current_main, .playback, v.drain, self.lifecycleSink()),
                .cleanup_tick => |v| try d.beginTick(self.life.current_main, .cleanup, v.drain, self.lifecycleSink()),
                .render, .cleanup_render => try d.beginRender(self.life.current_main),
                else => blk: {
                    _ = serial;
                    break :blk null;
                },
            };
        }
        fn lifecycleSink(self: *Self) f.rt.ControlRuntime.LiveAcceptanceSinkV1 {
            return .{ .context = self, .emit = acceptance, .frontier = frontier, .event = tickEvent, .input = liveInput };
        }
        fn lifecycleExpected(self: *Self) ?C.ReturnValue {
            if (!self.replaying) return null;
            const result = self.compact_guide.main_result orelse return null;
            return if (result == .returned) result.returned else null;
        }
        fn lifecycleToken(self: *Self, ref: C.Ref) !Quiescence {
            if (ref != 0 and ref == self.life.startup_ref) return self.life.startup orelse error.LifecycleMissingToken;
            if (ref != 0 and ref == self.life.final_ref) return self.life.final_token orelse error.LifecycleMissingToken;
            return error.LifecycleForeignToken;
        }
        fn lifecycleCapability(self: *Self, actual: Binding.Capability, creating: C.Ref) !C.Capability {
            const d = self.lifecycleDriver();
            if (actual.owner != self.rig.run.owner or actual.session != &d.session or actual.service != self.life.service or
                self.life.park == null or !std.meta.eql(actual.park, self.life.park.?) or actual.nonce == 0)
                return error.LifecycleCapabilityIdentity;
            const token_ref = if (self.life.final_token) |token| blk: {
                if (!std.meta.eql(token, actual.quiescence)) return error.LifecycleCapabilityIdentity;
                break :blk self.life.final_ref;
            } else blk: {
                if (!std.meta.eql(self.life.startup orelse return error.LifecycleMissingToken, actual.quiescence)) return error.LifecycleCapabilityIdentity;
                break :blk self.life.startup_ref;
            };
            if (self.life.capability) |prior| {
                if (!std.meta.eql(prior, actual)) return error.LifecycleCapabilityIdentity;
            } else {
                self.life.capability = actual;
                self.life.capability_ref = creating;
            }
            return .{ .capability = self.life.capability_ref, .owner = self.life.owner_ref, .session = self.life.session_ref, .service = self.life.service_ref, .park = self.life.park_ref, .nonce = actual.nonce, .token = token_ref };
        }
        fn lifecycleBoundary(self: *Self) !C.Boundary {
            const d = self.lifecycleDriver();
            const boundary = d.last_boundary orelse return error.LifecycleMissingBoundary;
            if (boundary.owner_alive != d.owner_alive or boundary.phase != d.session.phase.load(.acquire) or
                boundary.capability_issued != (d.session.capability != null) or !std.meta.eql(boundary.report, d.session.actual_report))
                return error.LifecycleBoundaryIdentity;
            if (d.owner_alive) {
                if (boundary.control_torn_down == null or boundary.control_torn_down.? != self.rig.run.owner.control_torn_down)
                    return error.LifecycleBoundaryIdentity;
            } else if (boundary.control_torn_down != null or boundary.report == null) return error.LifecycleBoundaryIdentity;
            var sealed_ref: ?C.Ref = null;
            if (d.sealed) |actual| {
                if (self.life.capability == null or !std.meta.eql(actual, self.life.capability.?)) return error.LifecycleCapabilityIdentity;
                sealed_ref = self.life.capability_ref;
            }
            return .{ .owner_alive = boundary.owner_alive, .control_torn_down = boundary.control_torn_down, .phase = C.Phase.fromNative(boundary.phase), .capability_issued = boundary.capability_issued, .gate_stopped = d.gate.stopped.load(.acquire), .sealed_capability = sealed_ref, .report = if (boundary.report) |report| C.values.Lifecycle.ShutdownReport.fromPublic(report) else null };
        }
        fn lifecycleJoin(self: *Self) C.Join {
            const d = self.lifecycleDriver();
            return .{ .thread_joined = self.life.worker_joined, .never_started = self.life.never_started, .worker_exited = d.worker_exited.load(.acquire), .gate_stopped = d.gate.stopped.load(.acquire), .begin_attempts = d.begin_attempts.load(.acquire), .end_attempts = d.end_attempts.load(.acquire), .ack_end_attempts = d.ack_end_attempts.load(.acquire) };
        }
        fn lifecycleNativeError(self: *Self, err: anyerror) anyerror {
            self.life.native_error = err;
            return err;
        }
        fn lifecycleConstructorConfigEqual(actual: f.music.MusicRuntimeConfigV1, requested: f.music.MusicRuntimeConfigV1) bool {
            // This fixed recipe admits no gain/crossfade bindings. Their owned
            // empty slice addresses are not caller identity. Canonicalize only
            // these verified-empty descriptors in a comparison copy; all other
            // native config fields still participate in the complete equality.
            if (actual.layer_gain.bindings.len != 0 or requested.layer_gain.bindings.len != 0 or
                actual.crossfade.bindings.len != 0 or requested.crossfade.bindings.len != 0) return false;
            var compared = actual;
            compared.layer_gain.bindings = requested.layer_gain.bindings;
            compared.crossfade.bindings = requested.crossfade.bindings;
            return std.meta.eql(compared, requested);
        }
        fn lifecycleInvoke(self: *Self, call: C.Call, serial: u64) !C.ReturnValue {
            const ref: C.Ref = std.math.cast(C.Ref, serial) orelse return error.LifecycleReferenceOverflow;
            switch (call) {
                .provider_create => |v| {
                    const fault: source_provider.Fault = switch (v.recipe) {
                        1 => .{},
                        2 => .{ .fail_open_call = 2 },
                        else => return error.LifecycleUnsupportedRecipe,
                    };
                    const provider = source_provider.Provider.create(a, self.lifecycle_compiled, fault) catch |err| return self.lifecycleNativeError(err);
                    self.life.provider = provider;
                    self.life.provider_ref = ref;
                    try self.life.source.init(provider, .{ .context = self, .emit = lifecycleSource });
                    self.life.source_table = self.life.source.provider();
                    return .{ .provider_create = .{ .provider = ref, .counts = try C.Counts.fromNative(provider.counts) } };
                },
                .owner_create => |v| {
                    if (v.provider != self.life.provider_ref or v.recipe != 1) return error.LifecycleForeignProvider;
                    const rig = unstartedControlledAuthoringRig(self.life.provider.?, a) catch |err| return self.lifecycleNativeError(err);
                    self.rig = rig;
                    self.life.owner_created = true;
                    self.life.owner_ref = ref;
                    self.process_owner_created = true;
                    const expected: f.music.MusicRuntimeConfigV1 = .{ .kind = .authoring, .control_driver = .integrated, .quantum_frames = 256 };
                    const actual = rig.run.owner.config_v1;
                    const owned_layer = rig.run.owner.layer_config orelse return error.LifecycleConstructorIdentity;
                    const owned_crossfade = rig.run.owner.crossfade_config orelse return error.LifecycleConstructorIdentity;
                    if (!lifecycleConstructorConfigEqual(actual, expected) or actual.context != self.compact_header.context or
                        actual.seed != self.compact_header.seed or rig.run.bank != null or rig.run.owner.owned_streaming != null or
                        !std.meta.eql(actual.layer_gain, owned_layer.value) or !std.meta.eql(actual.crossfade, owned_crossfade.value))
                        return error.LifecycleConstructorIdentity;
                    if (!std.meta.eql(actual, expected)) std.debug.print("controlled-lifecycle-constructor: all_config_values_equal=true owned_bindings_exact=true layer_empty_pointer_equal={} crossfade_empty_pointer_equal={}\n", .{
                        actual.layer_gain.bindings.ptr == expected.layer_gain.bindings.ptr,
                        actual.crossfade.bindings.ptr == expected.crossfade.bindings.ptr,
                    });
                    return .{ .owner_create = .{ .owner = ref, .recipe = 1, .context = actual.context, .seed = actual.seed } };
                },
                .quiescence_acquire => |v| {
                    if (v.owner != self.life.owner_ref) return error.LifecycleForeignOwner;
                    const token = self.rig.run.renderer.acquireDeviceQuiescence() catch |err| return self.lifecycleNativeError(err);
                    switch (v.purpose) {
                        .startup => {
                            self.life.startup = token;
                            self.life.startup_ref = ref;
                        },
                        .final => {
                            self.life.final_token = token;
                            self.life.final_ref = ref;
                        },
                    }
                    if (token.renderer != self.rig.run.renderer or token.context != self.rig.run.control or token.incarnation == 0)
                        return error.LifecycleQuiescenceIdentity;
                    return .{ .quiescence_acquire = .{ .token = ref, .owner = self.life.owner_ref, .incarnation = token.incarnation } };
                },
                .session_register => |v| {
                    if (v.owner != self.life.owner_ref or v.provider != self.life.provider_ref or v.token != self.life.startup_ref or v.hook_recipe != 1)
                        return error.LifecycleRegistrationIdentity;
                    self.rig.rig.gate_worker = .{};
                    const d = self.lifecycleDriver();
                    d.initJoinedHooks(self.rig.run.owner, self.lifecycleRoles(), self.lifecycle_compiled, self.life.source_table.?, try self.lifecycleToken(v.token), self.workerEndObserver(), self.lifecycleHooks()) catch |err| return self.lifecycleNativeError(err);
                    self.life.registered = true;
                    self.life.session_ref = ref;
                    return .{ .session_register = .{ .session = ref, .host = ref } };
                },
                .worker_start => |v| {
                    if (v.owner != self.life.owner_ref) return error.LifecycleForeignOwner;
                    self.lifecycleDriver().start() catch |err| return self.lifecycleNativeError(err);
                    self.life.worker_started = true;
                    return .worker_start;
                },
                .load_submit => |v| {
                    if (v.owner != self.life.owner_ref or v.provider != self.life.provider_ref) return error.LifecycleLoadIdentity;
                    const ticket = self.rig.run.owner.loadBankWithSources(self.lifecycle_compiled, self.life.source_table.?) catch |err| return self.lifecycleNativeError(err);
                    self.life.load = ticket;
                    self.life.load_ref = ref;
                    const actual = C.values.Lifecycle.LoadTicket.fromPublic(ticket);
                    const canonical = if (self.lifecycleExpected()) |value| if (value == .load_submit) value.load_submit.ticket else return error.LifecycleExpectedResult else actual;
                    if (actual.context != self.rig.run.owner.config_v1.context or actual.sequence == 0 or
                        canonical.context != self.compact_header.context or canonical.sequence == 0) return error.LifecycleLoadIdentity;
                    self.life.original_load = canonical;
                    return .{ .load_submit = .{ .load = ref, .ticket = canonical } };
                },
                .load_poll => |v| {
                    if (v.owner != self.life.owner_ref or v.load != self.life.load_ref) return error.LifecycleLoadIdentity;
                    const actual = self.rig.run.owner.pollLoad(self.life.load.?) catch |err| return self.lifecycleNativeError(err);
                    switch (actual) {
                        .pending => return .{ .load_poll = .pending },
                        .failed => |failure_value| return .{ .load_poll = .{ .failed = C.values.host.Failure.fromPublic(failure_value) } },
                        .ready => |ready| {
                            // Native publication is already real. Retain the
                            // returned bank and exact Service before comparison.
                            self.rig.run.bank = ready.bank;
                            const service = self.rig.run.owner.owned_streaming;
                            if (self.life.actual_bank == null) {
                                self.life.actual_bank = ready.bank;
                                self.life.service = service;
                                self.life.bank_ref = ref;
                                self.life.service_ref = ref;
                            }
                            if (!std.meta.eql(self.life.actual_bank.?, ready.bank) or service == null or self.life.service != service or
                                self.lifecycleDriver().bootstrap.service != service or self.lifecycleDriver().bootstrap.stage != .published)
                                return error.LifecyclePublishedIdentity;
                            const canonical = if (self.lifecycleExpected()) |value| if (value == .load_poll and value.load_poll == .ready)
                                value.load_poll.ready.actual_bank
                            else
                                return error.LifecycleExpectedResult else C.values.BankRef.fromPublic(ready.bank);
                            if (canonical.context != self.compact_header.context or ready.bank.context != self.rig.run.owner.config_v1.context)
                                return error.LifecyclePublishedIdentity;
                            self.header.bank = canonical.toPublic();
                            return .{ .load_poll = .{ .ready = .{ .bank = self.life.bank_ref, .service = self.life.service_ref, .actual_bank = canonical, .content_hash = ready.content_hash } } };
                        },
                    }
                },
                .load_ack => |v| {
                    if (v.owner != self.life.owner_ref or v.load != self.life.load_ref) return error.LifecycleLoadIdentity;
                    self.rig.run.owner.acknowledgeLoad(self.life.load.?) catch |err| return self.lifecycleNativeError(err);
                    self.life.load = null;
                    return .load_ack;
                },
                .post_load_milestone => |v| {
                    if (v.owner != self.life.owner_ref or v.bank != self.life.bank_ref or self.life.load != null or
                        !std.meta.eql(self.rig.run.bank.?, self.life.actual_bank.?)) return error.LifecyclePublishedIdentity;
                    const actual = bootstrap(self.rig);
                    self.header.bootstrap = actual;
                    return .{ .post_load_milestone = .{ .bank = self.life.bank_ref, .actual_bank = C.values.BankRef.fromPublic(self.header.bank), .bootstrap = actual } };
                },
                .quiescence_release => |v| {
                    if (v.owner != self.life.owner_ref) return error.LifecycleForeignOwner;
                    const token = try self.lifecycleToken(v.token);
                    self.rig.run.renderer.releaseDeviceQuiescence(token) catch |err| return self.lifecycleNativeError(err);
                    if (v.token == self.life.startup_ref) self.life.startup = null else self.life.final_token = null;
                    return .quiescence_release;
                },
                .worker => {
                    self.role = .worker;
                    const d = self.lifecycleDriver();
                    const result = d.oneMapped(self.life.current_main);
                    const mapping = d.workerMapping();
                    if (mapping) |actual| {
                        if (actual.driver == d and actual.session == &d.session and actual.main == self.life.current_main and actual.role == .worker)
                            self.life.active_mapping = actual;
                    }
                    const worked = result catch |err| return self.lifecycleNativeError(err);
                    if (self.life.active_mapping == null) return error.LifecycleWorkerMapping;
                    self.last_worker_result = worked;
                    return .{ .worker = worked };
                },
                .start => |v| {
                    if (v.bank != self.life.bank_ref or self.start_ticket != null) return error.LifecycleForeignBank;
                    const ticket = self.rig.run.owner.start(self.rig.run.bank.?, @enumFromInt(v.state)) catch |err| return self.lifecycleNativeError(err);
                    self.start_ticket = ticket;
                    const canonical = if (self.lifecycleExpected()) |value| if (value == .start) value.start.ticket.toPublic() else return error.LifecycleExpectedResult else ticket;
                    try self.bindTicket(ticket, canonical);
                    return .{ .start = .{ .request = ref, .ticket = C.values.Ticket.fromPublic(canonical) } };
                },
                .stop => |v| {
                    if (v.bank != self.life.bank_ref or self.stop_ticket != null or v.mode != 1) return error.LifecycleForeignBank;
                    const ticket = self.rig.run.owner.submitV1(self.rig.run.bank.?, .{ .stop = .emergency_ramp }) catch |err| return self.lifecycleNativeError(err);
                    self.stop_ticket = ticket;
                    const canonical = if (self.lifecycleExpected()) |value| if (value == .stop) value.stop.ticket.toPublic() else return error.LifecycleExpectedResult else ticket;
                    try self.bindTicket(ticket, canonical);
                    return .{ .stop = .{ .request = ref, .ticket = C.values.Ticket.fromPublic(canonical) } };
                },
                .tick, .cleanup_tick => {
                    const mode: Binding.TickMode = if (call == .tick) .playback else .cleanup;
                    const limit = if (call == .tick) call.tick.drain else call.cleanup_tick.drain;
                    self.life.tick_entered = true;
                    var actual = self.lifecycleDriver().tick(self.life.active_mapping.?, mode, limit, self.lifecycleSink()) catch |err| return self.lifecycleNativeError(err);
                    if (actual.stop_deferred) |*value| try self.normalizeTicket(&value.ticket);
                    if (actual.cold_start_deferred) |*value| try self.normalizeTicket(&value.ticket);
                    try self.finishControlChunk();
                    return if (call == .tick) .{ .tick = try C.values.TickOutcome.fromPublic(actual) } else .{ .cleanup_tick = try C.values.TickOutcome.fromPublic(actual) };
                },
                .initial_cleanup_tick => |v| {
                    if (v.owner != self.life.owner_ref or self.rig.run.owner.live_chronology_frontier != null or self.life.startup == null)
                        return error.LifecycleInitialCleanup;
                    const actual = self.rig.run.owner.controlTickV1(v.drain) catch |err| return self.lifecycleNativeError(err);
                    return .{ .initial_cleanup_tick = try C.values.countU32(actual) };
                },
                .render, .cleanup_render => {
                    var pcm: [512]f32 = undefined;
                    self.rig.run.renderer.render(&pcm, 256, 2);
                    self.observePcm(&pcm, false);
                    return if (call == .render) .{ .render = pcm.len } else .{ .cleanup_render = pcm.len };
                },
                .trace_drain => {
                    const batch = self.rig.run.owner.copyAndDrainTraceWithProvenanceV1(&self.trace_inputs, &self.trace_schedule) catch |err| return self.lifecycleNativeError(err);
                    if (batch.batch.inputs_dropped != 0 or batch.batch.schedule_dropped != 0 or batch.batch.counter_exhausted)
                        return error.LifecycleTraceLoss;
                    self.life.trace_batch = batch;
                    return .{ .trace_drain = try C.values.TraceDrain.fromPublic(batch) };
                },
                .receipt_poll => {
                    const actual = self.rig.run.owner.pollReceiptV1() catch |err| return self.lifecycleNativeError(err);
                    if (actual) |value| {
                        var copied = value;
                        try self.normalizeTicket(&copied.ticket);
                        if (self.start_ticket) |ticket| if (std.meta.eql(ticket, value.ticket) and value.event == .terminal) {
                            if (self.start_terminal or value.event.terminal != .executed) return error.LifecycleReceipt;
                            self.start_terminal = true;
                        };
                        if (self.stop_ticket) |ticket| if (std.meta.eql(ticket, value.ticket)) {
                            if (value.event == .accepted) self.stop_accepted += 1 else {
                                if (value.event.terminal != .executed) return error.LifecycleReceipt;
                                self.stop_terminal = true;
                                self.stop_terminal_count += 1;
                            }
                        };
                        return .{ .receipt_poll = C.values.Receipt.fromPublic(copied) };
                    }
                    return .{ .receipt_poll = null };
                },
                .snapshot => {
                    var actual = self.rig.run.owner.snapshotV1() catch |err| return self.lifecycleNativeError(err);
                    if (actual.context != self.rig.run.owner.config_v1.context) return error.LifecycleStatusIdentity;
                    actual.context = self.compact_header.context;
                    if (actual.bank) |bank| {
                        if (self.life.actual_bank == null or !std.meta.eql(bank, self.life.actual_bank.?)) return error.LifecycleStatusIdentity;
                        actual.bank = self.header.bank;
                    }
                    self.last_snapshot_faults = actual.stream_fault_count;
                    return .{ .snapshot = C.values.Status.fromPublic(actual) };
                },
                .shutdown => |v| {
                    if (v.owner != self.life.owner_ref) return error.LifecycleForeignOwner;
                    self.rig.run.owner.shutdown() catch |err| return self.lifecycleNativeError(err);
                    return .shutdown;
                },
                .park => |v| {
                    if (v.owner != self.life.owner_ref) return error.LifecycleForeignOwner;
                    const d = self.lifecycleDriver();
                    const actual = d.park() catch |err| return self.lifecycleNativeError(err);
                    self.life.park = actual;
                    self.life.park_ref = ref;
                    if (actual.host.context != @as(*anyopaque, @ptrCast(d)) or actual.host.gate != @as(*anyopaque, @ptrCast(&d.gate)) or actual.host.epoch != d.gate.epoch or
                        !std.meta.eql(d.current_park.?, actual)) return error.LifecycleParkIdentity;
                    return .{ .park = .{ .park = ref, .host = self.life.session_ref, .sequence = actual.sequence, .begin_attempts = d.begin_attempts.load(.acquire), .end_attempts = d.end_attempts.load(.acquire), .ack_end_attempts = d.ack_end_attempts.load(.acquire) } };
                },
                .prepare_final => |v| {
                    if (v.owner != self.life.owner_ref or v.park != self.life.park_ref) return error.LifecycleFinalizationIdentity;
                    const d = self.lifecycleDriver();
                    const actual = d.prepareObserved(try self.lifecycleToken(v.token)) catch |err| {
                        self.life.owner_destroyed = !d.owner_alive;
                        self.life.report = d.session.actual_report;
                        return self.lifecycleNativeError(err);
                    };
                    self.life.owner_destroyed = !d.owner_alive;
                    self.life.report = d.session.actual_report;
                    const result: C.PrepareOutcome = switch (actual) {
                        .ready_for_final_free => |capability| blk: {
                            if (self.life.capability == null) {
                                self.life.capability = capability;
                                self.life.capability_ref = ref;
                            }
                            break :blk .{ .ready = try self.lifecycleCapability(capability, ref) };
                        },
                        .destroyed => |report| blk: {
                            self.life.destroyed_ref = ref;
                            break :blk .{ .destroyed = .{ .destroyed = ref, .report = C.values.Lifecycle.ShutdownReport.fromPublic(report) } };
                        },
                    };
                    return .{ .prepare_final = .{ .outcome = result, .boundary = try self.lifecycleBoundary() } };
                },
                .resume_pending => |v| {
                    if (v.owner != self.life.owner_ref or v.park != self.life.park_ref) return error.LifecycleParkIdentity;
                    self.lifecycleDriver().resumePending() catch |err| return self.lifecycleNativeError(err);
                    self.life.park = null;
                    return .resume_pending;
                },
                .finalize, .destroy_empty => {
                    const d = self.lifecycleDriver();
                    const native = if (call == .finalize) blk: {
                        const v = call.finalize;
                        if (v.owner != self.life.owner_ref or v.capability != self.life.capability_ref) return error.LifecycleCapabilityIdentity;
                        break :blk d.finalizeObserved(self.life.capability.?);
                    } else blk: {
                        const v = call.destroy_empty;
                        if (v.owner != self.life.owner_ref or !std.meta.eql(v.park, if (self.life.park == null) @as(?C.Ref, null) else self.life.park_ref))
                            return error.LifecycleFinalizationIdentity;
                        break :blk d.destroyEmptyObserved(try self.lifecycleToken(v.token));
                    };
                    const report = native catch |err| {
                        self.life.owner_destroyed = !d.owner_alive;
                        self.life.report = d.session.actual_report;
                        return self.lifecycleNativeError(err);
                    };
                    self.life.owner_destroyed = !d.owner_alive;
                    self.life.report = report;
                    self.life.destroyed_ref = ref;
                    const result: C.DestroyedResult = .{ .destroyed = ref, .report = C.values.Lifecycle.ShutdownReport.fromPublic(report), .boundary = try self.lifecycleBoundary() };
                    return if (call == .finalize) .{ .finalize = result } else .{ .destroy_empty = result };
                },
                .stop_join_empty, .join_destroyed => {
                    const destroyed = if (call == .stop_join_empty) call.stop_join_empty.destroyed else call.join_destroyed.destroyed;
                    if (destroyed != self.life.destroyed_ref or !self.life.owner_destroyed) return error.LifecycleForeignDestroyed;
                    const d = self.lifecycleDriver();
                    if (call == .stop_join_empty) d.stopAndJoinEmpty() catch |err| return self.lifecycleNativeError(err) else d.joinAfterDestroyed() catch |err| return self.lifecycleNativeError(err);
                    self.life.worker_joined = self.life.worker_started;
                    self.life.never_started = !self.life.worker_started;
                    self.life.join_receipt = self.lifecycleJoin();
                    return if (call == .stop_join_empty) .{ .stop_join_empty = self.life.join_receipt.? } else .{ .join_destroyed = self.life.join_receipt.? };
                },
                .host_release => |v| {
                    if (v.owner != self.life.owner_ref or !self.life.owner_destroyed or
                        (!self.life.worker_joined and !self.life.never_started) or self.life.startup != null or self.life.final_token != null)
                        return error.LifecycleHostCustody;
                    // Every actual lane ended and was drained while its producer
                    // was excluded. Nothing on Worker can be needed after free.
                    inline for (.{ NativeOrder.Role.control, .render, .worker }) |role| {
                        const lane = self.lifecycleRoles().get(role);
                        if (lane.pop() != null or lane.incomplete()) return error.LifecycleResidualLane;
                    }
                    a.destroy(self.rig.run.renderer);
                    a.destroy(self.rig.run.control);
                    a.destroy(self.rig.run);
                    a.destroy(self.rig.rig);
                    a.destroy(self.rig);
                    self.life.host_released = true;
                    return .host_release;
                },
                .provider_release => |v| {
                    if (v.provider != self.life.provider_ref or !self.life.host_released) return error.LifecycleProviderCustody;
                    const provider = self.life.provider.?;
                    if (provider.counts.live != 0 or self.life.source.liveBindings() != 0) return error.LifecycleSourceCustody;
                    const counts = try C.Counts.fromNative(provider.counts);
                    const source_error = if (provider.first_error) |err| C.values.Lifecycle.SourceError.fromPublic(err) else null;
                    provider.destroy() catch |err| return self.lifecycleNativeError(err);
                    self.life.provider = null;
                    self.life.provider_released = true;
                    self.life.final_counts = counts;
                    self.life.final_source_error = source_error;
                    self.process_teardown_completed = true;
                    return .{ .provider_release = .{ .counts = counts, .first_error = source_error } };
                },
            }
        }
        const LifecycleReceipt = if (lifecycle) struct {
            main: u64,
            kind: C.Kind,
            owner_created: bool,
            registered: bool,
            owner_destroyed: bool,
            host_released: bool,
            provider_released: bool,
            thread_present: bool,
            worker_joined: bool,
            never_started: bool,
            gate_stopped: bool,
            native_phase: C.Phase,
            bootstrap_stage: enum(u8) { empty = 0, owner_bound = 1, load_queued = 2, candidate_borrowed = 3, borrow_ended = 4, published = 5, published_ended = 6 },
            service_address_retained: bool,
            source_installs: u64,
            source_borrow_ends: u64,
            worker_begin: u64,
            worker_end: u64,
            worker_ack_end: u64,
            control_begin: u64,
            control_end: u64,
            render_begin: u64,
            render_end: u64,
            native_records: u64,
            native_operations: u64,
            source_live: u16,
        } else void;
        fn lifecycleReceipt(self: *Self) !LifecycleReceipt {
            var result: LifecycleReceipt = .{
                .main = self.life.current_main,
                .kind = std.meta.activeTag(self.life.call),
                .owner_created = self.life.owner_created,
                .registered = self.life.registered,
                .owner_destroyed = self.life.owner_destroyed,
                .host_released = self.life.host_released,
                .provider_released = self.life.provider_released,
                .thread_present = false,
                .worker_joined = self.life.worker_joined,
                .never_started = self.life.never_started,
                .gate_stopped = false,
                .native_phase = .empty,
                .bootstrap_stage = .empty,
                .service_address_retained = false,
                .source_installs = 0,
                .source_borrow_ends = 0,
                .worker_begin = 0,
                .worker_end = 0,
                .worker_ack_end = 0,
                .control_begin = 0,
                .control_end = 0,
                .render_begin = 0,
                .render_end = 0,
                .native_records = self.life.native_records,
                .native_operations = self.life.native_operations,
                .source_live = @intCast(self.life.source.liveBindings()),
            };
            if (self.life.host_released) {
                // All fields came from the last genuine joined boundary before
                // carrier release. Never follow Driver/owner pointers now.
                const prior = self.life.last_receipt orelse return error.LifecycleMissingReceipt;
                result.gate_stopped = prior.gate_stopped;
                result.native_phase = prior.native_phase;
                result.bootstrap_stage = prior.bootstrap_stage;
                result.service_address_retained = prior.service_address_retained;
                result.source_installs = prior.source_installs;
                result.source_borrow_ends = prior.source_borrow_ends;
                result.worker_begin = prior.worker_begin;
                result.worker_end = prior.worker_end;
                result.worker_ack_end = prior.worker_ack_end;
                result.control_begin = prior.control_begin;
                result.control_end = prior.control_end;
                result.render_begin = prior.render_begin;
                result.render_end = prior.render_end;
            } else if (self.life.registered) {
                const d = self.lifecycleDriver();
                result.thread_present = d.thread != null;
                result.gate_stopped = d.gate.stopped.load(.acquire);
                result.native_phase = C.Phase.fromNative(d.session.phase.load(.acquire));
                result.bootstrap_stage = switch (d.bootstrap.stage) {
                    .empty => .empty,
                    .owner_bound => .owner_bound,
                    .load_queued => .load_queued,
                    .candidate_borrowed => .candidate_borrowed,
                    .borrow_ended => .borrow_ended,
                    .published => .published,
                    .published_ended => .published_ended,
                };
                result.service_address_retained = d.bootstrap.service != null;
                result.source_installs = @intCast(d.bootstrap.installs);
                result.source_borrow_ends = @intCast(d.bootstrap.borrow_ends);
                result.worker_begin = d.begin_attempts.load(.acquire);
                result.worker_end = d.end_attempts.load(.acquire);
                result.worker_ack_end = d.ack_end_attempts.load(.acquire);
                result.control_begin = d.control_begin_attempts;
                result.control_end = d.control_end_attempts;
                result.render_begin = d.render_begin_attempts;
                result.render_end = d.render_end_attempts;
                if (d.owner_alive == self.life.owner_destroyed) return error.LifecycleOwnerCustody;
            }
            if (self.life.call == .worker and result.worker_begin == result.worker_end and result.worker_ack_end < result.worker_end)
                self.life.ordinary_ack_lag_observed = true;
            if (self.life.call == .park) {
                if (result.worker_ack_end != result.worker_end) return error.LifecycleParkAcknowledgement;
                self.life.parked_ack_equal_observed = true;
            }
            return result;
        }
        fn lifecycleReturnLiterals(self: *Self, returned: C.ReturnValue) !void {
            switch (returned) {
                .start => |v| self.lifecycleLiteral(.start_return, .control, v.ticket),
                .stop => |v| self.lifecycleLiteral(.stop_return, .control, v.ticket),
                .worker => |v| self.lifecycleLiteral(.worker_return, .control, v),
                .tick, .cleanup_tick => |v| self.lifecycleLiteral(.tick_return, .control, v),
                .receipt_poll => |v| self.lifecycleLiteral(.receipt_poll, .control, v),
                .snapshot => |v| self.lifecycleLiteral(.actual_status_snapshot, .control, v),
                .trace_drain => |v| {
                    self.lifecycleLiteral(.trace_batch, .control, v);
                    const batch = self.life.trace_batch.?;
                    for (self.trace_inputs[0..batch.batch.input_count]) |value| {
                        try hashCanonical(&self.input_digest, value);
                        self.append(.actual_input, .{ .kind = "actual_input", .value = value });
                    }
                    for (self.trace_schedule[0..batch.batch.schedule_count]) |value| {
                        try hashCanonical(&self.schedule_digest, value);
                        self.append(.actual_canonical_schedule, .{ .kind = "actual_canonical_schedule", .value = value });
                    }
                    self.input_count += batch.batch.input_count;
                    self.schedule_count += batch.batch.schedule_count;
                },
                else => {}, // Full typed lifecycle returns live in compact.
            }
        }
        fn lifecycleSummary(self: *Self, frames: bool, before_frame: u64, after_frame: u64) CS.Summary {
            var clocks: [2]CS.Clock = @splat(.{});
            for (self.actual_clocks[0..self.actual_clock_count], 0..) |clock, index| clocks[index] = .{
                .operation = self.current.sequence,
                .stage = switch (clock.stage) {
                    .begin => .begin,
                    .end => .end,
                },
                .job = clock.job,
                .value = clock.sample.value,
                .available = clock.sample.available,
                .error_code = clock.sample.error_code,
            };
            return .{
                .sequence = self.current.sequence,
                .kind = std.meta.activeTag(self.life.call),
                .argument = self.current.argument,
                .allow_cut = self.current.allow_cut,
                .cut_limit = self.current.cut_limit,
                .cut_count = self.observed_cut_count,
                .cuts = self.observed_cuts,
                .accepted_tick = self.accepted_tick,
                .accepted_frame_count = self.accepted_frame_count,
                .accepted_first_frame = self.accepted_first_frame,
                .accepted_last_frame = self.accepted_last_frame,
                .clock_count = @intCast(self.actual_clock_count),
                .clocks = clocks,
                .checkpoints = self.observed_checkpoints,
                .after_scans = self.after_scans,
                .frame_before = .{ .present = frames, .value = before_frame },
                .frame_after = .{ .present = frames, .value = after_frame },
                .phase_before = self.life.before.phase(),
                .phase_after = self.life.history.phase(),
                .has_ticket = self.current.has_ticket,
                .ticket = if (self.current.has_ticket) C.values.Ticket.fromPublic(self.current.ticket) else std.mem.zeroes(C.values.Ticket),
            };
        }
        fn lifecycleExecute(self: *Self, call: C.Call) !C.Result {
            try self.check();
            if (self.active or self.operations >= operation_limit or self.life.aborting) return error.LifecycleOperationOrder;
            try self.life.history.validateCall(self.compact_header, call);
            self.life.before = self.life.history;
            self.life.call = call;
            self.life.native_error = null;
            self.life.tick_entered = false;
            self.life.actual_result = null;
            self.life.active_mapping = null;
            self.life.trace_batch = null;
            self.life.native_block_records = 0;
            self.life.native_block_points = 0;
            self.current = .{ .sequence = self.operations + 1, .kind = switch (call) {
                .start => .start,
                .stop => .stop,
                .worker => .worker,
                .tick, .cleanup_tick, .initial_cleanup_tick => .tick,
                .render, .cleanup_render => .render,
                else => .terminal,
            }, .argument = switch (call) {
                .start => |v| v.state,
                .tick => |v| v.drain,
                .cleanup_tick, .initial_cleanup_tick => |v| v.drain,
                .render => |v| v.frames,
                .cleanup_render => |v| v.frames,
                else => 0,
            } };
            if (call == .tick) {
                self.current.allow_cut = call.tick.allow_cut;
                self.current.cut_limit = call.tick.cut_limit;
            }
            if (self.replaying) {
                self.current.cut_count = self.compact_guide.cut_count;
                self.current.cuts = self.compact_guide.cuts;
                self.current.clock_count = @intCast(self.compact_guide.clock_count);
                for (self.compact_guide.raw_clocks[0..self.compact_guide.clock_count], 0..) |clock, index| self.current.clocks[index] = .{
                    .operation = self.current.sequence,
                    .stage = switch (clock.stage) {
                        .begin => .begin,
                        .end => .end,
                    },
                    .job = clock.job,
                    .sample = .{ .value = clock.value, .available = clock.available, .error_code = clock.error_code },
                };
            }
            self.observed_cuts = .{ 0, 0 };
            self.observed_cut_count = 0;
            self.accepted_tick = 0;
            self.accepted_frame_count = 0;
            self.accepted_first_frame = 0;
            self.accepted_last_frame = 0;
            self.after_scans = 0;
            self.observed_checkpoints = 0;
            self.actual_clock_count = 0;
            self.actual_clocks = @splat(.{});
            self.consumed_clocks = 0;
            self.active = true;
            defer self.active = false;
            self.role = switch (call) {
                .worker => .worker,
                .render, .cleanup_render => .render,
                else => .control,
            };
            self.compact_main_serial = try self.compactCall(call);
            self.life.current_main = self.compact_main_serial;
            self.life.current_call = self.compact_main_serial;
            const frames = self.life.before.framesRequired(call);
            const before_frame = if (frames) self.rig.run.renderer.renderFrame() else 0;
            // No native attribution exists before the successful registration
            // result. This preserves the actual pristine source gate.
            self.life.active_mapping = try self.lifecycleBegin(call, self.compact_main_serial);
            var native_ended = false;
            defer if (!native_ended) {
                if (self.life.active_mapping) |mapping| self.lifecycleEnd(mapping, self.compact_main_serial, self.life.native_error != null or ((call == .tick or call == .cleanup_tick) and !self.life.tick_entered));
            };
            if (call == .tick or call == .cleanup_tick) try self.beginControlChunk();
            const native = self.lifecycleInvoke(call, self.compact_main_serial);
            const result: C.Result = if (native) |returned| .{ .returned = returned } else |err| blk: {
                if (self.life.native_error == null) {
                    // A conversion/comparison error after a successful native
                    // side effect is evidence loss, never an engine error.
                    self.fail(err);
                    return err;
                }
                const boundary = switch (call) {
                    .prepare_final, .finalize, .destroy_empty => try self.lifecycleBoundary(),
                    else => null,
                };
                break :blk .{ .failed = .{ .kind = std.meta.activeTag(call), .reason = try C.Reason.fromError(err), .boundary = boundary } };
            };
            self.life.actual_result = result;
            // Worker emits its real typed result before native end/ACK inside
            // workerEnded. Every other call emits after its genuine return.
            if (call != .worker) self.compact_buffer.result(C.roleFor(call), result) catch |err| self.fail(err);
            if (self.life.active_mapping) |mapping| self.lifecycleEnd(mapping, self.compact_main_serial, self.life.native_error != null);
            native_ended = true;
            self.role = .control;
            if (result == .returned) self.lifecycleReturnLiterals(result.returned) catch |err| self.fail(err);
            if (self.life.source.proofFailure() != null) self.fail(error.LifecycleSourceProvenance);
            self.life.history.acceptResult(self.compact_header, self.compact_main_serial, call, result) catch |err| self.fail(err);
            if (self.life.clock.failure != .none) self.fail(error.LifecycleClockFailure);
            self.finishClocks() catch |err| self.fail(err);
            if (self.replaying and (self.observed_cut_count != self.current.cut_count or !std.meta.eql(self.observed_cuts, self.current.cuts)))
                self.fail(error.MissingControlledCut);
            if (self.current.cut_limit == 2 and (self.observed_cut_count != 2 or self.accepted_frame_count < 2)) self.fail(error.MissingControlledCut);
            if (self.accepted_frame_count >= 2) {
                self.multi_frame_ticks += 1;
                if (self.first_multi_tick == 0) {
                    self.first_multi_tick = self.accepted_tick;
                    self.first_multi_frame = self.accepted_first_frame;
                    self.last_multi_frame = self.accepted_last_frame;
                }
            }
            const receipt = try self.lifecycleReceipt();
            self.life.last_receipt = receipt;
            self.lifecycleLiteral(.lifecycle_receipt, .control, receipt);
            try self.check();
            const after_frame = if (frames) self.rig.run.renderer.renderFrame() else 0;
            const summary = self.lifecycleSummary(frames, before_frame, after_frame);
            const comparison = try self.comparison_buffer.finish(summary);
            self.comparison_peak_records = @max(self.comparison_peak_records, self.comparison_buffer.state.literal_sequence - self.comparison_block_literals);
            self.comparison_peak_bytes = @max(self.comparison_peak_bytes, comparison.len);
            try self.writeComparison(comparison);
            self.operations += 1;
            return result;
        }
        fn lifecycleRecord(self: *Self, call: C.Call) !C.Result {
            if (self.replaying) return error.LifecycleRecordMode;
            try self.compact_buffer.begin(null);
            try self.beginComparison(null);
            const result = try self.lifecycleExecute(call);
            try self.writeCompactBlock(try self.compact_buffer.finish());
            return result;
        }
        fn lifecycleAbortMain(self: *Self) !u64 {
            self.life.abort_main = try std.math.add(u64, @max(self.life.abort_main, self.life.current_main), 1);
            return self.life.abort_main;
        }
        fn lifecycleAbortEnd(self: *Self, mapping: Driver.Mapping, failed: bool) void {
            switch (mapping.role) {
                .control => self.lifecycleDriver().endControl(mapping, failed) catch @panic("abort Control end retained custody"),
                .render => self.lifecycleDriver().endRender(mapping, failed) catch @panic("abort Render end retained custody"),
                .worker => {},
            }
            const lane = self.lifecycleRoles().get(mapping.role);
            while (lane.pop() != null) {}
        }
        fn lifecycleAbortWorker(self: *Self) !bool {
            const d = self.lifecycleDriver();
            const result = d.oneMapped(try self.lifecycleAbortMain());
            if (d.workerMapping()) |mapping| self.lifecycleAbortEnd(mapping, if (result) |_| false else |_| true);
            return result;
        }
        fn lifecycleAbortTick(self: *Self, chronology: bool) !void {
            const d = self.lifecycleDriver();
            const main = try self.lifecycleAbortMain();
            const mapping = if (chronology) try d.beginTick(main, .cleanup, f.rt.max_control_drain, null) else try d.beginControl(main, .ordinary);
            if (chronology) {
                const result = d.tick(mapping, .cleanup, f.rt.max_control_drain, null);
                self.lifecycleAbortEnd(mapping, if (result) |_| false else |_| true);
                _ = try result;
            } else {
                const result = self.rig.run.owner.controlTickV1(f.rt.max_control_drain);
                self.lifecycleAbortEnd(mapping, if (result) |_| false else |_| true);
                _ = try result;
            }
        }
        fn lifecycleAbortCleanup(self: *Self) !void {
            if (self.process_teardown_completed) return;
            self.life.aborting = true;
            // Called only after the real command/end/ACK returns. The immutable
            // clock callback remains installed and now uses genuine native time.
            self.life.clock.abortAfterReturn();
            if (!self.life.owner_created) {
                if (self.life.provider) |provider| {
                    try provider.destroy();
                    self.life.provider = null;
                    self.life.provider_released = true;
                }
                self.process_teardown_completed = true;
                return;
            }
            if (!self.life.registered) {
                // A real owner was returned before registration. No Worker or
                // Service publication exists. Do not infer absence from error.
                if (self.rig.rig.gate_worker) |*d| {
                    if (d.registered or d.session.phase.load(.acquire) != .empty or self.rig.run.owner.test_live_bootstrap != null)
                        return error.LifecycleUncommittedCustody;
                    self.rig.rig.gate_worker = null;
                }
                if (self.life.startup) |token| {
                    try self.rig.run.renderer.releaseDeviceQuiescence(token);
                    self.life.startup = null;
                }
                self.rig.finish() catch @panic("unregistered lifecycle owner retained custody");
                self.life.owner_destroyed = true;
                self.life.host_released = true;
                self.life.provider = null;
                self.life.provider_released = true;
                self.process_teardown_completed = true;
                return;
            }
            if (self.life.host_released) {
                if (self.life.provider) |provider| {
                    try provider.destroy();
                    self.life.provider = null;
                    self.life.provider_released = true;
                }
                self.process_teardown_completed = true;
                return;
            }
            const d = self.lifecycleDriver();
            if (d.owner_alive and !d.session.blocked()) {
                const chronology = self.rig.run.owner.live_chronology_frontier != null;
                if (!self.rig.run.owner.shutdown_requested.load(.acquire)) {
                    const mapping = try d.beginControl(try self.lifecycleAbortMain(), .ordinary);
                    const result = self.rig.run.owner.shutdown();
                    self.lifecycleAbortEnd(mapping, if (result) |_| false else |_| true);
                    try result;
                }
                if (!self.rig.run.owner.control_torn_down) {
                    if (self.life.startup == null and self.life.final_token == null) {
                        for (0..16) |_| {
                            try self.lifecycleAbortTick(chronology);
                            for (0..f.rt.streaming.release_profile.job_capacity + f.resource_count * 3 + 8) |_| {
                                if (!try self.lifecycleAbortWorker()) break;
                            }
                            try self.lifecycleAbortTick(chronology);
                            const mapping = try d.beginRender(try self.lifecycleAbortMain());
                            var pcm: [512]f32 = undefined;
                            self.rig.run.renderer.render(&pcm, 256, 2);
                            self.lifecycleAbortEnd(mapping, false);
                        }
                    } else {
                        try self.lifecycleAbortTick(chronology);
                        try self.lifecycleAbortTick(chronology);
                    }
                }
                if (self.life.load) |ticket| {
                    for (0..f.resource_count + 4) |_| {
                        const mapping = try d.beginControl(try self.lifecycleAbortMain(), .ordinary);
                        const status = self.rig.run.owner.pollLoad(ticket);
                        self.lifecycleAbortEnd(mapping, if (status) |_| false else |_| true);
                        if ((try status) != .pending) {
                            const ack_mapping = try d.beginControl(try self.lifecycleAbortMain(), .ordinary);
                            const ack = self.rig.run.owner.acknowledgeLoad(ticket);
                            if (ack) |_| self.life.load = null else |_| {}
                            self.lifecycleAbortEnd(ack_mapping, if (ack) |_| false else |_| true);
                            try ack;
                            break;
                        }
                        _ = try self.lifecycleAbortWorker();
                    }
                    if (self.life.load != null) return error.LifecycleAbortLoadBudget;
                }
                if (self.life.startup == null and self.life.final_token == null)
                    self.life.final_token = try self.rig.run.renderer.acquireDeviceQuiescence();
                const token = self.life.final_token orelse self.life.startup.?;
                for (0..f.resource_count * 3 + 32) |_| {
                    if (d.thread != null and d.current_park == null) _ = try d.park();
                    const mapping = try d.beginControl(try self.lifecycleAbortMain(), .finalization);
                    const result = if (d.bootstrap.published_generation != null) blk: {
                        const outcome = d.prepareObserved(token) catch |err| break :blk @as(anyerror!void, err);
                        switch (outcome) {
                            .ready_for_final_free => |cap| {
                                self.life.capability = cap;
                            },
                            .destroyed => |report| {
                                self.life.report = report;
                            },
                        }
                        break :blk @as(anyerror!void, {});
                    } else blk: {
                        self.life.report = d.destroyEmptyObserved(token) catch |err| break :blk @as(anyerror!void, err);
                        break :blk @as(anyerror!void, {});
                    };
                    self.life.owner_destroyed = !d.owner_alive;
                    self.lifecycleAbortEnd(mapping, if (result) |_| false else |_| true);
                    result catch |err| {
                        if (err != error.DrainPending or d.thread == null or d.session.blocked()) return err;
                        try d.resumePending();
                        _ = try self.lifecycleAbortWorker();
                        if (!self.rig.run.owner.control_torn_down) try self.lifecycleAbortTick(chronology);
                        continue;
                    };
                    break;
                }
            }
            if (d.owner_alive) {
                const cap = d.session.capability orelse return error.LifecycleAbortFinalBudget;
                const mapping = try d.beginControl(try self.lifecycleAbortMain(), .finalization);
                const result = d.finalizeObserved(cap);
                self.life.owner_destroyed = !d.owner_alive;
                self.life.report = d.session.actual_report;
                self.lifecycleAbortEnd(mapping, if (result) |_| false else |_| true);
                _ = try result;
            }
            if (!d.joined) {
                if (d.session.phase.load(.acquire) == .destroyed_empty) try d.stopAndJoinEmpty() else try d.joinAfterDestroyed();
            }
            self.life.worker_joined = self.life.worker_started;
            self.life.never_started = !self.life.worker_started;
            if (self.life.final_token) |token| {
                try self.rig.run.renderer.releaseDeviceQuiescence(token);
                self.life.final_token = null;
            }
            if (self.life.startup) |token| {
                try self.rig.run.renderer.releaseDeviceQuiescence(token);
                self.life.startup = null;
            }
            a.destroy(self.rig.run.renderer);
            a.destroy(self.rig.run.control);
            a.destroy(self.rig.run);
            a.destroy(self.rig.rig);
            a.destroy(self.rig);
            self.life.host_released = true;
            if (self.life.provider) |provider| {
                try provider.destroy();
                self.life.provider = null;
                self.life.provider_released = true;
            }
            self.process_teardown_completed = true;
        }
        fn lifecycleRequireSuccess(result: C.Result) !void {
            if (result != .returned) return error.LifecycleRecipeNativeFailure;
        }
        fn lifecycleMaintain(self: *Self, poll_receipts: bool) !void {
            try lifecycleRequireSuccess(try self.lifecycleRecord(.{ .trace_drain = .{ .inputs = self.trace_inputs.len, .schedule = self.trace_schedule.len } }));
            if (poll_receipts) {
                for (0..C.max_block_calls) |_| {
                    const result = try self.lifecycleRecord(.receipt_poll);
                    try lifecycleRequireSuccess(result);
                    if (result.returned.receipt_poll == null) break;
                } else return error.LifecycleReceiptBudget;
            }
            try lifecycleRequireSuccess(try self.lifecycleRecord(.snapshot));
        }
        fn lifecyclePlayback(self: *Self, call: C.Call) !void {
            try lifecycleRequireSuccess(try self.lifecycleRecord(call));
            self.life.playback_cuts = self.observed_cut_count;
            try self.lifecycleMaintain(call == .tick);
        }
        fn lifecycleWorkers(self: *Self, maintain: bool) !void {
            for (0..f.rt.streaming.release_profile.job_capacity + f.resource_count * 3 + 8) |_| {
                try lifecycleRequireSuccess(try self.lifecycleRecord(.{ .worker = .{} }));
                if (maintain) try self.lifecycleMaintain(false);
                if (!self.last_worker_result) return;
            }
            return error.LifecycleWorkerBudget;
        }
        fn lifecycleCaptureRecipe(self: *Self, recipe: u8, start_worker: bool) !void {
            try lifecycleRequireSuccess(try self.lifecycleRecord(.{ .provider_create = .{ .recipe = recipe } }));
            try lifecycleRequireSuccess(try self.lifecycleRecord(.{ .owner_create = .{ .provider = self.life.provider_ref } }));
            try lifecycleRequireSuccess(try self.lifecycleRecord(.{ .quiescence_acquire = .{ .owner = self.life.owner_ref, .purpose = .startup } }));
            try lifecycleRequireSuccess(try self.lifecycleRecord(.{ .session_register = .{ .owner = self.life.owner_ref, .provider = self.life.provider_ref, .token = self.life.startup_ref } }));
            var loaded = false;
            if (start_worker) {
                const started = try self.lifecycleRecord(.{ .worker_start = .{ .owner = self.life.owner_ref } });
                if (started == .returned) {
                    try lifecycleRequireSuccess(try self.lifecycleRecord(.{ .load_submit = .{ .owner = self.life.owner_ref, .provider = self.life.provider_ref } }));
                    for (0..128) |_| {
                        try lifecycleRequireSuccess(try self.lifecycleRecord(.{ .worker = .{} }));
                        const result = try self.lifecycleRecord(.{ .load_poll = .{ .owner = self.life.owner_ref, .load = self.life.load_ref } });
                        try lifecycleRequireSuccess(result);
                        if (result.returned.load_poll == .pending) continue;
                        loaded = result.returned.load_poll == .ready;
                        try lifecycleRequireSuccess(try self.lifecycleRecord(.{ .load_ack = .{ .owner = self.life.owner_ref, .load = self.life.load_ref } }));
                        break;
                    }
                    if (self.life.load != null) return error.LifecycleLoadBudget;
                }
            }
            if (loaded) {
                try lifecycleRequireSuccess(try self.lifecycleRecord(.{ .post_load_milestone = .{ .owner = self.life.owner_ref, .bank = self.life.bank_ref } }));
                try lifecycleRequireSuccess(try self.lifecycleRecord(.{ .quiescence_release = .{ .owner = self.life.owner_ref, .token = self.life.startup_ref } }));
                try self.lifecyclePlayback(.{ .start = .{ .bank = self.life.bank_ref, .state = @intFromEnum(f.state) } });
                const tick: C.Call = .{ .tick = .{ .drain = f.rt.max_control_drain, .allow_cut = false, .cut_limit = 0 } };
                try self.lifecyclePlayback(tick);
                try self.lifecycleWorkers(true);
                for (0..256) |_| {
                    try self.lifecyclePlayback(tick);
                    if (self.start_terminal) break;
                    try self.lifecyclePlayback(.{ .render = .{ .frames = 256, .channels = 2, .path = 1, .anchor = 0, .parent = 0, .occurrence = 0 } });
                }
                if (!self.start_terminal) return error.LifecycleStartBudget;
                try self.lifecycleWorkers(true);
                for (0..128) |_| {
                    try self.lifecyclePlayback(.{ .tick = .{ .drain = f.rt.max_control_drain, .allow_cut = true, .cut_limit = if (self.compact_header.max_cuts == 2 and self.cut_count == 0) 2 else 1 } });
                    if (self.life.playback_cuts == 0) try self.lifecyclePlayback(.{ .render = .{ .frames = 256, .channels = 2, .path = 1, .anchor = 0, .parent = 0, .occurrence = 0 } });
                    try self.lifecycleWorkers(true);
                }
                try self.lifecyclePlayback(tick);
                try self.lifecyclePlayback(.{ .stop = .{ .bank = self.life.bank_ref } });
                for (0..256) |_| {
                    try self.lifecyclePlayback(tick);
                    try self.lifecycleWorkers(true);
                    try self.lifecyclePlayback(.{ .render = .{ .frames = 256, .channels = 2, .path = 1, .anchor = 0, .parent = 0, .occurrence = 0 } });
                    try self.lifecyclePlayback(tick);
                    if (self.stop_terminal) break;
                }
                try self.requireResult();
            }
            try lifecycleRequireSuccess(try self.lifecycleRecord(.{ .shutdown = .{ .owner = self.life.owner_ref } }));
            if (loaded) {
                const cleanup: C.Call = .{ .cleanup_tick = .{ .owner = self.life.owner_ref, .drain = f.rt.max_control_drain } };
                for (0..16) |_| {
                    try lifecycleRequireSuccess(try self.lifecycleRecord(cleanup));
                    try self.lifecycleWorkers(false);
                    try lifecycleRequireSuccess(try self.lifecycleRecord(cleanup));
                    try lifecycleRequireSuccess(try self.lifecycleRecord(.{ .cleanup_render = .{ .owner = self.life.owner_ref } }));
                    try self.lifecycleMaintain(true);
                }
                try lifecycleRequireSuccess(try self.lifecycleRecord(cleanup));
                try self.lifecycleWorkers(false);
                try lifecycleRequireSuccess(try self.lifecycleRecord(cleanup));
                try self.lifecycleMaintain(true);
                try lifecycleRequireSuccess(try self.lifecycleRecord(.{ .quiescence_acquire = .{ .owner = self.life.owner_ref, .purpose = .final } }));
            } else for (0..2) |_| try lifecycleRequireSuccess(try self.lifecycleRecord(.{ .initial_cleanup_tick = .{ .owner = self.life.owner_ref, .drain = f.rt.max_control_drain } }));
            for (0..f.resource_count * 3 + 32) |_| {
                if (self.life.worker_started) try lifecycleRequireSuccess(try self.lifecycleRecord(.{ .park = .{ .owner = self.life.owner_ref } }));
                const result = if (loaded) try self.lifecycleRecord(.{ .prepare_final = .{ .owner = self.life.owner_ref, .token = self.life.final_ref, .park = self.life.park_ref } }) else try self.lifecycleRecord(.{ .destroy_empty = .{ .owner = self.life.owner_ref, .token = self.life.startup_ref, .park = if (self.life.park != null) self.life.park_ref else null } });
                if (result == .failed) {
                    if (result.failed.reason != .drain_pending or !self.life.worker_started) return error.LifecycleFinalizationFailure;
                    try lifecycleRequireSuccess(try self.lifecycleRecord(.{ .resume_pending = .{ .owner = self.life.owner_ref, .park = self.life.park_ref } }));
                    try self.lifecycleWorkers(false);
                    const d = self.lifecycleDriver();
                    // The decision belongs only to this original Host capture.
                    // Replay dispatches explicit Guide calls and compares the
                    // copied actual Boundary, never branches on expected errors.
                    if (loaded and d.owner_alive and !d.last_boundary.?.control_torn_down.?) {
                        try lifecycleRequireSuccess(try self.lifecycleRecord(.{ .cleanup_tick = .{ .owner = self.life.owner_ref, .drain = f.rt.max_control_drain } }));
                        try self.lifecycleMaintain(true);
                    }
                    continue;
                }
                if (loaded and !self.life.owner_destroyed)
                    try lifecycleRequireSuccess(try self.lifecycleRecord(.{ .finalize = .{ .owner = self.life.owner_ref, .capability = self.life.capability_ref } }));
                break;
            }
            if (!self.life.owner_destroyed) return error.LifecycleFinalizationBudget;
            try lifecycleRequireSuccess(try self.lifecycleRecord(if (loaded) .{ .join_destroyed = .{ .destroyed = self.life.destroyed_ref } } else .{ .stop_join_empty = .{ .destroyed = self.life.destroyed_ref } }));
            try lifecycleRequireSuccess(try self.lifecycleRecord(.{ .quiescence_release = .{ .owner = self.life.owner_ref, .token = if (loaded) self.life.final_ref else self.life.startup_ref } }));
            try lifecycleRequireSuccess(try self.lifecycleRecord(.{ .host_release = .{ .owner = self.life.owner_ref } }));
            try lifecycleRequireSuccess(try self.lifecycleRecord(.{ .provider_release = .{ .provider = self.life.provider_ref } }));
        }
        const LifecycleBankInfo = struct { content_hash: [32]u8, source_ids: [4]u64, source_hashes: [4][32]u8 };
        fn lifecycleBankInfo(compiled: []const u8) !LifecycleBankInfo {
            if (compiled.len == 0 or compiled.len > PM.bank_limit) return error.ProcessBankIdentity;
            // Validation owns temporary immutable table storage, but creates no
            // Provider, owner, callback or runtime identity before dispatch.
            var loaded = try f.bank.MusicBank.load(a, compiled);
            defer loaded.deinit();
            const tables = loaded.tables;
            var stream_count: usize = 0;
            for (tables.sounds) |sound| if (sound.storage == .streaming) {
                stream_count += 1;
            };
            if (stream_count != f.resource_count) return error.CompactSourceCount;
            const state = for (tables.states) |state| {
                if (state.key.id == f.state.value()) break state;
            } else return error.CompactSourceCount;
            const selector = tables.selectors[state.selector];
            if (selector.kind != .fixed or selector.candidates.count != 1) return error.CompactSourceCount;
            const candidate = tables.candidates[selector.candidates.first];
            const segment = tables.segments[candidate.segment];
            if (segment.key.id != f.segment_id or segment.storage != .streaming or segment.layers.count != 4 or
                segment.loop_start != 0 or segment.loop_end != f.loop_frames) return error.CompactSourceCount;
            var info: LifecycleBankInfo = .{ .content_hash = loaded.content_hash, .source_ids = undefined, .source_hashes = undefined };
            var indices: [4]u32 = undefined;
            for (tables.layers[segment.layers.first..][0..4], 0..) |layer, index| {
                if (layer.segment != candidate.segment or layer.required != 1 or tables.sounds[layer.sound].storage != .streaming)
                    return error.CompactSourceCount;
                for (indices[0..index]) |prior| if (prior == layer.sound) return error.CompactSourceCount;
                indices[index] = layer.sound;
                info.source_ids[index] = tables.sounds[layer.sound].key.id;
                info.source_hashes[index] = tables.sounds[layer.sound].audio_hash;
            }
            return info;
        }
        fn makeLifecycleHeader(compiled: []const u8, header: Header) !C.Header {
            const info = try lifecycleBankInfo(compiled);
            if (!std.mem.eql(u8, &header.source_hash, &C.hash(compiled)) or
                !std.meta.eql(header.bank, std.mem.zeroes(f.music.MusicBankRefV1)) or
                !std.meta.eql(header.bootstrap, std.mem.zeroes(@import("controlled_packet.zig").Bootstrap)))
                return error.CompactReservedBootstrap;
            const config: f.music.MusicRuntimeConfigV1 = .{ .kind = .authoring, .control_driver = .integrated, .quantum_frames = 256 };
            var identity: C.grammar.Identity = .{ .session = undefined, .bank = info.content_hash, .build = try executableHash(), .sources = info.source_hashes };
            try std.Io.randomSecure(t.io, &identity.session);
            return .{ .wire_version = 2, .scope = 2, .max_cuts = header.max_cuts_per_tick, .identity = identity, .compiled_bank_hash = header.source_hash, .source_ids = info.source_ids, .sample_rate = header.sample_rate, .quantum = header.quantum, .channels = header.channels, .seed = config.seed, .context = config.context, .context_kind = 1, .control_driver = 1, .service_profile_hash = f.rt.streaming.release_profile.hash(), .bank = std.mem.zeroes(C.values.BankRef), .bootstrap = std.mem.zeroes(@import("controlled_packet.zig").Bootstrap) };
        }
        fn validateLifecycleBank(compiled: []const u8, header: C.Header) !void {
            var checked: [C.header_bytes]u8 = undefined;
            try C.encodeHeader(header, &checked);
            const info = try lifecycleBankInfo(compiled);
            const config: f.music.MusicRuntimeConfigV1 = .{ .kind = .authoring, .control_driver = .integrated, .quantum_frames = 256 };
            if (!std.mem.eql(u8, &header.compiled_bank_hash, &C.hash(compiled)) or
                !std.mem.eql(u8, &header.identity.bank, &info.content_hash) or
                !std.meta.eql(header.source_ids, info.source_ids) or !std.meta.eql(header.identity.sources, info.source_hashes) or
                header.seed != config.seed or header.context != config.context or header.quantum != config.quantum_frames)
                return error.ProcessBankIdentity;
        }
        fn finishLifecycleCompact(self: *Self) !void {
            try self.check();
            if (!self.process_teardown_completed or !self.life.owner_destroyed or !self.life.host_released or
                !self.life.provider_released or self.life.provider != null or self.life.startup != null or self.life.final_token != null or
                self.life.source.proofFailure() != null or self.life.clock.failure != .none or
                self.life.worker_joined == self.life.never_started) return error.LifecycleIncomplete;
            const terminal: C.Terminal = .{
                .wire_frames = self.compact_buffer.state.wire_frames,
                .calls = self.compact_buffer.state.calls,
                .points = self.compact_buffer.state.points,
                .total_bytes = self.compact_bytes + C.block_prefix + C.frame_overhead + C.codec.maxSize(C.Terminal) + 32,
                .body_hash = digestValue(self.compact_digest),
                .control_bytes = self.control_bytes,
                .control_chunks = self.control_chunks,
                .control_hash = digestValue(self.control_digest),
                .owner_destroyed = self.life.owner_destroyed,
                .worker_joined = self.life.worker_joined,
                .provider_closed = self.life.source.liveBindings() == 0,
                .branch = if (self.life.history.destroyed_empty) .empty else .loaded,
                .host_released = self.life.host_released,
                .provider_released = self.life.provider_released,
                .startup_released = self.life.startup == null and self.life.startup_ref != 0,
                .final_released = self.life.final_token == null and self.life.final_ref != 0,
                .never_started = self.life.never_started,
            };
            try self.life.history.validateTerminal(terminal);
            if (self.replaying) {
                try t.expectEqualDeep(self.expected_compact_terminal.?, terminal);
                try self.compact_buffer.begin(self.compact_expected[0..self.compact_block_length]);
            } else try self.compact_buffer.begin(null);
            try self.compact_buffer.terminal(terminal);
            try self.writeCompactBlock(try self.compact_buffer.finish());
        }
        fn lifecycleShape(comptime Actual: type, comptime Expected: type) void {
            const x = @typeInfo(Actual);
            const y = @typeInfo(Expected);
            if (std.meta.activeTag(x) != std.meta.activeTag(y)) @compileError("lifecycle native kind changed");
            switch (x) {
                .@"struct", .@"union" => {
                    const xf = std.meta.fields(Actual);
                    const yf = std.meta.fields(Expected);
                    if (xf.len != yf.len) @compileError("lifecycle native field inventory changed");
                    for (xf, yf) |af, ef| {
                        if (!std.mem.eql(u8, af.name, ef.name)) @compileError("lifecycle native field name changed");
                        lifecycleShape(af.type, ef.type);
                    }
                    if (x == .@"union") {
                        if ((x.@"union".tag_type == null) != (y.@"union".tag_type == null)) @compileError("lifecycle native union tag changed");
                        if (x.@"union".tag_type) |Tag| lifecycleShape(Tag, y.@"union".tag_type.?);
                    }
                },
                .@"enum" => |info| {
                    if (info.tag_type != y.@"enum".tag_type or info.is_exhaustive != y.@"enum".is_exhaustive or
                        info.fields.len != y.@"enum".fields.len) @compileError("lifecycle native enum shape changed");
                    for (info.fields, y.@"enum".fields) |af, ef| if (!std.mem.eql(u8, af.name, ef.name) or af.value != ef.value)
                        @compileError("lifecycle native enum member changed");
                },
                .pointer => |info| {
                    if (info.size != y.pointer.size or info.is_const != y.pointer.is_const or info.is_volatile != y.pointer.is_volatile or
                        info.is_allowzero != y.pointer.is_allowzero) @compileError("lifecycle native pointer shape changed");
                    lifecycleShape(info.child, y.pointer.child);
                },
                .optional => |info| lifecycleShape(info.child, y.optional.child),
                .array => |info| {
                    if (info.len != y.array.len) @compileError("lifecycle native array changed");
                    lifecycleShape(info.child, y.array.child);
                },
                else => if (Actual != Expected) @compileError("lifecycle native scalar type changed"),
            }
        }
        comptime {
            @setEvalBranchQuota(100_000);
            if (lifecycle) {
                const Duration = union(enum) { frames: u64, quarter_beats: struct { numerator: u64, denominator: u64 } };
                const StableId = enum(u64) { invalid = 0, _ };
                lifecycleShape(f.music.MusicRuntimeConfigV1, struct {
                    version: u16,
                    context: u64,
                    kind: enum { shipping_game, authoring, offline, debug },
                    seed: u64,
                    quantum_frames: u32,
                    capacity: struct {
                        request_slots: u32,
                        reserved_request_slots: u32,
                        receipt_slots: u32,
                        load_slots: u32,
                        snapshot_slots: u32,
                        borrowed_sound_lease_slots: u32,
                        trace_input_slots: u32,
                        trace_event_slots: u32,
                        max_in_flight_requests: u32,
                        music_request_drain: u32,
                        max_bank_bytes: u64,
                    },
                    policy_support: enum(u8) { disabled = 0, duck_v1 = 1, resident_stinger_v1 = 2, _ },
                    snapshot_profile: enum(u16) { resident_v1 = 1, stream_direct_v1 = 2, stream_fill_v1 = 3, _ },
                    layer_gain: struct {
                        version: u16,
                        bindings: []const struct {
                            layer: StableId,
                            parameter: StableId,
                            ramps: struct { attack: Duration, release: Duration },
                            output_policy: enum { reject, clamp },
                        },
                        parameter_sampling: enum { accepted_only, observed_control_v1 },
                    },
                    crossfade: struct { version: u16, bindings: []const struct {
                        transition_id: u64,
                        curve: enum(u8) { unspecified = 0, linear = 1, equal_power = 2, _ },
                    } },
                    sfx_generation_custody: enum { untracked, bounded_v1 },
                    control_driver: enum { resident_split, integrated },
                    streaming_reservation: enum { initial_bank_only, release_profile },
                    streamed_fill_mode: enum(u8) { full_span = 0, rolling_high_watermark = 1, _ },
                    boundary_stop: ?enum(u8) { next_beat = 1, next_bar = 2, _ },
                    preview_seek: ?enum(u8) { stream_same_segment_v1 = 1, _ },
                });
                // Pointer-bearing capability/token inventories are guarded by
                // the lifecycle packet mapper. This is the copied Driver-only
                // receipt, including errors and successful physical free.
                const fields = std.meta.fields(Driver.Boundary);
                const expected = std.meta.fields(struct { owner_alive: bool, control_torn_down: ?bool, phase: Binding.Session.Phase, capability_issued: bool, report: ?Binding.Report });
                if (fields.len != expected.len) @compileError("Driver boundary inventory changed");
                for (fields, expected) |actual, want| if (!std.mem.eql(u8, actual.name, want.name) or actual.type != want.type)
                    @compileError("Driver boundary field changed");
            }
        }
        // Output-only second-stage validation. This observes already-decoded
        // compact calls/results and never invokes the Driver or makes authority.
        // Keep the existing independent CS.Decoder covered stream and anchors.
        const LifecycleNativePreflight = if (lifecycle) struct {
            lanes: [3]NativeLane.LaneState = @splat(.{}),
            native_records: u64 = 0,
            native_operations: u64 = 0,
            covered_sequence: u64 = 0,
            last_receipt: ?LifecycleReceipt = null,
        } else void;

        fn lifecycleValidateLiteral(captured_record: CS.Record) anyerror!void {
            // Named translations deliberately pin all 24 old tags. No ordinal
            // cast, wildcard fallback, or v2 payload reaches the v1 adapter.
            switch (captured_record.tag) {
                .raw_clock => try CA.validate(.raw_clock, captured_record.payload),
                .service_checkpoint => try CA.validate(.service_checkpoint, captured_record.payload),
                .runtime_readiness_checkpoint => try CA.validate(.runtime_readiness_checkpoint, captured_record.payload),
                .acceptance => try CA.validate(.acceptance, captured_record.payload),
                .live_tick_event => try CA.validate(.live_tick_event, captured_record.payload),
                .live_tick_input => try CA.validate(.live_tick_input, captured_record.payload),
                .frontier => try CA.validate(.frontier, captured_record.payload),
                .pcm_f32le_v1_bits => try CA.validate(.pcm_f32le_v1_bits, captured_record.payload),
                .two_cut_real_visible_headroom => try CA.validate(.two_cut_real_visible_headroom, captured_record.payload),
                .acceptance_hook => try CA.validate(.acceptance_hook, captured_record.payload),
                .after_scan => try CA.validate(.after_scan, captured_record.payload),
                .nested_render_begin => try CA.validate(.nested_render_begin, captured_record.payload),
                .nested_render_end => try CA.validate(.nested_render_end, captured_record.payload),
                .trace_batch => try CA.validate(.trace_batch, captured_record.payload),
                .actual_input => try CA.validate(.actual_input, captured_record.payload),
                .actual_canonical_schedule => try CA.validate(.actual_canonical_schedule, captured_record.payload),
                .receipt_poll => try CA.validate(.receipt_poll, captured_record.payload),
                .actual_status_snapshot => try CA.validate(.actual_status_snapshot, captured_record.payload),
                .host_begin => try CA.validate(.host_begin, captured_record.payload),
                .start_return => try CA.validate(.start_return, captured_record.payload),
                .stop_return => try CA.validate(.stop_return, captured_record.payload),
                .worker_return => try CA.validate(.worker_return, captured_record.payload),
                .tick_return => try CA.validate(.tick_return, captured_record.payload),
                .host_end => try CA.validate(.host_end, captured_record.payload),
                .native_role_chunk => _ = try NativeLane.decode(captured_record.payload),
                .source_callback => _ = try CS.decodePayload(SourceCallbacks.Event, captured_record),
                .lifecycle_receipt => try lifecycleValidateReceiptFields(try CS.decodePayload(LifecycleReceipt, captured_record)),
                .actual_native_abort_clock => return error.LifecycleNativeAbortClock,
            }
        }

        fn lifecycleValidateReceiptFields(value: LifecycleReceipt) !void {
            if (value.main == 0 or value.main > C.max_calls or
                (value.registered and !value.owner_created) or
                (value.owner_destroyed and (!value.owner_created or !value.registered)) or
                (value.worker_joined and value.never_started) or
                ((value.worker_joined or value.never_started) and (!value.owner_destroyed or value.thread_present)) or
                (value.host_released and (!value.owner_destroyed or !(value.worker_joined or value.never_started))) or
                (value.provider_released and !value.host_released) or
                (value.thread_present and !value.registered) or
                value.source_live > SourceCallbacks.token_capacity or value.source_live > f.resource_count or
                (value.provider_released and value.source_live != 0) or
                value.source_installs > 1 or value.source_borrow_ends > value.source_installs or
                value.worker_begin != value.worker_end or value.worker_ack_end > value.worker_end or
                value.control_begin != value.control_end or value.render_begin != value.render_end)
                return error.LifecycleReceiptCanonical;
            if (value.worker_begin > C.max_calls or value.control_begin > C.max_calls or value.render_begin > C.max_calls)
                return error.LifecycleReceiptCanonical;
            const operations = try std.math.add(u64, value.control_end, value.render_end);
            if (value.native_operations != try std.math.add(u64, operations, value.worker_end) or value.native_operations > C.max_calls)
                return error.LifecycleReceiptCanonical;
            const minimum_records = try std.math.mul(u64, value.native_operations, 2);
            const maximum_records = try std.math.mul(u64, value.native_operations, C.max_points_per_operation + 2);
            if (value.native_records < minimum_records or value.native_records > maximum_records)
                return error.LifecycleReceiptCanonical;
            if (!value.registered) {
                if (value.native_phase != .empty or value.bootstrap_stage != .empty or value.gate_stopped or
                    value.source_installs != 0 or value.source_borrow_ends != 0 or value.service_address_retained or
                    value.thread_present or value.native_records != 0 or value.native_operations != 0 or value.source_live != 0)
                    return error.LifecycleReceiptCanonical;
            } else if (value.native_phase == .empty or value.bootstrap_stage == .empty) return error.LifecycleReceiptCanonical;
            switch (value.bootstrap_stage) {
                .empty, .owner_bound, .load_queued => if (value.service_address_retained or value.source_installs != 0 or value.source_borrow_ends != 0)
                    return error.LifecycleReceiptCanonical,
                .candidate_borrowed, .published => if (!value.service_address_retained or value.source_installs != 1 or value.source_borrow_ends != 0)
                    return error.LifecycleReceiptCanonical,
                .borrow_ended => if (value.service_address_retained or value.source_installs != 1 or value.source_borrow_ends != 1)
                    return error.LifecycleReceiptCanonical,
                // endPublished clears installed observers but intentionally
                // retains its historical Service address. Do not dereference it.
                .published_ended => if (!value.service_address_retained or value.source_installs != 1 or value.source_borrow_ends != 1)
                    return error.LifecycleReceiptCanonical,
            }
            switch (value.native_phase) {
                .empty => {},
                .registered, .issued, .sealing, .sealed, .borrow_ended => if (value.owner_destroyed)
                    return error.LifecycleReceiptCanonical,
                .destroyed, .destroyed_empty => if (!value.owner_destroyed)
                    return error.LifecycleReceiptCanonical,
            }
        }

        fn lifecycleExpectedNativeRole(call: C.Call, registered: bool) ?C.Role {
            if (!registered) return null;
            return switch (call) {
                // Exact ordinary Control inventory, including the milestone's
                // actual status/bootstrap reads. Producer must map this too.
                .start, .stop, .load_submit, .load_poll, .load_ack, .post_load_milestone, .trace_drain, .receipt_poll, .snapshot, .shutdown, .initial_cleanup_tick => .control,
                // Actual playback/cleanup beginTick and finalization spans.
                .tick, .cleanup_tick, .prepare_final, .finalize, .destroy_empty => .control,
                .render, .cleanup_render => .render,
                .worker => .worker, // oneMapped, ended on Worker before ACK
                .provider_create, .owner_create, .quiescence_acquire, .session_register, .worker_start, .quiescence_release, .park, .resume_pending, .stop_join_empty, .join_destroyed, .host_release, .provider_release => null,
            };
        }

        fn lifecycleGuideIndex(guide: *const CR.Guide, serial: u64) !usize {
            for (guide.calls[0..guide.call_count], 0..) |called, index| {
                if (called.serial == serial) return index;
            }
            return error.LifecycleNativeMapping;
        }

        const LifecycleCallObservation = if (lifecycle) struct {
            called: bool = false,
            resulted: bool = false,
            failed: bool = false,
            native_finished: bool = false,
            result_covered: u64 = 0,
        } else void;

        // The Guide intentionally retains only the main result. Read all actual
        // compact result frames to check native end codes for nested/maintenance
        // calls too. Input has already passed CR.Decoder and CS.Decoder; this
        // bounded pass does not replace either independent decoder.
        fn lifecycleObserveResults(compact: []const u8, guide: *const CR.Guide, calls: []LifecycleCallObservation) !u64 {
            if (compact.len < C.block_prefix + C.frame_overhead + 32 or compact.len > C.block_capacity or
                guide.call_count == 0 or guide.call_count > C.max_block_calls or calls.len != guide.call_count)
                return error.LifecycleNativeMapping;
            var offset: usize = C.block_prefix;
            const end = compact.len - 32;
            var covered: u64 = 0;
            while (offset < end) {
                if (end - offset < 2) return error.CompactFrameLength;
                const length = std.mem.readInt(u16, compact[offset..][0..2], .little);
                if (length < C.frame_overhead or length > C.max_frame or length > end - offset)
                    return error.CompactFrameLength;
                const frame = try C.decodeFrame(compact[offset..][0..length]);
                switch (frame.tag) {
                    .call => {
                        const index = try lifecycleGuideIndex(guide, frame.call);
                        const called = try C.decodePayload(C.Called, frame);
                        if (calls[index].called or !std.meta.eql(called.value, guide.calls[index].value) or
                            frame.role != C.roleFor(guide.calls[index].value)) return error.LifecycleNativeMapping;
                        calls[index].called = true;
                    },
                    .result => {
                        const index = try lifecycleGuideIndex(guide, frame.call);
                        const result = try C.decodePayload(C.Result, frame);
                        const kind = switch (result) {
                            .returned => |value| std.meta.activeTag(value),
                            .failed => |value| value.kind,
                        };
                        if (!calls[index].called or calls[index].resulted or frame.role != C.roleFor(guide.calls[index].value) or
                            kind != std.meta.activeTag(guide.calls[index].value)) return error.LifecycleNativeMapping;
                        calls[index].resulted = true;
                        calls[index].failed = result == .failed;
                        calls[index].result_covered = covered;
                    },
                    .point, .raw_clock => covered = try std.math.add(u64, covered, 1),
                    .scan => {
                        const scan = try C.decodePayload(C.Scan, frame);
                        covered = try std.math.add(u64, covered, @as(u64, scan.pairs) * 2);
                    },
                    .control_binding, .completed_identity => {},
                    .terminal => return error.LifecycleNativeMapping,
                }
                if (covered > CS.max_block_appends) return error.ComparisonBudget;
                offset += length;
            }
            if (offset != end) return error.CompactFrameLength;
            for (calls) |call| if (!call.called or !call.resulted) return error.LifecycleNativeMapping;
            return covered;
        }

        fn lifecycleValidateReceiptHistory(value: LifecycleReceipt, guide: *const CR.Guide, state: *const LifecycleNativePreflight) !void {
            try lifecycleValidateReceiptFields(value);
            const after = guide.after;
            const joined = after.worker == .joined;
            if (value.main != guide.main_serial or value.kind != std.meta.activeTag(guide.main) or
                guide.phase_before != guide.before.phase() or guide.phase_after != after.phase() or
                value.owner_created != (after.owner != null) or value.registered != (after.session != null) or
                value.owner_destroyed != (after.destroyed != null) or
                value.host_released != after.host_released or value.provider_released != after.provider_released or
                value.thread_present != (after.worker_ever_started and !joined and !after.host_released) or
                value.worker_joined != (joined and after.worker_ever_started) or
                value.never_started != (joined and !after.worker_ever_started) or
                value.native_phase != after.native_phase or value.gate_stopped != after.gate_stopped or
                value.native_records != state.native_records or value.native_operations != state.native_operations or
                value.control_begin != state.lanes[@intFromEnum(C.Role.control)].operation or
                value.render_begin != state.lanes[@intFromEnum(C.Role.render)].operation or
                value.worker_begin != state.lanes[@intFromEnum(C.Role.worker)].operation or
                value.worker_begin != after.worker_calls)
                return error.LifecycleReceiptHistory;
            // Driver updates this watermark only in its actual Park branch.
            // A returned oneMapped operation alone does not advance Park ACK.
            if ((after.worker == .parked or after.capability != null or joined) and value.worker_ack_end != value.worker_end)
                return error.LifecycleReceiptHistory;
            // Phase projection is checked against actual typed History, never
            // obtained by ordinal-casting the separate native Session phase.
            switch (after.load_state) {
                .none => if (value.registered and value.bootstrap_stage != .owner_bound)
                    return error.LifecycleReceiptHistory,
                .pending => if (value.bootstrap_stage != .load_queued and value.bootstrap_stage != .candidate_borrowed and value.bootstrap_stage != .borrow_ended)
                    return error.LifecycleReceiptHistory,
                .ready, .ack_ready => if (value.bootstrap_stage != .published and value.bootstrap_stage != .published_ended)
                    return error.LifecycleReceiptHistory,
                .failed, .ack_failed => if (value.bootstrap_stage != .load_queued and value.bootstrap_stage != .borrow_ended)
                    return error.LifecycleReceiptHistory,
            }
            if (after.native_phase == .borrow_ended or after.native_phase == .destroyed) {
                if (value.bootstrap_stage != .published_ended) return error.LifecycleReceiptHistory;
            }
            if (state.last_receipt) |prior| {
                if (value.source_installs < prior.source_installs or value.source_borrow_ends < prior.source_borrow_ends or
                    value.worker_ack_end < prior.worker_ack_end)
                    return error.LifecycleReceiptHistory;
                if (after.host_released and (value.gate_stopped != prior.gate_stopped or value.native_phase != prior.native_phase or
                    value.bootstrap_stage != prior.bootstrap_stage or value.service_address_retained != prior.service_address_retained or
                    value.source_installs != prior.source_installs or value.source_borrow_ends != prior.source_borrow_ends or
                    value.worker_begin != prior.worker_begin or value.worker_end != prior.worker_end or value.worker_ack_end != prior.worker_ack_end or
                    value.control_begin != prior.control_begin or value.control_end != prior.control_end or
                    value.render_begin != prior.render_begin or value.render_end != prior.render_end))
                    return error.LifecycleReceiptHistory;
            } else if (guide.before.session != null) return error.LifecycleReceiptHistory;
        }

        fn lifecycleValidateNativeBlock(state: *LifecycleNativePreflight, block: []const u8, compact: []const u8, guide: *const CR.Guide) !void {
            if (guide.terminal != null or guide.call_count == 0 or guide.call_count > C.max_block_calls or
                guide.calls[0].serial != guide.main_serial or !std.meta.eql(guide.calls[0].value, guide.main) or
                block.len < CS.minimum_block or block.len > CS.block_capacity)
                return error.LifecycleNativeMapping;
            var next = state.*;
            var calls: [C.max_block_calls]LifecycleCallObservation = @splat(.{});
            const covered = try lifecycleObserveResults(compact, guide, calls[0..guide.call_count]);
            const final_covered = try std.math.add(u64, next.covered_sequence, covered);
            var operations: [3]?NativeLane.Operation = @splat(null);
            var block_points: usize = 0;
            var block_records: usize = 0;
            var receipt: ?LifecycleReceipt = null;
            var offset: usize = CS.block_prefix;
            const end = block.len - CS.trailer_bytes;
            var count: u32 = 0;
            const expected_count = std.mem.readInt(u32, block[12..16], .little);
            while (offset < end) {
                if (receipt != null or end - offset < 2 or count >= CS.max_block_records)
                    return error.LifecycleReceiptOrder;
                const length = std.mem.readInt(u16, block[offset..][0..2], .little);
                if (length < CS.record_prefix or length > CS.max_record or length > end - offset)
                    return error.ComparisonRecordLength;
                const captured_record = try CS.decodeRecord(block[offset..][0..length]);
                if (captured_record.covered_sequence < next.covered_sequence or captured_record.covered_sequence > final_covered)
                    return error.ComparisonAnchor;
                switch (captured_record.tag) {
                    .native_role_chunk => {
                        if (guide.before.session == null or captured_record.active_call != 0)
                            return error.LifecycleNativeMapping;
                        const chunk = try NativeLane.decode(captured_record.payload);
                        const mapping = chunk.header.mapping;
                        const index = try lifecycleGuideIndex(guide, mapping.call);
                        const expected_role = lifecycleExpectedNativeRole(guide.calls[index].value, true) orelse
                            return error.LifecycleNativeMapping;
                        if (mapping.main != guide.main_serial or mapping.role != expected_role or captured_record.role != expected_role or
                            calls[index].native_finished or captured_record.covered_sequence - next.covered_sequence != calls[index].result_covered)
                            return error.LifecycleNativeMapping;
                        const lane = @intFromEnum(expected_role);
                        if (operations[lane] == null) operations[lane] = try NativeLane.Operation.init(mapping, next.lanes[lane]);
                        const operation = &operations[lane].?;
                        try operation.accept(&chunk);
                        if (operation.last_ordinal > C.max_points_per_operation + 2)
                            return error.LifecycleNativeBlockBudget;
                        for (chunk.retained()) |entry| if (entry == .point) {
                            block_points += 1;
                        };
                        block_records += chunk.header.count;
                        if (block_points > C.max_points_per_operation or block_records > C.max_points_per_operation + 2 * C.max_block_calls)
                            return error.LifecycleNativeBlockBudget;
                        next.native_records = try std.math.add(u64, next.native_records, chunk.header.count);
                        if (operation.ended) {
                            const finished = try operation.finish();
                            if (operation.result_code.? != @as(u32, @intFromBool(calls[index].failed)))
                                return error.LifecycleNativeResult;
                            next.lanes[lane] = finished;
                            next.native_operations = try std.math.add(u64, next.native_operations, 1);
                            calls[index].native_finished = true;
                            operations[lane] = null;
                        }
                    },
                    .source_callback => {
                        if (guide.before.session == null or captured_record.role != .worker or captured_record.active_call == 0)
                            return error.LifecycleSourceAttribution;
                        const index = try lifecycleGuideIndex(guide, captured_record.active_call);
                        if (guide.calls[index].value != .worker or calls[index].native_finished)
                            return error.LifecycleSourceAttribution;
                        // Exact tagged-union decoding checks boolean/enum and
                        // payload tails. These observations cannot feed inputs.
                        _ = try CS.decodePayload(SourceCallbacks.Event, captured_record);
                    },
                    .lifecycle_receipt => {
                        if (captured_record.role != .control or captured_record.active_call != 0 or captured_record.covered_sequence != final_covered or offset + length != end)
                            return error.LifecycleReceiptOrder;
                        receipt = try CS.decodePayload(LifecycleReceipt, captured_record);
                    },
                    .actual_native_abort_clock => return error.LifecycleNativeAbortClock,
                    else => {}, // Already exhaustively checked by literal validator.
                }
                offset += length;
                count += 1;
            }
            if (offset != end or count != expected_count) return error.ComparisonRecordLength;
            for (operations) |operation| if (operation != null) return error.NativeLaneIncomplete;
            for (guide.calls[0..guide.call_count], calls[0..guide.call_count]) |called, observed| {
                const expected = lifecycleExpectedNativeRole(called.value, guide.before.session != null) != null;
                if (observed.native_finished != expected) return error.LifecycleMissingNativeOperation;
            }
            const final_receipt = receipt orelse return error.LifecycleMissingReceipt;
            try lifecycleValidateReceiptHistory(final_receipt, guide, &next);
            next.last_receipt = final_receipt;
            next.covered_sequence = final_covered;
            state.* = next; // Commit only after every operation and receipt passes.
        }
        // Private v2 process consumer: only the first successful loaded,
        // four-required-stem/two-cut lifecycle. No public replay admission.
        fn preflightLifecycleProcess(self: *Self, bundle: *const ProcessBundle, control_fixture: *TickCaptureFixture) !void {
            // Never erase genuine custody while replacing pure preflight state.
            if (self.life.provider != null or (self.process_owner_created and !self.process_teardown_completed))
                return error.LifecyclePreflightCustody;
            const manifest = bundle.manifest;
            try PM.validate(manifest);
            if (!manifest.two_cut_mode or manifest.original_pid == processId()) return error.ProcessLifecycleScope;
            self.* = .{};
            var header_bytes: [C.header_bytes]u8 = undefined;
            if (try bundle.compact.readPositionalAll(t.io, &header_bytes, 0) != header_bytes.len) return error.CompactTruncated;
            const header = try C.decodeHeader(&header_bytes);
            if (!std.mem.eql(u8, &C.hash(&header_bytes), &manifest.compact_header_sha256) or
                !std.mem.eql(u8, &header.identity.build, &manifest.executable_sha256) or
                !std.mem.eql(u8, &header.identity.build, &try executableHash()) or
                !std.mem.eql(u8, &header.compiled_bank_hash, &manifest.compiled_bank.sha256) or
                header.max_cuts != 2) return error.ProcessHeaderIdentity;
            // MusicBank parsing may allocate bounded tables. No Provider, owner,
            // callbacks, registration, Worker or Service exists during preflight.
            try validateLifecycleBank(bundle.compiled, header);
            self.compact_header = header;
            self.header = .{ .source_hash = manifest.compiled_bank.sha256, .bank = header.bank.toPublic(), .bootstrap = header.bootstrap, .max_cuts_per_tick = 2 };
            self.compact_file = bundle.compact;
            self.control_file = bundle.control;
            self.comparison_file = bundle.comparison;
            self.comparison_source_bytes = manifest.comparison.bytes;
            self.control_fixture = control_fixture;
            // Reject alternative Provider recipes before any native call. The
            // complete structural pass below still validates this block again.
            self.compact_offset = C.header_bytes;
            var initial: CR.Decoder = .{ .header = header };
            const first = try initial.decodeBlock(try self.readCompactBlock());
            if (first.terminal != null or first.main != .provider_create or first.main.provider_create.recipe != 1)
                return error.ProcessLifecycleScope;
            try self.preflightCompact(manifest.compact.sha256, manifest.compact.bytes);
            const closed = self.expected_compact_terminal orelse return error.CompactTerminal;
            if (closed.branch != .loaded or !closed.worker_joined or closed.never_started or
                !closed.owner_destroyed or !closed.host_released or !closed.provider_released or
                !closed.startup_released or !closed.final_released or !closed.provider_closed)
                return error.ProcessLifecycleScope;
            try self.preflightComparison(manifest.comparison.sha256, manifest.comparison.bytes);
            const terminal = self.comparison_expected_terminal orelse return error.ComparisonTerminal;
            if (terminal.blocks != manifest.operations or terminal.pcm_frames != manifest.pcm_frames or
                terminal.inputs != manifest.input_count or terminal.schedule != manifest.schedule_count or
                !std.mem.eql(u8, &terminal.pcm_hash, &manifest.pcm_sha256) or
                !std.mem.eql(u8, &terminal.input_hash, &manifest.input_sha256) or
                !std.mem.eql(u8, &terminal.schedule_hash, &manifest.schedule_sha256)) return error.ProcessReferenceIdentity;
            try t.expect(self.life.provider == null and !self.life.owner_created and !self.life.registered and
                !self.process_owner_created and self.operations == 0 and !self.active and
                self.start_ticket == null and self.stop_ticket == null);
        }

        fn requireLifecycleProcessComplete(self: *Self) !void {
            try self.check();
            // These are actual-custody fields committed at genuine native
            // returns. Decoder History never decides whether to free anything.
            if (!self.process_owner_created or !self.process_teardown_completed or self.life.aborting or
                !self.life.owner_created or !self.life.registered or self.life.actual_bank == null or
                !self.life.owner_destroyed or !self.life.worker_started or !self.life.worker_joined or
                self.life.never_started or !self.life.host_released or !self.life.provider_released or
                self.life.provider != null or self.life.startup != null or self.life.final_token != null or
                self.life.load != null or self.life.final_counts == null or self.life.final_counts.?.live != 0 or
                self.life.source.liveBindings() != 0 or self.life.aborted_native_clocks != 0 or
                !self.life.ordinary_ack_lag_observed or !self.life.parked_ack_equal_observed)
                return error.ProcessLifecycleIncomplete;
            const receipt = self.life.last_receipt orelse return error.LifecycleMissingReceipt;
            if (!receipt.owner_destroyed or !receipt.host_released or !receipt.provider_released or
                !receipt.worker_joined or receipt.never_started or receipt.thread_present or
                receipt.bootstrap_stage != .published_ended or receipt.source_installs != 1 or
                receipt.source_borrow_ends != 1 or receipt.source_live != 0)
                return error.ProcessLifecycleIncomplete;
            if (!self.start_terminal or !self.stop_terminal or self.stop_accepted != 1 or self.stop_terminal_count != 1 or
                self.header.max_cuts_per_tick != 2 or self.cut_count < 2 or self.pcm_frames < 32768 or !self.audible or
                self.multi_frame_ticks == 0 or self.first_multi_tick == 0 or self.last_multi_frame < self.first_multi_frame + 256 or
                self.input_count == 0 or self.schedule_count == 0 or !self.initialReadinessQualified() or
                self.last_snapshot_faults == null or self.last_snapshot_faults.? != 0)
                return error.ProcessLifecycleIncomplete;
        }

        fn freshLifecycleProcess(self: *Self, bundle: *const ProcessBundle) !void {
            const manifest = bundle.manifest;
            if (!manifest.two_cut_mode or self.compact_header.max_cuts != 2 or self.process_owner_created or
                self.process_teardown_completed or self.life.provider != null or self.life.owner_created or
                self.life.registered or self.operations != 0 or self.active) return error.ProcessLifecycleScope;
            self.replaying = true;
            try self.initializeLifecycle(bundle.compiled);
            // One failure path owns genuine cleanup. It runs only after the real
            // call/end/ACK unwinds, including mismatches after native side effects.
            // Successful provider_release makes this a harmless no-op on a later
            // EOF/hash failure; no fallible comparison selects native ownership.
            errdefer self.lifecycleAbortCleanup() catch @panic("lifecycle process replay retained actual custody");
            try self.startCompact();
            try self.startComparison();
            var terminal_seen = false;
            for (0..operation_limit + 1) |_| {
                const block = try self.readCompactBlock();
                self.compact_guide = try self.compact_decoder.decodeBlock(block);
                if (self.compact_guide.terminal) |closed| {
                    if (closed.branch != .loaded or !closed.worker_joined or closed.never_started)
                        return error.ProcessLifecycleScope;
                    self.expected_compact_terminal = closed;
                    self.comparison_expected_terminal = try self.readComparisonTerminal();
                    terminal_seen = true;
                    break;
                }
                if (self.operations >= manifest.operations) return error.ProcessOperationCount;
                self.compact_call_cursor = 0;
                const reference = try self.readComparisonBlock();
                try self.compact_buffer.begin(block);
                try self.beginComparison(reference);
                // Match the capture's pre-shutdown playback postconditions while
                // the actual owner still exists, never by reading freed storage.
                if (self.compact_guide.main == .shutdown) try self.requireResult();
                _ = self.lifecycleExecute(self.compact_guide.main) catch |err| {
                    self.fail(err);
                    return err;
                };
                if (self.compact_call_cursor != self.compact_guide.call_count) return error.CompactMissingCall;
                try self.writeCompactBlock(try self.compact_buffer.finish());
            }
            if (!terminal_seen) return error.ProcessOperationCount;
            try self.requireLifecycleProcessComplete();
            // Every real lifecycle call is over before producing either terminal.
            // The terminal compact block remains in compact_expected; comparison
            // terminal reads use separate stack storage and cannot overwrite it.
            try self.finishCompact();
            try self.finishComparison();
            var extra: [1]u8 = undefined;
            if (self.compact_offset != manifest.compact.bytes or self.comparison_offset != manifest.comparison.bytes or
                try bundle.compact.readPositionalAll(t.io, &extra, self.compact_offset) != 0 or
                try bundle.control.readPositionalAll(t.io, &extra, self.control_bytes) != 0 or
                try bundle.comparison.readPositionalAll(t.io, &extra, self.comparison_offset) != 0)
                return error.ProcessExtraBytes;
            try t.expectEqual(manifest.operations, self.operations);
            try t.expectEqual(manifest.pcm_frames, self.pcm_frames);
            try t.expectEqual(manifest.input_count, self.input_count);
            try t.expectEqual(manifest.schedule_count, self.schedule_count);
            try t.expectEqual(manifest.cuts, self.cut_count);
            try t.expectEqual(manifest.multi_frame_ticks, self.multi_frame_ticks);
            try t.expectEqual(manifest.first_multi_tick, self.first_multi_tick);
            try t.expectEqual(manifest.accepted_first, self.first_multi_frame);
            try t.expectEqual(manifest.accepted_last, self.last_multi_frame);
            try t.expectEqual(manifest.compact.bytes, self.compact_bytes);
            try t.expectEqual(manifest.control.bytes, self.control_bytes);
            try t.expectEqual(manifest.comparison.bytes, self.comparison_bytes);
            try t.expectEqualSlices(u8, &manifest.compact.sha256, &digestValue(self.compact_digest));
            try t.expectEqualSlices(u8, &manifest.control.sha256, &digestValue(self.control_digest));
            try t.expectEqualSlices(u8, &manifest.comparison.sha256, &digestValue(self.comparison_digest));
            try t.expectEqualSlices(u8, &manifest.pcm_sha256, &digestValue(self.pcm_digest));
            try t.expectEqualSlices(u8, &manifest.input_sha256, &digestValue(self.input_digest));
            try t.expectEqualSlices(u8, &manifest.schedule_sha256, &digestValue(self.schedule_digest));
            // Recheck retained, read-only source handles before the success marker.
            try self.verifyExport(bundle.bank, manifest.compiled_bank.bytes, manifest.compiled_bank.sha256);
            try self.verifyExport(bundle.compact, manifest.compact.bytes, manifest.compact.sha256);
            try self.verifyExport(bundle.control, manifest.control.bytes, manifest.control.sha256);
            try self.verifyExport(bundle.comparison, manifest.comparison.bytes, manifest.comparison.sha256);
            try requireNoSuccess(bundle.directory);
        }
    };
}

test "test-only controlled after_scan record destroy fresh owner replays exact outputs" {
    try runControlledReplay(false);
}

test "test-only two after_scan renders yield distinct actual accepted frames within one tick and fresh replay" {
    try runControlledReplay(true);
}

test "comparison references preserve every controlled single-cut output without diagnostic oracle" {
    try runControlledReplayMode(false, true);
}

test "comparison references preserve every controlled two-cut output without diagnostic oracle" {
    try runControlledReplayMode(true, true);
}

fn runControlledReplay(two_cuts: bool) !void {
    try runControlledReplayMode(two_cuts, false);
}
fn runControlledReplayMode(two_cuts: bool, comparison_only: bool) !void {
    const C = ControlledReplay.C;
    const bytes = try buildStreamBank();
    defer a.free(bytes);
    const capture = try a.create(ControlledReplay);
    defer a.destroy(capture);
    capture.* = .{};
    var control_fixture = try TickCaptureFixture.init();
    defer control_fixture.deinit();
    var directory = t.tmpDir(.{});
    defer directory.cleanup();
    const writer = try directory.dir.createFile(t.io, "controlled-recipe.bin", .{ .exclusive = true });
    var writer_open = true;
    defer if (writer_open) writer.close(t.io);
    const compact_writer = try directory.dir.createFile(t.io, "controlled-compact.bin", .{ .exclusive = true });
    var compact_writer_open = true;
    defer if (compact_writer_open) compact_writer.close(t.io);
    const control_writer = try directory.dir.createFile(t.io, "controlled-control.bin", .{ .exclusive = true });
    var control_writer_open = true;
    defer if (control_writer_open) control_writer.close(t.io);
    const comparison_writer = if (comparison_only) try directory.dir.createFile(t.io, "controlled-comparison.bin", .{ .exclusive = true }) else null;
    var comparison_writer_open = comparison_writer != null;
    defer if (comparison_writer_open) comparison_writer.?.close(t.io);
    var original_alive = true;
    const original = try authoringRigWithGate(bytes);
    defer if (original_alive) {
        capture.detach();
        original.finishChronology() catch @panic("controlled original retained custody");
    };
    capture.header = .{ .source_hash = undefined, .bank = original.run.bank.?, .bootstrap = ControlledReplay.bootstrap(original), .max_cuts_per_tick = if (two_cuts) 2 else 1 };
    ControlledReplay.sha.hash(bytes, &capture.header.source_hash, .{});
    capture.compact_header = try ControlledReplay.makeCompactHeader(original, capture.header);
    capture.compact_file = compact_writer;
    capture.control_file = control_writer;
    capture.control_fixture = &control_fixture;
    capture.comparison_file = comparison_writer;
    try capture.attach(original, false);
    try capture.startCompact();
    try capture.startComparison();
    try capture.captureRecipe(if (comparison_only) null else writer);
    const original_hash = capture.hashValue();
    const original_bytes = capture.file_bytes;
    const header = capture.header;
    const compact_header = capture.compact_header;
    const original_operations = capture.operations;
    const pcm_hash = ControlledReplay.digestValue(capture.pcm_digest);
    const input_hash = ControlledReplay.digestValue(capture.input_digest);
    const schedule_hash = ControlledReplay.digestValue(capture.schedule_digest);
    capture.detach();
    original.finishChronology() catch @panic("controlled original finalization retained pinned custody");
    original_alive = false;
    // The separate terminal attests observed teardown only after it happened.
    try capture.finishCompact();
    try capture.finishComparison();
    const comparison_hash = ControlledReplay.digestValue(capture.comparison_digest);
    const comparison_bytes = capture.comparison_bytes;
    const compact_hash = ControlledReplay.digestValue(capture.compact_digest);
    const compact_bytes = capture.compact_bytes;
    const control_hash = ControlledReplay.digestValue(capture.control_digest);
    const control_bytes = capture.control_bytes;
    try t.expect(original_bytes <= C.file_limit - compact_bytes - control_bytes - comparison_bytes);
    writer.close(t.io);
    writer_open = false;
    compact_writer.close(t.io);
    compact_writer_open = false;
    control_writer.close(t.io);
    control_writer_open = false;
    if (comparison_writer) |file| file.close(t.io);
    comparison_writer_open = false;
    const comparison_reader = if (comparison_only) try directory.dir.openFile(t.io, "controlled-comparison.bin", .{ .mode = .read_only }) else null;
    defer if (comparison_reader) |file| file.close(t.io);
    const reader = try directory.dir.openFile(t.io, "controlled-recipe.bin", .{ .mode = .read_only });
    defer reader.close(t.io);
    const compact_reader = try directory.dir.openFile(t.io, "controlled-compact.bin", .{ .mode = .read_only });
    defer compact_reader.close(t.io);
    const control_reader = try directory.dir.openFile(t.io, "controlled-control.bin", .{ .mode = .read_only });
    defer control_reader.close(t.io);
    // Sole retained handles and no writers; still no public immutable-source capability.
    capture.* = .{};
    capture.header = header;
    capture.compact_header = compact_header;
    capture.compact_file = compact_reader;
    capture.control_file = control_reader;
    capture.control_fixture = &control_fixture;
    capture.comparison_file = comparison_reader;
    capture.comparison_source_bytes = comparison_bytes;
    if (!comparison_only) {
        try capture.preflight(reader, header, original_hash, original_bytes);
        try capture.preflightNegatives(directory.dir, reader, original_hash, original_bytes);
    }
    try capture.preflightCompact(compact_hash, compact_bytes);
    try capture.compactPreflightNegatives(directory.dir, compact_hash, compact_bytes);
    try capture.preflightComparison(comparison_hash, comparison_bytes);
    const fresh = try authoringRigWithGate(bytes);
    var fresh_alive = true;
    defer if (fresh_alive) {
        capture.detach();
        fresh.finishChronology() catch @panic("controlled fresh owner retained custody");
    };
    try capture.attach(fresh, true);
    // Real loading/provider/Worker/poll/ack established these values. Never reset
    // counters or fabricate a source/BankRef identity to pass this comparison.
    try t.expectEqualDeep(compact_header.bootstrap, ControlledReplay.bootstrap(fresh));
    try t.expectEqualSlices(u8, &compact_header.identity.bank, &fresh.provider.loaded.content_hash);
    try t.expectEqualSlices(u8, &compact_header.identity.build, &try ControlledReplay.executableHash());
    try t.expectEqualSlices(u8, &compact_header.service_profile_hash, &fresh.run.owner.owned_streaming.?.profile.hash());
    try t.expectEqual(compact_header.seed, fresh.run.owner.config_v1.seed);
    try t.expectEqual(compact_header.context, fresh.run.owner.config_v1.context);
    try t.expectEqual(@as(usize, f.resource_count), fresh.provider.stream_count);
    for (try ControlledReplay.orderedStemIndices(fresh.provider), 0..) |sound_index, index| {
        const sound = fresh.provider.loaded.tables.sounds[sound_index];
        try t.expectEqual(compact_header.source_ids[index], sound.key.id);
        try t.expectEqualSlices(u8, &compact_header.identity.sources[index], &sound.audio_hash);
    }
    try capture.startCompact();
    try capture.startComparison();
    try capture.replayRecipe(if (comparison_only) null else reader);
    try t.expectEqual(original_operations, capture.operations);
    capture.detach();
    fresh.finishChronology() catch @panic("controlled fresh finalization retained pinned custody");
    fresh_alive = false;
    try capture.finishCompact();
    try capture.finishComparison();
    try t.expectEqual(comparison_bytes, capture.comparison_bytes);
    try t.expectEqualSlices(u8, &comparison_hash, &ControlledReplay.digestValue(capture.comparison_digest));
    try t.expectEqual(compact_bytes, capture.compact_bytes);
    try t.expectEqual(control_bytes, capture.control_bytes);
    try t.expectEqualSlices(u8, &compact_hash, &ControlledReplay.digestValue(capture.compact_digest));
    try t.expectEqualSlices(u8, &control_hash, &ControlledReplay.digestValue(capture.control_digest));
    try t.expectEqualSlices(u8, &pcm_hash, &ControlledReplay.digestValue(capture.pcm_digest));
    try t.expectEqualSlices(u8, &input_hash, &ControlledReplay.digestValue(capture.input_digest));
    try t.expectEqualSlices(u8, &schedule_hash, &ControlledReplay.digestValue(capture.schedule_digest));
    try capture.exportArtifacts(two_cuts, bytes, original_hash, original_bytes);
    if (comparison_only) std.debug.print("controlled-comparison: two_cuts={} bytes={d} sha256={s} blocks={d} append={d} covered={d} literals={d} peak_block={d}/1048576 peak_literals={d}/32768 pcm_reference_bytes={d} original_oracle_bytes=0 fixed_buffers_reused=2097152 publication=false\n", .{
        two_cuts,                                        comparison_bytes,                                 std.fmt.bytesToHex(comparison_hash, .lower),      capture.comparison_buffer.state.blocks,
        capture.comparison_buffer.state.append_sequence, capture.comparison_buffer.state.covered_sequence, capture.comparison_buffer.state.literal_sequence, capture.comparison_peak_bytes,
        capture.comparison_peak_records,                 capture.pcm_frames * 2 * 4,
    });
    const original_hex = std.fmt.bytesToHex(original_hash, .lower);
    const compact_hex = std.fmt.bytesToHex(compact_hash, .lower);
    const control_hex = std.fmt.bytesToHex(control_hash, .lower);
    std.debug.print("controlled-replay: two_cuts={} sha256={s} file_bytes={d} operations={d} cuts={d} pcm_frames={d} inputs={d} schedule={d} multi_frame_ticks={d} first_multi_tick={d} accepted_frames={d},{d} preflight_negatives={d}\n", .{ two_cuts, original_hex, original_bytes, capture.operations, capture.cut_count, capture.pcm_frames, capture.input_count, capture.schedule_count, capture.multi_frame_ticks, capture.first_multi_tick, capture.first_multi_frame, capture.last_multi_frame, @as(u8, if (comparison_only) 0 else 6) });
    std.debug.print("controlled-compact: sha256={s} bytes={d} control_sha256={s} control_bytes={d} control_chunks={d} wire_frames={d} host_calls={d} points_CWR={any} peak_block={d}/{d} peak_points={d}/{d} peak_calls={d}/{d} added_compact_buffers={d} control_buffers={d} compact_preflight_negatives=8 publication=false\n", .{
        compact_hex,                              compact_bytes,                       control_hex,                control_bytes,                                                                                                              capture.control_chunks,        capture.compact_buffer.state.wire_sequence,
        capture.compact_buffer.state.host_serial, capture.compact_buffer.state.points, capture.peak_compact_block, C.block_capacity,                                                                                                           capture.peak_operation_points, C.max_points_per_operation,
        capture.peak_operation_calls,             C.max_block_calls,                   2 * C.block_capacity,       control_fixture.records.len * @sizeOf(live_capture.grammar.Record) + control_fixture.arena.len + control_fixture.bytes.len,
    });
}

// The runner invokes this same executable twice, waits for recording process
// termination, and keeps the input directory unchanged between the invocations.
// No production CLI or implicit replay mode is introduced by these test branches.
test "private controlled files use explicit record-only or replay-only process branch" {
    const mode = std.process.Environ.getPosix(t.environ, "SME_CONTROLLED_PROCESS_MODE") orelse return error.SkipZigTest;
    const output = std.process.Environ.getPosix(t.environ, "SME_CONTROLLED_PROCESS_OUTPUT") orelse return error.ProcessOutputRequired;
    if (!std.fs.path.isAbsolute(output)) return error.ControlledExportAbsoluteRequired;
    if (std.mem.eql(u8, mode, "record")) {
        const cuts = std.process.Environ.getPosix(t.environ, "SME_CONTROLLED_PROCESS_CUTS") orelse return error.ProcessCutsRequired;
        if (!std.mem.eql(u8, cuts, "1") and !std.mem.eql(u8, cuts, "2")) return error.ProcessCutsRequired;
        try recordControlledProcess(output, std.mem.eql(u8, cuts, "2"));
    } else if (std.mem.eql(u8, mode, "replay")) {
        const input = std.process.Environ.getPosix(t.environ, "SME_CONTROLLED_PROCESS_INPUT") orelse return error.ProcessInputRequired;
        try replayControlledProcess(input, output);
    } else return error.ProcessModeUnsupported;
}
fn recordControlledProcess(output: []const u8, two_cuts: bool) !void {
    const bytes = try buildStreamBank();
    defer a.free(bytes);
    const capture = try a.create(ControlledReplay);
    defer a.destroy(capture);
    capture.* = .{};
    var control_fixture = try TickCaptureFixture.init();
    defer control_fixture.deinit();
    var directory = t.tmpDir(.{});
    defer directory.cleanup();
    const compact_writer = try directory.dir.createFile(t.io, "compact.bin", .{ .exclusive = true });
    var compact_writer_open = true;
    defer if (compact_writer_open) compact_writer.close(t.io);
    const control_writer = try directory.dir.createFile(t.io, "control.bin", .{ .exclusive = true });
    var control_writer_open = true;
    defer if (control_writer_open) control_writer.close(t.io);
    const comparison_writer = try directory.dir.createFile(t.io, "comparison.bin", .{ .exclusive = true });
    var comparison_writer_open = true;
    defer if (comparison_writer_open) comparison_writer.close(t.io);
    const original = try authoringRigWithGate(bytes);
    var original_alive = true;
    var attached = false;
    defer if (original_alive) {
        if (attached) capture.detach();
        original.finishChronology() catch @panic("process recording retained actual custody");
    };
    capture.header = .{ .source_hash = ControlledReplay.C.hash(bytes), .bank = original.run.bank.?, .bootstrap = ControlledReplay.bootstrap(original), .max_cuts_per_tick = if (two_cuts) 2 else 1 };
    capture.compact_header = try ControlledReplay.makeCompactHeader(original, capture.header);
    capture.compact_file = compact_writer;
    capture.control_file = control_writer;
    capture.comparison_file = comparison_writer;
    capture.control_fixture = &control_fixture;
    attached = true;
    try capture.attach(original, false);
    try capture.startCompact();
    try capture.startComparison();
    try capture.captureRecipe(null);
    capture.detach();
    attached = false;
    original.finishChronology() catch @panic("process recording final free retained actual custody");
    original_alive = false;
    try capture.finishCompact();
    try capture.finishComparison();
    try compact_writer.sync(t.io);
    try control_writer.sync(t.io);
    try comparison_writer.sync(t.io);
    compact_writer.close(t.io);
    compact_writer_open = false;
    control_writer.close(t.io);
    control_writer_open = false;
    comparison_writer.close(t.io);
    comparison_writer_open = false;
    const compact_reader = try directory.dir.openFile(t.io, "compact.bin", .{ .mode = .read_only });
    defer compact_reader.close(t.io);
    const control_reader = try directory.dir.openFile(t.io, "control.bin", .{ .mode = .read_only });
    defer control_reader.close(t.io);
    const comparison_reader = try directory.dir.openFile(t.io, "comparison.bin", .{ .mode = .read_only });
    defer comparison_reader.close(t.io);
    capture.compact_file = compact_reader;
    capture.control_file = control_reader;
    capture.comparison_file = comparison_reader;
    // The original owner and Worker are gone and every temporary writer is
    // closed. Retained read-only references and the owned bank feed export.
    // Runner custody is private evidence, not a public immutable-source grant.
    try capture.exportProcessRecording(output, bytes);
}
fn replayControlledProcess(input: []const u8, output: []const u8) !void {
    const capture = try a.create(ControlledReplay);
    defer a.destroy(capture);
    capture.* = .{};
    var control_fixture = try TickCaptureFixture.init();
    defer control_fixture.deinit();
    var bundle = try capture.openProcessBundle(input);
    defer bundle.close();
    try ControlledReplay.requireNoSuccess(bundle.directory);
    var base = try std.Io.Dir.openDirAbsolute(t.io, output, .{ .follow_symlinks = false });
    defer base.close(t.io);
    const child = if (bundle.manifest.two_cut_mode) "two-cut-process-replay" else "single-cut-process-replay";
    try base.createDir(t.io, child, .default_dir);
    var directory = try base.openDir(t.io, child, .{ .follow_symlinks = false });
    defer directory.close(t.io);
    // No success marker exists during either preflight or actual-failure tests.
    try ControlledReplay.requireNoSuccess(directory);
    try capture.preflightProcess(&bundle, &control_fixture);
    try capture.processNegatives(&bundle, &control_fixture);
    try ControlledReplay.requireNoSuccess(directory);
    // Recheck retained originals after disposable mutants and before fresh work.
    try capture.preflightProcess(&bundle, &control_fixture);
    try capture.freshProcess(&bundle);
    try capture.processProof(directory, bundle.manifest);
}

test "controlled raw-clock reader rejects missing extra reorder and identity while preserving raw errors" {
    const replay = try a.create(ControlledReplay);
    defer a.destroy(replay);
    replay.* = .{};
    const sample: ControlledReplay.stream.OfflineClockSample = .{ .value = 0, .available = true, .error_code = @intFromEnum(ControlledReplay.stream.WorkerExternalError.clock_failure) };
    replay.current = .{ .kind = .worker, .sequence = 3, .clock_count = 2, .clocks = .{ .{ .operation = 3, .stage = .begin, .job = 9, .sample = sample }, .{ .operation = 3, .stage = .end, .job = 9, .sample = .{ .value = 0, .available = false } } } };
    replay.active = true;
    replay.replaying = true;
    replay.role = .worker;
    try t.expectEqualDeep(sample, try replay.takeClock(.begin, 9));
    try t.expectEqualDeep(replay.current.clocks[1].sample, try replay.takeClock(.end, 9));
    try t.expectError(error.MissingControlledClock, replay.takeClock(.end, 9));
    try t.expectError(error.MissingControlledClock, replay.check());
    replay.failure = null;
    replay.consumed_clocks = 0;
    try t.expectError(error.ControlledClockIdentity, replay.takeClock(.begin, 10));
    replay.failure = null;
    replay.consumed_clocks = 0;
    try t.expectError(error.ControlledClockIdentity, replay.takeClock(.end, 9));
    try t.expectError(error.ControlledClockIdentity, replay.check());
    replay.failure = null;
    replay.consumed_clocks = 1;
    try t.expectError(error.ExtraControlledClock, replay.finishClocks());
    try t.expectError(error.ExtraControlledClock, replay.check());
    replay.failure = null;
    replay.consumed_clocks = 0;
    replay.current.clocks[0].operation += 1;
    try t.expectError(error.ControlledClockIdentity, replay.takeClock(.begin, 9));
    replay.current.clocks[0].operation -= 1;
    var invalid = replay.current;
    invalid.clock_count = 1;
    try t.expectError(error.MissingControlledClock, ControlledReplay.validateOperation(invalid, 3));
}

const LiveReadinessEndpointProbe = struct {
    const Mode = enum { stable, outer_before_mismatch, inner_mismatch, outer_after_mismatch };
    renderer: *f.rt.RuntimeRenderer,
    mode: Mode,
    points: [64]f.rt.CausalReplayPoint = undefined,
    count: usize = 0,
    rendered: bool = false,
    overflow: bool = false,
    fn checkpoint(raw: *anyopaque, point: f.rt.CausalReplayPoint) void {
        const self: *LiveReadinessEndpointProbe = @ptrCast(@alignCast(raw));
        if (self.count == self.points.len) {
            self.overflow = true;
            return;
        }
        self.points[self.count] = point;
        self.count += 1;
        const cut = switch (self.mode) {
            .stable => false,
            .outer_before_mismatch => point.site == .readiness_outer_before and point.edge == .before,
            .inner_mismatch => point.site == .readiness_outer_before and point.edge == .after,
            .outer_after_mismatch => point.site == .readiness_outer_after and point.edge == .before,
        };
        if (cut and !self.rendered) {
            self.rendered = true;
            var pcm: [64]f32 = undefined;
            self.renderer.render(&pcm, 32, 2);
        }
    }
};

// Exercise the public Tick readiness operation with the owner's actual scoped
// handle. Initial chronology Play now intentionally uses source-only readiness,
// so its normal path no longer reaches these frame-relative endpoints.
const ScopedReadinessCall = struct {
    owner: *f.music.MusicRuntime,
    called: bool = false,
    failure: ?anyerror = null,
    deferred: ?f.rt.streaming.stream.LiveObservationDeferV1 = null,
    fn hook(raw: *anyopaque, stage: f.music.MusicRuntime.TickStage) void {
        const self: *ScopedReadinessCall = @ptrCast(@alignCast(raw));
        if (stage != .before_stream_readiness or self.called) return;
        self.called = true;
        self.sample() catch |err| {
            self.failure = err;
        };
    }
    fn sample(self: *ScopedReadinessCall) !void {
        const prepared = self.owner.preparing orelse return error.InvalidState;
        const bindings = self.owner.generation.?.requestBindings(prepared.intent.request_id);
        if (bindings.len != 4) return error.InvalidState;
        _ = try self.owner.tick_scope.?.streamReadinessLiveV1(bindings[0].handle, self.owner.config.context, prepared.intent.request_epoch, &self.deferred);
    }
};

test "live Tick readiness endpoints retain actual outer loads and only reached failure prefixes" {
    const bank = try buildStreamBank();
    defer a.free(bank);
    for ([_]LiveReadinessEndpointProbe.Mode{ .stable, .outer_before_mismatch, .inner_mismatch, .outer_after_mismatch }) |mode| {
        const rig = try authoringRig(bank);
        defer rig.finishChronology() catch @panic("readiness endpoint fixture retained custody");
        var fixture = try TickCaptureFixture.init();
        defer fixture.deinit();
        var probe: LiveReadinessEndpointProbe = .{ .renderer = rig.run.renderer, .mode = mode };
        rig.run.control.test_live_readiness_checkpoint_hook = .{ .context = &probe, .checkpoint = LiveReadinessEndpointProbe.checkpoint };
        defer rig.run.control.test_live_readiness_checkpoint_hook = null;
        var scoped: ScopedReadinessCall = .{ .owner = rig.run.owner };
        rig.run.owner.test_tick_hook = .{ .context = &scoped, .call = ScopedReadinessCall.hook };
        defer rig.run.owner.test_tick_hook = null;
        _ = try rig.run.owner.start(rig.run.bank.?, f.state);
        _ = try rig.run.owner.controlTickLiveChronologyV1(f.rt.max_control_drain, fixture.capture.sink());
        rig.run.control.test_live_readiness_checkpoint_hook = null;
        try t.expect(scoped.called);
        if (mode == .stable) try t.expect(scoped.failure == null) else try t.expectEqual(error.InvalidState, scoped.failure.?);
        try t.expect(!probe.overflow and probe.count >= 2 and fixture.capture.failure == null);
        for (probe.points[0..probe.count], 0..) |point, i| {
            try t.expectEqual(i % 2 == 0, point.edge == .before);
            try t.expect(point.generation != 0);
            if (i % 2 == 1) {
                try t.expectEqualDeep(probe.points[i - 1].site, point.site);
                try t.expectEqual(probe.points[i - 1].index, point.index);
                try t.expectEqual(probe.points[i - 1].generation, point.generation);
            } else try t.expectEqual(@as(u64, 0), point.value);
        }
        const first = probe.points[0];
        try t.expectEqual(.readiness_outer_before, first.site);
        if (mode == .stable) {
            try t.expect(!probe.rendered and scoped.deferred == null and probe.count % 4 == 0);
            for (probe.points[0..probe.count], 0..) |point, i| {
                try t.expectEqual(if (i % 4 < 2) f.rt.CausalReplaySite.readiness_outer_before else .readiness_outer_after, point.site);
                try t.expectEqual(@as(u64, 0), point.value);
            }
        } else {
            try t.expect(probe.rendered and scoped.deferred != null);
            const deferred = scoped.deferred.?;
            try t.expectEqual(@as(u64, first.index), @as(u64, deferred.handle.index));
            try t.expectEqual(first.generation, deferred.handle.generation);
            try t.expectEqual(@as(?u64, 0), deferred.requested_frame);
            try t.expectEqual(@as(?u64, 32), deferred.observed_frame);
            try t.expectEqual(.frame_mismatch, deferred.reason);
            switch (mode) {
                .outer_before_mismatch => {
                    try t.expectEqual(@as(usize, 2), probe.count);
                    try t.expectEqual(@as(u64, 32), probe.points[1].value);
                    try t.expectEqual(.readiness_control_before, deferred.operation);
                    try t.expect(deferred.sequence_before == null and deferred.sequence_after == null);
                },
                .inner_mismatch => {
                    try t.expectEqual(@as(usize, 2), probe.count);
                    try t.expectEqual(@as(u64, 0), probe.points[1].value);
                    try t.expectEqual(.readiness, deferred.operation);
                    try t.expectEqual(@as(?u64, 2), deferred.sequence_before);
                    try t.expect(deferred.sequence_after == null);
                },
                .outer_after_mismatch => {
                    try t.expectEqual(@as(usize, 4), probe.count);
                    try t.expectEqual(@as(u64, 0), probe.points[1].value);
                    try t.expectEqual(.readiness_outer_after, probe.points[2].site);
                    try t.expectEqual(@as(u64, 32), probe.points[3].value);
                    try t.expectEqual(.readiness_control_after, deferred.operation);
                    try t.expect(deferred.sequence_before == null and deferred.sequence_after == null);
                },
                .stable => unreachable,
            }
        }
        _ = try fixture.capture.encodeStructural(fixture.bytes);
    }
}

test "ordinary Live owner does not acquire new chronology readiness endpoint tags" {
    const bank = try buildStreamBank();
    defer a.free(bank);
    const rig = try authoringRig(bank);
    defer rig.finish() catch @panic("legacy readiness endpoint fixture retained custody");
    var probe: LiveReadinessEndpointProbe = .{ .renderer = rig.run.renderer, .mode = .stable };
    rig.run.control.test_live_readiness_checkpoint_hook = .{ .context = &probe, .checkpoint = LiveReadinessEndpointProbe.checkpoint };
    defer rig.run.control.test_live_readiness_checkpoint_hook = null;
    _ = try rig.run.owner.start(rig.run.bank.?, f.state);
    _ = try rig.run.owner.controlTickLiveV1(f.rt.max_control_drain);
    rig.run.control.test_live_readiness_checkpoint_hook = null;
    try t.expectEqual(@as(usize, 0), probe.count);
}
// Internal first bootstrap slice. Every source/candidate is produced and closed
// by the ordinary owner and its actual fixed Worker. This is not a public Host
// attachment, full lifecycle recording, or fresh semantic replay qualification.
const BootstrapFixture = struct {
    const Binding = f.music.MusicRuntime.BootstrapTests;
    const order = f.rt.capture_order;
    session: Binding.Session = .{},
    control: order.RoleCollector = .{},
    render: order.RoleCollector = .{},
    worker: order.RoleCollector = .{},
    control_cells: [16]order.Record = undefined,
    render_cells: [16]order.Record = undefined,
    worker_cells: [512]order.Record = undefined,
    fn init(self: *BootstrapFixture) !void {
        try self.control.initInPlace(.control, &self.control_cells);
        try self.render.initInPlace(.render, &self.render_cells);
        try self.worker.initInPlace(.worker, &self.worker_cells);
    }
    fn roles(self: *BootstrapFixture) order.Roles {
        return .{ .control = &self.control, .render = &self.render, .worker = &self.worker };
    }
    fn bind(self: *BootstrapFixture, rig: *f.Rig, bytes: []const u8, provider: *source_provider.Provider) !void {
        try Binding.bind(rig.run.owner, &self.session, self.roles(), bytes, provider.provider());
    }
    fn expectUnpublished(self: *BootstrapFixture, rig: *f.Rig) !void {
        try t.expect(rig.run.owner.generation == null and rig.run.owner.owned_streaming == null and rig.run.owner.service_custody == null);
        try t.expect(rig.run.owner.worker_generation.load(.acquire) == null and rig.run.owner.worker_streaming.load(.acquire) == null);
        try t.expect(rig.run.control.streaming_service == null);
        try t.expect(self.session.worker_begin_attempts == self.session.worker_end_attempts and !self.session.worker_active);
    }
    fn expectEnded(self: *BootstrapFixture, rig: *f.Rig) !void {
        try self.expectUnpublished(rig);
        try t.expectEqual(.borrow_ended, self.session.stage);
        try t.expectEqual(@as(usize, 1), self.session.installs);
        try t.expectEqual(@as(usize, 1), self.session.borrow_ends);
        try t.expect(self.session.candidate == null and self.session.service == null and rig.run.owner.load.candidate == null);
        try t.expect(self.session.end_operation != null);
        try t.expect(self.session.worker_end_attempts >= self.session.end_operation.?);
    }
};
fn bootstrapBytes() ![]u8 {
    const source = try std.mem.replaceOwned(u8, a, f.authored_source, "max_chunk_bytes=262144", "max_chunk_bytes=65536");
    defer a.free(source);
    return f.buildSource(.a, source, null);
}
fn bootstrapRig() !*f.Rig {
    return f.Rig.createWithConfig(.{ .kind = .authoring, .control_driver = .integrated, .quantum_frames = 256 });
}
fn retireBootstrap(rig: *f.Rig, fixture: *BootstrapFixture) !void {
    for (0..f.resource_count + 3) |_| {
        if (fixture.session.stage == .borrow_ended) return;
        _ = try rig.workerOne();
    }
    return error.BootstrapRetirementDidNotFinish;
}
const PoisonBootstrapLoad = struct {
    fixture: *BootstrapFixture,
    reached: bool = false,
    fn call(raw: *anyopaque, stage: f.music.MusicRuntime.LoadStage) void {
        const self: *PoisonBootstrapLoad = @ptrCast(@alignCast(raw));
        if (stage != .claimed) return;
        self.reached = true;
        // Actual Worker begin already published. Poison deliberately leaves
        // its lane active_operation stale; owner attribution must still end.
        self.fixture.worker.invalidateSource();
    }
};
const BootstrapFailureResult = struct { counts: source_provider.Counts, failure: f.music.MusicRuntimeFailureV1 };
fn failedBootstrap(bytes: []const u8, comptime poisoned: bool) !BootstrapFailureResult {
    var fixture: BootstrapFixture = .{};
    try fixture.init();
    const provider = try source_provider.Provider.create(a, bytes, .{ .fail_open_call = 2, .fail_close_call = 1 });
    defer provider.destroy() catch @panic("bootstrap provider retained real token");
    const rig = try bootstrapRig();
    defer rig.finish() catch @panic("bootstrap fixture retained actual custody");
    try fixture.bind(rig, bytes, provider);
    var poison: PoisonBootstrapLoad = .{ .fixture = &fixture };
    if (poisoned) rig.run.owner.test_load_hook = .{ .context = &poison, .call = PoisonBootstrapLoad.call };
    defer rig.run.owner.test_load_hook = null;
    try rig.enableWorkerThread();
    const ticket = try rig.run.owner.loadBankWithSources(bytes, provider.provider());
    try t.expectEqualDeep(ticket, fixture.session.ticket.?);
    try t.expect(try rig.workerOne());
    try fixture.expectUnpublished(rig);
    try t.expectEqual(.candidate_borrowed, fixture.session.stage);
    const candidate = fixture.session.candidate.?;
    const service = fixture.session.service.?;
    try t.expect(candidate == rig.run.owner.load.candidate.? and service == candidate.service.?);
    try t.expect(service.prerequisite_order.?.worker == &fixture.worker);
    try t.expectEqual(@as(usize, 2), provider.counts.open_attempts);
    try t.expectEqual(@as(usize, 1), provider.counts.live);
    try t.expect(!candidate.retirementAcknowledged());
    try t.expectError(error.SourceCloseFailed, rig.workerOne());
    // Failed real close keeps exactly this candidate, token and binding alive.
    try t.expectEqual(.candidate_borrowed, fixture.session.stage);
    try t.expectEqual(@as(usize, 0), fixture.session.borrow_ends);
    try t.expectEqual(@as(usize, 1), provider.counts.live);
    try t.expect(fixture.session.candidate == candidate and fixture.session.service == service);
    try t.expect(service.prerequisite_order.?.worker == &fixture.worker);
    try t.expectEqual(@as(u64, 1), fixture.session.worker_error_ends);
    try retireBootstrap(rig, &fixture);
    try fixture.expectEnded(rig);
    const terminal = try rig.run.owner.pollLoad(ticket);
    try t.expect(terminal == .failed);
    try rig.run.owner.acknowledgeLoad(ticket);
    try t.expectEqual(provider.counts.opened, provider.counts.closed);
    try t.expectEqual(@as(usize, 0), provider.counts.live);
    if (poisoned) {
        try t.expectEqual(.source_incomplete, fixture.worker.failureValue());
        try t.expect(poison.reached);
        try t.expectEqual(@as(u64, 1), fixture.worker.sequence);
        try t.expectEqual(@as(?u64, 1), fixture.worker.active_operation);
        try t.expect(fixture.session.worker_begin_attempts >= 4);
    } else {
        try t.expect(!fixture.worker.incomplete());
        var claimed = false;
        var final_end = false;
        while (fixture.worker.pop()) |record| {
            if (record.kind == .point and record.site == .service_service_prepare_claim) {
                claimed = true;
                try t.expectEqual(@as(u64, 1), record.operation);
            }
            if (record.kind == .end and record.operation == fixture.session.end_operation.?) final_end = true;
        }
        try t.expect(claimed and final_end);
    }
    return .{ .counts = provider.counts, .failure = terminal.failed };
}

test "bootstrap owner session follows real partial-open failure and close retry despite collector poison" {
    const bytes = try bootstrapBytes();
    defer a.free(bytes);
    const healthy = try failedBootstrap(bytes, false);
    const poisoned = try failedBootstrap(bytes, true);
    // No external clocks or PCM exist in this unopened-stream path. Compare
    // actual provider and load outcomes, not a synthesized capture history.
    try t.expectEqualDeep(healthy, poisoned);
}

test "bootstrap successful candidate stays unpublished then genuine shutdown closes all sources" {
    const bytes = try bootstrapBytes();
    defer a.free(bytes);
    var fixture: BootstrapFixture = .{};
    try fixture.init();
    const provider = try source_provider.Provider.create(a, bytes, .{});
    defer provider.destroy() catch @panic("bootstrap cancellation retained real token");
    const rig = try bootstrapRig();
    defer rig.finish() catch @panic("bootstrap cancellation retained actual custody");
    try fixture.bind(rig, bytes, provider);
    try rig.enableWorkerThread();
    const ticket = try rig.run.owner.loadBankWithSources(bytes, provider.provider());
    try t.expect(try rig.workerOne());
    const candidate = fixture.session.candidate.?;
    const service = fixture.session.service.?;
    try t.expect(candidate.preparation_failure == null);
    try t.expectEqual(@as(usize, f.resource_count), provider.counts.opened);
    // A mismatched session ticket cannot authorize this actual candidate.
    // Change only test binding identity, never the owner's actual load ticket.
    fixture.session.ticket.?.sequence += 1;
    try t.expectError(error.InvalidState, rig.run.owner.pollLoad(ticket));
    try t.expect(candidate == rig.run.owner.load.candidate.? and candidate.director == null and candidate.registry == null);
    fixture.session.ticket = ticket;
    // Explicit test-only gate runs before activate, registry or Service transfer.
    try t.expectError(error.InvalidMode, rig.run.owner.pollLoad(ticket));
    try t.expect(candidate == rig.run.owner.load.candidate.? and candidate.director == null and candidate.registry == null);
    try t.expect(candidate.owns_service and candidate.service_custody == null);
    try fixture.expectUnpublished(rig);
    try t.expect(service.prerequisite_order != null);
    try rig.run.owner.shutdown();
    try t.expect(rig.run.owner.load.cancelled.load(.acquire));
    try retireBootstrap(rig, &fixture);
    try fixture.expectEnded(rig);
    const terminal = try rig.run.owner.pollLoad(ticket);
    try t.expect(terminal == .failed);
    try t.expectEqual(.cancelled, terminal.failed);
    try rig.run.owner.acknowledgeLoad(ticket);
    try t.expectEqual(provider.counts.opened, provider.counts.closed);
    try t.expectEqual(@as(usize, 0), provider.counts.live);
}

test "bootstrap startup and load revalidate exact owner source provider and pinned roles before mutation" {
    const bytes = try bootstrapBytes();
    defer a.free(bytes);
    var fixture: BootstrapFixture = .{};
    try fixture.init();
    var duplicate: BootstrapFixture.Binding.Session = .{};
    const provider = try source_provider.Provider.create(a, bytes, .{ .fail_open_call = 2 });
    defer provider.destroy() catch @panic("bootstrap negative retained real token");
    const other_provider = try source_provider.Provider.create(a, bytes, .{});
    defer other_provider.destroy() catch @panic("foreign bootstrap provider retained token");
    const rig = try bootstrapRig();
    defer rig.finish() catch @panic("bootstrap negative retained actual custody");
    var aliased = fixture.roles();
    aliased.render = aliased.control;
    try t.expectError(error.InvalidState, BootstrapFixture.Binding.bind(rig.run.owner, &fixture.session, aliased, bytes, provider.provider()));
    try t.expect(rig.run.owner.test_live_bootstrap == null and fixture.session.stage == .empty);
    try fixture.bind(rig, bytes, provider);
    try t.expectError(error.InvalidState, BootstrapFixture.Binding.bind(rig.run.owner, &duplicate, fixture.roles(), bytes, provider.provider()));
    try t.expect(duplicate.stage == .empty and rig.run.owner.test_live_bootstrap == &fixture.session);
    var moved = fixture.session;
    try t.expectError(error.InvalidState, moved.validateOwner(rig.run.owner, &rig.run.owner.test_live_bootstrap, rig.run.control, rig.run.renderer));
    const other = try bootstrapRig();
    defer other.finish() catch @panic("foreign bootstrap owner retained custody");
    try t.expectError(error.InvalidState, fixture.session.validateOwner(other.run.owner, &other.run.owner.test_live_bootstrap, other.run.control, other.run.renderer));
    const changed = try a.dupe(u8, bytes);
    defer a.free(changed);
    changed[changed.len - 1] ^= 1;
    try t.expectError(error.InvalidState, rig.run.owner.loadBankWithSources(changed, provider.provider()));
    try t.expectError(error.InvalidState, rig.run.owner.loadBankWithSources(bytes, other_provider.provider()));
    try t.expect(fixture.session.ticket == null and fixture.session.stage == .owner_bound);
    try t.expect(rig.run.owner.load_ticket == null and rig.run.owner.next_load == 1);
    try t.expectEqual(@as(usize, 0), provider.counts.open_attempts);
    try t.expectEqual(@as(usize, 0), other_provider.counts.open_attempts);
    try rig.enableWorkerThread();
    const ticket = try rig.run.owner.loadBankWithSources(bytes, provider.provider());
    try t.expect(try rig.workerOne());
    try retireBootstrap(rig, &fixture);
    try fixture.expectEnded(rig);
    try t.expect((try rig.run.owner.pollLoad(ticket)) == .failed);
    try rig.run.owner.acknowledgeLoad(ticket);
}

test "bootstrap candidate borrow rejects foreign Service binding and retries only after exact restoration" {
    const bytes = try bootstrapBytes();
    defer a.free(bytes);
    var fixture: BootstrapFixture = .{};
    try fixture.init();
    var foreign: BootstrapFixture = .{};
    try foreign.init();
    const provider = try source_provider.Provider.create(a, bytes, .{ .fail_open_call = 2 });
    defer provider.destroy() catch @panic("bootstrap binding mismatch retained token");
    const rig = try bootstrapRig();
    defer rig.finish() catch @panic("bootstrap binding mismatch retained custody");
    try fixture.bind(rig, bytes, provider);
    try rig.enableWorkerThread();
    const ticket = try rig.run.owner.loadBankWithSources(bytes, provider.provider());
    try t.expect(try rig.workerOne());
    const candidate = fixture.session.candidate.?;
    const service = fixture.session.service.?;
    const original = service.prerequisite_order.?;
    var changed = original;
    changed.render = &foreign.render;
    service.prerequisite_order = changed;
    // Actual provider close happens first. The next genuine Worker finalize
    // refuses the foreign borrowed pointer without clearing any local flags.
    var rejected = false;
    for (0..f.resource_count + 3) |_| {
        _ = rig.workerOne() catch |err| {
            try t.expectEqual(error.InvalidState, err);
            rejected = true;
            break;
        };
    }
    try t.expect(rejected and candidate.retirementAcknowledged());
    try t.expectEqual(@as(usize, 0), provider.counts.live);
    try t.expect(fixture.session.candidate == candidate and fixture.session.service == service);
    try t.expectEqual(@as(usize, 0), fixture.session.borrow_ends);
    try t.expect(service.prerequisite_order.?.render == &foreign.render and service.live_slot_guard_points and service.live_availability_points);
    service.prerequisite_order = original;
    _ = try rig.workerOne();
    try fixture.expectEnded(rig);
    try t.expect((try rig.run.owner.pollLoad(ticket)) == .failed);
    try rig.run.owner.acknowledgeLoad(ticket);
}

test "bootstrap bound resident-only candidate cannot bypass unpublished success gate" {
    const bytes = try f.runtime.source.build(a);
    defer a.free(bytes);
    var fixture: BootstrapFixture = .{};
    try fixture.init();
    const provider = try source_provider.Provider.create(a, bytes, .{});
    defer provider.destroy() catch @panic("resident bootstrap provider retained token");
    const rig = try bootstrapRig();
    defer rig.finish() catch @panic("resident bootstrap retained custody");
    try fixture.bind(rig, bytes, provider);
    try rig.enableWorkerThread();
    const ticket = try rig.run.owner.loadBankWithSources(bytes, provider.provider());
    try t.expect(try rig.workerOne());
    const candidate = rig.run.owner.load.candidate.?;
    try t.expectEqual(@as(usize, 0), candidate.sources.len);
    try t.expect(candidate.service == null and candidate.test_live_bootstrap == null);
    try t.expectError(error.InvalidMode, rig.run.owner.pollLoad(ticket));
    try t.expect(candidate == rig.run.owner.load.candidate.? and candidate.director == null);
    try fixture.expectUnpublished(rig);
    try t.expectEqual(@as(usize, 0), fixture.session.installs);
    try rig.run.owner.shutdown();
    const terminal = try rig.run.owner.pollLoad(ticket);
    try t.expect(terminal == .failed and terminal.failed == .cancelled);
    try rig.run.owner.acknowledgeLoad(ticket);
    try t.expect(rig.run.owner.load.candidate == null);
    try t.expectEqual(@as(usize, 0), provider.counts.open_attempts);
    try t.expectEqual(@as(usize, 0), fixture.session.borrow_ends);
}

test "controlled constructor commits actual owner only after all fallible fixture setup" {
    const bytes = try buildStreamBank();
    defer a.free(bytes);
    const provider = try source_provider.Provider.create(a, bytes, .{});
    var provider_owned = true;
    defer if (provider_owned) provider.destroy() catch @panic("constructor provider retained custody");
    var measured = t.FailingAllocator.init(a, .{});
    const rig = try unstartedControlledAuthoringRig(provider, measured.allocator());
    provider_owned = false;
    var alive = true;
    defer if (alive) rig.finish() catch @panic("constructor test retained actual owner custody");
    try t.expect(rig.run.owner.control == rig.run.control and rig.run.owner.renderer == rig.run.renderer);
    try t.expect(rig.run.control.music_runtime != null);
    const requested: f.music.MusicRuntimeConfigV1 = .{ .kind = .authoring, .control_driver = .integrated, .quantum_frames = 256 };
    try t.expect(LifecycleReplay.lifecycleConstructorConfigEqual(rig.run.owner.config_v1, requested));
    try t.expect(std.meta.eql(rig.run.owner.config_v1.layer_gain, rig.run.owner.layer_config.?.value));
    try t.expect(std.meta.eql(rig.run.owner.config_v1.crossfade, rig.run.owner.crossfade_config.?.value));
    try t.expect(rig.run.bank == null and rig.run.owner.owned_streaming == null and rig.run.owner.generation == null);
    try t.expect(rig.rig.worker == null and rig.rig.gate_worker == null and rig.run.owner.worker_thread == null);
    try t.expectEqual(@as(usize, 0), provider.counts.open_attempts);
    try t.expectEqual(@as(usize, 0), provider.counts.live);
    try t.expect(measured.alloc_index != 0 and measured.allocated_bytes > 0);
    const final_allocation = measured.alloc_index - 1;
    rig.finish() catch @panic("constructor explicit teardown retained actual custody");
    alive = false;
    try t.expectEqual(measured.allocated_bytes, measured.freed_bytes);

    // Both the first and the last actual native owner allocation are failed.
    // Carrier/provider setup has already happened; the caller still owns the
    // unopened provider on either error. This is not a complete OOM matrix.
    const fresh_provider = try source_provider.Provider.create(a, bytes, .{});
    defer fresh_provider.destroy() catch @panic("failed constructor provider retained custody");
    for ([_]usize{ 0, final_allocation }) |failure_index| {
        var failed = t.FailingAllocator.init(a, .{ .fail_index = failure_index });
        try t.expectError(error.OutOfMemory, unstartedControlledAuthoringRig(fresh_provider, failed.allocator()));
        try t.expect(failed.has_induced_failure);
        try t.expectEqual(failed.allocated_bytes, failed.freed_bytes);
        try t.expectEqual(@as(usize, 0), fresh_provider.counts.open_attempts);
        try t.expectEqual(@as(usize, 0), fresh_provider.counts.live);
    }
}

// First R7 source/codec integration gate. This holds real DeviceQuiescence
// throughout and dispatches no playback. It consumes the exact joined adapter
// used by the forthcoming lifecycle branch. There is no persisted v2 operation
// grammar or record/fresh claim in this small component qualification.
const ControlledLifecyclePrelude = struct {
    const Self = @This();
    const C = @import("controlled_packet.zig");
    const N = @import("controlled_native_lane.zig");
    const CA = @import("controlled_comparison_adapter.zig");
    const V = C.values;
    const L = V.Lifecycle;
    const order = f.rt.capture_order;
    const Driver = f.FinalizationDriver;
    const Binding = f.music.MusicRuntime.FinalizationTests;
    const stream = f.rt.streaming.stream;
    const lane_capacity = C.max_points_per_operation + 2;
    rig: *AuthoringRig = undefined,
    token: f.runtime.audio.RuntimeRenderer.DeviceQuiescence = undefined,
    control_lane: order.Storage(lane_capacity) = .{},
    render_lane: order.Storage(lane_capacity) = .{},
    worker_lane: order.Storage(lane_capacity) = .{},
    lane_states: [3]N.LaneState = @splat(.{}),
    clock: Binding.JoinedClock = .{},
    main: u64 = 0,
    current_role: ?order.Role = null,
    failure: ?anyerror = null,
    failure_location: ?std.builtin.SourceLocation = null,
    failure_main: u64 = 0,
    failure_role: ?order.Role = null,
    failure_owner_alive: bool = false,
    failure_phase: ?Binding.Session.Phase = null,
    failure_bootstrap: ?f.music.MusicRuntime.BootstrapTests.Session.Stage = null,
    failure_reported: bool = false,
    ticket: ?f.music.MusicLoadTicketV1 = null,
    operation_bytes: [C.block_capacity]u8 = undefined,
    used: usize = 0,
    peak_bytes: usize = 0,
    peak_records: usize = 0,
    mapped_calls: usize = 0,
    native_records: usize = 0,
    checkpoint_calls: usize = 0,
    acceptance_calls: usize = 0,
    acceptance_bytes: usize = 0,
    initial_cleanup_ticks: usize = 0,
    in_initial_cleanup_tick: bool = false,
    end_calls: usize = 0,
    prepare_calls: usize = 0,
    empty_calls: usize = 0,
    native_clock_calls: usize = 0,
    cleaned: bool = false,

    fn driver(self: *Self) *Driver {
        return &self.rig.rig.gate_worker.?;
    }
    fn roles(self: *Self) order.Roles {
        return .{ .control = &self.control_lane.collector, .render = &self.render_lane.collector, .worker = &self.worker_lane.collector };
    }
    fn fail(self: *Self, err: anyerror, comptime location: std.builtin.SourceLocation) void {
        if (self.failure != null) return;
        // Copy only pinned Driver/Session state at the first real failure. No
        // printing, owner getter, allocation or altered return in a callback.
        self.failure = err;
        self.failure_location = location;
        self.failure_main = self.main;
        self.failure_role = self.current_role;
        const d = self.driver();
        self.failure_owner_alive = d.owner_alive;
        self.failure_phase = d.session.phase.load(.acquire);
        self.failure_bootstrap = d.bootstrap.stage;
    }
    fn check(self: *Self) !void {
        if (self.failure) |err| {
            if (!self.failure_reported) {
                self.failure_reported = true;
                const location = self.failure_location.?;
                // Host-only, possibly after owner/Host/provider release. Every
                // value below is the copied first-failure receipt, not a read
                // through any already-freed native pointer.
                std.debug.print("controlled-prelude-first-failure: error={s} main={d} role={s} owner_alive={any} phase={s} bootstrap={s} at={s}:{d} function={s}\n", .{
                    @errorName(err),          self.failure_main,              if (self.failure_role) |role| @tagName(role) else "none",
                    self.failure_owner_alive, @tagName(self.failure_phase.?), @tagName(self.failure_bootstrap.?),
                    location.file,            location.line,                  location.fn_name,
                });
            }
            return err;
        }
    }
    fn hooks(self: *Self) Binding.Hooks {
        return .{
            .checkpoint = .{ .context = self, .call = checkpoint },
            .acceptance = .{ .context = self, .call = acceptance },
            .worker_clock = .{ .context = self, .observe = observedClock, .joined = &self.clock },
            .control_readiness = .{ .context = self, .checkpoint = readiness },
        };
    }
    fn checkpoint(raw: *anyopaque, _: stream.OfflineCheckpoint) void {
        const self: *Self = @ptrCast(@alignCast(raw));
        self.checkpoint_calls += 1;
        if (self.current_role == null) self.fail(error.PreludeUnmappedCheckpoint, @src());
    }
    fn acceptance(raw: *anyopaque, stage: stream.AcceptanceStage, index: usize) void {
        const self: *Self = @ptrCast(@alignCast(raw));
        const d = self.driver();
        const mapping = d.active_control orelse return self.fail(error.PreludeUnmappedAcceptance, @src());
        // The native Service hook is shared by ordinary acceptance/visibility
        // and Live acceptance. This prelude reaches it only in the two genuine
        // initial shutdown ticks while its original startup token is retained.
        if (!self.in_initial_cleanup_tick or self.current_role != .control or
            mapping.driver != d or mapping.session != &d.session or mapping.role != .control or mapping.main != self.main or
            d.active_control_call != .ordinary or !d.owner_alive or
            !self.rig.run.owner.shutdown_requested.load(.acquire) or self.rig.run.owner.live_chronology_frontier != null)
            return self.fail(error.PreludeAcceptanceBoundary, @src());
        var bytes: [C.codec.maxSize(CA.Hook)]u8 = undefined;
        const encoded = CA.encode(.acceptance_hook, .{ .kind = "acceptance_hook", .stage = stage, .index = index }, &bytes) catch |err|
            return self.fail(err, @src());
        CA.validate(.acceptance_hook, encoded) catch |err| return self.fail(err, @src());
        self.retain(encoded) catch |err| return self.fail(err, @src());
        self.acceptance_calls += 1;
        self.acceptance_bytes += encoded.len;
    }
    fn readiness(raw: *anyopaque, _: f.rt.CausalReplayPoint) void {
        const self: *Self = @ptrCast(@alignCast(raw));
        self.fail(error.PreludeUnexpectedReadiness, @src());
    }
    fn observedClock(raw: *anyopaque, _: stream.WorkerClockStage, _: u64, _: stream.OfflineClockSample) void {
        const self: *Self = @ptrCast(@alignCast(raw));
        self.native_clock_calls += 1;
        if (self.current_role != .worker or self.clock.source != .capture_native) self.fail(error.PreludeClockSource, @src());
    }
    fn ended(raw: *anyopaque, _: anyerror!bool) void {
        const self: *Self = @ptrCast(@alignCast(raw));
        self.end_calls += 1;
        const d = self.driver();
        const mapping = d.workerMapping() orelse return self.fail(error.PreludeMissingWorkerMapping, @src());
        if (mapping.driver != d or mapping.session != &d.session or mapping.role != .worker or mapping.main != self.main or
            self.current_role != .worker or !d.bootstrap.worker_active or
            d.begin_attempts.load(.acquire) != d.end_attempts.load(.acquire) + 1)
            self.fail(error.PreludeWorkerBoundary, @src());
        // Callback storage and the exact table remain borrowed through every
        // actual close/result/end and final ACK. Never detach on recorder loss.
        if (d.bootstrap.service) |service| {
            if (!std.meta.eql(service.test_checkpoint_hook, @as(?stream.TestCheckpointHook, self.hooks().checkpoint)) or
                !std.meta.eql(service.test_acceptance_hook, @as(?stream.AcceptanceHook, self.hooks().acceptance)) or
                !std.meta.eql(service.test_worker_clock_hook, @as(?stream.TestWorkerClockHook, self.hooks().worker_clock)))
                self.fail(error.PreludeBorrowChanged, @src());
        }
        if (!std.meta.eql(self.rig.run.control.test_live_readiness_checkpoint_hook, @as(?f.rt.CausalReplayHooks, self.hooks().control_readiness)))
            self.fail(error.PreludeBorrowChanged, @src());
    }
    fn create(bytes: []const u8, fault: source_provider.Fault, start_worker: bool) !*Self {
        const self = try a.create(Self);
        errdefer a.destroy(self);
        self.* = .{};
        try self.control_lane.initInPlace(.control);
        try self.render_lane.initInPlace(.render);
        try self.worker_lane.initInPlace(.worker);
        try self.clock.init(self, null);
        const provider = try source_provider.Provider.create(a, bytes, fault);
        var provider_owned = true;
        errdefer if (provider_owned) provider.destroy() catch @panic("prelude provider retained custody");
        self.rig = try unstartedControlledAuthoringRig(provider, a);
        provider_owned = false;
        var ordinary = true;
        errdefer if (ordinary) self.rig.finish() catch @panic("unregistered prelude retained custody");
        self.token = try self.rig.run.renderer.acquireDeviceQuiescence();
        // No native role span exists before successful pristine registration.
        self.rig.rig.gate_worker = .{};
        self.driver().initJoinedHooks(self.rig.run.owner, self.roles(), bytes, provider.provider(), self.token, .{ .context = self, .emit = ended }, self.hooks()) catch @panic("prelude registration retained pinned custody");
        ordinary = false;
        if (start_worker) self.driver().start() catch |err| {
            // Registration already owns a real native owner. A genuine spawn
            // error uses its no-thread empty destruction/stop receipt before
            // returning that original error; the self errdefer runs last.
            self.cleanup() catch @panic("failed prelude spawn retained registered custody");
            return err;
        };
        return self;
    }
    fn next(self: *Self, role: ?order.Role) u64 {
        self.main = std.math.add(u64, self.main, 1) catch @panic("prelude fixed recipe exhausted main identity");
        if (self.main > C.max_calls) @panic("prelude fixed recipe exceeded call budget");
        self.current_role = role;
        self.used = 0;
        return self.main;
    }
    fn retain(self: *Self, bytes: []const u8) !void {
        if (bytes.len > self.operation_bytes.len - self.used) return error.PreludeOperationBudget;
        @memcpy(self.operation_bytes[self.used..][0..bytes.len], bytes);
        self.used += bytes.len;
        self.peak_bytes = @max(self.peak_bytes, self.used);
    }
    fn value(self: *Self, actual: anytype) void {
        var bytes: [512]u8 = undefined;
        const T = @TypeOf(actual);
        const milestone_value = T == V.BankRef or T == C.Bootstrap;
        const length = if (comptime milestone_value) blk: {
            var enc: C.codec.Encoder = .{ .bytes = &bytes };
            enc.put(actual) catch |err| return self.fail(err, @src());
            break :blk enc.offset;
        } else V.encode(&bytes, actual) catch |err| return self.fail(err, @src());
        const decoded = if (comptime milestone_value) blk: {
            var dec: C.codec.Decoder = .{ .bytes = bytes[0..length] };
            const result = dec.get(T) catch |err| return self.fail(err, @src());
            dec.finish() catch |err| return self.fail(err, @src());
            break :blk result;
        } else V.decode(T, bytes[0..length]) catch |err| return self.fail(err, @src());
        if (!std.meta.eql(actual, decoded)) return self.fail(error.PreludeValueRoundTrip, @src());
        self.retain(bytes[0..length]) catch |err| self.fail(err, @src());
    }
    fn chunk(self: *Self, mapping: N.Mapping, records: []const order.Record, operation: *N.Operation) !void {
        var bytes: [N.max_payload]u8 = undefined;
        const encoded = try N.encode(mapping, records, &bytes);
        const decoded = try N.decode(encoded);
        try operation.accept(&decoded);
        try self.retain(encoded);
    }
    fn drain(self: *Self, mapping: Driver.Mapping, failed: bool) void {
        const d = self.driver();
        if (mapping.driver != d or mapping.session != &d.session or mapping.main != self.main or self.current_role != mapping.role)
            self.fail(error.PreludeMappingIdentity, @src());
        const lane = self.roles().get(mapping.role);
        const role = N.roleFromNative(mapping.role);
        const index = @intFromEnum(role); // wire C/W/R; no native ordinal cast
        const wire: N.Mapping = .{ .role = role, .main = mapping.main, .call = self.main, .native_operation = mapping.role_operation };
        var operation = N.Operation.init(wire, self.lane_states[index]) catch |err| {
            self.fail(err, @src());
            while (lane.pop() != null) {}
            self.current_role = null;
            return;
        };
        var records: [N.max_records]order.Record = undefined;
        var count: usize = 0;
        var total: usize = 0;
        while (lane.pop()) |record| {
            records[count] = record;
            count += 1;
            total += 1;
            if (count == records.len) {
                self.chunk(wire, &records, &operation) catch |err| self.fail(err, @src());
                count = 0;
            }
        }
        if (count != 0) self.chunk(wire, records[0..count], &operation) catch |err| self.fail(err, @src());
        const state = operation.finish() catch |err| {
            self.fail(err, @src());
            self.current_role = null;
            return;
        };
        if (operation.result_code.? != @intFromBool(failed) or total > lane_capacity or lane.incomplete() or d.mapping_incomplete)
            self.fail(error.PreludeIncompleteLane, @src());
        self.lane_states[index] = state;
        self.peak_records = @max(self.peak_records, total);
        self.native_records += total;
        self.mapped_calls += 1;
        self.current_role = null;
    }
    fn control(self: *Self, finalization: bool) !Driver.Mapping {
        return self.driver().beginControl(self.next(.control), if (finalization) .finalization else .ordinary);
    }
    fn endControl(self: *Self, mapping: Driver.Mapping, failed: bool) void {
        // Always the real end attempt, independently of output encoder health.
        self.driver().endControl(mapping, failed) catch @panic("prelude Control end retained custody");
        self.drain(mapping, failed);
    }
    fn worker(self: *Self) !bool {
        const result = self.driver().oneMapped(self.next(.worker));
        const mapping = self.driver().workerMapping() orelse @panic("prelude actual Worker mapping missing");
        const worked = result catch |err| {
            self.drain(mapping, true);
            return err;
        };
        self.value(worked);
        self.drain(mapping, false);
        return worked;
    }
    fn poll(self: *Self) !f.music.MusicLoadStatusV1 {
        const mapping = try self.control(false);
        const result = self.rig.run.owner.pollLoad(self.ticket.?) catch |err| {
            self.endControl(mapping, true);
            return err;
        };
        if (result == .ready) self.rig.run.bank = result.ready.bank;
        self.value(L.LoadStatus.fromPublic(result));
        self.endControl(mapping, false);
        return result;
    }
    fn acknowledge(self: *Self) !void {
        const mapping = try self.control(false);
        self.rig.run.owner.acknowledgeLoad(self.ticket.?) catch |err| {
            self.endControl(mapping, true);
            return err;
        };
        self.ticket = null; // actual ownership transition before comparison
        self.endControl(mapping, false);
    }
    fn load(self: *Self, bytes: []const u8) !bool {
        const mapping = try self.control(false);
        const ticket = self.rig.run.owner.loadBankWithSources(bytes, self.rig.provider.provider()) catch |err| {
            self.endControl(mapping, true);
            return err;
        };
        self.ticket = ticket;
        self.value(L.LoadTicket.fromPublic(ticket));
        self.endControl(mapping, false);
        for (0..128) |_| {
            _ = try self.worker();
            const result = try self.poll();
            if (result == .pending) continue;
            try self.acknowledge();
            if (result == .ready) {
                // Genuine result milestone. No recorded allocation or frontier
                // is assigned to this newly constructed owner.
                _ = self.next(null);
                self.value(V.BankRef.fromPublic(result.ready.bank));
                self.value(ControlledReplay.bootstrap(self.rig));
                if (self.driver().bootstrap.stage != .published or self.driver().bootstrap.service != self.rig.run.owner.owned_streaming)
                    self.fail(error.PreludeTransferIdentity, @src());
            }
            return result == .ready;
        }
        return error.PreludeLoadBudget;
    }
    fn observeBoundary(self: *Self) void {
        const d = self.driver();
        const boundary = d.last_boundary orelse return self.fail(error.PreludeMissingBoundary, @src());
        if (boundary.owner_alive != d.owner_alive or boundary.phase != d.session.phase.load(.acquire) or
            boundary.capability_issued != (d.session.capability != null) or !std.meta.eql(boundary.report, d.session.actual_report))
            self.fail(error.PreludeBoundaryIdentity, @src());
        if (d.owner_alive) {
            // This is a genuine still-live boundary read, including the
            // DrainPending path; a result code never substitutes for it.
            if (boundary.control_torn_down == null or boundary.control_torn_down.? != self.rig.run.owner.control_torn_down)
                self.fail(error.PreludeBoundaryIdentity, @src());
        } else if (boundary.control_torn_down != null or boundary.report == null) {
            self.fail(error.PreludeBoundaryIdentity, @src());
        }
        if (boundary.report) |report| self.value(L.ShutdownReport.fromPublic(report));
    }
    fn cleanup(self: *Self) !void {
        if (self.cleaned) return error.InvalidState;
        const d = self.driver();
        if (d.owner_alive) {
            if (!self.rig.run.owner.shutdown_requested.load(.acquire)) {
                const mapping = try self.control(false);
                self.rig.run.owner.shutdown() catch |err| {
                    self.endControl(mapping, true);
                    return err;
                };
                self.endControl(mapping, false);
                for (0..2) |_| {
                    const tick = try self.control(false);
                    // No Live frontier was created in this prelude. This is
                    // the existing ordinary initial cleanup, not R7's pending
                    // chronology cleanup entry after actual playback.
                    {
                        self.in_initial_cleanup_tick = true;
                        defer self.in_initial_cleanup_tick = false;
                        self.initial_cleanup_ticks += 1;
                        _ = self.rig.run.owner.controlTickV1(f.rt.max_control_drain) catch |err| {
                            self.endControl(tick, true);
                            return err;
                        };
                    }
                    self.endControl(tick, false);
                }
            }
            if (self.ticket != null) {
                for (0..f.resource_count + 4) |_| {
                    if ((try self.poll()) != .pending) {
                        try self.acknowledge();
                        break;
                    }
                    _ = try self.worker();
                }
                if (self.ticket != null) return error.PreludeRollbackBudget;
            }
            for (0..f.resource_count + 4) |_| {
                if (d.current_park != null) return error.PreludeUnexpectedPark;
                if (d.thread != null) {
                    _ = self.next(null);
                    _ = try d.park(); // explicit actual call; none if never started
                }
                const mapping = try self.control(true);
                if (d.bootstrap.published_generation != null) {
                    self.prepare_calls += 1;
                    const outcome = d.prepareObserved(self.token) catch |err| {
                        self.observeBoundary();
                        self.endControl(mapping, true);
                        if (err != error.DrainPending or d.thread == null) return err;
                        _ = self.next(null);
                        try d.resumePending();
                        _ = try self.worker();
                        continue;
                    };
                    self.observeBoundary();
                    self.endControl(mapping, false);
                    if (outcome != .ready_for_final_free) return error.PreludeUnexpectedFree;
                    const final = try self.control(true);
                    const report = d.finalizeObserved(outcome.ready_for_final_free) catch |err| {
                        self.observeBoundary();
                        self.endControl(final, true);
                        return err;
                    };
                    self.value(L.ShutdownReport.fromPublic(report));
                    self.observeBoundary();
                    self.endControl(final, false); // post-free, pinned collectors only
                } else {
                    self.empty_calls += 1;
                    const report = d.destroyEmptyObserved(self.token) catch |err| {
                        self.observeBoundary();
                        self.endControl(mapping, true);
                        if (err != error.DrainPending or d.thread == null) return err;
                        _ = self.next(null);
                        try d.resumePending();
                        _ = try self.worker();
                        continue;
                    };
                    self.value(L.ShutdownReport.fromPublic(report));
                    self.observeBoundary();
                    self.endControl(mapping, false);
                }
                break;
            }
        }
        if (d.owner_alive) return error.PreludeFinalizationBudget;
        // Everything from here uses retained Driver/Host storage only.
        _ = self.next(null);
        if (d.session.phase.load(.acquire) == .destroyed_empty) try d.stopAndJoinEmpty() else try d.joinAfterDestroyed();
        _ = self.next(null);
        try self.rig.run.renderer.releaseDeviceQuiescence(self.token);
        if (!d.joined or self.rig.provider.counts.live != 0 or self.rig.provider.counts.opened != self.rig.provider.counts.closed or
            d.begin_attempts.load(.acquire) != d.end_attempts.load(.acquire) or self.end_calls != d.end_attempts.load(.acquire))
            self.fail(error.PreludeFinalReceipts, @src());
        inline for (.{ order.Role.control, order.Role.render, order.Role.worker }) |role| {
            const lane = self.roles().get(role);
            if (lane.pop() != null or lane.incomplete()) self.fail(error.PreludeResidualLane, @src());
        }
        _ = self.next(null);
        a.destroy(self.rig.run.renderer);
        a.destroy(self.rig.run.control);
        a.destroy(self.rig.run);
        a.destroy(self.rig.rig);
        _ = self.next(null);
        self.rig.provider.destroy() catch @panic("prelude provider retained real token");
        a.destroy(self.rig);
        self.cleaned = true;
    }
    fn finish(self: *Self) void {
        if (!self.cleaned) self.cleanup() catch @panic("prelude cleanup retained exact joined custody");
        a.destroy(self);
    }
};

test "controlled prelude encodes actual mapped load and exact joined cleanup lanes" {
    const bytes = try buildStreamBank();
    defer a.free(bytes);
    const Case = enum { successful_load, failed_second_open, never_started };
    for ([_]Case{ .successful_load, .failed_second_open, .never_started }) |case| {
        const prelude = try ControlledLifecyclePrelude.create(bytes, .{ .fail_open_call = if (case == .failed_second_open) 2 else null }, case != .never_started);
        defer prelude.finish();
        if (case != .never_started) {
            try t.expectEqual(case == .successful_load, try prelude.load(bytes));
            try prelude.check();
            try t.expect(prelude.checkpoint_calls != 0 and prelude.native_records > prelude.mapped_calls * 2);
        }
        prelude.cleanup() catch @panic("prelude explicit cleanup retained exact joined custody");
        try prelude.check();
        try t.expect(prelude.cleaned and prelude.mapped_calls != 0);
        try t.expectEqual(case != .successful_load, prelude.empty_calls != 0);
        try t.expectEqual(case == .successful_load, prelude.prepare_calls != 0);
        if (case == .never_started) try t.expectEqual(@as(usize, 0), prelude.end_calls);
        try t.expectEqual(@as(usize, 2), prelude.initial_cleanup_ticks);
        try t.expect(!prelude.in_initial_cleanup_tick);
        try t.expectEqual(prelude.acceptance_calls * ControlledLifecyclePrelude.C.codec.maxSize(ControlledLifecyclePrelude.CA.Hook), prelude.acceptance_bytes);
        if (case == .successful_load) try t.expect(prelude.acceptance_calls != 0);
        try t.expect(prelude.peak_bytes <= ControlledLifecyclePrelude.C.block_capacity and prelude.peak_records <= ControlledLifecyclePrelude.lane_capacity);
        std.debug.print("controlled-prelude case={s} calls={d} native_records={d} peak_records={d} peak_bytes={d} fixed_storage={d} ordinary_acceptance={d} acceptance_bytes={d} initial_ticks={d}\n", .{
            @tagName(case), prelude.main, prelude.native_records, prelude.peak_records, prelude.peak_bytes, @sizeOf(ControlledLifecyclePrelude), prelude.acceptance_calls, prelude.acceptance_bytes, prelude.initial_cleanup_ticks,
        });
    }
}

// One explicitly selected private test, invoked twice by the lifecycle runner.
// Recording returns and the runner waits for process exit before fresh replay.
// No production CLI, implicit scope detection, or independent-host claim.
test "private lifecycle files use explicit record-only or replay-only process branch" {
    const mode = std.process.Environ.getPosix(t.environ, "SME_CONTROLLED_LIFECYCLE_PROCESS_MODE") orelse return error.SkipZigTest;
    const output = std.process.Environ.getPosix(t.environ, "SME_CONTROLLED_LIFECYCLE_PROCESS_OUTPUT") orelse return error.ProcessOutputRequired;
    if (!std.fs.path.isAbsolute(output)) return error.ControlledExportAbsoluteRequired;
    if (std.mem.eql(u8, mode, "record")) {
        const cuts = std.process.Environ.getPosix(t.environ, "SME_CONTROLLED_LIFECYCLE_PROCESS_CUTS") orelse return error.ProcessCutsRequired;
        if (!std.mem.eql(u8, cuts, "2")) return error.ProcessLifecycleScope;
        try recordLifecycleProcess(output);
    } else if (std.mem.eql(u8, mode, "replay")) {
        const input = std.process.Environ.getPosix(t.environ, "SME_CONTROLLED_LIFECYCLE_PROCESS_INPUT") orelse return error.ProcessInputRequired;
        try replayLifecycleProcess(input, output);
    } else return error.ProcessModeUnsupported;
}

fn recordLifecycleProcess(output: []const u8) !void {
    const bytes = try buildStreamBank();
    defer a.free(bytes);
    const capture = try a.create(LifecycleReplay);
    defer a.destroy(capture);
    capture.* = .{};
    var control_fixture = try TickCaptureFixture.init();
    defer control_fixture.deinit();
    var directory = t.tmpDir(.{});
    defer directory.cleanup();
    const compact_writer = try directory.dir.createFile(t.io, "compact.bin", .{ .exclusive = true });
    var compact_writer_open = true;
    defer if (compact_writer_open) compact_writer.close(t.io);
    const control_writer = try directory.dir.createFile(t.io, "control.bin", .{ .exclusive = true });
    var control_writer_open = true;
    defer if (control_writer_open) control_writer.close(t.io);
    const comparison_writer = try directory.dir.createFile(t.io, "comparison.bin", .{ .exclusive = true });
    var comparison_writer_open = true;
    defer if (comparison_writer_open) comparison_writer.close(t.io);
    capture.header = .{
        .source_hash = LifecycleReplay.C.hash(bytes),
        .bank = std.mem.zeroes(f.music.MusicBankRefV1),
        .bootstrap = std.mem.zeroes(LifecycleReplay.Bootstrap),
        .max_cuts_per_tick = 2,
    };
    capture.compact_header = try LifecycleReplay.makeLifecycleHeader(bytes, capture.header);
    capture.compact_file = compact_writer;
    capture.control_file = control_writer;
    capture.comparison_file = comparison_writer;
    capture.control_fixture = &control_fixture;
    try capture.initializeLifecycle(bytes);
    errdefer capture.lifecycleAbortCleanup() catch @panic("lifecycle process recording retained actual custody");
    try capture.startCompact();
    try capture.startComparison();
    // Actual Provider/owner creation is recorded here, before any owner exists.
    try capture.lifecycleCaptureRecipe(1, true);
    try capture.requireLifecycleProcessComplete();
    try capture.finishCompact();
    try capture.finishComparison();
    std.debug.print("controlled-lifecycle-cost: operations={d} native_operations={d} native_records={d} compact_bytes={d} control_bytes={d} comparison_bytes={d} bank_bytes={d} pcm_frames={d} inputs={d} schedule={d} fixed_capture_storage={d} control_backing={d} peak_compact_block={d} peak_comparison_block={d} ordinary_ack_lag={} parked_ack_equal={}\n", .{
        capture.operations,                     capture.life.native_operations, capture.life.native_records,
        capture.compact_bytes,                  capture.control_bytes,          capture.comparison_bytes,
        bytes.len,                              capture.pcm_frames,             capture.input_count,
        capture.schedule_count,                 @sizeOf(LifecycleReplay),       control_fixture.records.len * @sizeOf(live_capture.grammar.Record) + control_fixture.arena.len + control_fixture.bytes.len,
        capture.peak_compact_block,             capture.comparison_peak_bytes,  capture.life.ordinary_ack_lag_observed,
        capture.life.parked_ack_equal_observed,
    });
    try compact_writer.sync(t.io);
    try control_writer.sync(t.io);
    try comparison_writer.sync(t.io);
    compact_writer.close(t.io);
    compact_writer_open = false;
    control_writer.close(t.io);
    control_writer_open = false;
    comparison_writer.close(t.io);
    comparison_writer_open = false;
    const compact_reader = try directory.dir.openFile(t.io, "compact.bin", .{ .mode = .read_only });
    defer compact_reader.close(t.io);
    const control_reader = try directory.dir.openFile(t.io, "control.bin", .{ .mode = .read_only });
    defer control_reader.close(t.io);
    const comparison_reader = try directory.dir.openFile(t.io, "comparison.bin", .{ .mode = .read_only });
    defer comparison_reader.close(t.io);
    capture.compact_file = compact_reader;
    capture.control_file = control_reader;
    capture.comparison_file = comparison_reader;
    // Owner destruction, genuine Worker join, token/host/provider release and
    // writer closure all precede the recording-only manifest. No fresh replay.
    try capture.exportProcessRecording(output, bytes);
}

fn replayLifecycleProcess(input: []const u8, output: []const u8) !void {
    const capture = try a.create(LifecycleReplay);
    defer a.destroy(capture);
    capture.* = .{};
    var control_fixture = try TickCaptureFixture.init();
    defer control_fixture.deinit();
    var bundle = try capture.openProcessBundle(input);
    defer bundle.close();
    if (!bundle.manifest.two_cut_mode) return error.ProcessLifecycleScope;
    try LifecycleReplay.requireNoSuccess(bundle.directory);
    var base = try std.Io.Dir.openDirAbsolute(t.io, output, .{ .follow_symlinks = false });
    defer base.close(t.io);
    const child = "lifecycle-two-cut-process-replay";
    try base.createDir(t.io, child, .default_dir);
    var directory = try base.openDir(t.io, child, .{ .follow_symlinks = false });
    defer directory.close(t.io);
    try LifecycleReplay.requireNoSuccess(directory);
    try capture.preflightProcess(&bundle, &control_fixture);
    try capture.processNegatives(&bundle, &control_fixture);
    try LifecycleReplay.requireNoSuccess(directory);
    // Mutants use disposable files. Revalidate retained originals before the
    // successful actual lifecycle replay; never rewrite an original reference.
    try capture.preflightProcess(&bundle, &control_fixture);
    try capture.freshProcess(&bundle);
    try capture.processProof(directory, bundle.manifest);
}

// Regression of actual Driver facts: a returned Worker command does not
// advance the Park watermark, and an ended Bootstrap retains identity only.
test "private lifecycle receipts retain ordinary ACK lag and ended Service address" {
    const L = LifecycleReplay;
    var value = std.mem.zeroInit(L.LifecycleReceipt, .{ .kind = .worker });
    value.main = 1;
    value.kind = .worker;
    value.owner_created = true;
    value.registered = true;
    value.thread_present = true;
    value.native_phase = .registered;
    value.bootstrap_stage = .owner_bound;
    value.worker_begin = 1;
    value.worker_end = 1;
    value.native_operations = 1;
    value.native_records = 2;
    try L.lifecycleValidateReceiptFields(value); // genuine ordinary ACK can be 0
    value.worker_ack_end = 2;
    try t.expectError(error.LifecycleReceiptCanonical, L.lifecycleValidateReceiptFields(value));
    value.worker_ack_end = 1;
    value.native_phase = .destroyed;
    value.bootstrap_stage = .published_ended;
    value.owner_destroyed = true;
    value.thread_present = false;
    value.worker_joined = true;
    value.gate_stopped = true;
    value.source_installs = 1;
    value.source_borrow_ends = 1;
    value.service_address_retained = true;
    try L.lifecycleValidateReceiptFields(value);
    value.service_address_retained = false;
    try t.expectError(error.LifecycleReceiptCanonical, L.lifecycleValidateReceiptFields(value));
}

// Owned zero-length descriptors can have different addresses without changing
// any constructor input. Nonempty bindings and all scalar differences reject.
test "private lifecycle constructor binds owned empty config values" {
    const Config = f.music.MusicRuntimeConfigV1;
    const requested: Config = .{ .kind = .authoring, .control_driver = .integrated, .quantum_frames = 256 };
    var actual = requested;
    var layer: [1]@typeInfo(@FieldType(@FieldType(Config, "layer_gain"), "bindings")).pointer.child = undefined;
    var crossfade: [1]@typeInfo(@FieldType(@FieldType(Config, "crossfade"), "bindings")).pointer.child = undefined;
    actual.layer_gain.bindings = layer[0..0];
    actual.crossfade.bindings = crossfade[0..0];
    const retained = actual;
    try t.expect(!std.meta.eql(actual, requested));
    try t.expect(LifecycleReplay.lifecycleConstructorConfigEqual(actual, requested));
    try t.expect(std.meta.eql(actual, retained));
    actual.layer_gain.bindings = layer[0..1];
    try t.expect(!LifecycleReplay.lifecycleConstructorConfigEqual(actual, requested));
    actual = retained;
    actual.crossfade.bindings = crossfade[0..1];
    try t.expect(!LifecycleReplay.lifecycleConstructorConfigEqual(actual, requested));
    actual = retained;
    actual.seed += 1;
    try t.expect(!LifecycleReplay.lifecycleConstructorConfigEqual(actual, requested));
    actual = retained;
    actual.context += 1;
    try t.expect(!LifecycleReplay.lifecycleConstructorConfigEqual(actual, requested));
    actual = retained;
    actual.layer_gain.parameter_sampling = .observed_control_v1;
    try t.expect(!LifecycleReplay.lifecycleConstructorConfigEqual(actual, requested));
    actual = retained;
    actual.crossfade.version += 1;
    try t.expect(!LifecycleReplay.lifecycleConstructorConfigEqual(actual, requested));
}

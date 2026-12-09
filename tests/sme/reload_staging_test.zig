//! Real production Worker/Control/Render qualification for the internal asset
//! stage. This is not qualification of reload activation or rollback.
const std = @import("std");
const f = @import("sme-runtime-v1-fixture");
const music = f.music;
const a = std.testing.allocator;
const stage = music.MusicRuntime.ReloadTesting;

fn replacement() ![]u8 {
    const source = try std.mem.replaceOwned(u8, a, f.source.source, "generation=26", "generation=27");
    defer a.free(source);
    return f.source.buildSource(a, source);
}
fn expectActiveUnchanged(before: music.MusicRuntimeStatusV1, after: music.MusicRuntimeStatusV1) !void {
    try std.testing.expectEqual(before.bank, after.bank);
    try std.testing.expectEqualSlices(u8, &before.bank_content_hash, &after.bank_content_hash);
    try std.testing.expectEqual(before.committed_state, after.committed_state);
    try std.testing.expectEqual(before.committed_segment, after.committed_segment);
    try std.testing.expectEqual(before.transport_epoch, after.transport_epoch);
    try std.testing.expectEqual(before.state, after.state);
}

test "R16-stage copies input and retains the exact source before Worker preparation" {
    const run = try f.Run.create(.{});
    defer run.finish() catch unreachable;
    try run.load();
    const bytes = try replacement();
    defer a.free(bytes);
    const before = try run.owner.snapshotV1();
    const memory = try run.owner.memoryUsageV1();
    const ticket = try stage.begin(run.owner, run.bank.?, bytes);
    @memset(bytes, 0); // Caller input no longer participates in real decoding.
    try std.testing.expectEqual(.pending, try stage.poll(run.owner, ticket));
    const queued = try stage.diagnostics(run.owner);
    try std.testing.expectEqual(@as(u32, 1), queued.source_preparation_leases);
    try std.testing.expectEqual(@as(u64, bytes.len), queued.input_bytes);
    try std.testing.expectEqual(@as(u32, 1), (try run.owner.drainStatusV1()).load_transactions);
    try std.testing.expectEqual(memory.compiled_input_bytes + bytes.len, (try run.owner.memoryUsageV1()).compiled_input_bytes);
    try std.testing.expect(try run.owner.workerOneV1());
    const prepared = try stage.poll(run.owner, ticket);
    try std.testing.expect(prepared == .assets_prepared);
    try std.testing.expectEqual(@as(u64, 27), prepared.assets_prepared.authored_generation);
    try std.testing.expect(prepared.assets_prepared.source_build_id != prepared.assets_prepared.target_build_id);
    try expectActiveUnchanged(before, try run.owner.snapshotV1());
    const held = try stage.diagnostics(run.owner);
    try std.testing.expect(held.candidate_owned);
    try std.testing.expectEqual(@as(u64, 0), held.input_bytes);
    const both = try run.owner.memoryUsageV1();
    try std.testing.expectEqual(memory.resident_pcm_bytes * 2, both.resident_pcm_bytes);
    try std.testing.expectEqual(memory.bank_metadata_bytes * 2, both.bank_metadata_bytes);
    try std.testing.expectEqual(memory.control_state_bytes, both.control_state_bytes);
    try std.testing.expectEqual(.requested, (try stage.abort(run.owner, ticket)).aborted);
    try std.testing.expectEqual(memory, try run.owner.memoryUsageV1());
}

test "R16-stage memory ledger conservatively marks queued initial and reload preparation" {
    const run = try f.Run.create(.{});
    defer run.finish() catch unreachable;
    const bytes = try f.source.build(a);
    defer a.free(bytes);
    try std.testing.expect(!(try run.owner.memoryUsageV1()).worker_allocations_unobserved);
    const load = try run.owner.loadBank(bytes);
    // No Worker has run: this proves conservative queued-state semantics, not a
    // forced or reproduced concurrent sampling interleaving.
    try std.testing.expect((try run.owner.memoryUsageV1()).worker_allocations_unobserved);
    try std.testing.expectEqual(@as(u64, bytes.len), (try run.owner.memoryUsageV1()).compiled_input_bytes);
    try std.testing.expect(try run.owner.workerOneV1());
    // Acquire-completed makes the immutable candidate safe to account directly.
    try std.testing.expect(!(try run.owner.memoryUsageV1()).worker_allocations_unobserved);
    run.bank = (try run.owner.pollLoad(load)).ready.bank;
    try run.owner.acknowledgeLoad(load);
    const ticket = try stage.begin(run.owner, run.bank.?, bytes);
    try std.testing.expect((try run.owner.memoryUsageV1()).worker_allocations_unobserved);
    try std.testing.expect(try run.owner.workerOneV1());
    try std.testing.expect(!(try run.owner.memoryUsageV1()).worker_allocations_unobserved);
    try std.testing.expectEqual(.unchanged, try stage.poll(run.owner, ticket));
    try std.testing.expect(!(try run.owner.memoryUsageV1()).worker_allocations_unobserved);
}

test "R16-stage one slot retains one terminal until explicit acknowledgement" {
    const run = try f.Run.create(.{});
    defer run.finish() catch unreachable;
    try run.load();
    const bytes = try replacement();
    defer a.free(bytes);
    const first = try stage.begin(run.owner, run.bank.?, bytes);
    try std.testing.expectError(error.LoadPending, stage.begin(run.owner, run.bank.?, bytes));
    try std.testing.expectError(error.DrainPending, stage.acknowledge(run.owner, first));
    _ = try stage.abort(run.owner, first);
    const terminal = try stage.poll(run.owner, first);
    try std.testing.expectEqual(terminal, try stage.abort(run.owner, first));
    try std.testing.expectEqual(terminal, try stage.poll(run.owner, first));
    try std.testing.expectError(error.LoadPending, stage.begin(run.owner, run.bank.?, bytes));
    try stage.acknowledge(run.owner, first);
    try std.testing.expectError(error.InvalidHandle, stage.poll(run.owner, first));
    const second = try stage.begin(run.owner, run.bank.?, bytes);
    try std.testing.expect(second.sequence > first.sequence);
    try std.testing.expectError(error.InvalidHandle, stage.abort(run.owner, first));
    try std.testing.expectEqual(@as(u32, 1), (try stage.diagnostics(run.owner)).source_preparation_leases);
    _ = try stage.abort(run.owner, second);
}

test "R16-stage source context incarnation generation and ticket identity are exact" {
    const run = try f.Run.create(.{});
    defer run.finish() catch unreachable;
    try std.testing.expectError(error.StaleAssetGeneration, stage.begin(run.owner, .{ .context = 1, .handle = .{ .index = 0, .generation = 1 }, .asset_generation = 26 }, "input"));
    try run.load();
    var source = run.bank.?;
    source.context += 1;
    try std.testing.expectError(error.WrongContext, stage.begin(run.owner, source, "input"));
    source = run.bank.?;
    source.handle.generation += 1;
    try std.testing.expectError(error.StaleAssetGeneration, stage.begin(run.owner, source, "input"));
    source = run.bank.?;
    source.asset_generation += 1;
    try std.testing.expectError(error.StaleAssetGeneration, stage.begin(run.owner, source, "input"));
    try std.testing.expectError(error.ResourceLimitExceeded, stage.begin(run.owner, run.bank.?, ""));
    const ticket = try stage.begin(run.owner, run.bank.?, "input");
    var bad = ticket;
    bad.source.context += 1;
    try std.testing.expectError(error.WrongContext, stage.abort(run.owner, bad));
    bad = ticket;
    bad.source.asset_generation += 1;
    try std.testing.expectError(error.InvalidHandle, stage.poll(run.owner, bad));
    bad = ticket;
    bad.source.handle.generation += 1;
    try std.testing.expectError(error.InvalidHandle, stage.acknowledge(run.owner, bad));
    _ = try stage.abort(run.owner, ticket);
}

test "R16-stage queued abort reclaims copied bytes and source without Worker" {
    const run = try f.Run.create(.{});
    defer run.finish() catch unreachable;
    try run.load();
    const before = try run.owner.memoryUsageV1();
    const ticket = try stage.begin(run.owner, run.bank.?, "never decoded");
    try std.testing.expectEqual(.requested, (try stage.abort(run.owner, ticket)).aborted);
    try std.testing.expect(!(try run.owner.workerOneV1()));
    const released = try stage.diagnostics(run.owner);
    try std.testing.expectEqual(@as(u32, 0), released.source_preparation_leases);
    try std.testing.expectEqual(@as(u64, 0), released.input_bytes);
    try std.testing.expect(!released.candidate_owned);
    try std.testing.expectEqual(before, try run.owner.memoryUsageV1());
    try std.testing.expectEqual(@as(u32, 0), (try run.owner.drainStatusV1()).load_transactions);
}

test "R16-stage corrupt candidate produces retained failure without changing active state" {
    const run = try f.Run.create(.{});
    defer run.finish() catch unreachable;
    try run.load();
    const before = try run.owner.snapshotV1();
    const memory = try run.owner.memoryUsageV1();
    const ticket = try stage.begin(run.owner, run.bank.?, "not a compiled bank");
    try std.testing.expect(try run.owner.workerOneV1());
    const failed = try stage.poll(run.owner, ticket);
    try std.testing.expectEqual(.invalid_bank, failed.failed);
    try std.testing.expectEqual(failed, try stage.abort(run.owner, ticket));
    try expectActiveUnchanged(before, try run.owner.snapshotV1());
    try std.testing.expectEqual(memory, try run.owner.memoryUsageV1());
    try std.testing.expectEqual(@as(u32, 0), (try stage.diagnostics(run.owner)).source_preparation_leases);
}

test "R16-stage same content returns unchanged without identity or epoch churn" {
    const run = try f.Run.create(.{});
    defer run.finish() catch unreachable;
    try run.load();
    const bytes = try f.source.build(a);
    defer a.free(bytes);
    const before = try run.owner.snapshotV1();
    const memory = try run.owner.memoryUsageV1();
    const ticket = try stage.begin(run.owner, run.bank.?, bytes);
    try std.testing.expect(try run.owner.workerOneV1());
    try std.testing.expectEqual(.unchanged, try stage.poll(run.owner, ticket));
    try expectActiveUnchanged(before, try run.owner.snapshotV1());
    try std.testing.expectEqual(memory, try run.owner.memoryUsageV1());
    try std.testing.expectEqual(@as(u32, 0), (try stage.diagnostics(run.owner)).source_preparation_leases);
}

test "R16-stage real Control tick adopts candidate without host polling or activation" {
    const run = try f.Run.create(.{ .control_driver = .integrated });
    defer run.finish() catch unreachable;
    try run.load();
    const bytes = try replacement();
    defer a.free(bytes);
    const before = try run.owner.snapshotV1();
    const ticket = try stage.begin(run.owner, run.bank.?, bytes);
    try std.testing.expect(try run.owner.workerOneV1());
    try run.pump();
    try std.testing.expect((try stage.poll(run.owner, ticket)) == .assets_prepared);
    try std.testing.expectEqual(@as(u32, 1), (try stage.diagnostics(run.owner)).source_preparation_leases);
    try expectActiveUnchanged(before, try run.owner.snapshotV1());
    try std.testing.expectError(error.DrainPending, stage.acknowledge(run.owner, ticket));
    _ = try stage.abort(run.owner, ticket);
}

test "R16-stage held candidate and abort preserve real audible PCM" {
    const run = try f.Run.create(.{});
    defer run.finish() catch unreachable;
    const reference = try f.Run.create(.{});
    defer reference.finish() catch unreachable;
    try run.load();
    try reference.load();
    _ = try run.start();
    _ = try reference.start();
    // Both real start receipts fix the source/render phase used by this oracle.
    for ([_]*f.Run{ run, reference }) |playing| {
        const accepted = (try playing.owner.pollReceiptV1()).?;
        try std.testing.expect(accepted.event == .accepted);
        const terminal = (try playing.owner.pollReceiptV1()).?;
        try std.testing.expect(terminal.event == .terminal);
        try std.testing.expect(terminal.event.terminal == .executed);
        try std.testing.expectEqual(@as(u64, 128), terminal.event.terminal.executed.effective_frame);
        try std.testing.expectEqual(@as(u64, 256), (try playing.owner.snapshotV1()).render_frame);
    }
    const before = try run.owner.snapshotV1();
    const bytes = try replacement();
    defer a.free(bytes);
    const ticket = try stage.begin(run.owner, run.bank.?, bytes);
    try std.testing.expect(try run.owner.workerOneV1());
    try std.testing.expect((try stage.poll(run.owner, ticket)) == .assets_prepared);
    // Calm source pulses occupy [480k,480k+8) and [600k+24,600k+32).
    // Source cursor is 128 after the real start above. [128,384) is authored
    // silence, so the original 256-frame positivity oracle was invalid. These
    // 768-frame windows [128,896) and [896,1664) each include pulses from both
    // stems, respectively while a candidate is held and after its abort.
    for (0..2) |i| {
        const actual = try run.render(768);
        defer a.free(actual);
        const expected = try reference.render(768);
        defer a.free(expected);
        try std.testing.expect(f.peak(actual) > 0.01);
        try std.testing.expectEqualSlices(f32, expected, actual);
        try run.pump();
        try reference.pump();
        if (i == 0) _ = try stage.abort(run.owner, ticket);
    }
    try expectActiveUnchanged(before, try run.owner.snapshotV1());
}

test "R16-stage Pending owns source lease through real terminal collection" {
    const run = try f.Run.create(.{});
    defer run.finish() catch unreachable;
    try run.load();
    _ = try run.owner.start(run.bank.?, f.source.state_calm);
    try run.pump();
    try std.testing.expectEqual(@as(u32, 1), (try stage.diagnostics(run.owner)).pending_plan_leases);
    const ticket = try stage.begin(run.owner, run.bank.?, "cancel before Worker");
    const held = try stage.diagnostics(run.owner);
    try std.testing.expectEqual(@as(u32, 1), held.source_preparation_leases);
    try std.testing.expectEqual(@as(u32, 1), held.pending_plan_leases);
    _ = try stage.abort(run.owner, ticket);
    try std.testing.expectEqual(@as(u32, 1), (try stage.diagnostics(run.owner)).pending_plan_leases);
    const pcm = try run.render(256);
    defer a.free(pcm);
    try std.testing.expect(f.peak(pcm) > 0.01);
    // Render completing a phase is not Control returning the generation lease.
    try std.testing.expectEqual(@as(u32, 1), (try stage.diagnostics(run.owner)).pending_plan_leases);
    try run.pump();
    try std.testing.expectEqual(@as(u32, 0), (try stage.diagnostics(run.owner)).pending_plan_leases);
    try std.testing.expectEqual(.playing, (try run.owner.snapshotV1()).state);
    _ = try run.owner.submitV1(run.bank.?, .pause);
    try run.pump();
    try std.testing.expectEqual(@as(u32, 1), (try stage.diagnostics(run.owner)).pending_plan_leases);
    const paused = try run.render(256);
    a.free(paused);
    try run.pump();
    try std.testing.expectEqual(@as(u32, 0), (try stage.diagnostics(run.owner)).pending_plan_leases);
}

test "R16-stage unload aborts owned candidate before releasing source generation" {
    const run = try f.Run.create(.{});
    defer run.finish() catch unreachable;
    try run.load();
    const bytes = try replacement();
    defer a.free(bytes);
    const ticket = try stage.begin(run.owner, run.bank.?, bytes);
    try std.testing.expect(try run.owner.workerOneV1());
    try std.testing.expect((try stage.poll(run.owner, ticket)) == .assets_prepared);
    try std.testing.expectError(error.DrainPending, run.owner.unloadBank(run.bank.?));
    try std.testing.expectEqual(.unloading, (try stage.poll(run.owner, ticket)).aborted);
    try run.pump();
    try std.testing.expectEqual(.uninitialized, (try run.owner.snapshotV1()).state);
    try std.testing.expectEqual(@as(u64, 0), (try run.owner.memoryUsageV1()).generation_storage_bytes);
    try std.testing.expectEqual(@as(u32, 0), (try run.owner.drainStatusV1()).load_transactions);
    // Terminal remains readable even after its source generation was released.
    try stage.acknowledge(run.owner, ticket);
}

test "R16-stage shutdown aborts queued and held ownership without acknowledgement" {
    for ([_]bool{ false, true }) |prepare| {
        const run = try f.Run.create(.{});
        defer run.finish() catch unreachable;
        try run.load();
        const bytes = try replacement();
        defer a.free(bytes);
        const ticket = try stage.begin(run.owner, run.bank.?, bytes);
        if (prepare) {
            try std.testing.expect(try run.owner.workerOneV1());
            try std.testing.expect((try stage.poll(run.owner, ticket)) == .assets_prepared);
        }
        try run.owner.shutdown();
        try std.testing.expectEqual(.shutdown, (try stage.poll(run.owner, ticket)).aborted);
        try std.testing.expectEqual(@as(u32, 0), (try stage.diagnostics(run.owner)).source_preparation_leases);
        try std.testing.expectEqual(@as(u32, 0), (try run.owner.drainStatusV1()).load_transactions);
        try std.testing.expectError(error.RuntimeStopped, stage.begin(run.owner, run.bank.?, bytes));
    }
}

// The same real Worker thread performs startup and candidate decode. The hook
// only pauses an actual prepared result; it never fabricates a generation.
const Worker = struct {
    owner: *music.MusicRuntime,
    requested: std.atomic.Value(u32) = .init(0),
    completed: std.atomic.Value(u32) = .init(0),
    stop: std.atomic.Value(bool) = .init(false),
    armed: std.atomic.Value(bool) = .init(false),
    entered: std.atomic.Value(bool) = .init(false),
    resume_thread: std.atomic.Value(bool) = .init(false),
    fn hook(raw: *anyopaque, point: music.MusicRuntime.LoadStage) void {
        const self: *@This() = @ptrCast(@alignCast(raw));
        if (point != .prepared or !self.armed.load(.acquire)) return;
        self.entered.store(true, .release);
        while (!self.resume_thread.load(.acquire)) std.atomic.spinLoopHint();
    }
    fn run(self: *@This()) void {
        while (!self.stop.load(.acquire)) {
            const request = self.requested.load(.acquire);
            if (request == self.completed.load(.acquire)) {
                std.atomic.spinLoopHint();
                continue;
            }
            std.debug.assert(self.owner.workerOneV1() catch unreachable);
            self.completed.store(request, .release);
        }
    }
    fn wait(self: *@This(), count: u32) void {
        while (self.completed.load(.acquire) != count) std.atomic.spinLoopHint();
    }
};
fn lateCompletion(shutdown: bool) !void {
    const run = try f.Run.create(.{});
    defer run.finish() catch unreachable;
    var worker: Worker = .{ .owner = run.owner };
    run.owner.test_load_hook = .{ .context = &worker, .call = Worker.hook };
    const thread = try std.Thread.spawn(.{}, Worker.run, .{&worker});
    defer {
        worker.resume_thread.store(true, .release);
        worker.stop.store(true, .release);
        thread.join();
        run.owner.test_load_hook = null;
    }
    const initial = try f.source.build(a);
    defer a.free(initial);
    const load = try run.owner.loadBank(initial);
    worker.requested.store(1, .release);
    worker.wait(1);
    run.bank = (try run.owner.pollLoad(load)).ready.bank;
    try run.owner.acknowledgeLoad(load);
    const before = try run.owner.memoryUsageV1();
    const bytes = try replacement();
    defer a.free(bytes);
    const ticket = try stage.begin(run.owner, run.bank.?, bytes);
    worker.armed.store(true, .release);
    worker.requested.store(2, .release);
    while (!worker.entered.load(.acquire)) std.atomic.spinLoopHint();
    if (shutdown) {
        try run.owner.shutdown();
        try std.testing.expectError(error.DrainPending, run.owner.destroyQuiescent());
    } else try std.testing.expectEqual(.pending, try stage.abort(run.owner, ticket));
    const inflight = try stage.diagnostics(run.owner);
    try std.testing.expect(inflight.worker_preparing);
    try std.testing.expectEqual(@as(u32, 1), inflight.source_preparation_leases);
    try std.testing.expect((try run.owner.memoryUsageV1()).worker_allocations_unobserved);
    try std.testing.expectEqual(@as(u32, 1), (try run.owner.drainStatusV1()).load_transactions);
    worker.resume_thread.store(true, .release);
    worker.wait(2);
    try run.pump();
    const terminal = try stage.poll(run.owner, ticket);
    const expected_reason: @TypeOf(terminal.aborted) = if (shutdown) .shutdown else .requested;
    try std.testing.expectEqual(expected_reason, terminal.aborted);
    try std.testing.expectEqual(terminal, try stage.abort(run.owner, ticket));
    try std.testing.expectEqual(@as(u32, 0), (try stage.diagnostics(run.owner)).source_preparation_leases);
    try std.testing.expectEqual(@as(u32, 0), (try run.owner.drainStatusV1()).load_transactions);
    try std.testing.expectEqual(before, try run.owner.memoryUsageV1());
}

test "R16-stage late real Worker result after abort returns owners exactly once" {
    try lateCompletion(false);
}

test "R16-stage late real Worker result after shutdown keeps destruction pending until collected" {
    try lateCompletion(true);
}

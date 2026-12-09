const std = @import("std");
const f = @import("sme-runtime-v1-fixture");
const audio = @import("bugu_audio");
const music = audio.music;
const a = std.testing.allocator;

test "R14-A copied load owns real compiled bytes and Ready is Control adoption" {
    const run = try f.Run.create(.{ .kind = .offline });
    defer run.finish() catch unreachable;
    const bytes = try f.source.build(a);
    const ticket = try run.owner.loadBank(bytes);
    @memset(bytes, 0);
    a.free(bytes);
    try std.testing.expectEqual(.loading_bank, (try run.owner.snapshotV1()).state);
    const loading_memory = try run.owner.memoryUsageV1();
    try std.testing.expect(loading_memory.compiled_input_bytes > 0);
    try std.testing.expectEqual(@as(u64, 0), loading_memory.resident_pcm_bytes);
    try std.testing.expect(try run.owner.workerOneV1());
    try std.testing.expectEqual(.loading_bank, (try run.owner.snapshotV1()).state);
    const prepared_memory = try run.owner.memoryUsageV1();
    try std.testing.expectEqual(@as(u64, 0), prepared_memory.compiled_input_bytes);
    try std.testing.expect(prepared_memory.resident_pcm_bytes > 0);
    try std.testing.expectEqual(@as(u64, 0), prepared_memory.control_state_bytes);
    const loaded = try run.owner.pollLoad(ticket);
    try std.testing.expect(loaded == .ready);
    run.bank = loaded.ready.bank;
    try std.testing.expectEqual(@as(u64, f.source.generation), loaded.ready.bank.asset_generation);
    try std.testing.expectEqual(@as(u32, 1), loaded.ready.bank.handle.generation);
    const ready_memory = try run.owner.memoryUsageV1();
    try std.testing.expect(ready_memory.control_state_bytes > 0);
    try std.testing.expect(ready_memory.observedRetainedBytes() > ready_memory.owner_storage_bytes);
    try std.testing.expectEqual(.ready, (try run.owner.snapshotV1()).state);
    try std.testing.expectEqual(loaded, try run.owner.pollLoad(ticket));
    try run.owner.acknowledgeLoad(ticket);
    try std.testing.expectError(error.InvalidHandle, run.owner.pollLoad(ticket));
    try std.testing.expectError(error.UnsupportedOperation, run.owner.loadBank("replacement"));
    try std.testing.expectEqual(run.bank.?, (try run.owner.snapshotV1()).bank.?);
}

test "R14-A failed worker load is retained then acknowledged and retried without detaching" {
    const run = try f.Run.create(.{});
    defer run.finish() catch unreachable;
    const ticket = try run.owner.loadBank("not a compiled bank");
    try std.testing.expectError(error.LoadPending, run.owner.acknowledgeLoad(ticket));
    try std.testing.expectError(error.LoadPending, run.owner.loadBank("second"));
    try std.testing.expect(try run.owner.workerOneV1());
    const failed = try run.owner.pollLoad(ticket);
    try std.testing.expect(failed == .failed);
    try std.testing.expectEqual(.invalid_bank, failed.failed);
    try std.testing.expectEqual(.uninitialized, (try run.owner.snapshotV1()).state);
    try std.testing.expect(run.control.music_runtime == run.owner and run.renderer.music_trace != null);
    try std.testing.expectEqual(@as(u64, 0), (try run.owner.memoryUsageV1()).generation_storage_bytes);
    try run.owner.acknowledgeLoad(ticket);
    try run.load();
    try std.testing.expectEqual(.ready, (try run.owner.snapshotV1()).state);
}

test "R14-A shutdown cancels queued bytes without requiring a worker or host receipt poll" {
    const run = try f.Run.create(.{});
    defer run.finish() catch unreachable;
    const bytes = try f.source.build(a);
    defer a.free(bytes);
    const ticket = try run.owner.loadBank(bytes);
    try run.owner.shutdown();
    try run.owner.shutdown();
    try std.testing.expect(!(try run.owner.workerOneV1()));
    const status = try run.owner.pollLoad(ticket);
    try std.testing.expectEqual(.cancelled, status.failed);
    try std.testing.expectEqual(@as(u64, 0), (try run.owner.memoryUsageV1()).compiled_input_bytes);
    try std.testing.expectEqual(@as(u32, 0), (try run.owner.drainStatusV1()).load_transactions);
    try std.testing.expectError(error.RuntimeStopped, run.owner.loadBank(bytes));
}

test "R14-A late real worker success after shutdown cannot publish Ready and is reclaimed once" {
    const run = try f.Run.create(.{});
    defer run.finish() catch unreachable;
    const bytes = try f.source.build(a);
    defer a.free(bytes);
    const ticket = try run.owner.loadBank(bytes);
    const Barrier = struct {
        entered: std.atomic.Value(bool) = .init(false),
        resume_thread: std.atomic.Value(bool) = .init(false),
        fn call(raw: *anyopaque, stage: music.MusicRuntime.LoadStage) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            if (stage != .prepared) return;
            self.entered.store(true, .release);
            while (!self.resume_thread.load(.acquire)) std.atomic.spinLoopHint();
        }
    };
    var barrier: Barrier = .{};
    run.owner.test_load_hook = .{ .context = &barrier, .call = Barrier.call };
    const Worker = struct {
        owner: *music.MusicRuntime,
        fn call(self: *@This()) void {
            std.debug.assert(self.owner.workerOneV1() catch unreachable);
        }
    };
    var worker: Worker = .{ .owner = run.owner };
    const thread = try std.Thread.spawn(.{}, Worker.call, .{&worker});
    var joined = false;
    defer if (!joined) {
        barrier.resume_thread.store(true, .release);
        thread.join();
    };
    while (!barrier.entered.load(.acquire)) std.atomic.spinLoopHint();
    try run.owner.shutdown();
    try std.testing.expectError(error.DrainPending, run.owner.destroyQuiescent());
    try std.testing.expect((try run.owner.memoryUsageV1()).worker_allocations_unobserved);
    barrier.resume_thread.store(true, .release);
    thread.join();
    joined = true;
    run.owner.test_load_hook = null;
    try run.pump();
    try std.testing.expectEqual(.cancelled, (try run.owner.pollLoad(ticket)).failed);
    try std.testing.expectEqual(.shutting_down, (try run.owner.snapshotV1()).state);
    try std.testing.expectEqual(@as(u64, 0), (try run.owner.memoryUsageV1()).generation_storage_bytes);
    try std.testing.expectEqual(@as(u32, 0), (try run.owner.drainStatusV1()).load_transactions);
}

test "R14-A start reaches real Planner scheduler PCM and committed status only at execution receipt" {
    const run = try f.Run.create(.{});
    defer run.finish() catch unreachable;
    try run.load();
    const ticket = try run.owner.start(run.bank.?, f.source.state_calm);
    try std.testing.expectEqual(.ready, (try run.owner.snapshotV1()).state);
    try run.pump();
    try std.testing.expectEqual(.starting, (try run.owner.snapshotV1()).state);
    try std.testing.expect(!(try run.owner.snapshotV1()).committed_state.isValid());
    const accepted = (try run.owner.pollReceiptV1()).?;
    try std.testing.expect(accepted.event == .accepted);
    try std.testing.expectEqual(ticket, accepted.ticket);
    const pcm = try run.render(256);
    defer a.free(pcm);
    try std.testing.expectEqual(@as(f32, 0), f.peak(pcm[0 .. 128 * 2]));
    try std.testing.expect(f.peak(pcm[128 * 2 ..]) > 0.01);
    try std.testing.expectEqual(@as(usize, 2), run.renderer.activeVoiceCount());
    try std.testing.expectEqual(.starting, (try run.owner.snapshotV1()).state);
    try run.pump();
    const terminal = (try run.owner.pollReceiptV1()).?;
    try std.testing.expectEqual(ticket, terminal.ticket);
    try std.testing.expectEqual(@as(u64, 128), terminal.event.terminal.executed.effective_frame);
    const status = try run.owner.snapshotV1();
    try std.testing.expectEqual(.playing, status.state);
    try std.testing.expectEqual(f.source.state_calm, status.committed_state);
    try std.testing.expectEqual(@as(u64, 256), status.render_frame);
    try std.testing.expect((try run.owner.pollReceiptV1()) == null);
}

test "R14-A music-only unload keeps ordinary SFX audible and waits for its bank SampleOwner lease" {
    const run = try f.Run.create(.{});
    defer run.finish() catch unreachable;
    try run.load();
    _ = try run.start();
    const lease = try run.owner.acquireSound(@enumFromInt(run.bank.?.asset_generation), f.source.sound_sfx);
    const instance = try run.control.reserveInstance();
    try run.control.submitPlay(.{ .instance = instance, .owner = lease.owner, .params = .{ .loop = true, .bus = .sfx, .gain = 0.25, .lowpass_hz = 24000, .pan = -1 } });
    lease.release();
    try run.pump();
    const mixed = try run.render(256);
    a.free(mixed);
    try std.testing.expectError(error.DrainPending, run.owner.unloadBank(run.bank.?));
    try std.testing.expectError(error.StaleAssetGeneration, run.owner.submitV1(run.bank.?, .pause));
    for (0..4) |_| {
        try run.pump();
        const pcm = try run.render(256);
        a.free(pcm);
    }
    try run.pump();
    const draining = try run.owner.drainStatusV1();
    try std.testing.expect(draining.unloading and draining.sample_leases > 0);
    try std.testing.expectEqual(@as(u32, 1), draining.live_instances);
    try std.testing.expectEqual(@as(usize, 1), run.renderer.activeVoiceCount());
    const sfx = try run.render(256);
    defer a.free(sfx);
    try std.testing.expect(f.peak(sfx) > 0.001);
    try run.control.submitStop(.{ .instance = instance, .fade_frames = 0 });
    for (0..4) |_| {
        try run.pump();
        const pcm = try run.render(256);
        a.free(pcm);
    }
    try run.pump();
    const unloaded = try run.owner.snapshotV1();
    try std.testing.expectEqual(.uninitialized, unloaded.state);
    try std.testing.expect(unloaded.bank == null);
    try std.testing.expectEqual(@as(u64, 0), (try run.owner.memoryUsageV1()).resident_pcm_bytes);
    try std.testing.expectError(error.UnsupportedOperation, run.owner.loadBank("new generation requires epoch gate"));
}

test "R14-A request exhaustion fails closed and releases claim and receipt credits" {
    const run = try f.Run.create(.{});
    defer run.finish() catch unreachable;
    try run.load();
    const last = std.math.maxInt(u64) - 1;
    // Deterministic test-only counter placement preserves empty queue ordering.
    run.owner.ingress.next_ticket.store(last, .release);
    run.owner.ingress.next_control = last;
    const request = try run.owner.submitV1(run.bank.?, .pause);
    try std.testing.expectEqual(last, request.request_id);
    const credits = run.owner.ingress.credits.load(.acquire);
    try std.testing.expectError(error.TicketExhausted, run.owner.submitV1(run.bank.?, .pause));
    try std.testing.expectEqual(credits, run.owner.ingress.credits.load(.acquire));
    try std.testing.expectEqual(@as(u32, 1), (try run.owner.drainStatusV1()).queued_requests);
    try run.pump();
    try std.testing.expectEqual(request, (try run.owner.pollReceiptV1()).?.ticket);
    try std.testing.expectEqual(request, (try run.owner.pollReceiptV1()).?.ticket);
    try std.testing.expectEqual(@as(u32, 16384), run.owner.ingress.credits.load(.acquire));
}

test "R14-A pending start shutdown drains real scheduled ownership without host polling" {
    const run = try f.Run.create(.{});
    try run.load();
    _ = try run.owner.start(run.bank.?, f.source.state_calm);
    try run.pump();
    try std.testing.expect((try run.owner.snapshotV1()).pending);
    try run.owner.shutdown();
    try std.testing.expectError(error.RuntimeStopped, run.owner.submitV1(run.bank.?, .pause));
    try run.finish();
}

test "R14-A shutdown waits for a claimed producer and preserves its eventual terminal receipt" {
    const run = try f.Run.create(.{});
    defer run.finish() catch unreachable;
    try run.load();
    const Barrier = struct {
        entered: std.atomic.Value(bool) = .init(false),
        resume_thread: std.atomic.Value(bool) = .init(false),
        fn call(raw: *anyopaque, stage: music.MusicRuntime.IngressStage, _: music.MusicRequestPayload) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            if (stage != .claimed) return;
            self.entered.store(true, .release);
            while (!self.resume_thread.load(.acquire)) std.atomic.spinLoopHint();
        }
    };
    var barrier: Barrier = .{};
    run.owner.ingress.test_hook = .{ .context = &barrier, .call = Barrier.call };
    const Producer = struct {
        run: *f.Run,
        result: ?music.MusicRequestTicketV1 = null,
        fn call(self: *@This()) void { self.result = self.run.owner.submitV1(self.run.bank.?, .pause) catch unreachable; }
    };
    var producer: Producer = .{ .run = run };
    const thread = try std.Thread.spawn(.{}, Producer.call, .{&producer});
    var joined = false;
    defer if (!joined) { barrier.resume_thread.store(true, .release); thread.join(); };
    while (!barrier.entered.load(.acquire)) std.atomic.spinLoopHint();
    try run.owner.shutdown();
    try std.testing.expectError(error.DrainPending, run.owner.destroyQuiescent());
    try std.testing.expectEqual(@as(u32, 1), (try run.owner.drainStatusV1()).active_producers);
    barrier.resume_thread.store(true, .release);
    thread.join();
    joined = true;
    run.owner.ingress.test_hook = null;
    try run.pump();
    try std.testing.expectEqual(producer.result.?, (try run.owner.pollReceiptV1()).?.ticket);
    const terminal = (try run.owner.pollReceiptV1()).?;
    try std.testing.expectEqual(producer.result.?, terminal.ticket);
    try std.testing.expectEqual(.runtime_stopped, terminal.event.terminal.rejected);
    try std.testing.expect((try run.owner.pollReceiptV1()) == null);
}

test "R14-A already audible entry remains executed when shutdown precedes Control collection" {
    const run = try f.Run.create(.{});
    defer run.finish() catch unreachable;
    try run.load();
    const ticket = try run.owner.start(run.bank.?, f.source.state_calm);
    try run.pump();
    const pcm = try run.render(256);
    defer a.free(pcm);
    try std.testing.expect(f.peak(pcm[128 * 2 ..]) > 0.01);
    try std.testing.expectEqual(.starting, (try run.owner.snapshotV1()).state);
    try run.owner.shutdown();
    const accepted = (try run.owner.pollReceiptV1()).?;
    const terminal = (try run.owner.pollReceiptV1()).?;
    try std.testing.expectEqual(ticket, accepted.ticket);
    try std.testing.expectEqual(ticket, terminal.ticket);
    try std.testing.expectEqual(@as(u64, 128), terminal.event.terminal.executed.effective_frame);
    try std.testing.expectEqual(.executed, terminal.event.terminal.executed.outcome);
    try std.testing.expect((try run.owner.pollReceiptV1()) == null);
    try std.testing.expectEqual(.shutting_down, (try run.owner.snapshotV1()).state);
}

test "R14-A already audible entry remains executed when unload precedes Control collection" {
    const run = try f.Run.create(.{});
    defer run.finish() catch unreachable;
    try run.load();
    const ticket = try run.owner.start(run.bank.?, f.source.state_calm);
    try run.pump();
    const pcm = try run.render(256);
    defer a.free(pcm);
    try std.testing.expect(f.peak(pcm[128 * 2 ..]) > 0.01);
    try std.testing.expectError(error.DrainPending, run.owner.unloadBank(run.bank.?));
    try run.pump();
    const accepted = (try run.owner.pollReceiptV1()).?;
    const terminal = (try run.owner.pollReceiptV1()).?;
    try std.testing.expectEqual(ticket, accepted.ticket);
    try std.testing.expectEqual(ticket, terminal.ticket);
    try std.testing.expectEqual(@as(u64, 128), terminal.event.terminal.executed.effective_frame);
    try std.testing.expectEqual(.executed, terminal.event.terminal.executed.outcome);
    try std.testing.expect((try run.owner.pollReceiptV1()) == null);
}

test "R14-A plan-counter exhaustion preserves resource-limit error in owned V1 terminal" {
    const run = try f.Run.create(.{});
    defer run.finish() catch unreachable;
    try run.load();
    run.owner.next_plan_id = std.math.maxInt(u64);
    const ticket = try run.owner.start(run.bank.?, f.source.state_calm);
    try std.testing.expectError(error.Overflow, run.pump());
    try std.testing.expectEqual(ticket, (try run.owner.pollReceiptV1()).?.ticket);
    const terminal = (try run.owner.pollReceiptV1()).?;
    try std.testing.expectEqual(ticket, terminal.ticket);
    try std.testing.expectEqual(.resource_limit, terminal.event.terminal.rejected);
    try std.testing.expectEqual(.resource_limit, (try run.owner.drainStatusV1()).last_error.?);
    try std.testing.expect((try run.owner.pollReceiptV1()) == null);
}

//! Narrow R14-B resident interruption/integrated driver candidate. Actual compiler
//! fixture, scheduler gate and offline PCM only; no fill/stream/reload claim.
const std = @import("std");
const f = @import("sme-runtime-v1-fixture");
const audio = @import("bugu_audio");
const music = audio.music;
const a = std.testing.allocator;
const Driver = @FieldType(music.MusicRuntimeConfigV1, "control_driver");

fn renderAndPump(run: *f.Run, frames: u32) !void {
    const pcm = try run.render(frames);
    a.free(pcm);
    try run.pump();
}
fn clearReceipts(run: *f.Run) !void {
    while (try run.owner.pollReceiptV1() != null) {}
}
fn sfx(run: *f.Run) !audio.runtime.InstanceHandle {
    const lease = try run.owner.acquireSound(@enumFromInt(run.bank.?.asset_generation), f.source.sound_sfx);
    defer lease.release();
    const instance = try run.control.reserveInstance();
    try run.control.submitPlay(.{ .instance = instance, .owner = lease.owner, .params = .{ .loop = true, .bus = .sfx, .gain = 0.25, .lowpass_hz = 24000, .pan = -1 } });
    return instance;
}
fn expectPair(run: *f.Run, original: music.MusicRequestTicketV1, interruption: music.MusicRequestTicketV1, original_executed: bool) !void {
    var accepted = [_]usize{0} ** 2;
    var terminals = [_]usize{0} ** 2;
    var previous: u64 = 0;
    while (try run.owner.pollReceiptV1()) |receipt| {
        const index: usize = if (std.meta.eql(receipt.ticket, original)) 0 else 1;
        if (index == 1) try std.testing.expectEqual(interruption, receipt.ticket);
        if (receipt.event == .accepted) {
            try std.testing.expect(receipt.ticket.request_id > previous);
            previous = receipt.ticket.request_id;
            accepted[index] += 1;
        } else {
            terminals[index] += 1;
            if (index == 0 and !original_executed) {
                try std.testing.expectEqual(.cancelled, receipt.event.terminal.rejected);
            } else try std.testing.expect(receipt.event.terminal == .executed);
        }
    }
    try std.testing.expectEqualSlices(usize, &.{ 1, 1 }, &accepted);
    try std.testing.expectEqualSlices(usize, &.{ 1, 1 }, &terminals);
}

fn futureInterruption(driver: Driver, payload: music.MusicRequestPayload) !void {
    const run = try f.Run.create(.{ .control_driver = driver });
    defer run.finish() catch unreachable;
    try run.load();
    _ = try run.start();
    try clearReceipts(run);
    const source_group = run.owner.active_group.?;
    const instance = try sfx(run);
    const transition = try run.owner.submitV1(run.bank.?, .{ .set_state = .{ .state = f.source.state_active } });
    try run.pump();
    const interruption = try run.owner.submitV1(run.bank.?, payload);
    try run.pump();
    for (0..8) |_| try renderAndPump(run, 256);
    const early = try run.owner.snapshotV1();
    try std.testing.expect(early.render_frame < f.source.bar_frames);
    try std.testing.expectEqual(f.source.state_calm, early.committed_state);
    try std.testing.expectEqual(if (payload == .pause) music.MusicRuntimeState.paused else music.MusicRuntimeState.ready, early.state);
    const paused = if (payload == .pause) try run.control.musicVoiceObservation(source_group) else null;
    const epoch = early.transport_epoch;
    for (0..16) |_| try renderAndPump(run, 256);
    const after = try run.owner.snapshotV1();
    try std.testing.expect(after.render_frame > f.source.bar_frames + 128);
    try std.testing.expectEqual(f.source.state_calm, after.committed_state);
    if (paused) |before| {
        const actual = try run.control.musicVoiceObservation(source_group);
        try std.testing.expect(actual.paused);
        try std.testing.expectEqual(before.cursor, actual.cursor);
        try std.testing.expectEqual(before.loop_epoch, actual.loop_epoch);
        try std.testing.expectEqual(epoch, after.transport_epoch);
        for (actual.layers[0..actual.layer_count], before.layers[0..before.layer_count]) |x, y| try std.testing.expectEqual(y.sample_reads, x.sample_reads);
    }
    const pcm = try run.render(256);
    defer a.free(pcm);
    try std.testing.expect(f.peak(pcm) > 0.001);
    try std.testing.expect(run.control.desired[instance.index].active and run.control.desired[instance.index].instance.eql(instance));
    try expectPair(run, transition, interruption, false);
    try std.testing.expectEqual(@as(u32, if (payload == .pause) 3 else 1), (try run.owner.drainStatusV1()).live_instances);
    if (payload == .pause) {
        _ = try run.owner.submitV1(run.bank.?, .@"resume");
        try run.pump();
        for (0..24) |_| try renderAndPump(run, 256);
        try std.testing.expectEqual(f.source.state_calm, (try run.owner.snapshotV1()).committed_state);
        try std.testing.expectEqual(.playing, (try run.owner.snapshotV1()).state);
        try std.testing.expect((try run.control.musicVoiceObservation(source_group)).cursor != paused.?.cursor);
        _ = try run.owner.submitV1(run.bank.?, .{ .stop = .emergency_ramp });
        try run.pump();
        for (0..4) |_| try renderAndPump(run, 256);
        try std.testing.expectEqual(@as(u32, 1), (try run.owner.drainStatusV1()).live_instances);
    }
}

test "R14-B stop cancels a published future entry before target boundary with SFX continuing" {
    try futureInterruption(.resident_split, .{ .stop = .emergency_ramp });
    try futureInterruption(.integrated, .{ .stop = .emergency_ramp });
}
test "R14-B pause cancels a future entry freezes only music and resume never revives old desire" {
    try futureInterruption(.resident_split, .pause);
    try futureInterruption(.integrated, .pause);
}

test "R14-B already executed transition remains executed when interruption precedes Control collection" {
    for ([_]Driver{ .resident_split, .integrated }) |driver| {
        const run = try f.Run.create(.{ .control_driver = driver });
        defer run.finish() catch unreachable;
        try run.load();
        _ = try run.start();
        try clearReceipts(run);
        const transition = try run.owner.submitV1(run.bank.?, .{ .set_state = .{ .state = f.source.state_active } });
        try run.pump();
        const pcm = try run.render(4864);
        a.free(pcm);
        const interruption = try run.owner.submitV1(run.bank.?, .pause);
        try run.pump();
        for (0..4) |_| try renderAndPump(run, 256);
        try std.testing.expectEqual(f.source.state_active, (try run.owner.snapshotV1()).committed_state);
        try std.testing.expectEqual(.paused, (try run.owner.snapshotV1()).state);
        try expectPair(run, transition, interruption, true);
    }
}

test "R14-B cancellation before initial target entry has no invented group execution" {
    for ([_]music.MusicRequestPayload{ .pause, .{ .stop = .emergency_ramp } }) |payload| {
        const run = try f.Run.create(.{ .control_driver = .integrated });
        defer run.finish() catch unreachable;
        try run.load();
        const start = try run.owner.start(run.bank.?, f.source.state_calm);
        try run.pump();
        const interruption = try run.owner.submitV1(run.bank.?, payload);
        try run.pump();
        for (0..4) |_| try renderAndPump(run, 256);
        try std.testing.expectEqual(.ready, (try run.owner.snapshotV1()).state);
        try std.testing.expect(!(try run.owner.snapshotV1()).committed_state.isValid());
        try std.testing.expectEqual(@as(usize, 0), run.renderer.activeVoiceCount());
        var terminals: usize = 0;
        while (try run.owner.pollReceiptV1()) |receipt| if (receipt.event == .terminal) {
            terminals += 1;
            if (std.meta.eql(receipt.ticket, start)) {
                try std.testing.expectEqual(.cancelled, receipt.event.terminal.rejected);
            } else {
                try std.testing.expectEqual(interruption, receipt.ticket);
                try std.testing.expectEqual(.cancelled, receipt.event.terminal.cancelled_before_entry.outcome);
            }
        };
        try std.testing.expectEqual(@as(usize, 2), terminals);
        try std.testing.expectEqual(@as(u32, 0), (try run.owner.drainStatusV1()).in_flight_requests);
    }
}

test "R14-B bounded exact-order Busy scan reaches reserved stop without skipping older tickets" {
    const run = try f.Run.create(.{ .control_driver = .integrated });
    defer run.finish() catch unreachable;
    try run.load();
    _ = try run.start();
    try clearReceipts(run);
    const original = try run.owner.submitV1(run.bank.?, .{ .set_state = .{ .state = f.source.state_active } });
    try run.pump();
    for (0..3968) |_| _ = try run.owner.submitV1(run.bank.?, .{ .set_state = .{ .state = f.source.state_calm } });
    const stop = try run.owner.submitV1(run.bank.?, .{ .stop = .emergency_ramp });
    for (0..12) |_| {
        try run.pump();
        const pcm = try run.render(256);
        a.free(pcm);
    }
    try run.pump();
    const status = try run.owner.snapshotV1();
    try std.testing.expect(status.render_frame < f.source.bar_frames);
    try std.testing.expectEqual(.ready, status.state);
    try std.testing.expectEqual(f.source.state_calm, status.committed_state);
    var previous: u64 = 0;
    var busy: usize = 0;
    var original_terminal: usize = 0;
    var stop_terminal: usize = 0;
    while (try run.owner.pollReceiptV1()) |receipt| {
        if (receipt.event == .accepted) {
            try std.testing.expectEqual(previous + 1, receipt.ticket.request_id - original.request_id + 1);
            previous += 1;
        } else if (std.meta.eql(receipt.ticket, original)) {
            try std.testing.expectEqual(.cancelled, receipt.event.terminal.rejected);
            original_terminal += 1;
        } else if (std.meta.eql(receipt.ticket, stop)) {
            try std.testing.expect(receipt.event.terminal == .executed);
            stop_terminal += 1;
        } else {
            try std.testing.expectEqual(.request_in_progress, receipt.event.terminal.rejected);
            busy += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, 3968), busy);
    try std.testing.expectEqual(@as(usize, 1), original_terminal);
    try std.testing.expectEqual(@as(usize, 1), stop_terminal);
}

test "R14-B integrated driver owns both guards and scoped operations expire at tick end" {
    const run = try f.Run.create(.{ .control_driver = .integrated });
    defer run.finish() catch unreachable;
    try run.load();
    const Probe = struct {
        run: *f.Run,
        saved: ?audio.ControlRuntime.TickV1 = null,
        guarded: bool = false,
        fn call(raw: *anyopaque, stage: music.MusicRuntime.CollectStage) void {
            if (stage != .after_frame_observation) return;
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.saved = self.run.owner.tick_scope;
            self.guarded = self.run.control.control_active.load(.acquire) and self.run.owner.control_guard.load(.acquire);
            _ = self.run.control.prepareSchedule(0, 1, &.{}) catch |err| {
                self.guarded = self.guarded and err == error.ConcurrentControl;
                return;
            };
            self.guarded = false;
        }
    };
    var probe: Probe = .{ .run = run };
    run.owner.test_collect_hook = .{ .context = &probe, .call = Probe.call };
    defer run.owner.test_collect_hook = null;
    _ = try run.owner.start(run.bank.?, f.source.state_calm);
    try run.pump();
    run.owner.test_collect_hook = null;
    try std.testing.expect(probe.guarded);
    try std.testing.expectError(error.InvalidState, probe.saved.?.validate());
    try std.testing.expectError(error.InvalidState, probe.saved.?.position(0));
    try std.testing.expectError(error.InvalidMode, run.owner.pumpResidentV1(512));
    try std.testing.expectError(error.InvalidState, run.control.controlTick(512));
    try std.testing.expectEqual(run.owner.tick, run.control.stream_control_tick);
    const inputs = run.owner.inputs[0..run.owner.input_count];
    try std.testing.expectEqual(@as(usize, 1), inputs.len);
    try std.testing.expectEqual(run.control.stream_control_tick, inputs[0].position.control_tick);
    try std.testing.expectEqual(@as(u64, 0), inputs[0].position.accepted_control_frame);
}

test "R14-B zero integrated publication budget does not invent execution or duplicate admission" {
    const run = try f.Run.create(.{ .control_driver = .integrated });
    defer run.finish() catch unreachable;
    try run.load();
    const start = try run.owner.start(run.bank.?, f.source.state_calm);
    try std.testing.expectEqual(@as(usize, 0), try run.control.controlTickV1(0));
    try std.testing.expectEqual(start, (try run.owner.pollReceiptV1()).?.ticket);
    try std.testing.expect((try run.owner.pollReceiptV1()) == null);
    try run.pump();
    try renderAndPump(run, 256);
    const terminal = (try run.owner.pollReceiptV1()).?;
    try std.testing.expectEqual(start, terminal.ticket);
    try std.testing.expect(terminal.event.terminal == .executed);
    try std.testing.expect((try run.owner.pollReceiptV1()) == null);
}

test "R14-B music plan exhaustion still publishes independently accepted SFX on integrated tick" {
    const run = try f.Run.create(.{ .control_driver = .integrated });
    defer run.finish() catch unreachable;
    try run.load();
    _ = try sfx(run);
    const start = try run.owner.start(run.bank.?, f.source.state_calm);
    run.owner.next_plan_id = std.math.maxInt(u64);
    try std.testing.expectError(error.Overflow, run.control.controlTickV1(512));
    const pcm = try run.render(256);
    defer a.free(pcm);
    try std.testing.expect(f.peak(pcm) > 0.001);
    _ = try run.owner.pollReceiptV1();
    const rejected = (try run.owner.pollReceiptV1()).?;
    try std.testing.expectEqual(start, rejected.ticket);
    try std.testing.expectEqual(.resource_limit, rejected.event.terminal.rejected);
    try std.testing.expectEqual(.resource_limit, (try run.owner.drainStatusV1()).last_error.?);
}

test "R14-B two owned requests converge through shutdown without host receipt polling" {
    const run = try f.Run.create(.{ .control_driver = .integrated });
    defer run.finish() catch unreachable;
    try run.load();
    _ = try run.start();
    try clearReceipts(run);
    const original = try run.owner.submitV1(run.bank.?, .{ .set_state = .{ .state = f.source.state_active } });
    try run.pump();
    const interruption = try run.owner.submitV1(run.bank.?, .pause);
    try run.pump();
    try std.testing.expectEqual(@as(u32, 2), (try run.owner.drainStatusV1()).in_flight_requests);
    // Render the actual cancellation, but do not collect it before shutdown.
    const pcm = try run.render(256);
    a.free(pcm);
    try run.owner.shutdown();
    for (0..4) |_| try renderAndPump(run, 256);
    const drain = try run.owner.drainStatusV1();
    try std.testing.expectEqual(@as(u32, 0), drain.in_flight_requests);
    try std.testing.expectEqual(@as(u32, 0), drain.pending_plans);
    try std.testing.expectEqual(@as(u32, 0), drain.live_instances);
    var original_terminal: usize = 0;
    var interrupt_terminal: usize = 0;
    while (try run.owner.pollReceiptV1()) |receipt| if (receipt.event == .terminal) {
        if (std.meta.eql(receipt.ticket, original)) {
            try std.testing.expectEqual(.cancelled, receipt.event.terminal.rejected);
            original_terminal += 1;
        } else {
            try std.testing.expectEqual(interruption, receipt.ticket);
            try std.testing.expectEqual(.runtime_stopped, receipt.event.terminal.rejected);
            interrupt_terminal += 1;
        }
    };
    try std.testing.expectEqual(@as(usize, 1), original_terminal);
    try std.testing.expectEqual(@as(usize, 1), interrupt_terminal);
}

test "R14-B live scoped operations reject a real foreign thread without unlocking Control" {
    const run = try f.Run.create(.{ .control_driver = .integrated });
    defer run.finish() catch unreachable;
    try run.load();
    const Worker = struct {
        run: *f.Run,
        scope: audio.ControlRuntime.TickV1,
        result: ?anyerror = null,
        fn check(self: *@This()) !void {
            try std.testing.expectError(error.InvalidState, self.scope.validate());
            try std.testing.expectError(error.InvalidState, self.scope.position(0));
            try std.testing.expectError(error.InvalidState, self.scope.prepareSchedule(0, 1, &.{}));
            try std.testing.expectError(error.WrongThread, self.run.control.controlTickV1(512));
        }
        fn call(self: *@This()) void {
            self.check() catch |err| {
                self.result = err;
            };
        }
    };
    const Probe = struct {
        run: *f.Run,
        result: ?anyerror = null,
        called: bool = false,
        fn call(raw: *anyopaque, stage: music.MusicRuntime.CollectStage) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            if (stage != .after_frame_observation or self.called) return;
            self.called = true;
            var worker: Worker = .{ .run = self.run, .scope = self.run.owner.tick_scope.? };
            const thread = std.Thread.spawn(.{}, Worker.call, .{&worker}) catch |err| {
                self.result = err;
                return;
            };
            thread.join();
            self.result = worker.result;
        }
    };
    var probe: Probe = .{ .run = run };
    run.owner.test_collect_hook = .{ .context = &probe, .call = Probe.call };
    defer run.owner.test_collect_hook = null;
    try run.pump();
    run.owner.test_collect_hook = null;
    try std.testing.expect(probe.called and probe.result == null);
    try std.testing.expect(!run.control.control_active.load(.acquire));
    try std.testing.expect(!run.owner.control_guard.load(.acquire));
    try std.testing.expectEqual(@as(u64, 0), run.control.tick_v1.active.load(.acquire));
}

test "R14-B integrated serial exhaustion precedes request mutation and storage is explicitly accounted" {
    const run = try f.Run.create(.{ .control_driver = .integrated });
    defer run.finish() catch unreachable;
    try run.load();
    const start = try run.owner.start(run.bank.?, f.source.state_calm);
    const previous_tick = run.control.stream_control_tick;
    const previous_serial = run.control.tick_v1.next;
    run.control.tick_v1.next = std.math.maxInt(u64);
    try std.testing.expectError(error.Overflow, run.control.controlTickV1(512));
    try std.testing.expectEqual(previous_tick, run.control.stream_control_tick);
    try std.testing.expectEqual(@as(u32, 1), (try run.owner.drainStatusV1()).queued_requests);
    try std.testing.expect((try run.owner.pollReceiptV1()) == null);
    run.control.tick_v1.next = previous_serial;
    try run.pump();
    try std.testing.expectEqual(start, (try run.owner.pollReceiptV1()).?.ticket);
    const usage = try run.owner.memoryUsageV1();
    try std.testing.expect(usage.request_ownership_storage_bytes > 0);
    try std.testing.expect(usage.control_tick_storage_bytes > 0);
    try std.testing.expect(usage.request_ownership_storage_bytes < usage.owner_storage_bytes);
    try std.testing.expectEqual(@as(u32, 2), run.owner.config_v1.capacity.max_in_flight_requests);
    try std.testing.expectEqual(@as(u32, 512), run.owner.config_v1.capacity.music_request_drain);
    try std.testing.expect(music.capabilities.integrated_tick);
}

test "R14-B rejected interrupt preflight keeps the original desire and exact terminal ownership" {
    const run = try f.Run.create(.{ .control_driver = .integrated });
    defer run.finish() catch unreachable;
    try run.load();
    _ = try run.start();
    try clearReceipts(run);
    const original = try run.owner.submitV1(run.bank.?, .{ .set_state = .{ .state = f.source.state_active } });
    try run.pump();
    const saved_epoch = run.owner.generation.?.director.?.request_epoch;
    run.owner.generation.?.director.?.request_epoch = std.math.maxInt(u64);
    defer run.owner.generation.?.director.?.request_epoch = saved_epoch;
    const interruption = try run.owner.submitV1(run.bank.?, .pause);
    try std.testing.expectError(error.ResourceLimitExceeded, run.control.controlTickV1(512));
    try std.testing.expectEqual(original.request_id, run.owner.generation.?.director.?.desired.?.request_id);
    try std.testing.expect(run.owner.pending.?.invalidation == null);
    try std.testing.expectEqual(@as(u32, 1), (try run.owner.drainStatusV1()).in_flight_requests);
    run.owner.generation.?.director.?.request_epoch = saved_epoch;
    try renderAndPump(run, 4864);
    var original_terminal: usize = 0;
    var interrupt_terminal: usize = 0;
    while (try run.owner.pollReceiptV1()) |receipt| if (receipt.event == .terminal) {
        if (std.meta.eql(receipt.ticket, original)) {
            try std.testing.expect(receipt.event.terminal == .executed);
            original_terminal += 1;
        } else {
            try std.testing.expectEqual(interruption, receipt.ticket);
            try std.testing.expectEqual(.resource_limit, receipt.event.terminal.rejected);
            interrupt_terminal += 1;
        }
    };
    try std.testing.expectEqual(@as(usize, 1), original_terminal);
    try std.testing.expectEqual(@as(usize, 1), interrupt_terminal);
}

test "R14-B preferred constructor initializes a nonzero first integrated tick serial" {
    const run = try f.Run.create(.{ .control_driver = .integrated });
    defer run.finish() catch unreachable;
    try std.testing.expectEqual(@as(u64, 1), run.control.tick_v1.next);
    try std.testing.expectEqual(@as(u64, 0), run.control.tick_v1.active.load(.acquire));
    try std.testing.expectEqual(@as(usize, 0), try run.control.controlTickV1(0));
    try std.testing.expectEqual(@as(u64, 2), run.control.tick_v1.next);
    try std.testing.expectEqual(@as(u64, 1), run.owner.tick);
    try std.testing.expectEqual(run.owner.tick, run.control.stream_control_tick);
    try std.testing.expectEqual(@as(u64, 0), run.control.scheduled.render_frame.load(.acquire));
    try std.testing.expectEqual(@as(u64, 0), run.control.tick_v1.active.load(.acquire));
    try std.testing.expect(run.owner.tick_scope == null);
}

fn loadMinimumHold(run: *f.Run) !void {
    const authored = try std.mem.replaceOwned(u8, a, f.source.source, "id=\"early-calm\"\ntheme=\"early-theme\"", "id=\"early-calm\"\nminimum_hold_bars=2\ntheme=\"early-theme\"");
    defer a.free(authored);
    try std.testing.expect(!std.mem.eql(u8, authored, f.source.source));
    const bytes = try f.source.buildSource(a, authored);
    defer a.free(bytes);
    const load = try run.owner.loadBank(bytes);
    try std.testing.expect(try run.owner.workerOneV1());
    const status = try run.owner.pollLoad(load);
    try std.testing.expect(status == .ready);
    run.bank = status.ready.bank;
    try run.owner.acknowledgeLoad(load);
}

test "R14-B failed interrupt preserves an unpublished minimum-hold request through actual execution" {
    for ([_]Driver{ .resident_split, .integrated }) |driver| {
        const run = try f.Run.create(.{ .control_driver = driver });
        defer run.finish() catch unreachable;
        try loadMinimumHold(run);
        _ = try run.start();
        try clearReceipts(run);
        const original = try run.owner.submitV1(run.bank.?, .{ .set_state = .{ .state = f.source.state_active } });
        try run.pump();
        try std.testing.expect(run.owner.pending == null);
        try std.testing.expectEqual(original.request_id, run.owner.generation.?.director.?.desired.?.request_id);
        const interruption = try run.owner.submitV1(run.bank.?, .pause);
        const saved_epoch = run.owner.generation.?.director.?.request_epoch;
        run.owner.generation.?.director.?.request_epoch = std.math.maxInt(u64);
        const result = run.pump();
        run.owner.generation.?.director.?.request_epoch = saved_epoch;
        try std.testing.expectError(error.ResourceLimitExceeded, result);
        try std.testing.expect(run.owner.in_flight != null);
        try std.testing.expectEqual(original, run.owner.in_flight.?);
        try std.testing.expect(run.owner.interruption == null);
        try std.testing.expectEqual(original.request_id, run.owner.generation.?.director.?.desired.?.request_id);
        for (0..64) |_| try renderAndPump(run, 256);
        try std.testing.expectEqual(f.source.state_active, (try run.owner.snapshotV1()).committed_state);
        var accepted = [_]usize{0} ** 2;
        var terminal = [_]usize{0} ** 2;
        while (try run.owner.pollReceiptV1()) |receipt| {
            const i: usize = if (std.meta.eql(receipt.ticket, original)) 0 else 1;
            if (i == 1) try std.testing.expectEqual(interruption, receipt.ticket);
            if (receipt.event == .accepted) accepted[i] += 1 else {
                terminal[i] += 1;
                if (i == 0) {
                    try std.testing.expect(receipt.event.terminal == .executed);
                } else {
                    try std.testing.expect(receipt.event.terminal == .rejected);
                    try std.testing.expectEqual(.resource_limit, receipt.event.terminal.rejected);
                }
            }
        }
        try std.testing.expectEqualSlices(usize, &.{ 1, 1 }, &accepted);
        try std.testing.expectEqualSlices(usize, &.{ 1, 1 }, &terminal);
    }
}

test "R14-B unloading owns its internal stop independently of both external requests" {
    for ([_]Driver{ .resident_split, .integrated }) |driver| {
        const run = try f.Run.create(.{ .control_driver = driver });
        defer run.finish() catch unreachable;
        try run.load();
        _ = try run.start();
        try clearReceipts(run);
        const voice = try sfx(run);
        const original = try run.owner.submitV1(run.bank.?, .{ .set_state = .{ .state = f.source.state_active } });
        try run.pump();
        const interruption = try run.owner.submitV1(run.bank.?, .pause);
        try run.pump();
        try std.testing.expectEqual(@as(u32, 2), (try run.owner.drainStatusV1()).in_flight_requests);
        try std.testing.expectError(error.DrainPending, run.owner.unloadBank(run.bank.?));
        try std.testing.expectError(error.StaleAssetGeneration, run.owner.submitV1(run.bank.?, .pause));
        var internal_stop = false;
        for (0..10) |_| {
            try renderAndPump(run, 256);
            if (run.owner.pending) |pending| if (pending.operation == .stop) {
                internal_stop = true;
                try std.testing.expect(pending.request_ticket == null);
            };
        }
        try std.testing.expect(internal_stop);
        const drain = try run.owner.drainStatusV1();
        try std.testing.expect(drain.unloading);
        try std.testing.expectEqual(@as(u32, 0), drain.in_flight_requests);
        try std.testing.expectEqual(@as(u32, 0), drain.pending_plans);
        try std.testing.expectEqual(@as(u32, 1), drain.live_instances);
        const before = (try run.owner.snapshotV1()).render_frame;
        const pcm = try run.render(256);
        defer a.free(pcm);
        try std.testing.expect(f.peak(pcm) > 0.001);
        try run.pump();
        try std.testing.expectEqual(before + 256, (try run.owner.snapshotV1()).render_frame);
        var terminals = [_]usize{0} ** 2;
        while (try run.owner.pollReceiptV1()) |receipt| if (receipt.event == .terminal) {
            const i: usize = if (std.meta.eql(receipt.ticket, original)) 0 else 1;
            if (i == 1) try std.testing.expectEqual(interruption, receipt.ticket);
            terminals[i] += 1;
            try std.testing.expect(receipt.event.terminal == .rejected);
            try std.testing.expectEqual(if (i == 0) music.MusicRuntimeFailureV1.cancelled else .stale_bank, receipt.event.terminal.rejected);
        };
        try std.testing.expectEqualSlices(usize, &.{ 1, 1 }, &terminals);
        try run.control.submitStop(.{ .instance = voice, .fade_frames = 0 });
        for (0..4) |_| try renderAndPump(run, 256);
        // The first render precedes stop publication. After completion, three
        // Control publications retire the old immutable SFX snapshot slots.
        // The final pin releases after this pump's music collection, so collect
        // once more without advancing Render or forcing any lease release.
        const retired = try run.owner.drainStatusV1();
        try std.testing.expectEqual(@as(u64, 0), retired.sample_leases);
        try std.testing.expectEqual(@as(u32, 0), retired.live_instances);
        try std.testing.expectEqual(@as(u64, 0), run.control.telemetry().snapshot_pins);
        const retired_frame = (try run.owner.snapshotV1()).render_frame;
        try run.pump();
        const unloaded = try run.owner.snapshotV1();
        try std.testing.expectEqual(.uninitialized, unloaded.state);
        try std.testing.expectEqual(retired_frame, unloaded.render_frame);
        try std.testing.expectEqual(@as(u64, 0), (try run.owner.drainStatusV1()).sample_leases);
    }
}

test "R14-B unloading preserves a real pause phase executed before its collection" {
    for ([_]Driver{ .resident_split, .integrated }) |driver| {
        const run = try f.Run.create(.{ .control_driver = driver });
        defer run.finish() catch unreachable;
        try run.load();
        _ = try run.start();
        try clearReceipts(run);
        const pause = try run.owner.submitV1(run.bank.?, .pause);
        try run.pump();
        try std.testing.expectEqual(.pause, run.owner.pending.?.operation);
        try std.testing.expectEqual(pause, run.owner.pending.?.request_ticket.?);
        const token = run.owner.pending.?.token;
        const pcm = try run.render(256);
        a.free(pcm);
        try std.testing.expectError(error.DrainPending, run.owner.unloadBank(run.bank.?));
        var internal_stop = false;
        for (0..6) |_| {
            try run.pump();
            if (run.owner.pending) |pending| if (pending.operation == .stop) {
                internal_stop = true;
                try std.testing.expect(pending.request_ticket == null);
            };
            const output = try run.render(256);
            a.free(output);
        }
        try run.pump();
        try std.testing.expect(internal_stop);
        try std.testing.expectEqual(.uninitialized, (try run.owner.snapshotV1()).state);
        var terminals: usize = 0;
        while (try run.owner.pollReceiptV1()) |receipt| {
            try std.testing.expectEqual(pause, receipt.ticket);
            if (receipt.event == .terminal) {
                terminals += 1;
                try std.testing.expect(receipt.event.terminal == .executed);
                try std.testing.expectEqual(token, receipt.event.terminal.executed.token);
            }
        }
        try std.testing.expectEqual(@as(usize, 1), terminals);
        try std.testing.expectEqual(@as(u64, 0), (try run.owner.drainStatusV1()).sample_leases);
    }
}

test "R14-B integrated collection and preparation are once-only ordered live phases" {
    const run = try f.Run.create(.{ .control_driver = .integrated });
    defer run.finish() catch unreachable;
    try run.load();
    const Probe = struct {
        run: *f.Run,
        collecting: bool = false,
        prepared: bool = false,
        failure: ?anyerror = null,
        fn checkCollection(self: *@This()) !void {
            const scope = self.run.owner.tick_scope.?;
            try scope.requirePhase(.collect);
            try std.testing.expectError(error.InvalidState, self.run.owner.collectControlTickV1(scope));
            try std.testing.expectError(error.InvalidState, self.run.owner.prepareControlTickV1(scope, 0));
            try std.testing.expectError(error.InvalidState, scope.prepareSchedule(0, 1, &.{}));
            try std.testing.expectError(error.InvalidState, self.run.owner.publishControlTickV1(scope));
        }
        fn collect(raw: *anyopaque, stage: music.MusicRuntime.CollectStage) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            if (stage != .after_frame_observation or self.collecting) return;
            self.collecting = true;
            self.checkCollection() catch |err| {
                self.failure = err;
            };
        }
        fn checkPrepared(self: *@This()) !void {
            const scope = self.run.owner.tick_scope.?;
            try scope.requirePhase(.prepare);
            try std.testing.expectError(error.InvalidState, self.run.owner.prepareControlTickV1(scope, 0));
            try std.testing.expectError(error.InvalidState, self.run.owner.collectControlTickV1(scope));
            try std.testing.expectError(error.InvalidState, self.run.owner.publishControlTickV1(scope));
        }
        fn tick(raw: *anyopaque, stage: music.MusicRuntime.TickStage) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            if (stage != .after_prepare or self.prepared) return;
            self.prepared = true;
            self.checkPrepared() catch |err| {
                self.failure = err;
            };
        }
    };
    var probe: Probe = .{ .run = run };
    run.owner.test_collect_hook = .{ .context = &probe, .call = Probe.collect };
    defer run.owner.test_collect_hook = null;
    run.owner.test_tick_hook = .{ .context = &probe, .call = Probe.tick };
    defer run.owner.test_tick_hook = null;
    _ = try run.owner.start(run.bank.?, f.source.state_calm);
    try run.pump();
    run.owner.test_collect_hook = null;
    run.owner.test_tick_hook = null;
    try std.testing.expect(probe.collecting and probe.prepared);
    if (probe.failure) |err| return err;
    try std.testing.expect(!run.owner.control_guard.load(.acquire));
    try std.testing.expect(!run.control.control_active.load(.acquire));
    try std.testing.expectEqual(.idle, run.control.tick_v1.phase);
}

test "R14-B music snapshot publishes with both live guards on success and planning failure" {
    for ([_]bool{ false, true }) |fail_planning| {
        const run = try f.Run.create(.{ .control_driver = .integrated });
        defer run.finish() catch unreachable;
        try run.load();
        const Probe = struct {
            run: *f.Run,
            before: usize = 0,
            after: usize = 0,
            previous_sequence: u64 = 0,
            saved: ?audio.ControlRuntime.TickV1 = null,
            failure: ?anyerror = null,
            fn check(self: *@This(), stage: music.MusicRuntime.TickStage) !void {
                const scope = self.run.owner.tick_scope.?;
                self.saved = scope;
                try scope.requirePhase(.publish);
                try std.testing.expect(self.run.owner.control_guard.load(.acquire));
                try std.testing.expect(self.run.control.control_active.load(.acquire));
                try std.testing.expectError(error.ConcurrentControl, self.run.owner.controlTickV1(0));
                try std.testing.expectError(error.ConcurrentControl, self.run.control.prepareSchedule(0, 1, &.{}));
                try std.testing.expectError(error.InvalidState, scope.position(0));
                try std.testing.expectError(error.InvalidState, self.run.owner.publishControlTickV1(scope));
                try std.testing.expectError(error.InvalidState, self.run.owner.collectControlTickV1(scope));
                try std.testing.expectError(error.InvalidState, self.run.owner.prepareControlTickV1(scope, 0));
                const snapshot = try self.run.owner.snapshotV1();
                if (stage == .before_music_publish) {
                    self.before += 1;
                    self.previous_sequence = snapshot.observation_sequence;
                } else {
                    self.after += 1;
                    try std.testing.expectEqual(self.previous_sequence + 1, snapshot.observation_sequence);
                    try std.testing.expectEqual(self.run.owner.state, snapshot.state);
                    try std.testing.expectEqual(self.run.control.scheduled.render_frame.load(.acquire), snapshot.render_frame);
                }
            }
            fn call(raw: *anyopaque, stage: music.MusicRuntime.TickStage) void {
                // Supply hooks run in prepare; this witness owns publish only.
                if (stage != .before_music_publish and stage != .after_music_publish) return;
                const self: *@This() = @ptrCast(@alignCast(raw));
                self.check(stage) catch |err| {
                    self.failure = err;
                };
            }
        };
        var probe: Probe = .{ .run = run };
        run.owner.test_tick_hook = .{ .context = &probe, .call = Probe.call };
        defer run.owner.test_tick_hook = null;
        const start = try run.owner.start(run.bank.?, f.source.state_calm);
        if (fail_planning) run.owner.next_plan_id = std.math.maxInt(u64);
        const result = run.pump();
        run.owner.test_tick_hook = null;
        if (fail_planning) try std.testing.expectError(error.Overflow, result) else try result;
        if (probe.failure) |err| return err;
        try std.testing.expectEqual(@as(usize, 1), probe.before);
        try std.testing.expectEqual(@as(usize, 1), probe.after);
        try std.testing.expectError(error.InvalidState, probe.saved.?.validate());
        try std.testing.expectEqual(.idle, run.control.tick_v1.phase);
        try std.testing.expect(!run.owner.control_guard.load(.acquire));
        try std.testing.expect(!run.control.control_active.load(.acquire));
        if (fail_planning) {
            const accepted = (try run.owner.pollReceiptV1()).?;
            try std.testing.expectEqual(start, accepted.ticket);
            try std.testing.expect(accepted.event == .accepted);
            const rejected = (try run.owner.pollReceiptV1()).?;
            try std.testing.expectEqual(start, rejected.ticket);
            try std.testing.expect(rejected.event == .terminal);
            try std.testing.expect(rejected.event.terminal == .rejected);
            try std.testing.expectEqual(.resource_limit, rejected.event.terminal.rejected);
            try std.testing.expect((try run.owner.pollReceiptV1()) == null);
        }
    }
}

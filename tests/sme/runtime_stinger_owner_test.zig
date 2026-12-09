//! Real public resident-stinger owner consumers. Source-only until named gates.
const std = @import("std");
const audio = @import("bugu_audio");
const rt = audio.runtime;
const music = audio.music;
const bank = @import("sme-bank");
const compiler = @import("sme-compiler");
const producer = @import("sme-music-policy-compiler");
const pf = @import("sme-music-policy-fixture");
const base = @import("sme-bus-bank-fixture");
const f = @import("sme-runtime-v1-fixture");
const t = std.testing;
const a = t.allocator;
const stinger = music.StingerId.fromName("early-sfx-entry") catch unreachable;
const Overrides = producer.source.defaults.StingerOverride;
fn build(overrides: Overrides) !compiler.BuildResult {
    const session = try pf.Session.create(a, false);
    defer session.deinit();
    const source = try base.stereoSource(a, rt.channel_layout.mono);
    defer a.free(source);
    const text = try std.mem.concat(a, u8, &.{ source, "\n[[graph_edges]]\nid=\"stinger-foreign-sfx\"\nsource=\"dialogue\"\ndestination=\"output\"\n" });
    defer a.free(text);
    const ast = try compiler.parse(a, text);
    session.ast.deinit();
    session.ast = ast;
    session.ast.metadata.required_capabilities |= bank.schema.bit(.music_policy_v1);
    // Typed authored cue before normal media/tempo/compiler passes, never an
    // edit to a compiled bank or a substitute for real prepared source PCM.
    const cues = try session.ast.arena.allocator().dupe(bank.schema.Cue, session.ast.tables.cues);
    cues[4].kind = .stinger;
    session.ast.tables.cues = cues;
    const rows = [_]producer.source.Stinger{.{ .key = cues[4].key, .segment = 2, .cue = 4, .overrides = overrides }};
    try producer.attach(&session.ast, .{ .sample_rate = 48000, .max_stingers = 4, .platform = .{ .stinger = .{ .sync = .immediate, .conflict = .@"defer", .max_polyphony = 1, .repeat_frames = 0, .deadline_frames = 20000, .duck_preset = @as(?u64, null) } }, .stingers = &rows });
    return session.build();
}
fn load(run: *f.Run, bytes: []const u8) !void {
    const ticket = try run.owner.loadBank(bytes);
    try t.expect(try run.owner.workerOneV1());
    for (0..16) |_| {
        try run.pump();
        const status = try run.owner.pollLoad(ticket);
        if (status == .failed) return error.LoadFailed;
        if (status == .ready) {
            run.bank = status.ready.bank;
            try run.owner.acknowledgeLoad(ticket);
            return;
        }
        if ((try run.owner.loadProgressV1(ticket)).render_permitted) try advance(run, 64);
    }
    return error.LoadDidNotComplete;
}
fn create(bytes: []const u8) !*f.Run {
    const run = try f.Run.create(.{ .control_driver = .integrated, .policy_support = .resident_stinger_v1, .quantum_frames = 64 });
    errdefer finish(run);
    try load(run, bytes);
    return run;
}
fn finish(run: *f.Run) void {
    run.finish() catch |err| std.debug.print("stinger cleanup: {s}\n", .{@errorName(err)});
}
fn advance(run: *f.Run, frames: u32) !void {
    const pcm = try run.render(frames);
    a.free(pcm);
}
fn waitPhase(run: *f.Run, ticket: music.MusicRequestTicketV1) !music.PhaseReceipt {
    for (0..400) |_| {
        try run.pump();
        while (try run.owner.pollReceiptV1()) |receipt| if (std.meta.eql(receipt.ticket, ticket) and receipt.event == .terminal) {
            try t.expect(receipt.event.terminal == .executed);
            return receipt.event.terminal.executed;
        };
        try advance(run, 64);
    }
    return error.MissingExecution;
}
fn trigger(run: *f.Run) !music.MusicRequestTicketV1 {
    return run.owner.submitV1(run.bank.?, .{ .trigger_stinger = stinger });
}
fn waitDrained(run: *f.Run, ticket: music.MusicRequestTicketV1) !music.MusicStingerLifetimeV1 {
    for (0..400) |_| {
        try run.pump();
        const value = try run.owner.stingerLifetimeV1(ticket);
        if (value.physical_drained) return value;
        try advance(run, 64);
    }
    return error.StingerDidNotDrain;
}
fn sfx(run: *f.Run) !rt.InstanceHandle {
    const sound = try run.owner.acquireSoundV1(run.bank.?, base.sound_sfx);
    defer sound.release();
    const instance = try run.control.reserveInstance();
    try run.control.submitPlay(.{ .instance = instance, .owner = sound.owner, .params = .{ .loop = true } });
    try run.pump();
    return instance;
}
fn expectSfx(run: *f.Run, instance: rt.InstanceHandle) !void {
    const snapshot = run.control.acquireSnapshot();
    defer snapshot.release();
    for (snapshot.snapshot.voices[0..snapshot.snapshot.voice_count]) |voice| if (voice.instance.eql(instance)) return;
    return error.ForeignSfxStopped;
}

test "resident stinger profile uses real bootstrap while duck-only admission remains closed" {
    var built = try build(.{});
    defer built.deinit();
    const disabled = try f.Run.create(.{ .control_driver = .integrated, .policy_support = .duck_v1 });
    defer finish(disabled);
    const ticket = try disabled.owner.loadBank(built.bytes);
    try t.expect(try disabled.owner.workerOneV1());
    const status = try disabled.owner.pollLoad(ticket);
    try t.expect(status == .failed and status.failed == .unsupported_capability);
    try disabled.owner.acknowledgeLoad(ticket);
    const run = try create(built.bytes);
    defer finish(run);
    try t.expect(!music.capabilities.full_runtime);
    try t.expect(run.renderer.renderFrame() > 0);
}

test "public stinger natural terminal retains exact phase incarnation and real PCM" {
    var built = try build(.{});
    defer built.deinit();
    const run = try create(built.bytes);
    defer finish(run);
    const ticket = try trigger(run);
    const phase = try waitPhase(run, ticket);
    const pcm = try run.render(600);
    defer a.free(pcm);
    try t.expect(f.peak(pcm) > 0);
    const value = try waitDrained(run, ticket);
    try t.expectEqualDeep(phase, value.start_phase.?);
    try t.expectEqual(.natural, value.terminal.?.reason);
    try t.expectEqual(phase.effective_frame + base.segment_frames, value.terminal.?.boundary_frame);
    try t.expectEqual(@as(?u64, value.terminal.?.boundary_frame - 1), value.terminal.?.last_sample_frame);
    try t.expectError(error.InvalidHandle, run.owner.acknowledgeStingerV1(ticket, value.incarnation + 1));
    try run.owner.acknowledgeStingerV1(ticket, value.incarnation);
    try t.expectError(error.InvalidHandle, run.owner.stingerLifetimeV1(ticket));
    const next = try trigger(run);
    _ = try waitPhase(run, next);
    try t.expect((try run.owner.stingerLifetimeV1(next)).incarnation > value.incarnation);
}

test "retained public stinger deferral keeps original request Position through real natural release" {
    var built = try build(.{});
    defer built.deinit();
    const run = try create(built.bytes);
    defer finish(run);
    const first = try trigger(run);
    _ = try waitPhase(run, first);
    const second = try trigger(run);
    try run.pump();
    const original = try run.owner.stingerLifetimeV1(second);
    try run.pump();
    try t.expect((try run.owner.stingerLifetimeV1(second)).start_phase == null);
    _ = try waitDrained(run, first);
    const phase = try waitPhase(run, second);
    const result = try run.owner.stingerLifetimeV1(second);
    try t.expectEqualDeep(original.accepted, result.accepted);
    try t.expectEqualDeep(second, result.trigger_ticket);
    try t.expect(result.last_retry.?.accepted_control_frame >= original.accepted.accepted_control_frame);
    try t.expect(phase.effective_frame <= original.accepted.accepted_control_frame + 20000);
}

test "public replace proposal lowers an actual atomic old-stop and new-start phase" {
    var built = try build(.{ .conflict = .replace });
    defer built.deinit();
    const run = try create(built.bytes);
    defer finish(run);
    const old = try trigger(run);
    _ = try waitPhase(run, old);
    const fresh = try trigger(run);
    const phase = try waitPhase(run, fresh);
    const retired = try waitDrained(run, old);
    try t.expectEqual(.stopped, retired.terminal.?.reason);
    try t.expectEqual(phase.effective_frame, retired.terminal.?.boundary_frame);
    const pcm = try run.render(600);
    defer a.free(pcm);
    try t.expect(f.peak(pcm) > 0);
    try t.expect((try run.owner.stingerLifetimeV1(fresh)).terminal == null);
}

test "public music stop waits for owned stinger drain and preserves the same audible foreign SFX" {
    var built = try build(.{});
    defer built.deinit();
    const run = try create(built.bytes);
    defer finish(run);
    _ = try waitPhase(run, try run.owner.start(run.bank.?, base.state_calm));
    const instance = try sfx(run);
    const st = try trigger(run);
    _ = try waitPhase(run, st);
    const stop = try run.owner.submitV1(run.bank.?, .{ .stop = .emergency_ramp });
    const phase = try waitPhase(run, stop);
    const value = try run.owner.stingerLifetimeV1(st);
    try t.expect(value.physical_drained);
    try t.expectEqual(.stopped, value.terminal.?.reason);
    try t.expect(phase.effective_frame <= run.renderer.renderFrame());
    try expectSfx(run, instance);
    const pcm = try run.render(600);
    defer a.free(pcm);
    try t.expect(f.peak(pcm) > 0);
    try expectSfx(run, instance);
}

test "public shutdown publishes real stinger terminal and retires its source without result acknowledgement" {
    var built = try build(.{});
    defer built.deinit();
    const run = try create(built.bytes);
    defer finish(run);
    const st = try trigger(run);
    _ = try waitPhase(run, st);
    try run.owner.shutdown();
    try advance(run, 256);
    const value = try waitDrained(run, st);
    try t.expectEqual(.shutdown, value.terminal.?.reason);
    try t.expect(value.terminal.?.boundary_frame <= run.renderer.renderFrame());
    try t.expectError(error.RuntimeStopped, trigger(run));
}

test "public pause retains a future stinger ticket for actual reprepare after resume" {
    var built = try build(.{ .sync = .next_bar });
    defer built.deinit();
    const run = try create(built.bytes);
    defer finish(run);
    _ = try waitPhase(run, try run.owner.start(run.bank.?, base.state_calm));
    const st = try trigger(run);
    try run.pump();
    const original = try run.owner.stingerLifetimeV1(st);
    try run.pump(); // Real future block, no fabricated phase.
    const pause = try run.owner.submitV1(run.bank.?, .pause);
    _ = try waitPhase(run, pause);
    try advance(run, 600);
    try run.pump();
    const paused = try run.owner.stingerLifetimeV1(st);
    try t.expect(paused.start_phase == null and !paused.physical_drained);
    try t.expectEqualDeep(original.accepted, paused.accepted);
    _ = try waitPhase(run, try run.owner.submitV1(run.bank.?, .@"resume"));
    const phase = try waitPhase(run, st);
    const resumed = try run.owner.stingerLifetimeV1(st);
    try t.expectEqualDeep(original.accepted, resumed.accepted);
    try t.expectEqualDeep(st, resumed.trigger_ticket);
    try t.expectEqualDeep(phase, resumed.start_phase.?);
    try t.expect(phase.token.transport_epoch.value() > 1);
}

test "already executed public stinger finishes during music pause with foreign SFX still advancing" {
    var built = try build(.{});
    defer built.deinit();
    const run = try create(built.bytes);
    defer finish(run);
    _ = try waitPhase(run, try run.owner.start(run.bank.?, base.state_calm));
    const instance = try sfx(run);
    const st = try trigger(run);
    const phase = try waitPhase(run, st);
    _ = try waitPhase(run, try run.owner.submitV1(run.bank.?, .pause));
    const paused_frame = run.renderer.renderFrame();
    const result = try waitDrained(run, st);
    try t.expectEqual(.natural, result.terminal.?.reason);
    try t.expectEqual(phase.effective_frame + base.segment_frames, result.terminal.?.boundary_frame);
    try t.expect(run.renderer.renderFrame() > paused_frame);
    try t.expectEqual(.paused, (try run.owner.snapshotV1()).state);
    try expectSfx(run, instance);
    const pcm = try run.render(600);
    defer a.free(pcm);
    try t.expect(f.peak(pcm) > 0);
}

const TicketFacts = struct {
    ticket: music.MusicRequestTicketV1,
    accepted: usize = 0,
    terminals: usize = 0,
    phase: ?music.PhaseReceipt = null,
    rejected: ?music.MusicRuntimeFailureV1 = null,
    fn observe(self: *@This(), receipt: music.MusicRuntimeReceiptV1) void {
        if (!std.meta.eql(receipt.ticket, self.ticket)) return;
        switch (receipt.event) {
            .accepted => self.accepted += 1,
            .terminal => |terminal| {
                self.terminals += 1;
                switch (terminal) {
                    .executed => |phase| self.phase = phase,
                    .rejected => |failure| self.rejected = failure,
                    .unchanged, .cancelled_before_entry => {},
                    .control_applied => unreachable,
                }
            },
        }
    }
};
fn collectFacts(run: *f.Run, left: *TicketFacts, right: *TicketFacts) !void {
    while (try run.owner.pollReceiptV1()) |receipt| {
        left.observe(receipt);
        right.observe(receipt);
    }
}
/// Render actually executes after policy phase collection and before this tick's
/// cancellation preparation. The next cancellation must acquire a real too-late
/// result; neither its phase nor the old request terminal is manufactured.
const LateVictim = struct {
    run: *f.Run,
    called: bool = false,
    failure: ?anyerror = null,
    fn call(raw: *anyopaque, stage: music.MusicRuntime.CollectStage) void {
        const self: *@This() = @ptrCast(@alignCast(raw));
        if (stage != .after_frame_observation or self.called) return;
        self.called = true;
        for (0..3) |_| advance(self.run, 64) catch |err| {
            self.failure = err;
            return;
        };
    }
};

test "pending stinger replacement retains exact victim until actual cancellation or late execution drains" {
    for ([_]bool{ false, true }) |execute_before_cancel| {
        var built = try build(.{ .conflict = .replace });
        defer built.deinit();
        const run = try create(built.bytes);
        defer finish(run);
        const old = try trigger(run);
        try run.pump(); // Accept the original request.
        try run.pump(); // Publish its real future start; Render has not run.
        const old_slot = run.owner.policy_storage.?.slotForTicket(old).?;
        try t.expect(old_slot.data.stinger.begin != null);
        const old_incarnation = old_slot.incarnation;
        const successor = try trigger(run);
        try run.pump(); // Accept successor without relabeling the old request.
        const accepted = (try run.owner.stingerLifetimeV1(successor)).accepted;
        try run.pump(); // Select the genuinely pending victim.
        const next_slot = run.owner.policy_storage.?.slotForTicket(successor).?;
        const dependency = next_slot.data.stinger.waiting_victim.?;
        try t.expectEqualDeep(old, dependency.ticket);
        try t.expectEqual(old_incarnation, dependency.incarnation);
        try t.expect(next_slot.data.stinger.group == null and next_slot.data.stinger.begin == null);
        try t.expectError(error.DrainPending, run.owner.acknowledgeStingerV1(old, old_incarnation));
        var late: LateVictim = .{ .run = run };
        if (execute_before_cancel) run.owner.test_collect_hook = .{ .context = &late, .call = LateVictim.call };
        defer run.owner.test_collect_hook = null;
        try run.pump(); // Real cancel request, including the forced losing race.
        run.owner.test_collect_hook = null;
        if (late.failure) |err| return err;
        try t.expectEqual(execute_before_cancel, late.called);
        try t.expect(old_slot.data.stinger.begin.?.cancellation != null);
        try t.expect(next_slot.data.stinger.group == null);
        var first: TicketFacts = .{ .ticket = old };
        var second: TicketFacts = .{ .ticket = successor };
        try collectFacts(run, &first, &second);
        var observed_drain = false;
        for (0..100) |_| {
            try advance(run, 64);
            try run.pump();
            try collectFacts(run, &first, &second);
            const victim = try run.owner.stingerLifetimeV1(old);
            const current = try run.owner.stingerLifetimeV1(successor);
            try t.expectEqualDeep(accepted, current.accepted);
            if (!victim.physical_drained) {
                try t.expect(next_slot.data.stinger.group == null);
                try t.expect(current.start_phase == null);
            } else {
                // A terminal alone did not release the prepared group/blocks.
                try t.expect(old_slot.data.stinger.group == null and old_slot.data.stinger.begin == null and old_slot.data.stinger.end == null);
                observed_drain = true;
            }
            if (second.terminals != 0) break;
        }
        try t.expect(observed_drain);
        try t.expectEqual(@as(usize, 1), first.accepted);
        try t.expectEqual(@as(usize, 1), first.terminals);
        try t.expectEqual(@as(usize, 1), second.accepted);
        try t.expectEqual(@as(usize, 1), second.terminals);
        try t.expect(second.phase != null and second.rejected == null);
        const victim = try run.owner.stingerLifetimeV1(old);
        if (execute_before_cancel) {
            try t.expect(first.phase != null and first.rejected == null);
            try t.expectEqualDeep(first.phase.?, victim.start_phase.?);
            try t.expectEqual(.stopped, victim.terminal.?.reason);
            try t.expect(second.phase.?.effective_frame >= victim.terminal.?.boundary_frame);
        } else try t.expect(first.phase == null and first.rejected != null);
        try t.expect(next_slot.data.stinger.waiting_victim == null);
        try run.owner.acknowledgeStingerV1(old, old_incarnation);
        const reused = try trigger(run);
        try run.pump();
        const reused_slot = run.owner.policy_storage.?.slotForTicket(reused).?;
        try t.expect(reused_slot == old_slot);
        try t.expect(reused_slot.incarnation > old_incarnation);
        try t.expectError(error.InvalidHandle, run.owner.acknowledgeStingerV1(old, old_incarnation));
        _ = try waitPhase(run, reused);
        const pcm = try run.render(600);
        defer a.free(pcm);
        try t.expect(f.peak(pcm) > 0);
    }
}

test "pending replacement timeout preserves its original deadline while the victim retires independently" {
    var built = try build(.{ .conflict = .replace, .deadline_frames = 256 });
    defer built.deinit();
    const run = try create(built.bytes);
    defer finish(run);
    const old = try trigger(run);
    try run.pump();
    try run.pump();
    const successor = try trigger(run);
    try run.pump();
    const original = try run.owner.stingerLifetimeV1(successor);
    try run.pump();
    try t.expect(run.owner.policy_storage.?.slotForTicket(successor).?.data.stinger.waiting_victim != null);
    // Real Render passes both the old start and the original successor deadline.
    // Its retained lifetime must not restart at the later observed frontier.
    try advance(run, 320);
    try run.pump();
    const expired = try run.owner.stingerLifetimeV1(successor);
    try t.expectEqualDeep(original.accepted, expired.accepted);
    try t.expectEqual(.deadline, expired.policy_reason.?);
    try t.expectEqual(.cancelled, expired.preparation_failure.?);
    try t.expect(expired.start_phase == null and expired.physical_drained);
    try t.expect(run.owner.policy_storage.?.slotForTicket(successor).?.data.stinger.waiting_victim == null);
    var first: TicketFacts = .{ .ticket = old };
    var second: TicketFacts = .{ .ticket = successor };
    try collectFacts(run, &first, &second);
    const retired = try waitDrained(run, old);
    try collectFacts(run, &first, &second);
    try t.expectEqual(.stopped, retired.terminal.?.reason);
    try t.expect(first.phase != null);
    try t.expectEqual(@as(usize, 1), first.terminals);
    try t.expectEqual(@as(usize, 1), second.terminals);
    try t.expectEqual(.cancelled, second.rejected.?);
    try advance(run, 600);
    try run.pump();
    try collectFacts(run, &first, &second);
    try t.expectEqual(@as(usize, 1), second.terminals);
    try t.expectEqualDeep(original.accepted, (try run.owner.stingerLifetimeV1(successor)).accepted);
}

fn expectPendingUnchanged(run: *f.Run, ticket: music.MusicRequestTicketV1, before: music.MusicStingerLifetimeV1, block: rt.scheduler.Handle) !void {
    const slot = run.owner.policy_storage.?.slotForTicket(ticket).?;
    try t.expectEqualDeep(before, try run.owner.stingerLifetimeV1(ticket));
    try t.expectEqualDeep(block, slot.data.stinger.begin.?.block);
    try t.expect(!slot.data.stinger.reprepare and !slot.data.stinger.stop_requested);
    try t.expect(slot.data.stinger.begin.?.cancellation == null);
}

test "rejected Ready lifecycle requests leave the exact pending stinger and original deadline untouched" {
    for ([_]music.MusicRequestPayload{ .pause, .@"resume" }) |invalid| {
        var built = try build(.{ .deadline_frames = 128 });
        defer built.deinit();
        const run = try create(built.bytes);
        defer finish(run);
        const st = try trigger(run);
        try run.pump();
        try run.pump();
        const original = try run.owner.stingerLifetimeV1(st);
        const block = run.owner.policy_storage.?.slotForTicket(st).?.data.stinger.begin.?.block;
        const bad = try run.owner.submitV1(run.bank.?, invalid);
        try run.pump();
        try expectPendingUnchanged(run, st, original, block);
        try run.pump(); // Rejection cannot cause a delayed cancellation either.
        try expectPendingUnchanged(run, st, original, block);
        var first: TicketFacts = .{ .ticket = st };
        var second: TicketFacts = .{ .ticket = bad };
        try collectFacts(run, &first, &second);
        try t.expectEqual(@as(usize, 1), second.accepted);
        try t.expectEqual(@as(usize, 1), second.terminals);
        try t.expectEqual(.invalid_state, second.rejected.?);
        try t.expectEqual(.ready, (try run.owner.snapshotV1()).state);
        const pcm = try run.render(192);
        defer a.free(pcm);
        try run.pump();
        try collectFacts(run, &first, &second);
        try t.expectEqual(@as(usize, 1), first.accepted);
        try t.expectEqual(@as(usize, 1), first.terminals);
        try t.expect(first.rejected == null);
        try t.expectEqual(original.accepted.accepted_control_frame + 128, first.phase.?.effective_frame);
        try t.expect(f.peak(pcm) > 0);
        try t.expectEqualDeep(original.accepted, (try run.owner.stingerLifetimeV1(st)).accepted);
    }
}

test "rejected pause counter preflight cannot revoke an already published stinger" {
    var built = try build(.{ .deadline_frames = 128 });
    defer built.deinit();
    const run = try create(built.bytes);
    defer finish(run);
    _ = try waitPhase(run, try run.owner.start(run.bank.?, base.state_calm));
    const st = try trigger(run);
    try run.pump();
    try run.pump();
    const original = try run.owner.stingerLifetimeV1(st);
    const block = run.owner.policy_storage.?.slotForTicket(st).?.data.stinger.begin.?.block;
    const previous = run.owner.generation.?.director.?.request_epoch;
    run.owner.generation.?.director.?.request_epoch = std.math.maxInt(u64);
    defer run.owner.generation.?.director.?.request_epoch = previous;
    const bad = try run.owner.submitV1(run.bank.?, .pause);
    try t.expectError(error.ResourceLimitExceeded, run.pump());
    run.owner.generation.?.director.?.request_epoch = previous;
    try expectPendingUnchanged(run, st, original, block);
    try t.expectEqual(.playing, (try run.owner.snapshotV1()).state);
    try t.expect(!run.owner.generation.?.director.?.paused);
    var first: TicketFacts = .{ .ticket = st };
    var second: TicketFacts = .{ .ticket = bad };
    try collectFacts(run, &first, &second);
    try t.expectEqual(@as(usize, 1), second.accepted);
    try t.expectEqual(@as(usize, 1), second.terminals);
    try t.expectEqual(.resource_limit, second.rejected.?);
    try run.pump();
    try expectPendingUnchanged(run, st, original, block);
    try advance(run, 192);
    try run.pump();
    try collectFacts(run, &first, &second);
    try t.expectEqual(@as(usize, 1), first.accepted);
    try t.expectEqual(@as(usize, 1), first.terminals);
    try t.expectEqual(original.accepted.accepted_control_frame + 128, first.phase.?.effective_frame);
    try t.expectEqualDeep(original.accepted, (try run.owner.stingerLifetimeV1(st)).accepted);
}

test "public emergency stop renders the exact 32 frame stinger envelope before physical terminal" {
    var built = try build(.{});
    defer built.deinit();
    const run = try create(built.bytes);
    defer finish(run);
    const reference = try create(built.bytes);
    defer finish(reference);
    const st = try trigger(run);
    const started = try waitPhase(run, st);
    const reference_start = try waitPhase(reference, try trigger(reference));
    try t.expectEqualDeep(started, reference_start);
    const stop = try run.owner.submitV1(run.bank.?, .{ .stop = .emergency_ramp });
    for (0..2) |_| {
        try run.pump();
        try reference.pump();
    }
    const before = run.renderer.renderFrame();
    try t.expectEqual(before, reference.renderer.renderFrame());
    const pcm = try run.render(256);
    defer a.free(pcm);
    const original_pcm = try reference.render(256);
    defer a.free(original_pcm);
    var first: TicketFacts = .{ .ticket = st };
    var second: TicketFacts = .{ .ticket = stop };
    for (0..4) |_| {
        try run.pump();
        try collectFacts(run, &first, &second);
    }
    const result = try run.owner.stingerLifetimeV1(st);
    const phase = second.phase.?;
    const ramp = rt.scheduler.default_profile.emergency_ramp_frames;
    try t.expectEqual(@as(u32, 32), ramp);
    try t.expectEqual(@as(usize, 1), second.accepted);
    try t.expectEqual(@as(usize, 1), second.terminals);
    try t.expect(result.physical_drained);
    try t.expectEqual(.stopped, result.terminal.?.reason);
    try t.expectEqual(phase.effective_frame + ramp, result.terminal.?.boundary_frame);
    try t.expectEqual(@as(?u64, phase.effective_frame + ramp - 1), result.terminal.?.last_sample_frame);
    // The real authored DAG has compressor lookahead3 plus longest route7.
    // Its bypasses preserve this ten-frame latency. Both dry/send paths are
    // compensated equally, so the envelope is checked against independent PCM.
    const latency = run.owner.generation.?.loaded.bus_graph.?.report.graph.latency_frames;
    try t.expectEqual(@as(u32, 10), latency);
    var audible_tail: usize = 0;
    for (pcm, original_pcm, 0..) |sample, unattenuated, i| {
        const output_frame = before + i / 2;
        const source_frame = output_frame - latency;
        const gain: f32 = if (source_frame < phase.effective_frame) 1 else if (source_frame >= phase.effective_frame + ramp) 0 else 1 - @as(f32, @floatFromInt(source_frame - phase.effective_frame)) / @as(f32, @floatFromInt(ramp));
        try t.expectApproxEqAbs(unattenuated * gain, sample, 0.0000001);
        if (source_frame >= phase.effective_frame and source_frame < phase.effective_frame + ramp and sample != 0) audible_tail += 1;
    }
    try t.expect(audible_tail >= 16); // Eight genuine nonzero source samples, stereo.
    const offset: usize = @intCast((phase.effective_frame - before) * 2);
    try t.expect(f.peak(pcm[offset..][0 .. ramp * 2]) > 0);
    try t.expectEqual(@as(f32, 0), f.peak(pcm[offset + ramp * 2 ..]));
    const silence = try run.render(192);
    defer a.free(silence);
    try t.expectEqual(@as(f32, 0), f.peak(silence));
    try run.pump();
    try collectFacts(run, &first, &second);
    try t.expectEqual(@as(usize, 1), second.terminals);
}

test "natural victim rejection reevaluates the retained request without restarting its deadline" {
    for ([_]u64{ 20000, 128 }) |deadline| {
        var built = try build(.{ .conflict = .replace, .deadline_frames = deadline });
        defer built.deinit();
        const run = try create(built.bytes);
        defer finish(run);
        const old = try trigger(run);
        // The tight-deadline variant also applies to this first victim. Give
        // its actual acceptance/preparation both legal same-frame Control turns
        // before advancing Render; do not spend64 frames of its128-frame budget.
        try run.pump();
        try run.pump();
        const old_phase = try waitPhase(run, old);
        const natural_end = old_phase.effective_frame + base.segment_frames;
        try advance(run, @intCast(natural_end - 64 - run.renderer.renderFrame()));
        try run.pump();
        try t.expect((try run.owner.stingerLifetimeV1(old)).terminal == null);
        const successor = try trigger(run);
        try run.pump();
        const original = try run.owner.stingerLifetimeV1(successor);
        try run.pump();
        const slot = run.owner.policy_storage.?.slotForTicket(successor).?;
        const first_token = slot.data.stinger.begin.?.token;
        const dependency = slot.data.stinger.prepared_victim.?;
        try t.expectEqualDeep(old, dependency.identity.ticket);
        try t.expectEqual((try run.owner.stingerLifetimeV1(old)).incarnation, dependency.identity.incarnation);
        var first: TicketFacts = .{ .ticket = successor };
        var unused: TicketFacts = .{ .ticket = old };
        var audible_after_victim: f32 = 0;
        for (0..64) |_| {
            const before = run.renderer.renderFrame();
            const pcm = try run.render(64);
            defer a.free(pcm);
            if (before >= natural_end) audible_after_victim = @max(audible_after_victim, f.peak(pcm));
            try run.pump();
            try collectFacts(run, &first, &unused);
            try t.expectEqualDeep(original.accepted, (try run.owner.stingerLifetimeV1(successor)).accepted);
            if (first.terminals != 0) break;
        }
        const actual = try run.owner.stingerLifetimeV1(successor);
        const victim = try run.owner.stingerLifetimeV1(old);
        try t.expectEqual(.natural, victim.terminal.?.reason);
        try t.expectEqual(natural_end, victim.terminal.?.boundary_frame);
        try t.expectEqualDeep(old_phase, victim.start_phase.?);
        var rejected_commands: usize = 0;
        for (run.owner.scheduleRecords()) |entry| if (entry == .event) {
            const event = entry.event;
            if (event.plan_id == first_token.plan_id.value() and event.result == .rejected) {
                try t.expect(event.reason == .invalid_state or event.reason == .invalid_handle);
                try t.expect(event.effective_frame >= natural_end);
                try t.expectEqual(@as(u64, 0), event.executed_frame);
                rejected_commands += 1;
            }
        };
        try t.expectEqual(@as(usize, 2), rejected_commands);
        try t.expectEqual(@as(usize, 1), first.accepted);
        try t.expectEqual(@as(usize, 1), first.terminals);
        try t.expectEqualDeep(successor, actual.trigger_ticket);
        if (deadline == 128) {
            try t.expectEqual(.cancelled, first.rejected.?);
            try t.expectEqual(.deadline, actual.policy_reason.?);
            try t.expect(actual.start_phase == null and actual.physical_drained);
            try t.expectEqual(@as(f32, 0), audible_after_victim);
        } else {
            try t.expect(first.rejected == null and first.phase != null);
            try t.expect(first.phase.?.token.plan_id.value() > first_token.plan_id.value());
            try t.expect(first.phase.?.effective_frame > natural_end);
            try t.expect(first.phase.?.effective_frame <= original.accepted.accepted_control_frame + deadline);
            try t.expect(audible_after_victim > 0);
        }
        try advance(run, 256);
        try run.pump();
        try collectFacts(run, &first, &unused);
        try t.expectEqual(@as(usize, 1), first.terminals);
        try t.expectEqualDeep(original.accepted, (try run.owner.stingerLifetimeV1(successor)).accepted);
    }
}

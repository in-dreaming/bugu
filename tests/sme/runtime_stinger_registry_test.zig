//! Real public stinger lifetimes composed with exact generation and Render-pin custody.
//! Source-only until this normal registered root is executed.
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

const registry = music.MusicRuntime.RegistryTesting;
const stage = music.MusicRuntime.ReloadTesting;
fn expectCredits(run: *f.Run, policy_count: u32, control_count: u64, group_count: u64) !void {
    const generation = run.owner.generation.?;
    const entry = try registry.entry(run.owner, generation.registry_handle.?);
    try t.expectEqual(policy_count, generation.policy_leases);
    try t.expectEqual(control_count, entry.control_plan_leases);
    try t.expectEqual(group_count, entry.prepared_music_groups);
    try t.expectEqual(control_count, @as(u64, generation.preparation_leases) + generation.pending_plan_leases + generation.policy_leases);
}
const PausedReturn = struct {
    renderer: *rt.RuntimeRenderer,
    group: rt.GroupHandle,
    frames: u32,
    output: [6144 * 2]f32 = undefined,
    observation: ?rt.RuntimeRenderer.GroupReleaseObservation = null,
    entered: std.atomic.Value(bool) = .init(false),
    proceed: std.atomic.Value(bool) = .init(false),
    finished: std.atomic.Value(bool) = .init(false),
    fn hook(raw: *anyopaque, observed: rt.RuntimeRenderer.GroupReleaseObservation) void {
        const self: *@This() = @ptrCast(@alignCast(raw));
        if (!observed.group.eql(self.group)) return;
        self.observation = observed;
        self.entered.store(true, .release);
        while (!self.proceed.load(.acquire)) std.atomic.spinLoopHint();
    }
    fn render(self: *@This()) void {
        self.renderer.render(self.output[0 .. self.frames * 2], self.frames, 2);
        self.finished.store(true, .release);
    }
    fn awaitEntry(self: *@This()) !void {
        while (!self.entered.load(.acquire) and !self.finished.load(.acquire)) std.atomic.spinLoopHint();
        try t.expect(self.entered.load(.acquire));
    }
};

test "public natural stinger retains policy and group credits after logical terminal until real Render return" {
    var built = try build(.{});
    defer built.deinit();
    const run = try create(built.bytes);
    defer finish(run);
    const ticket = try trigger(run);
    const phase = try waitPhase(run, ticket);
    const slot = run.owner.policy_storage.?.slotForTicket(ticket).?;
    const lease = slot.generation_lease.?;
    const group = slot.data.stinger.group.?;
    const incarnation = slot.incarnation;
    const credit = run.control.prepared_groups[group.index].generation_credit.?;
    try t.expectEqual(lease.registry, credit.registry);
    try t.expectEqual(lease.runtime_generation, credit.runtime_generation);
    try expectCredits(run, 1, 1, 1);
    var paused: PausedReturn = .{ .renderer = run.renderer, .group = group, .frames = 6144 };
    run.renderer.test_group_release_hook = .{ .context = &paused, .call = PausedReturn.hook };
    defer run.renderer.test_group_release_hook = null;
    const thread = try std.Thread.spawn(.{}, PausedReturn.render, .{&paused});
    var joined = false;
    defer if (!joined) {
        paused.proceed.store(true, .release);
        thread.join();
    };
    try paused.awaitEntry();
    try t.expectEqual(credit, paused.observation.?.generation_credit.?);
    // The hook pauses AFTER actual completion publication, before SampleOwner
    // release and the final mask return. Control may collect only logical facts.
    try run.pump();
    const held = try run.owner.stingerLifetimeV1(ticket);
    try t.expectEqual(.natural, held.terminal.?.reason);
    try t.expectEqual(phase.effective_frame + base.segment_frames, held.terminal.?.boundary_frame);
    try t.expectEqual(@as(?u64, held.terminal.?.boundary_frame - 1), held.terminal.?.last_sample_frame);
    try t.expect(!held.physical_drained);
    try t.expectEqualDeep(phase, held.start_phase.?);
    try t.expectEqual(@as(u32, 0), run.control.telemetry().live_instances);
    try t.expectEqual(@as(u16, 1), run.control.prepared_groups[group.index].render_pin_mask.load(.acquire));
    try t.expectError(error.DrainPending, run.owner.acknowledgeStingerV1(ticket, incarnation));
    try t.expectError(error.DrainPending, run.control.releaseMusicGroup(group));
    try t.expectError(error.OwnershipPending, run.owner.generations.withdraw(lease.registry));
    try t.expectError(error.DrainPending, lease.payload.requestRetirement());
    try t.expect(std.meta.eql(lease, slot.generation_lease.?));
    try expectCredits(run, 1, 1, 1);
    paused.proceed.store(true, .release);
    thread.join();
    joined = true;
    run.renderer.test_group_release_hook = null;
    try t.expect(f.peak(paused.output[0 .. paused.frames * 2]) > 0.001);
    try run.pump();
    const drained = try run.owner.stingerLifetimeV1(ticket);
    try t.expect(drained.physical_drained and slot.generation_lease == null);
    try t.expectEqualDeep(held.terminal, drained.terminal);
    try expectCredits(run, 0, 0, 0);
    // A slow observer retains a copied result only. Same bank/group slot reuse
    // cannot revive either the old policy incarnation or its terminal cell.
    try run.owner.acknowledgeStingerV1(ticket, incarnation);
    const next = try trigger(run);
    _ = try waitPhase(run, next);
    const fresh = run.owner.policy_storage.?.slotForTicket(next).?;
    try t.expect(fresh == slot and fresh.incarnation > incarnation);
    try t.expectEqual(group.index, fresh.data.stinger.group.?.index);
    try t.expect(group.generation != fresh.data.stinger.group.?.generation);
    try t.expectError(error.InvalidHandle, run.owner.stingerLifetimeV1(ticket));
    try t.expectError(error.StaleInstance, run.control.musicGroupTerminal(group));
    try expectCredits(run, 1, 1, 1);
    const pcm = try run.render(600);
    defer a.free(pcm);
    try t.expect(f.peak(pcm) > 0.001);
}

test "deferred public stinger and real staged generation conserve distinct original custody" {
    var built = try build(.{});
    defer built.deinit();
    var replacement = try build(.{ .priority = 1 });
    defer replacement.deinit();
    const run = try create(built.bytes);
    defer finish(run);
    const original_generation = run.owner.generation.?;
    const first = try trigger(run);
    _ = try waitPhase(run, first);
    const second = try trigger(run);
    try run.pump();
    try run.pump();
    const slot = run.owner.policy_storage.?.slotForTicket(second).?;
    const before = try run.owner.stingerLifetimeV1(second);
    const lease = slot.generation_lease.?;
    try t.expect(slot.data.stinger.group == null and slot.data.stinger.begin == null);
    try t.expect(before.start_phase == null and !before.physical_drained);
    try expectCredits(run, 2, 2, 1);
    const candidate_ticket = try stage.begin(run.owner, run.bank.?, replacement.bytes);
    try t.expect(try run.owner.workerOneV1());
    const prepared = try stage.poll(run.owner, candidate_ticket);
    try t.expect(prepared == .assets_prepared);
    const view = try registry.view(run.owner);
    const candidate = try registry.entry(run.owner, view.candidate.?);
    try t.expect(candidate.runtime_generation.value() != lease.runtime_generation);
    try t.expectEqual(@as(u64, 1), candidate.control_plan_leases);
    try t.expect(!std.mem.eql(u8, &candidate.content_hash, &lease.bank_content_hash));
    try t.expect(run.owner.generation.? == original_generation);
    try t.expect(std.meta.eql(lease, slot.generation_lease.?));
    try t.expectEqualDeep(before.accepted, (try run.owner.stingerLifetimeV1(second)).accepted);
    try expectCredits(run, 2, 3, 1); // two policies + one actual source-preparation credit
    try t.expectError(error.DrainPending, original_generation.requestRetirement());
    _ = try waitPhase(run, try run.owner.submitV1(run.bank.?, .{ .stop = .emergency_ramp }));
    const stopped = try run.owner.stingerLifetimeV1(first);
    const deferred = try run.owner.stingerLifetimeV1(second);
    try t.expect(stopped.physical_drained and deferred.physical_drained);
    try t.expectEqual(.cancelled, deferred.preparation_failure.?);
    try t.expectEqualDeep(before.accepted, deferred.accepted);
    try t.expectEqualDeep(second, deferred.trigger_ticket);
    try t.expect(slot.generation_lease == null);
    try expectCredits(run, 0, 1, 0);
    _ = try stage.abort(run.owner, candidate_ticket);
    try t.expectError(error.InvalidHandle, registry.entry(run.owner, view.candidate.?));
    try expectCredits(run, 0, 0, 0);
    try t.expectEqualDeep(stopped, try run.owner.stingerLifetimeV1(first));
    try t.expectEqualDeep(deferred, try run.owner.stingerLifetimeV1(second));
    try run.owner.acknowledgeStingerV1(first, stopped.incarnation);
    try run.owner.acknowledgeStingerV1(second, deferred.incarnation);
    try stage.acknowledge(run.owner, candidate_ticket);
}

test "public stinger actual plan exhaustion returns original policy credit once without a group" {
    var built = try build(.{});
    defer built.deinit();
    const run = try create(built.bytes);
    defer finish(run);
    const ticket = try trigger(run);
    try run.pump();
    const slot = run.owner.policy_storage.?.slotForTicket(ticket).?;
    const original = try run.owner.stingerLifetimeV1(ticket);
    try expectCredits(run, 1, 1, 0);
    {
        const next_plan = run.owner.next_plan_id;
        defer run.owner.next_plan_id = next_plan;
        run.owner.next_plan_id = std.math.maxInt(u64);
        try run.pump();
    }
    const failed = try run.owner.stingerLifetimeV1(ticket);
    try t.expectEqual(.resource_limit, failed.preparation_failure.?);
    try t.expect(failed.physical_drained and failed.start_phase == null and failed.terminal == null);
    try t.expectEqualDeep(original.accepted, failed.accepted);
    try t.expect(slot.generation_lease == null and slot.data.stinger.group == null and slot.data.stinger.begin == null);
    try expectCredits(run, 0, 0, 0);
    var accepted: usize = 0;
    var rejected: usize = 0;
    while (try run.owner.pollReceiptV1()) |receipt| if (std.meta.eql(receipt.ticket, ticket)) switch (receipt.event) {
        .accepted => accepted += 1,
        .terminal => |terminal| {
            try t.expect(terminal == .rejected and terminal.rejected == .resource_limit);
            rejected += 1;
        },
    };
    try t.expectEqual(@as(usize, 1), accepted);
    try t.expectEqual(@as(usize, 1), rejected);
    for (0..3) |_| try run.pump();
    try t.expect((try run.owner.pollReceiptV1()) == null);
    try expectCredits(run, 0, 0, 0);
    try run.owner.acknowledgeStingerV1(ticket, failed.incarnation);
    const next = try trigger(run);
    _ = try waitPhase(run, next);
    try expectCredits(run, 1, 1, 1);
}

const LeaseChecks = struct {
    owner: *music.MusicRuntime,
    ticket: music.MusicRequestTicketV1,
    checked: u32 = 0,
    failure: ?anyerror = null,
    fn call(raw: *anyopaque, tick_stage: music.MusicRuntime.TickStage) void {
        if (tick_stage != .after_prepare) return;
        const self: *@This() = @ptrCast(@alignCast(raw));
        self.check() catch |err| {
            self.failure = err;
        };
    }
    fn check(self: *@This()) !void {
        const slot = self.owner.policy_storage.?.slotForTicket(self.ticket).?;
        const lease = slot.generation_lease.?;
        try t.expect((try self.owner.retainedPolicyGeneration(self.owner.control, self.ticket)).? == lease.payload);
        const before = (try self.owner.generations.get(lease.registry)).control_plan_leases;
        var bad = lease;
        bad.registry.incarnation += 1;
        try t.expectError(error.InvalidState, lease.payload.releasePolicy(bad));
        bad = lease;
        bad.runtime_generation += 1;
        try t.expectError(error.InvalidState, lease.payload.releasePolicy(bad));
        bad = lease;
        bad.authored_generation += 1;
        try t.expectError(error.InvalidState, lease.payload.releasePolicy(bad));
        bad = lease;
        bad.bank_content_hash[0] ^= 1;
        try t.expectError(error.InvalidState, lease.payload.releasePolicy(bad));
        try t.expectEqual(before, (try self.owner.generations.get(lease.registry)).control_plan_leases);
        try t.expect(std.meta.eql(lease, slot.generation_lease.?));
        self.checked += 1;
    }
};
test "retained public policy binding rejects stale registry and resource identities without debiting credit" {
    var built = try build(.{});
    defer built.deinit();
    const run = try create(built.bytes);
    defer finish(run);
    const ticket = try trigger(run);
    try run.pump();
    var checks: LeaseChecks = .{ .owner = run.owner, .ticket = ticket };
    run.owner.test_tick_hook = .{ .context = &checks, .call = LeaseChecks.call };
    defer run.owner.test_tick_hook = null;
    try run.pump();
    run.owner.test_tick_hook = null;
    if (checks.failure) |err| return err;
    try t.expectEqual(@as(u32, 1), checks.checked);
    try expectCredits(run, 1, 1, 1);
    const phase = try waitPhase(run, ticket);
    const drained = try waitDrained(run, ticket);
    try t.expectEqual(phase.effective_frame + base.segment_frames, drained.terminal.?.boundary_frame);
    try expectCredits(run, 0, 0, 0);
    try run.owner.acknowledgeStingerV1(ticket, drained.incarnation);
}

test "public stinger-only stop cannot report Ready while final physical return is held and SFX stays audible" {
    var built = try build(.{});
    defer built.deinit();
    const run = try create(built.bytes);
    defer finish(run);
    const instance = try sfx(run);
    const ticket = try trigger(run);
    _ = try waitPhase(run, ticket);
    const slot = run.owner.policy_storage.?.slotForTicket(ticket).?;
    const group = slot.data.stinger.group.?;
    const stop = try run.owner.submitV1(run.bank.?, .{ .stop = .emergency_ramp });
    try run.pump();
    try run.pump();
    try t.expect(slot.data.stinger.end != null);
    var paused: PausedReturn = .{ .renderer = run.renderer, .group = group, .frames = 512 };
    run.renderer.test_group_release_hook = .{ .context = &paused, .call = PausedReturn.hook };
    defer run.renderer.test_group_release_hook = null;
    const thread = try std.Thread.spawn(.{}, PausedReturn.render, .{&paused});
    var joined = false;
    defer if (!joined) {
        paused.proceed.store(true, .release);
        thread.join();
    };
    try paused.awaitEntry();
    try run.pump();
    const held = try run.owner.stingerLifetimeV1(ticket);
    const actual_stop = run.owner.policy_storage.?.cleanup_phase.?;
    try t.expectEqual(.stopped, held.terminal.?.reason);
    try t.expectEqual(actual_stop.effective_frame + rt.scheduler.default_profile.emergency_ramp_frames, held.terminal.?.boundary_frame);
    try t.expectEqual(@as(?u64, held.terminal.?.boundary_frame - 1), held.terminal.?.last_sample_frame);
    try t.expect(!held.physical_drained);
    try t.expectEqual(.stopping, (try run.owner.snapshotV1()).state);
    try expectCredits(run, 1, 1, 1);
    var accepted: usize = 0;
    while (try run.owner.pollReceiptV1()) |receipt| if (std.meta.eql(receipt.ticket, stop)) {
        try t.expect(receipt.event == .accepted);
        accepted += 1;
    };
    try t.expectEqual(@as(usize, 1), accepted);
    try expectSfx(run, instance);
    paused.proceed.store(true, .release);
    thread.join();
    joined = true;
    run.renderer.test_group_release_hook = null;
    try run.pump();
    var terminals: usize = 0;
    while (try run.owner.pollReceiptV1()) |receipt| if (std.meta.eql(receipt.ticket, stop)) {
        try t.expect(receipt.event == .terminal and receipt.event.terminal == .executed);
        try t.expectEqualDeep(actual_stop, receipt.event.terminal.executed);
        terminals += 1;
    };
    try t.expectEqual(@as(usize, 1), terminals);
    try t.expectEqual(.ready, (try run.owner.snapshotV1()).state);
    try t.expect((try run.owner.stingerLifetimeV1(ticket)).physical_drained);
    try expectCredits(run, 0, 0, 0);
    try expectSfx(run, instance);
    const pcm = try run.render(600);
    defer a.free(pcm);
    try t.expect(f.peak(pcm) > 0.001);
    try expectSfx(run, instance);
}

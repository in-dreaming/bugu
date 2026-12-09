//! Connected resident-only B candidate. No native, graph, streaming or stress claim.
const std = @import("std");
const audio = @import("bugu_audio");
const music = audio.music;
const rt = audio.runtime;
const source = @import("sme-runtime-v1-fixture").source;
const t = std.testing;
const a = t.allocator;
const Session = audio.BoundOfflineSession;
const Config = music.MusicRuntimeConfigV1;
const BindingIdentity = music.MusicRuntime.ResidentBindingIdentityV1;
const next_state = music.MusicStateId.fromName("next-calm") catch unreachable;
const next_sound = @import("sme-bank").schema.music.hashName("next-sfx") catch unreachable;
const base_config: Config = .{ .kind = .offline, .control_driver = .integrated, .quantum_frames = 256 };

fn secondBank() ![]u8 {
    // Change real authored identities and layer gains before normal media/domain
    // compilation. Never rewrite serialized metadata or expected PCM.
    const renamed = try std.mem.replaceOwned(u8, a, source.source, "early-", "next-");
    defer a.free(renamed);
    try t.expectEqual(@as(usize, 1), std.mem.count(u8, renamed, "generation=26"));
    const generation = try std.mem.replaceOwned(u8, a, renamed, "generation=26", "generation=27");
    defer a.free(generation);
    try t.expectEqual(@as(usize, 5), std.mem.count(u8, generation, "bus=\"next-mono\"\n"));
    const gained = try std.mem.replaceOwned(u8, a, generation, "bus=\"next-mono\"\n", "bus=\"next-mono\"\ngain_db=-6\n");
    defer a.free(gained);
    return source.buildSource(a, gained);
}
const Rig = struct {
    control: *audio.ControlRuntime,
    session: *Session,
    owner: *music.MusicRuntime,
    bank: ?music.MusicBankRefV1 = null,
    rebind_ticket: ?music.MusicRuntime.ResidentRebindTicketV1 = null,
    fn create(config: Config, opt_in: bool) !*Rig {
        return createWithOwnerAllocator(config, opt_in, a);
    }
    fn createWithOwnerAllocator(config: Config, opt_in: bool, owner_allocator: std.mem.Allocator) !*Rig {
        const self = try a.create(Rig);
        errdefer a.destroy(self);
        const control = try audio.ControlRuntime.create(a);
        errdefer a.destroy(control);
        const session = Session.create(a, control, 48000, rt.channel_layout.stereo, config.quantum_frames) catch |err| {
            try control.destroy();
            return err;
        };
        errdefer session.close() catch @panic("unattached session cleanup failed");
        const owner = if (opt_in) try music.MusicRuntime.createV1WithResidentRebind(owner_allocator, control, session, config) else try music.MusicRuntime.createV1(owner_allocator, control, session.renderer(), config);
        self.* = .{ .control = control, .session = session, .owner = owner };
        return self;
    }
    fn pump(self: *Rig) !void {
        _ = try self.control.controlTickV1(rt.max_control_drain);
    }
    fn render(self: *Rig, frames: u32) !void {
        const samples = try a.alloc(f32, frames * 2);
        defer a.free(samples);
        try self.session.renderInto(samples, frames);
    }
    fn load(self: *Rig, bytes: []const u8) !void {
        const ticket = try self.owner.loadBank(bytes);
        try t.expect(try self.owner.workerOneV1());
        const status = try self.owner.pollLoad(ticket);
        try t.expect(status == .ready);
        self.bank = status.ready.bank;
        try self.owner.acknowledgeLoad(ticket);
        try t.expectError(error.InvalidHandle, self.owner.pollLoad(ticket));
    }
    fn prepare(self: *Rig, previous: BindingIdentity, bytes: []const u8) !music.MusicRuntime.ResidentRebindTicketV1 {
        const ticket = try self.owner.prepareResidentRebindV1(previous, bytes);
        self.rebind_ticket = ticket;
        return ticket;
    }
    fn ack(self: *Rig, ticket: music.MusicRuntime.ResidentRebindTicketV1) !void {
        try self.owner.ackResidentRebindV1(ticket);
        if (self.rebind_ticket) |tracked| if (std.meta.eql(tracked, ticket)) {
            self.rebind_ticket = null;
        };
    }
    fn destroy(self: *Rig) !void {
        // Failed assertions do not erase retained result credit or hide it
        // behind a later destroy error. Perform actual cancellation/ack first.
        if (self.rebind_ticket) |ticket| {
            const result = try self.owner.pollResidentRebindV1(ticket);
            if (result == .preparing) return error.DrainPending;
            if (result == .prepared) try self.owner.cancelResidentRebindV1(ticket);
            try self.ack(ticket);
        }
        try self.owner.shutdown();
        if ((try self.session.lossStatus()).lost) {
            for (0..16) |_| {
                self.pump() catch |err| {
                    if (err == error.DrainPending) continue;
                    return err;
                };
                try self.session.drainShutdown();
            }
            try self.pump();
        } else {
            for (0..10) |_| try self.pump();
            try self.render(512);
            for (0..2) |_| try self.pump();
        }
        const report = try self.owner.destroyQuiescent();
        try t.expectEqual(@as(u64, 0), report.sample_leases);
        try t.expectEqual(@as(u64, 0), report.live_instances);
        try self.session.close();
        a.destroy(self.control);
        a.destroy(self);
    }
};
fn cleanup(run: *Rig) void {
    run.destroy() catch @panic("connected rebind real cleanup incomplete");
}
const StartPcm = struct { phase: music.PhaseReceipt, samples: [256]f32 };
fn startPcm(run: *Rig, state: music.MusicStateId) !StartPcm {
    const first_frame = run.session.renderer().renderFrame();
    const capture = try a.alloc(f32, 4096 * 2);
    defer a.free(capture);
    const ticket = try run.owner.start(run.bank.?, state);
    var accepted: usize = 0;
    var executed: ?music.PhaseReceipt = null;
    for (0..16) |block| {
        try run.pump();
        try run.session.renderInto(capture[block * 512 ..][0..512], 256);
        try run.pump();
        while (try run.owner.pollReceiptV1()) |receipt| {
            try t.expectEqual(ticket, receipt.ticket);
            if (receipt.event == .accepted) accepted += 1 else {
                try t.expect(executed == null and receipt.event.terminal == .executed);
                try t.expectEqual(.executed, receipt.event.terminal.executed.outcome);
                executed = receipt.event.terminal.executed;
            }
        }
        if (executed) |phase| if (run.session.renderer().renderFrame() >= phase.effective_frame + 128) {
            try t.expectEqual(@as(usize, 1), accepted);
            try t.expectEqual(state, (try run.owner.snapshotV1()).committed_state);
            try t.expect(phase.effective_frame >= first_frame);
            const offset = (phase.effective_frame - first_frame) * 2;
            var result: StartPcm = .{ .phase = phase, .samples = undefined };
            @memcpy(&result.samples, capture[offset..][0..256]);
            var audible = false;
            for (result.samples) |sample| {
                try t.expect(std.math.isFinite(sample));
                audible = audible or sample != 0;
            }
            try t.expect(audible);
            while (try run.owner.pollPhaseReceiptV1()) |actual| try t.expectEqual(.executed, actual.outcome);
            return result;
        };
    }
    return error.StartNeverExecuted;
}
fn stop(run: *Rig) !void {
    const ticket = try run.owner.submitV1(run.bank.?, .{ .stop = .emergency_ramp });
    var accepted: usize = 0;
    var executed = false;
    for (0..32) |_| {
        try run.pump();
        try run.render(256);
        try run.pump();
        while (try run.owner.pollReceiptV1()) |receipt| {
            try t.expectEqual(ticket, receipt.ticket);
            if (receipt.event == .accepted) accepted += 1 else {
                try t.expect(!executed and receipt.event.terminal == .executed);
                try t.expectEqual(.executed, receipt.event.terminal.executed.outcome);
                executed = true;
            }
        }
        while (try run.owner.pollPhaseReceiptV1()) |phase| try t.expectEqual(.executed, phase.outcome);
        const status = try run.owner.stopProgressV1();
        if (executed and status.active_music_groups == 0 and status.retired_music_groups == 0) {
            try t.expectEqual(@as(usize, 1), accepted);
            return;
        }
    }
    return error.StopDidNotDrain;
}
fn finishUnload(run: *Rig) !void {
    for (0..32) |_| {
        try run.pump();
        try run.render(256);
        try run.pump();
        const snapshot = try run.owner.snapshotV1();
        if (snapshot.state == .uninitialized and snapshot.bank == null) {
            const drain = try run.owner.drainStatusV1();
            try t.expect(!drain.unloading);
            run.bank = null;
            return;
        }
    }
    return error.UnloadDidNotReallyComplete;
}
fn stopUnload(run: *Rig) !BindingIdentity {
    try stop(run);
    const prior = try run.owner.residentBindingIdentityV1();
    try t.expectError(error.DrainPending, run.owner.unloadBank(run.bank.?));
    try finishUnload(run);
    try t.expectEqualDeep(prior, try run.owner.residentBindingIdentityV1());
    return prior;
}
fn commitAndReady(run: *Rig, previous: BindingIdentity, bytes: []const u8) !music.MusicRuntime.ResidentCommittedBindingV1 {
    const ticket = try run.prepare(previous, bytes);
    try t.expect((try run.owner.pollResidentRebindV1(ticket)) == .prepared);
    try t.expectError(error.DrainPending, run.owner.ackResidentRebindV1(ticket));
    const token = try run.session.acquireBoundary();
    var held = true;
    defer if (held) run.session.releaseBoundary(token) catch unreachable;
    const before = try run.session.validateBoundary(token);
    const binding = try run.session.commitResidentRebindV1(token, run.owner, ticket);
    const committed = try run.owner.pollResidentRebindV1(ticket);
    try t.expect(committed == .committed_stopped);
    try t.expectEqualDeep(binding, committed.committed_stopped);
    try t.expectEqual(.loading_bank, (try run.owner.snapshotV1()).state);
    try t.expect(binding.bank.asset_generation > previous.bank.asset_generation);
    try t.expect(binding.bank.handle.generation > previous.bank.handle.generation);
    try t.expect(binding.binding_serial > previous.binding_serial);
    try t.expectEqual(previous.bank.context, binding.bank.context);
    try t.expectError(error.InvalidState, run.owner.start(binding.bank, next_state));
    try t.expectError(error.AcquisitionClosed, run.owner.submitV1(binding.bank, .{ .set_state = .{ .state = next_state } }));
    try t.expectError(error.InvalidState, run.owner.acquireSoundV1(binding.bank, next_sound));
    try t.expectError(error.InvalidState, run.session.commitResidentRebindV1(token, run.owner, ticket));
    // Result-slot lifetime is explicitly not the readiness capability lifetime.
    try run.ack(ticket);
    try t.expectError(error.InvalidHandle, run.owner.pollResidentRebindV1(ticket));
    try t.expectError(error.InvalidState, run.session.makeResidentRebindReadyV1(token, run.owner, .{ .bank = binding.bank, .binding_serial = binding.binding_serial + 1 }));
    try t.expectEqual(.loading_bank, (try run.owner.snapshotV1()).state);
    try run.session.makeResidentRebindReadyV1(token, run.owner, binding);
    try t.expectEqual(.ready, (try run.owner.snapshotV1()).state);
    try t.expectError(error.InvalidState, run.session.makeResidentRebindReadyV1(token, run.owner, binding));
    const after = try run.session.validateBoundary(token);
    try t.expectEqual(before.render_frame, after.render_frame);
    try t.expectEqual(before.render_call_sequence, after.render_call_sequence);
    try t.expectEqualDeep(before.accounting, after.accounting);
    try run.session.releaseBoundary(token);
    held = false;
    run.bank = binding.bank;
    try t.expectError(error.StaleAssetGeneration, run.owner.start(previous.bank, source.state_calm));
    return binding;
}

test "same ordinary context commits a different resident bank stopped then readiness survives ticket acknowledgement" {
    const first = try source.build(a);
    defer a.free(first);
    const second = try secondBank();
    defer a.free(second);
    const run = try Rig.create(base_config, true);
    defer cleanup(run);
    const owner = run.owner;
    const control = run.control;
    const session = run.session;
    const renderer = session.renderer();
    try run.load(first);
    const old = try startPcm(run, source.state_calm);
    const previous = try stopUnload(run);
    try t.expectError(error.UnsupportedOperation, run.owner.loadBank(second));
    const frame = renderer.renderFrame();
    try t.expect(frame != 0);
    const binding = try commitAndReady(run, previous, second);
    try t.expect(run.owner == owner and run.control == control and run.session == session and session.renderer() == renderer);
    try t.expectEqual(frame, renderer.renderFrame());
    const current = try run.owner.residentBindingIdentityV1();
    try t.expectEqual(binding.binding_serial, current.binding_serial);
    try t.expect(current.transport_epoch > previous.transport_epoch);
    const next = try startPcm(run, next_state);
    try t.expectEqual(binding.bank.asset_generation, next.phase.token.asset_generation.value());
    try t.expectEqual(current.transport_epoch, next.phase.token.transport_epoch.value());
    const ratio = std.math.pow(f32, 10, -6.0 / 20.0);
    for (old.samples, next.samples) |before, after| try t.expectApproxEqAbs(before * ratio, after, 0.00001);
}

fn expectExternal(run: *Rig, instance: rt.InstanceHandle) !void {
    const view = run.control.acquireSnapshot();
    defer view.release();
    for (view.snapshot.voices[0..view.snapshot.voice_count]) |voice| if (voice.instance.eql(instance)) return;
    return error.ExternalSfxDisappeared;
}
const external_samples = [_]f32{0.0625} ** 1024;
test "bounded bank custody and real borrowed lease delay unload while independent SFX survives same-owner replacement" {
    const first = try source.build(a);
    defer a.free(first);
    const second = try secondBank();
    defer a.free(second);
    var config = base_config;
    config.sfx_generation_custody = .bounded_v1;
    const run = try Rig.create(config, true);
    const external = a.create(rt.SampleOwner) catch |err| {
        cleanup(run);
        return err;
    };
    external.* = rt.SampleOwner.init(&external_samples) catch unreachable;
    defer {
        external.retire();
        cleanup(run); // Real global shutdown returns voices/snapshot references.
        t.expect(external.canDestroy()) catch @panic("foreign SFX custody still live");
        a.destroy(external);
    }
    const instance = try run.control.reserveInstance();
    try run.control.submitPlay(.{ .instance = instance, .owner = external, .params = .{ .loop = true, .bus = .sfx, .gain = 1, .lowpass_hz = 24000, .pan = -1 } });
    try run.pump();
    // Initial bank admission still requires renderer frame0; independent SFX
    // is prepared but its first execution shares the real initial Music render.
    try run.load(first);
    const old = try startPcm(run, source.state_calm);
    try expectExternal(run, instance);
    const lease = try run.owner.acquireSoundV1(run.bank.?, source.sound_sfx);
    var held_lease = true;
    defer if (held_lease) lease.release();
    try stop(run);
    const previous = try run.owner.residentBindingIdentityV1();
    try t.expectError(error.DrainPending, run.owner.unloadBank(run.bank.?));
    for (0..4) |_| {
        try run.pump();
        try run.render(256);
    }
    try run.pump();
    const blocked = try run.owner.drainStatusV1();
    try t.expect(blocked.unloading and blocked.sample_leases > 0);
    try t.expect((try run.owner.snapshotV1()).bank != null);
    // No drained LastBinding exists yet. This is an authentic identity failure,
    // not a fake assumption that current frame or no music group proves drain.
    try t.expectError(error.InvalidState, run.owner.prepareResidentRebindV1(previous, second));
    try expectExternal(run, instance);
    lease.release();
    held_lease = false;
    try finishUnload(run);
    try t.expectEqualDeep(previous, try run.owner.residentBindingIdentityV1());
    try t.expectEqual(@as(u64, 0), (try run.owner.memoryUsageV1()).resident_pcm_bytes);
    var sfx_only: [512]f32 = undefined;
    try run.session.renderInto(&sfx_only, 256);
    try run.pump();
    try expectExternal(run, instance);
    var audible = false;
    for (sfx_only) |sample| {
        try t.expect(std.math.isFinite(sample));
        audible = audible or sample != 0;
    }
    try t.expect(audible);
    const binding = try commitAndReady(run, previous, second);
    try expectExternal(run, instance);
    const next = try startPcm(run, next_state);
    try t.expectEqual(binding.bank.asset_generation, next.phase.token.asset_generation.value());
    try expectExternal(run, instance);
    const ratio = std.math.pow(f32, 10, -6.0 / 20.0);
    var music_changed = false;
    for (old.samples, next.samples, sfx_only[0..256]) |before, after, foreign| {
        try t.expectApproxEqAbs((before - foreign) * ratio, after - foreign, 0.00001);
        music_changed = music_changed or @abs(before - foreign) > 0.001;
    }
    try t.expect(music_changed);
}

test "cancel and failed same-content replacement retain exact result until acknowledgement without reopening old load" {
    const first = try source.build(a);
    defer a.free(first);
    const second = try secondBank();
    defer a.free(second);
    const run = try Rig.create(base_config, true);
    defer cleanup(run);
    try run.load(first);
    _ = try startPcm(run, source.state_calm);
    const previous = try stopUnload(run);
    const identical = try run.prepare(previous, first);
    const failed = try run.owner.pollResidentRebindV1(identical);
    try t.expect(failed == .failed);
    try t.expectEqual(error.SameContent, failed.failed);
    try t.expectError(error.ResidentTransactionBusy, run.owner.prepareResidentRebindV1(previous, second));
    try run.ack(identical);
    const cancelled = try run.prepare(previous, second);
    try t.expect((try run.owner.pollResidentRebindV1(cancelled)) == .prepared);
    try run.owner.cancelResidentRebindV1(cancelled);
    try t.expect((try run.owner.pollResidentRebindV1(cancelled)) == .cancelled);
    try t.expectError(error.InvalidState, run.owner.cancelResidentRebindV1(cancelled));
    const boundary = try run.session.acquireBoundary();
    var held = true;
    defer if (held) run.session.releaseBoundary(boundary) catch unreachable;
    try t.expectError(error.InvalidState, run.session.commitResidentRebindV1(boundary, run.owner, cancelled));
    try run.session.releaseBoundary(boundary);
    held = false;
    try run.ack(cancelled);
    try t.expectError(error.InvalidHandle, run.owner.pollResidentRebindV1(cancelled));
    try t.expectError(error.UnsupportedOperation, run.owner.loadBank(second));
    const binding = try commitAndReady(run, previous, second);
    // Cancellation consumed a real reservation; successful replacement does
    // not recycle that asset identity into the next valid binding.
    try t.expect(binding.bank.asset_generation >= previous.bank.asset_generation + 2);
    _ = try startPcm(run, next_state);
}

test "default ordinary owner on a bound session still cannot replace its rendered unloaded bank" {
    const first = try source.build(a);
    defer a.free(first);
    const second = try secondBank();
    defer a.free(second);
    const run = try Rig.create(base_config, false);
    defer cleanup(run);
    try run.load(first);
    _ = try startPcm(run, source.state_calm);
    try stop(run);
    try t.expectError(error.DrainPending, run.owner.unloadBank(run.bank.?));
    try finishUnload(run);
    try t.expectError(error.UnsupportedOperation, run.owner.loadBank(second));
    try t.expectError(error.UnsupportedCapability, run.owner.residentBindingIdentityV1());
}

test "real loss after committed-stopped preserves notice and cannot make the acknowledged binding ready implicitly" {
    const first = try source.build(a);
    defer a.free(first);
    const second = try secondBank();
    defer a.free(second);
    const run = try Rig.create(base_config, true);
    defer cleanup(run);
    try run.load(first);
    _ = try startPcm(run, source.state_calm);
    const previous = try stopUnload(run);
    const ticket = try run.prepare(previous, second);
    try t.expect((try run.owner.pollResidentRebindV1(ticket)) == .prepared);
    const boundary = try run.session.acquireBoundary();
    var held = true;
    defer if (held) run.session.releaseBoundary(boundary) catch unreachable;
    const before = try run.session.validateBoundary(boundary);
    const binding = try run.session.commitResidentRebindV1(boundary, run.owner, ticket);
    run.bank = binding.bank;
    try run.ack(ticket);
    try t.expectError(error.InvalidHandle, run.owner.pollResidentRebindV1(ticket));
    try t.expect(run.session.signalLost());
    try t.expect(!run.session.signalLost());
    try t.expectError(error.DeviceUnavailable, run.session.validateBoundary(boundary));
    try t.expectError(error.DeviceUnavailable, run.session.makeResidentRebindReadyV1(boundary, run.owner, binding));
    try t.expectEqual(.loading_bank, (try run.owner.snapshotV1()).state);
    try run.session.releaseBoundary(boundary);
    held = false;
    try run.session.serviceDeviceLoss(.restart_at_bar);
    const loss = try run.session.lossStatus();
    try t.expect(loss.lost and loss.pending);
    try t.expectEqual(before.accounting.device_epoch + 1, loss.epoch);
    try t.expectError(error.DrainPending, run.session.reopen(loss.epoch));
    try run.pump();
    try t.expect(run.owner.deviceEpochAcceptedV1(loss.epoch));
    try t.expectEqual(loss.epoch, (try run.owner.deviceRecoveryStatusV1()).device_epoch);
    try run.session.reopen(loss.epoch);
    // Historical ticket was acknowledged before loss. Only the current exact
    // committed BankRef+serial can authorize readiness, never a generic recovery.
    try t.expectEqual(.loading_bank, (try run.owner.snapshotV1()).state);
    try t.expectError(error.InvalidState, run.owner.acquireSoundV1(binding.bank, next_sound));
    try t.expectError(error.InvalidState, run.owner.start(binding.bank, next_state));
    try t.expectError(error.AcquisitionClosed, run.owner.submitV1(binding.bank, .{ .set_state = .{ .state = next_state } }));
    const retry = try run.session.acquireBoundary();
    var retry_held = true;
    defer if (retry_held) run.session.releaseBoundary(retry) catch unreachable;
    try run.session.makeResidentRebindReadyV1(retry, run.owner, binding);
    try run.session.releaseBoundary(retry);
    retry_held = false;
    try t.expectEqual(.ready, (try run.owner.snapshotV1()).state);
    const started = try startPcm(run, next_state);
    try t.expectEqual(binding.bank.asset_generation, started.phase.token.asset_generation.value());
    try t.expectEqual(loss.epoch, (try run.session.accountingSnapshot()).device_epoch);
}

test "prepared resident replacement cannot obtain boundary until actual pending255 is consumed" {
    const first = try source.build(a);
    defer a.free(first);
    const second = try secondBank();
    defer a.free(second);
    const run = try Rig.create(base_config, true);
    defer cleanup(run);
    try run.load(first);
    _ = try startPcm(run, source.state_calm);
    const previous = try stopUnload(run);
    const ticket = try run.prepare(previous, second);
    try t.expect((try run.owner.pollResidentRebindV1(ticket)) == .prepared);
    var one: [2]f32 = undefined;
    try run.session.renderInto(&one, 1);
    const pending = try run.session.accountingSnapshot();
    try t.expectEqual(@as(u64, 255), pending.pending_frames);
    try t.expectError(error.PendingPcm, run.session.acquireBoundary());
    try t.expect((try run.owner.pollResidentRebindV1(ticket)) == .prepared);
    try t.expectEqualDeep(pending, try run.session.accountingSnapshot());
    var tail: [510]f32 = undefined;
    try run.session.renderInto(&tail, 255);
    const consumed = try run.session.accountingSnapshot();
    try t.expectEqual(pending.generated_frames, consumed.generated_frames);
    try t.expectEqual(pending.submitted_frames + 255, consumed.submitted_frames);
    try t.expectEqual(pending.flushed_frames, consumed.flushed_frames);
    try t.expectEqual(pending.device_epoch, consumed.device_epoch);
    try t.expectEqual(@as(u64, 0), consumed.pending_frames);
    const boundary = try run.session.acquireBoundary();
    var held = true;
    defer if (held) run.session.releaseBoundary(boundary) catch unreachable;
    const binding = try run.session.commitResidentRebindV1(boundary, run.owner, ticket);
    try run.ack(ticket);
    try run.session.makeResidentRebindReadyV1(boundary, run.owner, binding);
    try run.session.releaseBoundary(boundary);
    held = false;
    run.bank = binding.bank;
    _ = try startPcm(run, next_state);
}

const Stage = music.MusicRuntime.ResidentRebindTestStage;
const Pause = struct {
    stage: Stage,
    entered: std.atomic.Value(bool) = .init(false),
    release: std.atomic.Value(bool) = .init(false),
    fn hook(context: *anyopaque, stage: Stage) void {
        const self: *Pause = @ptrCast(@alignCast(context));
        if (stage != self.stage) return;
        if (self.entered.cmpxchgStrong(false, true, .acq_rel, .acquire) != null) return;
        while (!self.release.load(.acquire)) std.Thread.yield() catch {};
    }
    fn awaitEntry(self: *Pause) !void {
        for (0..1_000_000) |_| {
            if (self.entered.load(.acquire)) return;
            std.Thread.yield() catch {};
        }
        return error.HookNotReached;
    }
};
const Producer = struct {
    owner: *music.MusicRuntime,
    bank: music.MusicBankRefV1,
    failure: ?anyerror = null,
    accepted: bool = false,
    fn run(self: *Producer) void {
        _ = self.owner.submitV1(self.bank, .pause) catch |err| {
            self.failure = err;
            return;
        };
        self.accepted = true;
    }
};
fn producerRace(stage: Stage) !void {
    const first = try source.build(a);
    defer a.free(first);
    const second = try secondBank();
    defer a.free(second);
    const run = try Rig.create(base_config, true);
    defer cleanup(run);
    try run.load(first);
    _ = try startPcm(run, source.state_calm);
    try stop(run);
    const previous = try run.owner.residentBindingIdentityV1();
    var pause: Pause = .{ .stage = stage };
    var producer: Producer = .{ .owner = run.owner, .bank = run.bank.? };
    run.owner.resident_rebind_test_hook = .{ .context = &pause, .call = Pause.hook };
    const thread = std.Thread.spawn(.{}, Producer.run, .{&producer}) catch |err| {
        run.owner.resident_rebind_test_hook = null;
        return err;
    };
    var joined = false;
    defer {
        pause.release.store(true, .release);
        if (!joined) thread.join();
        run.owner.resident_rebind_test_hook = null;
    }
    try pause.awaitEntry();
    try t.expectEqual(@as(u64, if (stage == .producer_entered) 1 else 0), (try run.owner.residentRebindStatusV1()).producer_count);
    try t.expectError(error.DrainPending, run.owner.unloadBank(run.bank.?));
    if (stage == .producer_entered) {
        // Packed credit exists, while the older active_producers increment has
        // deliberately not occurred. No private gate/counter is modified here.
        for (0..4) |_| {
            try run.pump();
            try run.render(256);
        }
        try t.expect((try run.owner.drainStatusV1()).unloading);
        try t.expect((try run.owner.snapshotV1()).bank != null);
        try t.expectError(error.InvalidState, run.owner.prepareResidentRebindV1(previous, second));
        pause.release.store(true, .release);
        thread.join();
        joined = true;
        try t.expect(!producer.accepted);
        try t.expectEqual(error.StaleAssetGeneration, producer.failure.?);
        run.owner.resident_rebind_test_hook = null;
        try finishUnload(run);
        _ = try commitAndReady(run, previous, second);
    } else {
        // Before packed entry the call owns no admission credit. Rebinding is
        // allowed, but the old BankRef cannot acquire the newly opened gate.
        try finishUnload(run);
        _ = try commitAndReady(run, previous, second);
        pause.release.store(true, .release);
        thread.join();
        joined = true;
        try t.expect(!producer.accepted);
        try t.expectEqual(error.StaleAssetGeneration, producer.failure.?);
        run.owner.resident_rebind_test_hook = null;
    }
    try t.expect((try run.owner.pollReceiptV1()) == null);
    _ = try startPcm(run, next_state);
}
test "producer paused before packed entry cannot use old bank after actual replacement" {
    try producerRace(.producer_before_entry);
}
test "packed entrant paused before legacy producer counter really prevents old generation retirement" {
    try producerRace(.producer_entered);
}

const CommitObserver = struct {
    pause: *Pause,
    session: *Session,
    owner: *music.MusicRuntime,
    boundary: Session.Boundary,
    ticket: music.MusicRuntime.ResidentRebindTicketV1,
    cancel: std.atomic.Value(bool) = .init(false),
    release_error: ?anyerror = null,
    hook_error: ?anyerror = null,
    release_succeeded: bool = false,
    hook_succeeded: bool = false,
    first_loss: bool = false,
    second_loss: bool = true,
    observed: bool = false,
    fn run(self: *CommitObserver) void {
        while (!self.pause.entered.load(.acquire)) {
            if (self.cancel.load(.acquire)) return;
            std.Thread.yield() catch {};
        }
        defer self.pause.release.store(true, .release);
        self.observed = true;
        if (self.session.releaseBoundary(self.boundary)) |_| {
            self.release_succeeded = true;
        } else |err| self.release_error = err;
        if (self.owner.commitResidentRebindOwnedV1(self.session, 0, self.ticket)) |_| {
            self.hook_succeeded = true;
        } else |err| self.hook_error = err;
        self.first_loss = self.session.signalLost();
        self.second_loss = self.session.signalLost();
    }
};
test "wholeclaim excludes boundary release and foreign hook while late loss survives stopped publication" {
    const first = try source.build(a);
    defer a.free(first);
    const second = try secondBank();
    defer a.free(second);
    const run = try Rig.create(base_config, true);
    defer cleanup(run);
    try run.load(first);
    _ = try startPcm(run, source.state_calm);
    const previous = try stopUnload(run);
    const ticket = try run.prepare(previous, second);
    const boundary = try run.session.acquireBoundary();
    var held = true;
    defer if (held) run.session.releaseBoundary(boundary) catch unreachable;
    try t.expectError(error.InvalidState, run.owner.commitResidentRebindOwnedV1(run.session, 0, ticket));
    var pause: Pause = .{ .stage = .commit_before_publish };
    var observer: CommitObserver = .{ .pause = &pause, .session = run.session, .owner = run.owner, .boundary = boundary, .ticket = ticket };
    run.owner.resident_rebind_test_hook = .{ .context = &pause, .call = Pause.hook };
    const thread = std.Thread.spawn(.{}, CommitObserver.run, .{&observer}) catch |err| {
        run.owner.resident_rebind_test_hook = null;
        return err;
    };
    var joined = false;
    defer {
        observer.cancel.store(true, .release);
        pause.release.store(true, .release);
        if (!joined) thread.join();
        run.owner.resident_rebind_test_hook = null;
    }
    const binding = try run.session.commitResidentRebindV1(boundary, run.owner, ticket);
    thread.join();
    joined = true;
    run.owner.resident_rebind_test_hook = null;
    try t.expect(observer.observed and !observer.release_succeeded and !observer.hook_succeeded);
    try t.expectEqual(error.InvalidBoundary, observer.release_error.?);
    try t.expectEqual(error.WrongThread, observer.hook_error.?);
    try t.expect(observer.first_loss and !observer.second_loss);
    try t.expect((try run.owner.pollResidentRebindV1(ticket)) == .committed_stopped);
    try run.ack(ticket);
    try t.expectError(error.DeviceUnavailable, run.session.validateBoundary(boundary));
    try t.expectError(error.DeviceUnavailable, run.session.makeResidentRebindReadyV1(boundary, run.owner, binding));
    try run.session.releaseBoundary(boundary);
    held = false;
    try run.session.serviceDeviceLoss(.restart_at_bar);
    const loss = try run.session.lossStatus();
    try t.expect(loss.lost and loss.pending);
    try run.pump();
    try t.expect(run.owner.deviceEpochAcceptedV1(loss.epoch));
    try run.session.reopen(loss.epoch);
    try t.expectEqual(.loading_bank, (try run.owner.snapshotV1()).state);
    try t.expectError(error.InvalidState, run.owner.start(binding.bank, next_state));
    const ready = try run.session.acquireBoundary();
    var ready_held = true;
    defer if (ready_held) run.session.releaseBoundary(ready) catch unreachable;
    try run.session.makeResidentRebindReadyV1(ready, run.owner, binding);
    try run.session.releaseBoundary(ready);
    ready_held = false;
    run.bank = binding.bank;
    _ = try startPcm(run, next_state);
}

test "real owner allocator failure before acceptance versus after source copy retains exact ticket credit" {
    const first = try source.build(a);
    defer a.free(first);
    const second = try secondBank();
    defer a.free(second);
    var failing = t.FailingAllocator.init(a, .{});
    const run = try Rig.createWithOwnerAllocator(base_config, true, failing.allocator());
    defer {
        // Cleanup is real production destruction, never subject to a second
        // injected allocation failure that could mask the tested first error.
        failing.fail_index = std.math.maxInt(usize);
        failing.resize_fail_index = std.math.maxInt(usize);
        cleanup(run);
    }
    try run.load(first);
    _ = try startPcm(run, source.state_calm);
    const previous = try stopUnload(run);
    failing.fail_index = failing.alloc_index;
    try t.expectError(error.OutOfMemory, run.prepare(previous, second));
    const before_accept = try run.owner.residentRebindStatusV1();
    try t.expect(before_accept.ticket == null and !before_accept.prepared_candidate);
    try t.expectEqualDeep(previous, before_accept.last_drained.?);
    // The implementation's first allocation is the private source dupe. The
    // next allocation is real Generation preparation, after ticket acceptance.
    failing.fail_index = failing.alloc_index + 1;
    const ticket = try run.prepare(previous, second);
    const result = try run.owner.pollResidentRebindV1(ticket);
    try t.expect(result == .failed);
    try t.expectEqual(error.OutOfMemory, result.failed);
    const accepted = try run.owner.residentRebindStatusV1();
    try t.expectEqualDeep(ticket, accepted.ticket.?);
    try t.expect(!accepted.prepared_candidate);
    try run.ack(ticket);
    try t.expect((try run.owner.residentRebindStatusV1()).ticket == null);
    failing.fail_index = std.math.maxInt(usize);
    failing.resize_fail_index = std.math.maxInt(usize);
    _ = try commitAndReady(run, previous, second);
    _ = try startPcm(run, next_state);
}

const SameWorker = struct {
    owner: *music.MusicRuntime,
    pause: Pause = .{ .stage = .worker_claimed },
    enable_pause: std.atomic.Value(bool) = .init(false),
    initial_done: std.atomic.Value(bool) = .init(false),
    request_second: std.atomic.Value(bool) = .init(false),
    cancel: std.atomic.Value(bool) = .init(false),
    first_worked: bool = false,
    second_worked: bool = false,
    first_error: ?anyerror = null,
    second_error: ?anyerror = null,
    fn hook(context: *anyopaque, stage: Stage) void {
        const self: *SameWorker = @ptrCast(@alignCast(context));
        if (self.enable_pause.load(.acquire)) Pause.hook(&self.pause, stage);
    }
    fn run(self: *SameWorker) void {
        if (self.owner.workerOneV1()) |worked| self.first_worked = worked else |err| self.first_error = err;
        self.initial_done.store(true, .release);
        while (!self.request_second.load(.acquire)) {
            if (self.cancel.load(.acquire)) return;
            std.Thread.yield() catch {};
        }
        if (self.owner.workerOneV1()) |worked| self.second_worked = worked else |err| self.second_error = err;
    }
    fn awaitInitial(self: *SameWorker) !void {
        for (0..1_000_000) |_| {
            if (self.initial_done.load(.acquire)) return;
            std.Thread.yield() catch {};
        }
        return error.WorkerDidNotCompleteInitialLoad;
    }
};
test "same actually registered Worker guards initial load and blocks rebind publication without losing prepared credit" {
    const first = try source.build(a);
    defer a.free(first);
    const second = try secondBank();
    defer a.free(second);
    const run = try Rig.create(base_config, true);
    defer cleanup(run);
    // Do not call Rig.load: its Worker is the main thread. This one thread
    // performs both actual initial load and later idle Worker exclusion.
    const initial = try run.owner.loadBank(first);
    var worker: SameWorker = .{ .owner = run.owner };
    run.owner.resident_rebind_test_hook = .{ .context = &worker, .call = SameWorker.hook };
    const thread = std.Thread.spawn(.{}, SameWorker.run, .{&worker}) catch |err| {
        run.owner.resident_rebind_test_hook = null;
        return err;
    };
    var joined = false;
    defer {
        worker.cancel.store(true, .release);
        worker.pause.release.store(true, .release);
        if (!joined) thread.join();
        run.owner.resident_rebind_test_hook = null;
    }
    try worker.awaitInitial();
    try t.expect(worker.first_error == null and worker.first_worked);
    const loaded = try run.owner.pollLoad(initial);
    try t.expect(loaded == .ready);
    run.bank = loaded.ready.bank;
    try run.owner.acknowledgeLoad(initial);
    _ = try startPcm(run, source.state_calm);
    const previous = try stopUnload(run);
    const ticket = try run.prepare(previous, second);
    const boundary = try run.session.acquireBoundary();
    var held = true;
    defer if (held) run.session.releaseBoundary(boundary) catch unreachable;
    const before = try run.session.validateBoundary(boundary);
    worker.enable_pause.store(true, .release);
    worker.request_second.store(true, .release);
    try worker.pause.awaitEntry();
    try t.expectError(error.ConcurrentWorker, run.session.commitResidentRebindV1(boundary, run.owner, ticket));
    try t.expect((try run.owner.pollResidentRebindV1(ticket)) == .prepared);
    const credit = try run.owner.residentRebindStatusV1();
    try t.expect(credit.prepared_candidate);
    try t.expectEqualDeep(ticket, credit.ticket.?);
    try t.expectEqualDeep(previous, credit.last_drained.?);
    const after = try run.session.validateBoundary(boundary);
    try t.expectEqual(before.render_frame, after.render_frame);
    try t.expectEqual(before.render_call_sequence, after.render_call_sequence);
    try t.expectEqualDeep(before.accounting, after.accounting);
    worker.pause.release.store(true, .release);
    thread.join();
    joined = true;
    run.owner.resident_rebind_test_hook = null;
    try t.expect(worker.second_error == null and !worker.second_worked);
    const binding = try run.session.commitResidentRebindV1(boundary, run.owner, ticket);
    try run.ack(ticket);
    try run.session.makeResidentRebindReadyV1(boundary, run.owner, binding);
    try run.session.releaseBoundary(boundary);
    held = false;
    run.bank = binding.bank;
    _ = try startPcm(run, next_state);
}

fn cancelAndReleasePrepared(control: *audio.ControlRuntime, renderer: *audio.RuntimeRenderer, block: rt.scheduler.Handle) !void {
    if ((try control.scheduleResult(block)) == null) {
        try t.expect((try control.cancelSchedule(.{ .target = block, .requested_frame = renderer.renderFrame() })) == null);
    }
    try control.releaseSchedule(block);
}
test "foreign prepared schedule custody blocks replacement until its caller really cancels and releases it" {
    const first = try source.build(a);
    defer a.free(first);
    const second = try secondBank();
    defer a.free(second);
    const run = try Rig.create(base_config, true);
    defer cleanup(run);
    try run.load(first);
    _ = try startPcm(run, source.state_calm);
    const previous = try stopUnload(run);
    const ticket = try run.prepare(previous, second);
    const schedule = &run.control.scheduled;
    const at = try std.math.add(u64, run.session.renderer().renderFrame(), 4800);
    // Exactly the public raw-plan pattern used by device recovery's unrelated
    // SFX fixture. Read identities only; never patch scheduler fields.
    const command: rt.ScheduledCommand = .{ .identity = .{ .command_id = 1, .token = .{
        .context = @enumFromInt(previous.bank.context),
        .asset_generation = @enumFromInt(previous.bank.asset_generation),
        .transport_epoch = @enumFromInt(previous.transport_epoch),
        .plan_id = @enumFromInt(schedule.latest_plan_id),
        .plan_epoch = @enumFromInt(try std.math.add(u64, schedule.latest_plan_epoch, 1)),
        .phase_id = @enumFromInt(1),
    }, .phase_order = 0, .execute_frame = at, .group_id = 1 }, .payload = .{ .bus = .{ .bus = .sfx, .gain = 1, .ramp_frames = 0 } } };
    const block = try run.control.prepareSchedule(at, try std.math.add(u64, at, 1), &.{command});
    var block_live = true;
    defer if (block_live) cancelAndReleasePrepared(run.control, run.session.renderer(), block) catch @panic("foreign prepared caller cleanup incomplete");
    // Deliberately no submitSchedule: local prepared credit itself is owned.
    try t.expect((try run.control.scheduleResult(block)) == null);
    const boundary = try run.session.acquireBoundary();
    var held = true;
    defer if (held) run.session.releaseBoundary(boundary) catch unreachable;
    const before = try run.session.validateBoundary(boundary);
    try t.expectError(error.DrainPending, run.session.commitResidentRebindV1(boundary, run.owner, ticket));
    try t.expect((try run.owner.pollResidentRebindV1(ticket)) == .prepared);
    const status = try run.owner.residentRebindStatusV1();
    try t.expect(status.prepared_candidate);
    try t.expectEqualDeep(ticket, status.ticket.?);
    try t.expectEqualDeep(previous, status.last_drained.?);
    try t.expect((try run.control.scheduleResult(block)) == null);
    const after = try run.session.validateBoundary(boundary);
    try t.expectEqual(before.render_frame, after.render_frame);
    try t.expectEqualDeep(before.accounting, after.accounting);
    try run.session.releaseBoundary(boundary);
    held = false;
    try t.expect((try run.control.cancelSchedule(.{ .target = block, .requested_frame = run.session.renderer().renderFrame() })) == null);
    const terminal = (try run.control.scheduleResult(block)).?;
    try t.expectEqual(@as(u16, 1), terminal.count);
    try t.expectEqual(.cancelled, terminal.receipts[0].result);
    try run.control.releaseSchedule(block);
    block_live = false;
    const retry = try run.session.acquireBoundary();
    var retry_held = true;
    defer if (retry_held) run.session.releaseBoundary(retry) catch unreachable;
    const binding = try run.session.commitResidentRebindV1(retry, run.owner, ticket);
    try run.ack(ticket);
    try run.session.makeResidentRebindReadyV1(retry, run.owner, binding);
    try run.session.releaseBoundary(retry);
    retry_held = false;
    run.bank = binding.bank;
    _ = try startPcm(run, next_state);
}

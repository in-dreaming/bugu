//! Connected public plain-resident <-> optional-resident stage lifecycle.
//! No native, graph, stream, pressure-start, internal hook or TASK022 run claim.
const std = @import("std");
const audio = @import("bugu_audio");
const f = @import("sme-optional-resident-owner-fixture");
const bank_module = @import("sme-bank");
const rt = audio.runtime;
const music = audio.music;
const t = std.testing;
const a = t.allocator;
const Session = audio.BoundOfflineSession;
const Identity = music.MusicRuntime.ResidentBindingIdentityV1;
const Binding = music.MusicRuntime.ResidentCommittedBindingV1;
const RebindTicket = music.MusicRuntime.ResidentRebindTicketV1;
const OptionalStatus = music.MusicRuntime.ResidentOptionalStatusV1;
const config: music.MusicRuntimeConfigV1 = .{ .kind = .offline, .control_driver = .integrated, .quantum_frames = f.quantum };

fn plainBank(expected_platform: bank_module.schema.Platform, different_platform: bool) ![]u8 {
    // Compile the full common authored source/string table. A decoded Platform
    // carries string-table indices and must never be copied into a different AST.
    var built = if (different_platform) try f.buildPlainDifferentPlatform(a) else try f.buildPlain(a);
    errdefer built.deinit();
    try t.expectEqualDeep(expected_platform, built.platform);
    // Transfer only the owned byte allocation; Built has no other owned storage.
    return built.bytes;
}

const Rig = struct {
    control: *rt.ControlRuntime,
    session: *Session,
    owner: *music.MusicRuntime,
    bank: ?music.MusicBankRefV1 = null,
    ticket: ?RebindTicket = null,
    status: OptionalStatus = .{},
    output: [f.quantum * 2]f32 = undefined,
    rounds: usize = 0,
    entry_frame: u64 = 0,

    fn create(built: *const f.Built, staged: bool) !*Rig {
        return createWithOwnerAllocator(built, staged, a);
    }
    fn createWithOwnerAllocator(built: *const f.Built, staged: bool, owner_allocator: std.mem.Allocator) !*Rig {
        const self = try a.create(Rig);
        errdefer a.destroy(self);
        const control = try rt.ControlRuntime.create(a);
        errdefer a.destroy(control);
        try control.admitVoiceCapacityForContext(1, built.platform, built.profile);
        const session = Session.create(a, control, f.sample_rate, rt.channel_layout.stereo, f.quantum) catch |err| {
            try control.destroy();
            return err;
        };
        errdefer session.close() catch @panic("unattached stage session cleanup failed");
        const owner = if (staged)
            try music.MusicRuntime.createV1WithResidentStages(owner_allocator, control, session, config, .{ .max_gain_bindings = 1 })
        else
            try music.MusicRuntime.createV1WithResidentRebind(owner_allocator, control, session, config);
        self.* = .{ .control = control, .session = session, .owner = owner };
        return self;
    }
    fn pump(self: *Rig) !void {
        _ = try self.control.controlTickV1(rt.max_control_drain);
    }
    fn step(self: *Rig) !void {
        if (self.rounds >= 384) return error.FixedStageFrameBudgetExceeded;
        try self.pump();
        try self.session.renderInto(&self.output, f.quantum);
        try self.pump();
        self.rounds += 1;
    }
    fn load(self: *Rig, bytes: []const u8) !void {
        const ticket = try self.owner.loadBank(bytes);
        try t.expect(try self.owner.workerOneV1());
        const loaded = try self.owner.pollLoad(ticket);
        try t.expect(loaded == .ready);
        self.bank = loaded.ready.bank;
        try self.owner.acknowledgeLoad(ticket);
        try t.expectError(error.InvalidHandle, self.owner.pollLoad(ticket));
    }
    fn waitRequest(self: *Rig, ticket: music.MusicRequestTicketV1) !music.PhaseReceipt {
        var accepted: usize = 0;
        for (0..24) |_| {
            while (try self.owner.pollReceiptV1()) |receipt| {
                try t.expectEqualDeep(ticket, receipt.ticket);
                switch (receipt.event) {
                    .accepted => accepted += 1,
                    .terminal => |terminal| {
                        try t.expectEqual(@as(usize, 1), accepted);
                        try t.expect(terminal == .executed);
                        try t.expectEqual(.executed, terminal.executed.outcome);
                        try t.expect((try self.owner.pollReceiptV1()) == null);
                        while (try self.owner.pollPhaseReceiptV1()) |phase| try t.expectEqual(.executed, phase.outcome);
                        return terminal.executed;
                    },
                }
            }
            try self.step();
        }
        return error.StageRequestDidNotExecute;
    }
    fn start(self: *Rig) !void {
        const phase = try self.waitRequest(try self.owner.start(self.bank.?, f.state));
        self.entry_frame = phase.effective_frame;
        try t.expectEqual(self.bank.?.asset_generation, phase.token.asset_generation.value());
        try t.expectEqual(f.state, (try self.owner.snapshotV1()).committed_state);
        for (0..4) |_| try self.step();
        var audible = false;
        for (self.output) |sample| {
            try t.expect(std.math.isFinite(sample));
            audible = audible or sample != 0;
        }
        try t.expect(audible);
    }
    fn gain(self: *Rig, value: f32) !u64 {
        return (try self.waitRequest(try self.owner.submitV1(self.bank.?, .{ .set_parameter = .{ .parameter = f.parameter, .value = value } }))).effective_frame;
    }
    fn read(self: *Rig) !*const OptionalStatus {
        try self.owner.residentOptionalStatusV1(&self.status);
        return &self.status;
    }
    fn waitOptional(self: *Rig, wanted: rt.virtual_voice.State, expected_gain: f32, after: u64) !void {
        for (0..32) |_| {
            const observed = try self.read();
            if (observed.observation) |*o| {
                try t.expectEqual(@as(u16, 2), o.layer_count);
                try t.expect(o.layers[0].state == .real and o.dropped == 0 and o.stolen == 0);
                if (o.layers[1].state == wanted and @abs(o.layers[1].gain - expected_gain) < 0.000001 and o.frame >= after and observed.pending == null and observed.changes_started == observed.changes_returned) return;
            }
            try self.step();
        }
        return error.StageOptionalStateDidNotSettle;
    }
    fn stableOptionalPcm(self: *Rig, expected_gain: f32, virtual: bool) !void {
        const begin = self.session.renderer().renderFrame();
        try self.step();
        for (0..f.quantum) |i| {
            const wanted = try f.expectedStereo(begin + i, self.entry_frame, expected_gain, virtual);
            for (0..2) |channel| {
                try t.expect(std.math.isFinite(self.output[i * 2 + channel]));
                try t.expectApproxEqAbs(wanted, self.output[i * 2 + channel], f.tolerance);
            }
        }
        const o = (try self.read()).observation orelse return error.MissingStageObservation;
        const loop = o.loop orelse return error.MissingAuthoredLoop;
        try t.expectEqual(@as(u64, 0), loop.start);
        try t.expectEqual(@as(u64, f.segment_frames), loop.end);
        try t.expectEqual(@as(u64, 0), o.loop_epoch);
        try t.expect(!o.paused and o.cursor < loop.end);
        try t.expectEqual(o.frame - self.entry_frame, o.cursor);
    }
    fn stop(self: *Rig) !void {
        _ = try self.waitRequest(try self.owner.submitV1(self.bank.?, .{ .stop = .emergency_ramp }));
        for (0..32) |_| {
            const status = try self.owner.stopProgressV1();
            if (status.active_music_groups == 0 and status.retired_music_groups == 0) return;
            try self.step();
        }
        return error.StageStopDidNotDrain;
    }
    fn unload(self: *Rig) !Identity {
        const identity = try self.owner.residentBindingIdentityV1();
        try t.expectError(error.DrainPending, self.owner.unloadBank(self.bank.?));
        try self.finishUnload(identity);
        return identity;
    }
    fn finishUnload(self: *Rig, identity: Identity) !void {
        for (0..32) |_| {
            const snapshot = try self.owner.snapshotV1();
            if (snapshot.state == .uninitialized and snapshot.bank == null) {
                const drain = try self.owner.drainStatusV1();
                try t.expect(!drain.unloading and drain.layer_controller_lifetimes == 0 and drain.pending_plans == 0 and drain.active_music_groups == 0 and drain.retired_music_groups == 0);
                self.bank = null;
                try t.expectEqualDeep(identity, try self.owner.residentBindingIdentityV1());
                return;
            }
            try self.step();
        }
        return error.StageUnloadDidNotDrain;
    }
    fn stopUnload(self: *Rig) !Identity {
        try self.stop();
        return self.unload();
    }
    fn prepare(self: *Rig, previous: Identity, bytes: []const u8, request: music.MusicRuntime.ResidentStageRequestV1) !RebindTicket {
        const ticket = try self.owner.prepareResidentStageV1(previous, bytes, request);
        self.ticket = ticket;
        return ticket;
    }
    fn ack(self: *Rig, ticket: RebindTicket) !void {
        try self.owner.ackResidentRebindV1(ticket);
        if (self.ticket) |tracked| if (std.meta.eql(tracked, ticket)) {
            self.ticket = null;
        };
    }
    fn commit(self: *Rig, previous: Identity, bytes: []const u8, request: music.MusicRuntime.ResidentStageRequestV1, ready: bool) !Binding {
        const ticket = try self.prepare(previous, bytes, request);
        return self.commitPrepared(previous, ticket, ready);
    }
    fn commitPrepared(self: *Rig, previous: Identity, ticket: RebindTicket, ready: bool) !Binding {
        try t.expect((try self.owner.pollResidentRebindV1(ticket)) == .prepared);
        const boundary = try self.session.acquireBoundary();
        var held = true;
        defer if (held) self.session.releaseBoundary(boundary) catch unreachable;
        const before = try self.session.validateBoundary(boundary); // certificate identity only
        const frame = self.session.renderer().renderFrame();
        const call = self.session.renderer().callObservation();
        const binding = try self.session.commitResidentRebindV1(boundary, self.owner, ticket);
        self.bank = binding.bank;
        try t.expectEqual(.loading_bank, (try self.owner.snapshotV1()).state);
        try t.expect(binding.bank.asset_generation > previous.bank.asset_generation and binding.bank.handle.generation > previous.bank.handle.generation and binding.binding_serial > previous.binding_serial);
        try t.expectEqual(previous.bank.context, binding.bank.context);
        try t.expectError(error.InvalidState, self.owner.start(binding.bank, f.state));
        try t.expectError(error.AcquisitionClosed, self.owner.submitV1(binding.bank, .{ .set_state = .{ .state = f.state } }));
        try self.ack(ticket);
        try t.expectError(error.InvalidHandle, self.owner.pollResidentRebindV1(ticket));
        if (ready) try self.session.makeResidentRebindReadyV1(boundary, self.owner, binding);
        try t.expectEqual(frame, self.session.renderer().renderFrame());
        try t.expectEqualDeep(call, self.session.renderer().callObservation());
        try self.session.releaseBoundary(boundary);
        held = false;
        // First related operation after release: an actual accounting read,
        // not a second read of the acquisition-cached boundary observation.
        try t.expectEqualDeep(before.accounting, try self.session.accountingSnapshot());
        if (ready) try t.expectError(error.StaleAssetGeneration, self.owner.start(previous.bank, f.state));
        return binding;
    }
    fn finish(self: *Rig) !void {
        if (self.ticket) |ticket| {
            const state = try self.owner.pollResidentRebindV1(ticket);
            if (state == .preparing) return error.DrainPending;
            if (state == .prepared) try self.owner.cancelResidentRebindV1(ticket);
            try self.ack(ticket);
        }
        try self.owner.shutdown();
        for (0..32) |_| {
            try self.pump();
            if ((try self.session.lossStatus()).lost) try self.session.drainShutdown() else try self.session.renderInto(&self.output, f.quantum);
        }
        try self.pump();
        const report = try self.owner.destroyQuiescent();
        try t.expectEqual(@as(u64, 0), report.sample_leases);
        try t.expectEqual(@as(u64, 0), report.live_instances);
        try self.session.close();
        a.destroy(self.control);
        a.destroy(self);
    }
    fn cleanup(self: *Rig) void {
        // Do not free live storage if an original failed assertion leaves
        // genuinely undrained custody; preserve the first error and leak report.
        self.finish() catch |err| std.debug.print("resident stage cleanup retained: {s}\n", .{@errorName(err)});
    }
};

fn optionalRequest() music.MusicRuntime.ResidentStageRequestV1 {
    // Static immutable storage: the public prepare API must nevertheless copy it.
    const Holder = struct {
        const values = f.bindings();
    };
    return .{ .optional = .{ .bindings = &Holder.values } };
}

test "one owned session executes plain optional plain with real virtual cursor PCM and retired binding identities" {
    var built = try f.build(a);
    defer built.deinit();
    const plain = try plainBank(built.platform, false);
    defer a.free(plain);
    const run = try Rig.create(&built, true);
    defer run.cleanup();
    const control = run.control;
    const owner = run.owner;
    const renderer = run.session.renderer();
    try run.load(plain);
    try t.expectEqual(.plain, (try run.owner.residentStageStatusV1()).kind);
    try run.start();
    const first_frame = renderer.renderFrame();
    const first_call = renderer.callObservation().sequence;
    const old = try run.stopUnload();
    const optional = try run.commit(old, built.bytes, optionalRequest(), true);
    try t.expectEqual(.optional, (try run.owner.residentStageStatusV1()).kind);
    try run.start();
    const high = try run.gain(1);
    try run.waitOptional(.real, 0.25, high + f.ramp_frames + 64);
    try run.stableOptionalPcm(0.25, false);
    const initial = (try run.read()).observation.?;
    const low = try run.gain(0);
    try run.waitOptional(.virtual, 0, low + f.ramp_frames + 64);
    try run.stableOptionalPcm(0, true);
    const virtual = (try run.read()).observation.?;
    for (0..4) |_| try run.stableOptionalPcm(0, true);
    const later = (try run.read()).observation.?;
    try t.expectEqualDeep(initial.group, later.group);
    try t.expectEqual(initial.source_incarnation, later.source_incarnation);
    try t.expectEqual(initial.transport_epoch, later.transport_epoch);
    try t.expectEqual(virtual.layers[1].sample_reads, later.layers[1].sample_reads);
    try t.expect(later.layers[0].sample_reads > virtual.layers[0].sample_reads and later.cursor > virtual.cursor);
    const loud = try run.gain(1);
    try run.waitOptional(.real, 0.25, loud + f.ramp_frames + 64);
    try run.stableOptionalPcm(0.25, false);
    const realized = (try run.read()).observation.?;
    try t.expectEqualDeep(initial.group, realized.group);
    try t.expect(realized.layers[1].sample_reads > later.layers[1].sample_reads and realized.cursor > later.cursor);
    const status = try run.read();
    try t.expect(status.changes_started >= 2 and status.changes_started == status.changes_returned and status.pending == null);
    const old_optional = try run.stopUnload();
    try t.expectEqualDeep(optional.bank, old_optional.bank);
    _ = try run.commit(old_optional, plain, .plain, true);
    try t.expectEqual(.plain, (try run.owner.residentStageStatusV1()).kind);
    try t.expectError(error.UnsupportedCapability, run.owner.residentOptionalStatusV1(&run.status));
    try t.expectError(error.UnsupportedOperation, run.owner.submitV1(run.bank.?, .{ .set_parameter = .{ .parameter = f.parameter, .value = 1 } }));
    try run.start();
    const second_plain = try run.stopUnload();
    var caller_bindings = f.bindings();
    var caller_config: music.MusicLayerGainConfigV1 = .{ .bindings = &caller_bindings };
    const copied = try run.prepare(second_plain, built.bytes, .{ .optional = caller_config });
    try t.expect((try run.owner.pollResidentRebindV1(copied)) == .prepared);
    // The caller immediately reuses both the input array and config. Active
    // mapping must come from the copied candidate slot, now used a second time.
    caller_bindings[0].parameter = try music.MusicParameterId.fromName("reused-invalid-parameter");
    caller_bindings[0].layer = try music.LayerId.fromName("reused-invalid-layer");
    caller_config.bindings = &.{};
    caller_config.parameter_sampling = .observed_control_v1;
    const second_optional = try run.commitPrepared(second_plain, copied, true);
    try t.expect(second_optional.binding_serial > optional.binding_serial);
    try run.start();
    const copied_high = try run.gain(1);
    try run.waitOptional(.real, 0.25, copied_high + f.ramp_frames + 64);
    try run.stableOptionalPcm(0.25, false);
    const copied_low = try run.gain(0);
    try run.waitOptional(.virtual, 0, copied_low + f.ramp_frames + 64);
    try run.stableOptionalPcm(0, true);
    try t.expect(run.control == control and run.owner == owner and run.session.renderer() == renderer);
    try t.expect(renderer.renderFrame() > first_frame and renderer.callObservation().sequence > first_call);
}

test "optional committed binding stays closed after serviced loss and only next authentic plain binding becomes ready" {
    var built = try f.build(a);
    defer built.deinit();
    const plain = try plainBank(built.platform, false);
    defer a.free(plain);
    const run = try Rig.create(&built, true);
    defer run.cleanup();
    try run.load(plain);
    try run.start();
    const prior = try run.stopUnload();
    const binding = try run.commit(prior, built.bytes, optionalRequest(), false);
    try t.expect(run.session.signalLost());
    try t.expect(!run.session.signalLost());
    try run.session.serviceDeviceLoss(.restart_at_bar);
    const loss = try run.session.lossStatus();
    try t.expect(loss.lost and loss.pending);
    try t.expectError(error.DrainPending, run.session.reopen(loss.epoch));
    try run.pump();
    try t.expect(run.owner.deviceEpochAcceptedV1(loss.epoch));
    try run.session.reopen(loss.epoch);
    const after_loss = try run.owner.residentStageStatusV1();
    try t.expect(after_loss.loss_stopped);
    try t.expectEqualDeep(binding, after_loss.last_optional_loss_binding.?);
    const boundary = try run.session.acquireBoundary();
    var held = true;
    defer if (held) run.session.releaseBoundary(boundary) catch unreachable;
    try t.expectError(error.UnsupportedCapability, run.session.makeResidentRebindReadyV1(boundary, run.owner, binding));
    try t.expect(!(try run.owner.residentStageStatusV1()).explicit_ready);
    try t.expectError(error.AcquisitionClosed, run.owner.submitV1(binding.bank, .{ .set_parameter = .{ .parameter = f.parameter, .value = 1 } }));
    try run.session.releaseBoundary(boundary);
    held = false;
    const old_optional = try run.unload(); // never started: no invented stop receipt
    const next = try run.commit(old_optional, plain, .plain, true);
    try t.expect(next.binding_serial > binding.binding_serial);
    const next_status = try run.owner.residentStageStatusV1();
    try t.expect(!next_status.loss_stopped);
    try t.expectEqualDeep(binding, next_status.last_optional_loss_binding.?);
    try t.expectEqual(loss.epoch, (try run.session.accountingSnapshot()).device_epoch);
    try run.start();
}

test "stage candidates reject real Platform mismatch and bad gain mappings retain terminal credit then retry" {
    var built = try f.build(a);
    defer built.deinit();
    var foreign = try f.buildDifferentPlatform(a);
    defer foreign.deinit();
    const plain = try plainBank(built.platform, false);
    defer a.free(plain);
    const run = try Rig.create(&built, true);
    defer run.cleanup();
    try run.load(plain);
    try run.start();
    const prior = try run.stopUnload();
    const mismatch = try run.prepare(prior, foreign.bytes, optionalRequest());
    const failed = try run.owner.pollResidentRebindV1(mismatch);
    try t.expect(failed == .failed);
    try t.expectEqual(error.ProfileMismatch, failed.failed);
    try t.expectError(error.ResidentTransactionBusy, run.prepare(prior, built.bytes, optionalRequest()));
    try run.ack(mismatch);
    var wrong = f.bindings();
    wrong[0].parameter = try music.MusicParameterId.fromName("absent-stage-parameter");
    const invalid = try run.prepare(prior, built.bytes, .{ .optional = .{ .bindings = &wrong } });
    const invalid_result = try run.owner.pollResidentRebindV1(invalid);
    try t.expect(invalid_result == .failed);
    try t.expectEqual(error.InvalidBinding, invalid_result.failed);
    try run.ack(invalid);
    const bindings = f.bindings();
    const excessive = [_]music.MusicLayerGainBindingV1{ bindings[0], .{ .layer = f.required_layer, .parameter = f.parameter } };
    try t.expectError(error.ResourceLimitExceeded, run.prepare(prior, built.bytes, .{ .optional = .{ .bindings = &excessive } }));
    try t.expect((try run.owner.residentRebindStatusV1()).ticket == null);
    _ = try run.commit(prior, built.bytes, optionalRequest(), true);
    try run.start();
    const high = try run.gain(1);
    try run.waitOptional(.real, 0.25, high + f.ramp_frames + 64);
    try run.stableOptionalPcm(0.25, false);
}

test "initial stage plain bank uses true Platform matching and original failed load acknowledgement permits retry" {
    var built = try f.build(a);
    defer built.deinit();
    var foreign = try f.buildDifferentPlatform(a);
    defer foreign.deinit();
    const wrong = try plainBank(foreign.platform, true);
    defer a.free(wrong);
    const plain = try plainBank(built.platform, false);
    defer a.free(plain);
    const run = try Rig.create(&built, true);
    defer run.cleanup();
    const ticket = try run.owner.loadBank(wrong);
    try t.expect(try run.owner.workerOneV1());
    const status = try run.owner.pollLoad(ticket);
    try t.expect(status == .failed);
    try run.owner.acknowledgeLoad(ticket);
    try t.expectError(error.InvalidHandle, run.owner.pollLoad(ticket));
    try t.expect((try run.owner.snapshotV1()).bank == null);
    try run.load(plain);
    try run.start();
}

test "original resident rebind constructor cannot opt into optional stage preparation" {
    var built = try f.build(a);
    defer built.deinit();
    const plain = try plainBank(built.platform, false);
    defer a.free(plain);
    const run = try Rig.create(&built, false);
    defer run.cleanup();
    try run.load(plain);
    try run.start();
    const prior = try run.stopUnload();
    try t.expectError(error.UnsupportedCapability, run.prepare(prior, built.bytes, optionalRequest()));
    try t.expectError(error.UnsupportedCapability, run.owner.residentStageStatusV1());
    try t.expect((try run.owner.residentRebindStatusV1()).ticket == null);
}

test "real optional pending schedule prevents new stage until stop unload return acknowledgement and generation retirement" {
    var built = try f.build(a);
    defer built.deinit();
    const plain = try plainBank(built.platform, false);
    defer a.free(plain);
    const run = try Rig.create(&built, true);
    defer run.cleanup();
    try run.load(plain);
    try run.start();
    const first = try run.stopUnload();
    _ = try run.commit(first, built.bytes, optionalRequest(), true);
    try run.start();
    const high = try run.gain(1);
    try run.waitOptional(.real, 0.25, high + f.ramp_frames + 64);
    _ = try run.gain(0);
    const pending = found: {
        for (0..32) |_| {
            if ((try run.read()).pending) |value| break :found value;
            try run.step();
        }
        return error.NoRealPendingStageChange;
    };
    const identity = try run.owner.residentBindingIdentityV1();
    const stop = try run.owner.submitV1(run.bank.?, .{ .stop = .emergency_ramp });
    try run.pump(); // no Render: retain the real scheduled optional change
    try t.expectEqualDeep(pending, (try run.read()).pending.?);
    try t.expectError(error.DrainPending, run.owner.unloadBank(run.bank.?));
    try t.expectError(error.DrainPending, run.prepare(identity, plain, .plain));
    try t.expect((try run.owner.residentRebindStatusV1()).ticket == null);
    _ = try run.waitRequest(stop);
    try run.finishUnload(identity);
    const retired = try run.read();
    try t.expect(retired.pending == null and retired.changes_started == retired.changes_returned);
    try t.expectEqualDeep(pending, retired.last_return.?.preparation);
    _ = try run.commit(identity, plain, .plain, true);
    try run.start();
}

test "stage source-copy OOM is not accepted while real candidate OOM keeps failed ticket until acknowledgement and retry" {
    var built = try f.build(a);
    defer built.deinit();
    const plain = try plainBank(built.platform, false);
    defer a.free(plain);
    var failing = t.FailingAllocator.init(a, .{});
    const run = try Rig.createWithOwnerAllocator(&built, true, failing.allocator());
    defer {
        failing.fail_index = std.math.maxInt(usize);
        failing.resize_fail_index = std.math.maxInt(usize);
        run.cleanup();
    }
    try run.load(plain);
    try run.start();
    const identity = try run.stopUnload();
    failing.fail_index = failing.alloc_index;
    try t.expectError(error.OutOfMemory, run.prepare(identity, built.bytes, optionalRequest()));
    const before_accept = try run.owner.residentRebindStatusV1();
    try t.expect(before_accept.ticket == null and !before_accept.prepared_candidate);
    failing.fail_index = failing.alloc_index + 1; // actual source dupe succeeds; real candidate allocation fails
    const ticket = try run.prepare(identity, built.bytes, optionalRequest());
    const result = try run.owner.pollResidentRebindV1(ticket);
    try t.expect(result == .failed);
    try t.expectEqual(error.OutOfMemory, result.failed);
    try t.expectEqualDeep(ticket, (try run.owner.residentRebindStatusV1()).ticket.?);
    try run.ack(ticket);
    failing.fail_index = std.math.maxInt(usize);
    failing.resize_fail_index = std.math.maxInt(usize);
    _ = try run.commit(identity, built.bytes, optionalRequest(), true);
    try run.start();
    const high = try run.gain(1);
    try run.waitOptional(.real, 0.25, high + f.ramp_frames + 64);
    try run.stableOptionalPcm(0.25, false);
}

test "each real stage constructor allocation failure leaves same session available for successful attachment and shutdown" {
    var built = try f.build(a);
    defer built.deinit();
    var observed_failure = false;
    var reached_success = false;
    for (0..64) |index| {
        const control = try rt.ControlRuntime.create(a);
        try control.admitVoiceCapacityForContext(1, built.platform, built.profile);
        const session = try Session.create(a, control, f.sample_rate, rt.channel_layout.stereo, f.quantum);
        var failing = t.FailingAllocator.init(a, .{ .fail_index = index });
        var owner: *music.MusicRuntime = undefined;
        if (music.MusicRuntime.createV1WithResidentStages(failing.allocator(), control, session, config, .{ .max_gain_bindings = 1 })) |created| {
            owner = created;
            reached_success = true;
        } else |err| {
            try t.expectEqual(error.OutOfMemory, err);
            observed_failure = true;
            // Successful attachment on the exact same Control/session is the
            // public proof: do not repair or inspect mutable attachment fields.
            owner = try music.MusicRuntime.createV1WithResidentStages(a, control, session, config, .{ .max_gain_bindings = 1 });
        }
        failing.fail_index = std.math.maxInt(usize);
        failing.resize_fail_index = std.math.maxInt(usize);
        const run = try a.create(Rig);
        run.* = .{ .control = control, .session = session, .owner = owner };
        try run.finish();
        if (reached_success) break;
    }
    try t.expect(observed_failure and reached_success);
}

const ProducerStage = music.MusicRuntime.ResidentRebindTestStage;
const ProducerPause = struct {
    stage: ProducerStage,
    enabled: std.atomic.Value(bool) = .init(false),
    entered: std.atomic.Value(bool) = .init(false),
    released: std.atomic.Value(bool) = .init(false),
    fn hook(context: *anyopaque, stage: ProducerStage) void {
        const self: *ProducerPause = @ptrCast(@alignCast(context));
        if (stage != self.stage or !self.enabled.load(.acquire)) return;
        if (self.entered.cmpxchgStrong(false, true, .acq_rel, .acquire) != null) return;
        while (!self.released.load(.acquire)) std.Thread.yield() catch {};
    }
    fn awaitEntry(self: *ProducerPause) !void {
        for (0..1_000_000) |_| {
            if (self.entered.load(.acquire)) return;
            std.Thread.yield() catch {};
        }
        return error.StageProducerHookNotReached;
    }
};
const MappingProducer = struct {
    owner: *music.MusicRuntime,
    bank: music.MusicBankRefV1,
    pause: *ProducerPause,
    mapping_failure: ?anyerror = null,
    stale_failure: ?anyerror = null,
    mapping_accepted: bool = false,
    stale_accepted: bool = false,
    fn run(self: *MappingProducer) void {
        // This complete call enters the packed credit and really consults the
        // active gain view before returning. No hook pretends an earlier pause
        // point occurred after that read.
        if (self.owner.submitV1(self.bank, .{ .set_parameter = .{ .parameter = music.MusicParameterId.fromName("absent-racing-parameter") catch unreachable, .value = 1 } })) |_| {
            self.mapping_accepted = true;
        } else |err| self.mapping_failure = err;
        self.pause.enabled.store(true, .release);
        _ = self.owner.submitV1(self.bank, .{ .set_parameter = .{ .parameter = f.parameter, .value = 1 } }) catch |err| {
            self.stale_failure = err;
            return;
        };
        self.stale_accepted = true;
    }
};
fn mappingProducerRace(stage: ProducerStage, from_optional: bool) !void {
    var built = try f.build(a);
    defer built.deinit();
    const plain = try plainBank(built.platform, false);
    defer a.free(plain);
    const run = try Rig.create(&built, true);
    defer run.cleanup();
    try run.load(plain);
    try run.start();
    if (from_optional) {
        const previous = try run.stopUnload();
        _ = try run.commit(previous, built.bytes, optionalRequest(), true);
        try run.start();
        const high = try run.gain(1);
        try run.waitOptional(.real, 0.25, high + f.ramp_frames + 64);
    }
    try run.stop();
    const previous = try run.owner.residentBindingIdentityV1();
    var pause: ProducerPause = .{ .stage = stage };
    var producer: MappingProducer = .{ .owner = run.owner, .bank = run.bank.?, .pause = &pause };
    run.owner.resident_rebind_test_hook = .{ .context = &pause, .call = ProducerPause.hook };
    const thread = std.Thread.spawn(.{}, MappingProducer.run, .{&producer}) catch |err| {
        run.owner.resident_rebind_test_hook = null;
        return err;
    };
    var joined = false;
    defer {
        pause.released.store(true, .release);
        if (!joined) thread.join();
        run.owner.resident_rebind_test_hook = null;
    }
    try pause.awaitEntry();
    try t.expectEqual(@as(u32, if (stage == .producer_entered) 1 else 0), (try run.owner.residentRebindStatusV1()).producer_count);
    try t.expectError(error.DrainPending, run.owner.unloadBank(run.bank.?));
    const next_bytes = if (from_optional) plain else built.bytes;
    const request: music.MusicRuntime.ResidentStageRequestV1 = if (from_optional) .plain else optionalRequest();
    if (stage == .producer_entered) {
        // Actual entry credit, not a manually written counter, prevents old
        // Generation/config retirement before the legacy producer count exists.
        for (0..4) |_| try run.step();
        try t.expect((try run.owner.drainStatusV1()).unloading);
        try t.expect((try run.owner.snapshotV1()).bank != null);
        try t.expectError(error.InvalidState, run.prepare(previous, next_bytes, request));
        pause.released.store(true, .release);
        thread.join();
        joined = true;
        run.owner.resident_rebind_test_hook = null;
        try run.finishUnload(previous);
        _ = try run.commit(previous, next_bytes, request, true);
    } else {
        // A caller paused before admission owns nothing. The actual profile can
        // change, but the old BankRef must not enter the new immutable mapping.
        try run.finishUnload(previous);
        _ = try run.commit(previous, next_bytes, request, true);
        pause.released.store(true, .release);
        thread.join();
        joined = true;
        run.owner.resident_rebind_test_hook = null;
    }
    try t.expect(!producer.mapping_accepted and !producer.stale_accepted);
    try t.expectEqual(if (from_optional) error.UnsupportedCapability else error.UnsupportedOperation, producer.mapping_failure.?);
    try t.expectEqual(error.StaleAssetGeneration, producer.stale_failure.?);
    try t.expect((try run.owner.pollReceiptV1()) == null);
    try run.start();
    if (from_optional) {
        try t.expectError(error.UnsupportedOperation, run.owner.submitV1(run.bank.?, .{ .set_parameter = .{ .parameter = f.parameter, .value = 1 } }));
    } else {
        const high = try run.gain(1);
        try run.waitOptional(.real, 0.25, high + f.ramp_frames + 64);
        try run.stableOptionalPcm(0.25, false);
    }
}

test "producer before packed entry cannot enter replaced plain or optional mapping with old bank identity" {
    try mappingProducerRace(.producer_before_entry, false);
    try mappingProducerRace(.producer_before_entry, true);
}

test "real entered producer credit prevents plain or optional mapping retirement before replacement" {
    try mappingProducerRace(.producer_entered, false);
    try mappingProducerRace(.producer_entered, true);
}

const StageMemoryReading = struct { retained: usize, control_state_bytes: u64, owner_storage_bytes: u64 };
fn measureStageConstruction(built: *const f.Built, capacity: ?u16) !StageMemoryReading {
    var counted = t.FailingAllocator.init(a, .{}); // counting only; no induced failure
    const run = try a.create(Rig);
    var transferred = false;
    errdefer if (!transferred) a.destroy(run);
    const control = try rt.ControlRuntime.create(a);
    errdefer if (!transferred) a.destroy(control);
    try control.admitVoiceCapacityForContext(1, built.platform, built.profile);
    const session = Session.create(a, control, f.sample_rate, rt.channel_layout.stereo, f.quantum) catch |err| {
        try control.destroy();
        return err;
    };
    const owner = (if (capacity) |limit|
        music.MusicRuntime.createV1WithResidentStages(counted.allocator(), control, session, config, .{ .max_gain_bindings = limit })
    else
        music.MusicRuntime.createV1WithResidentRebind(counted.allocator(), control, session, config)) catch |err| {
        try session.close();
        return err;
    };
    run.* = .{ .control = control, .session = session, .owner = owner };
    transferred = true;
    var live = true;
    defer if (live) run.cleanup();
    // No bank/renderer workload: this is actual owner constructor retention,
    // not whole-program peak memory, old-source ABI or realtime timing evidence.
    const memory = try owner.memoryUsageV1();
    const reading: StageMemoryReading = .{ .retained = counted.allocated_bytes - counted.freed_bytes, .control_state_bytes = memory.control_state_bytes, .owner_storage_bytes = memory.owner_storage_bytes };
    try run.finish(); // true shutdown/destroy/session close before allocator dies
    live = false;
    try t.expectEqual(counted.allocated_bytes, counted.freed_bytes);
    return reading;
}

test "stage fixed reservation is retained once and two mapping buffers scale with declared capacity" {
    var built = try f.build(a);
    defer built.deinit();
    const plain = try measureStageConstruction(&built, null);
    const one = try measureStageConstruction(&built, 1);
    const two = try measureStageConstruction(&built, 2);
    try t.expect(one.retained > plain.retained and two.retained > one.retained);
    try t.expectEqual(@as(u64, @intCast(one.retained - plain.retained)), one.control_state_bytes - plain.control_state_bytes);
    try t.expectEqual(@as(usize, 2 * @sizeOf(music.MusicLayerGainBindingV1)), two.retained - one.retained);
    try t.expectEqual(@as(u64, 2 * @sizeOf(music.MusicLayerGainBindingV1)), two.control_state_bytes - one.control_state_bytes);
    try t.expectEqual(@as(u64, @sizeOf(music.MusicRuntime)), plain.owner_storage_bytes);
    try t.expectEqual(plain.owner_storage_bytes, one.owner_storage_bytes);
    try t.expectEqual(plain.owner_storage_bytes, two.owner_storage_bytes);
    std.debug.print("SME_RESIDENT_STAGE_MEMORY_V1 owner_size={d} optional_pointer_size={d} binding_size={d} plain_retained={d} stage1_retained={d} stage2_retained={d} reservation1={d} reservation2={d}\n", .{ @sizeOf(music.MusicRuntime), @sizeOf(?*anyopaque), @sizeOf(music.MusicLayerGainBindingV1), plain.retained, one.retained, two.retained, one.retained - plain.retained, two.retained - plain.retained });
}

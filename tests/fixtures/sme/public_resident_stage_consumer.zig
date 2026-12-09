//! Installed public API: one owned offline session, plain -> optional -> plain -> optional.
//! Initial fixed stage envelope only. No native, graph, stream or full TASK022 claim.
//! Failure exits nonzero retaining live custody; no private fixture or test hooks.
const std = @import("std");
const audio = @import("bugu_audio");
const rt = audio.runtime;
const music = audio.music;
const a = std.heap.page_allocator;
const Contract = struct {
    schema: u32,
    bank_sha256: [32]u8,
    content_hash: [32]u8,
    platform: @FieldType(rt.virtual_voice.Admission, "platform"),
    profile: rt.virtual_voice.VoiceCapacityProfile,
};
const t = struct {
    fn expect(ok: bool) !void {
        if (!ok) return error.ConsumerContractFailed;
    }
    fn expectEqual(expected: anytype, actual: anytype) !void {
        try expect(expected == actual);
    }
    fn expectEqualDeep(expected: anytype, actual: @TypeOf(expected)) !void {
        try expect(std.meta.eql(expected, actual));
    }
    fn expectError(expected: anyerror, result: anytype) !void {
        if (result) |_| return error.ExpectedPublicRejection else |actual| try expect(actual == expected);
    }
    fn expectApproxEqAbs(expected: f32, actual: f32, tolerance: f32) !void {
        try expect(std.math.isFinite(expected) and std.math.isFinite(actual) and @abs(expected - actual) <= tolerance);
    }
};
const f = struct {
    const sample_rate: u32 = 48000;
    const segment_frames: u32 = 24576;
    const quantum: u32 = 64;
    const ramp_frames: u64 = 32;
    const tolerance: f32 = 0.00001;
    const restart_separation: f32 = 0.0001;
    const max_main_rounds: usize = 128;
    const parameter = music.MusicParameterId.fromName("gain-driver") catch unreachable;
    const state = music.MusicStateId.fromName("idle") catch unreachable;
    const optional_layer = music.LayerId.fromName("optional-layer") catch unreachable;
    fn bindings() [1]music.MusicLayerGainBindingV1 {
        return .{.{ .layer = optional_layer, .parameter = parameter, .ramps = .{ .attack = .{ .frames = ramp_frames }, .release = .{ .frames = ramp_frames } } }};
    }
    fn expectedStereo(frame: u64, entry: u64, gain: f32, virtual: bool) !f32 {
        if (frame < entry or frame - entry >= segment_frames) return error.OracleFrameOutOfRange;
        const cursor = frame - entry;
        const required: f64 = 2048.0 / 32768.0;
        const optional: f64 = if (virtual) 0 else @as(f64, @floatFromInt(1024 + cursor / 2)) / 32768.0 * @as(f64, gain);
        return @floatCast((required + optional) * @sqrt(@as(f64, 0.5)));
    }
};
const Session = audio.BoundOfflineSession;
const Identity = music.MusicRuntime.ResidentBindingIdentityV1;
const Binding = music.MusicRuntime.ResidentCommittedBindingV1;
const RebindTicket = music.MusicRuntime.ResidentRebindTicketV1;
const OptionalStatus = music.MusicRuntime.ResidentOptionalStatusV1;
const config: music.MusicRuntimeConfigV1 = .{ .kind = .offline, .control_driver = .integrated, .quantum_frames = f.quantum };
const Provenance = struct {
    schema: u32,
    source_commit_claim: []const u8,
    fixture_sha256: []const u8,
    plain_bank_sha256: [32]u8,
    optional_bank_sha256: [32]u8,
    plain_content_hash: [32]u8,
    optional_content_hash: [32]u8,
};
fn hexIdentity(value: []const u8, length: usize) !void {
    try t.expect(value.len == length);
    for (value) |c| try t.expect((c >= '0' and c <= '9') or (c >= 'a' and c <= 'f'));
}
fn decode(comptime filename: []const u8, expected: [32]u8) ![]u8 {
    const hex = @embedFile(filename);
    if (hex.len % 2 != 0) return error.InvalidHexLength;
    const bytes = try a.alloc(u8, hex.len / 2);
    errdefer a.free(bytes);
    _ = try std.fmt.hexToBytes(bytes, hex);
    var hash: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &hash, .{});
    try t.expectEqualDeep(expected, hash);
    return bytes;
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

    fn create(built: *const Contract) !*Rig {
        const self = try a.create(Rig);
        // Failure retains allocations rather than freeing undrained owners.
        const control = try rt.ControlRuntime.create(a);
        try control.admitVoiceCapacityForContext(1, built.platform, built.profile);
        const session = try Session.create(a, control, f.sample_rate, rt.channel_layout.stereo, f.quantum);
        const owner = try music.MusicRuntime.createV1WithResidentStages(a, control, session, config, .{ .max_gain_bindings = 1 });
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
    fn stablePlainPcm(self: *Rig) !void {
        // Same authored WAVs, both required and 0 dB with no gain curve.
        // Align the independent source formula to this real start receipt.
        const begin = self.session.renderer().renderFrame();
        try self.step();
        for (0..f.quantum) |i| {
            const wanted = try f.expectedStereo(begin + i, self.entry_frame, 1, false);
            for (0..2) |channel| try t.expectApproxEqAbs(wanted, self.output[i * 2 + channel], f.tolerance);
        }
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
        const accounting = try self.session.accountingSnapshot();
        try t.expect(accounting.pending_frames == 0);
        try t.expect(accounting.generated_frames == try std.math.add(u64, accounting.submitted_frames, accounting.flushed_frames));
        try self.session.close();
        a.destroy(self.control);
        a.destroy(self);
    }
};

fn optionalRequest() music.MusicRuntime.ResidentStageRequestV1 {
    // Static immutable storage: the public prepare API must nevertheless copy it.
    const Holder = struct {
        const values = f.bindings();
    };
    return .{ .optional = .{ .bindings = &Holder.values } };
}

fn checkExecution(record: rt.scheduler.trace.ScheduleRecord, preparation: rt.MusicLayerChangePreparation) !void {
    try t.expect(record.kind == .executed and record.result == .success and record.plan_id != 0);
    try t.expectEqual(preparation.ticket.realize_frame, record.effective_frame);
    try t.expectEqual(preparation.ticket.generation, record.asset_generation);
    try t.expectEqual(preparation.ticket.transport_epoch, record.transport_epoch);
}

pub fn main(init: std.process.Init) !void {
    var args = try std.process.Args.Iterator.initAllocator(init.minimal.args, a);
    defer args.deinit();
    _ = args.next();
    if (args.next() != null) return error.UnexpectedArgument;
    // Caller configuration and provenance are NOT an admission authority.
    // All parsing/hash checks precede any Runtime/Control construction.
    const parsed = try std.json.parseFromSlice(Contract, a, @embedFile("public-runtime/optional-contract.json"), .{ .ignore_unknown_fields = false });
    const built = parsed.value;
    const provenance_parsed = try std.json.parseFromSlice(Provenance, a, @embedFile("public-runtime/STAGE-PROVENANCE.json"), .{ .ignore_unknown_fields = false });
    const provenance = provenance_parsed.value;
    try t.expect(built.schema == 1 and provenance.schema == 1);
    try hexIdentity(provenance.source_commit_claim, 40);
    try hexIdentity(provenance.fixture_sha256, 64);
    try t.expectEqualDeep(built.bank_sha256, provenance.optional_bank_sha256);
    try t.expectEqualDeep(built.content_hash, provenance.optional_content_hash);
    try t.expect(!std.meta.eql(provenance.plain_bank_sha256, provenance.optional_bank_sha256));
    const plain = try decode("public-runtime/stage-plain-bank.hex", provenance.plain_bank_sha256);
    const optional_bytes = try decode("public-runtime/optional-bank.hex", provenance.optional_bank_sha256);
    _ = try rt.virtual_voice.admitWithPlatform(built.platform, built.profile);
    const run = try Rig.create(&built);
    const control = run.control;
    const owner = run.owner;
    const renderer = run.session.renderer();
    try run.load(plain);
    try t.expectEqual(.plain, (try run.owner.residentStageStatusV1()).kind);
    try t.expectEqualDeep(provenance.plain_content_hash, (try run.owner.snapshotV1()).bank_content_hash);
    try run.start();
    try run.stablePlainPcm();
    const first_frame = renderer.renderFrame();
    const first_call = renderer.callObservation().sequence;
    const old = try run.stopUnload();
    const optional = try run.commit(old, optional_bytes, optionalRequest(), true);
    try t.expectEqual(.optional, (try run.owner.residentStageStatusV1()).kind);
    try t.expectEqualDeep(built.content_hash, (try run.owner.snapshotV1()).bank_content_hash);
    try run.start();
    const high = try run.gain(1);
    try run.waitOptional(.real, 0.25, high + f.ramp_frames + 64);
    try run.stableOptionalPcm(0.25, false);
    const initial = (try run.read()).observation.?;
    const low = try run.gain(0);
    try run.waitOptional(.virtual, 0, low + f.ramp_frames + 64);
    try run.stableOptionalPcm(0, true);
    const virtual = (try run.read()).observation.?;
    const virtual_return = run.status.last_return orelse return error.MissingReturnReceipt;
    const virtual_execution = run.status.last_execution orelse return error.MissingExecution;
    try t.expect(virtual_return.reason == .postframe_reconciled);
    try checkExecution(virtual_execution, virtual_return.preparation);
    try t.expectEqualDeep(initial.group, virtual_return.preparation.group);
    try t.expectEqual(initial.source_incarnation, virtual_return.preparation.source_incarnation);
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
    try t.expect(status.changes_started == 2 and status.changes_started == status.changes_returned and status.pending == null);
    const real_return = status.last_return orelse return error.MissingReturnReceipt;
    const real_execution = status.last_execution orelse return error.MissingExecution;
    try t.expect(real_return.reason == .postframe_reconciled);
    try checkExecution(real_execution, real_return.preparation);
    try t.expect(real_execution.plan_id > virtual_execution.plan_id);
    try t.expectEqualDeep(initial.group, real_return.preparation.group);
    try t.expectEqual(initial.source_incarnation, real_return.preparation.source_incarnation);
    try t.expectEqual(real_return.preparation.ticket.cursor + realized.frame - real_return.preparation.ticket.realize_frame, realized.cursor);
    const old_optional = try run.stopUnload();
    try t.expectEqualDeep(optional.bank, old_optional.bank);
    _ = try run.commit(old_optional, plain, .plain, true);
    try t.expectEqual(.plain, (try run.owner.residentStageStatusV1()).kind);
    try t.expectError(error.UnsupportedCapability, run.owner.residentOptionalStatusV1(&run.status));
    try t.expectError(error.UnsupportedOperation, run.owner.submitV1(run.bank.?, .{ .set_parameter = .{ .parameter = f.parameter, .value = 1 } }));
    try run.start();
    try run.stablePlainPcm();
    const second_plain = try run.stopUnload();
    var caller_bindings = f.bindings();
    var caller_config: music.MusicLayerGainConfigV1 = .{ .bindings = &caller_bindings };
    const copied = try run.prepare(second_plain, optional_bytes, .{ .optional = caller_config });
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
    _ = try run.stopUnload();
    try run.finish();
    a.free(plain);
    a.free(optional_bytes);
    parsed.deinit();
    provenance_parsed.deinit();
    std.debug.print("sme-public-resident-stage-consumer: PASS\n", .{});
}

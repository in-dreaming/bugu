//! Same-owner authored resident graph stage transitions. No native/stream/optional composition.
const std = @import("std");
const audio = @import("bugu_audio");
const bank = @import("sme-bank");
const f = @import("sme-resident-graph-stage-fixture");
const rt = audio.runtime;
const music = audio.music;
const t = std.testing;
const a = t.allocator;
const quantum: u32 = 64;
const base = f.source_base;
const stinger = music.StingerId.fromName("early-sfx-entry") catch unreachable;
const blocks = 48;
const on_block = 8;
const off_block = 32;
const latency = 10;
const post_compressor_delay = 7;
const Session = audio.BoundOfflineSession;
const Identity = music.MusicRuntime.ResidentBindingIdentityV1;
const Binding = music.MusicRuntime.ResidentCommittedBindingV1;
const RebindTicket = music.MusicRuntime.ResidentRebindTicketV1;
const GraphTicket = music.MusicRuntime.ResidentGraphTransitionTicketV1;
const config: music.MusicRuntimeConfigV1 = .{ .kind = .offline, .control_driver = .integrated, .quantum_frames = quantum };
fn checkPhase(phase: music.PhaseReceipt, binding: Binding) !void {
    try t.expect(phase.outcome == .executed);
    try t.expectEqual(binding.bank.context, phase.token.context.value());
    try t.expectEqual(binding.bank.asset_generation, phase.token.asset_generation.value());
}
fn samePlatform(plain: f.Built, graph: f.Built) !void {
    try t.expectEqualDeep(plain.platform, graph.platform);
    try t.expectEqualDeep(plain.profile, graph.profile);
    try t.expect(!std.meta.eql(plain.content_hash, graph.content_hash));
    try t.expect(plain.graph_profile == null and graph.graph_profile != null);
}
const Rig = struct {
    control: *rt.ControlRuntime,
    session: *Session,
    owner: *music.MusicRuntime,
    bank: ?music.MusicBankRefV1 = null,
    ticket: ?RebindTicket = null,
    output: [quantum * 2]f32 = undefined,
    rounds: usize = 0,
    entry_frame: u64 = 0,

    fn create(built: *const f.Built, graph_profile: rt.bus_runtime.bg.Profile) !*Rig {
        return createWithOwnerAllocator(built, graph_profile, a);
    }
    fn createWithOwnerAllocator(built: *const f.Built, graph_profile: rt.bus_runtime.bg.Profile, owner_allocator: std.mem.Allocator) !*Rig {
        const self = try a.create(Rig);
        errdefer a.destroy(self);
        const control = try rt.ControlRuntime.create(a);
        errdefer a.destroy(control);
        try control.admitVoiceCapacityForContext(1, built.platform, built.profile);
        const session = Session.create(a, control, 48000, rt.channel_layout.stereo, quantum) catch |err| {
            try control.destroy();
            return err;
        };
        errdefer session.close() catch @panic("unattached graph session cleanup failed");
        const owner = try music.MusicRuntime.createV1WithResidentGraphStages(owner_allocator, control, session, config, .{ .profile = graph_profile, .max_stingers = 4 });
        self.* = .{ .control = control, .session = session, .owner = owner };
        return self;
    }
    fn pump(self: *Rig) !void {
        _ = try self.control.controlTickV1(rt.max_control_drain);
    }
    fn step(self: *Rig) !void {
        if (self.rounds >= 2048) return error.FixedStageFrameBudgetExceeded;
        try self.pump();
        try self.session.renderInto(&self.output, quantum);
        try self.pump();
        self.rounds += 1;
    }
    fn render(self: *Rig, frames: u32) ![]f32 {
        if (frames != quantum or self.rounds >= 2048) return error.FixedStageFrameBudgetExceeded;
        const pcm = try self.session.renderFrames(a, frames);
        self.rounds += 1;
        return pcm;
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
        const phase = try self.waitRequest(try self.owner.start(self.bank.?, f.source_base.state_calm));
        self.entry_frame = phase.effective_frame;
        try t.expectEqual(self.bank.?.asset_generation, phase.token.asset_generation.value());
        try t.expectEqual(f.source_base.state_calm, (try self.owner.snapshotV1()).committed_state);
        var audible = false;
        // Pulse fixture has actual quiet intervals: inspect a fixed 1024 frames,
        // not only the final quantum or an adaptive search for a nonzero sample.
        for (0..16) |_| {
            try self.step();
            for (self.output) |sample| {
                try t.expect(std.math.isFinite(sample));
                audible = audible or sample != 0;
            }
        }
        try t.expect(audible);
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
        try t.expectError(error.InvalidState, self.owner.start(binding.bank, f.source_base.state_calm));
        try t.expectError(error.AcquisitionClosed, self.owner.submitV1(binding.bank, .{ .set_state = .{ .state = f.source_base.state_calm } }));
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
        if (ready) try t.expectError(error.StaleAssetGeneration, self.owner.start(previous.bank, f.source_base.state_calm));
        return binding;
    }
    fn beginGraph(self: *Rig, binding: Binding, is_activation: bool) !GraphTicket {
        const boundary = try self.session.acquireBoundary();
        defer self.session.releaseBoundary(boundary) catch unreachable;
        return if (is_activation)
            try self.session.beginResidentGraphActivationV1(boundary, self.owner, binding)
        else
            try self.session.beginResidentGraphRetirementV1(boundary, self.owner, binding);
    }
    fn graphPhase(self: *Rig, ticket: GraphTicket, is_activation: bool) !music.PhaseReceipt {
        for (0..64) |_| {
            const result = try self.owner.pollResidentGraphTransitionV1(ticket);
            switch (result) {
                .pending => try self.step(),
                .activation_ready => |phase| {
                    try t.expect(is_activation);
                    try checkPhase(phase, ticket.binding);
                    return phase;
                },
                .retired => |phase| {
                    try t.expect(!is_activation);
                    try checkPhase(phase, ticket.binding);
                    return phase;
                },
                else => return error.UnexpectedGraphTransitionTerminal,
            }
        }
        return error.GraphTransitionDidNotComplete;
    }
    fn activate(self: *Rig, binding: Binding) !music.PhaseReceipt {
        const boundary = try self.session.acquireBoundary();
        try t.expectError(error.DrainPending, self.session.makeResidentRebindReadyV1(boundary, self.owner, binding));
        const ticket = try self.session.beginResidentGraphActivationV1(boundary, self.owner, binding);
        try self.session.releaseBoundary(boundary);
        const phase = try self.graphPhase(ticket, true);
        const status = try self.owner.residentGraphStageStatusV1();
        try t.expect(status.graph != null and !status.explicit_ready);
        try t.expectEqualDeep(phase, status.activation.?);
        try self.owner.ackResidentGraphTransitionV1(ticket);
        try t.expectError(error.InvalidHandle, self.owner.pollResidentGraphTransitionV1(ticket));
        try t.expectError(error.InvalidState, self.owner.start(binding.bank, f.source_base.state_calm));
        const ready_boundary = try self.session.acquireBoundary();
        defer self.session.releaseBoundary(ready_boundary) catch unreachable;
        try self.session.makeResidentRebindReadyV1(ready_boundary, self.owner, binding);
        try t.expect((try self.owner.residentGraphStageStatusV1()).explicit_ready);
        return phase;
    }
    fn retire(self: *Rig, binding: Binding) !music.PhaseReceipt {
        const ticket = try self.beginGraph(binding, false);
        const phase = try self.graphPhase(ticket, false);
        try t.expect((try self.owner.residentGraphStageStatusV1()).graph == null);
        try self.owner.ackResidentGraphTransitionV1(ticket);
        try t.expectError(error.InvalidHandle, self.owner.pollResidentGraphTransitionV1(ticket));
        return phase;
    }
    fn finish(self: *Rig) !void {
        if (self.ticket) |ticket| {
            const state = try self.owner.pollResidentRebindV1(ticket);
            if (state == .preparing) return error.DrainPending;
            if (state == .prepared) try self.owner.cancelResidentRebindV1(ticket);
            try self.ack(ticket);
        }
        try self.owner.shutdown();
        for (0..64) |_| {
            try self.pump();
            if ((try self.session.lossStatus()).lost) try self.session.drainShutdown() else try self.session.renderInto(&self.output, quantum);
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
        self.finish() catch |err| std.debug.print("graph stage cleanup retained: {s}\n", .{@errorName(err)});
    }
};

test "same owner plain graph plain graph uses real install retire receipts and serial bound explicit readiness" {
    var plain = try f.buildPlain(a);
    defer plain.deinit();
    var graph = try f.buildGraph(a, false);
    defer graph.deinit();
    var dynamic = try f.buildGraph(a, true);
    defer dynamic.deinit();
    try samePlatform(plain, graph);
    try samePlatform(plain, dynamic);
    try t.expectEqualDeep(graph.graph_profile, dynamic.graph_profile);
    const run = try Rig.create(&plain, graph.graph_profile.?);
    defer run.cleanup();
    const owner = run.owner;
    const renderer = run.session.renderer();
    try run.load(plain.bytes);
    try run.start();
    const frame = renderer.renderFrame();
    const call = renderer.callObservation().sequence;
    const old = try run.stopUnload();
    const bound = try run.commit(old, graph.bytes, .graph_resident_stinger, false);
    const installed = try run.activate(bound);
    const old_graph = (try run.owner.residentGraphStageStatusV1()).graph.?;
    try run.start();
    try run.stop();
    const retired = try run.retire(bound);
    try t.expect(retired.effective_frame > installed.effective_frame);
    try t.expectError(error.StaleGraph, run.control.prepareBusTargetBatch(old_graph, &.{.{ .target = .{ .target = .{ .bus_gain = 0 }, .value = 1 } }}));
    const old_graph_binding = try run.unload();
    const new_plain = try run.commit(old_graph_binding, plain.bytes, .plain, true);
    try run.start();
    const old_plain = try run.stopUnload();
    const new_graph = try run.commit(old_plain, dynamic.bytes, .graph_resident_stinger, false);
    try t.expect(new_graph.binding_serial > new_plain.binding_serial and new_plain.binding_serial > bound.binding_serial);
    const new_installed = try run.activate(new_graph);
    try t.expect(new_installed.effective_frame > retired.effective_frame);
    try t.expect(!std.meta.eql(old_graph, (try run.owner.residentGraphStageStatusV1()).graph.?));
    try run.start();
    try run.stop();
    _ = try run.retire(new_graph);
    _ = try run.unload();
    try t.expect(run.owner == owner and run.session.renderer() == renderer);
    try t.expect(renderer.renderFrame() > frame and renderer.callObservation().sequence > call);
}

test "foreign prepared target batch holds one real retire in pending release until original caller releases" {
    var plain = try f.buildPlain(a);
    defer plain.deinit();
    var graph = try f.buildGraph(a, false);
    defer graph.deinit();
    try samePlatform(plain, graph);
    const run = try Rig.create(&plain, graph.graph_profile.?);
    defer run.cleanup();
    try run.load(plain.bytes);
    const old = try run.unload();
    const bound = try run.commit(old, graph.bytes, .graph_resident_stinger, false);
    _ = try run.activate(bound);
    const handle = (try run.owner.residentGraphStageStatusV1()).graph.?;
    // Prepared only: no schedule owns it, and no retained ref can hide the slot.
    const foreign = try run.control.prepareBusTargetBatch(handle, &.{.{ .target = .{ .target = .{ .bus_gain = 0 }, .value = 1 } }});
    var owned = true;
    defer if (owned) run.control.releaseBusTargetBatch(foreign) catch unreachable;
    const ticket = try run.beginGraph(bound, false);
    var pending_release = false;
    for (0..32) |_| {
        const observed = try run.owner.pollResidentGraphTransitionV1(ticket);
        try t.expect(observed == .pending);
        if (observed.pending == .pending_release) {
            pending_release = true;
            break;
        }
        try run.step();
    }
    try t.expect(pending_release);
    const status = try run.owner.residentGraphStageStatusV1();
    try t.expectEqualDeep(handle, status.graph.?);
    try t.expectEqualDeep(ticket, status.transition.?);
    for (0..4) |_| {
        try run.step();
        const observed = try run.owner.pollResidentGraphTransitionV1(ticket);
        try t.expect(observed == .pending and observed.pending == .pending_release);
    }
    try run.control.releaseBusTargetBatch(foreign);
    owned = false;
    const phase = try run.graphPhase(ticket, false);
    try t.expect(phase.outcome == .executed);
    try run.owner.ackResidentGraphTransitionV1(ticket);
    try t.expectError(error.InvalidHandle, run.owner.ackResidentGraphTransitionV1(ticket));
    try t.expect((try run.owner.residentGraphStageStatusV1()).graph == null);
    _ = try run.unload();
}

test "committed graph never activated releases without an invented render retirement phase" {
    var plain = try f.buildPlain(a);
    defer plain.deinit();
    var graph = try f.buildGraph(a, false);
    defer graph.deinit();
    const run = try Rig.create(&plain, graph.graph_profile.?);
    defer run.cleanup();
    try run.load(plain.bytes);
    const previous = try run.unload();
    const bound = try run.commit(previous, graph.bytes, .graph_resident_stinger, false);
    try t.expect((try run.owner.residentGraphStageStatusV1()).graph == null);
    const ticket = try run.beginGraph(bound, false);
    var released = false;
    for (0..32) |_| {
        const result = try run.owner.pollResidentGraphTransitionV1(ticket);
        if (result == .released_without_install) {
            released = true;
            break;
        }
        try t.expect(result == .pending);
        try run.step();
    }
    try t.expect(released);
    try run.owner.ackResidentGraphTransitionV1(ticket);
    const old = try run.unload();
    _ = try run.commit(old, plain.bytes, .plain, true);
    try run.start();
    _ = try run.stopUnload();
}

test "serviced loss after real graph install cannot open ready and preserves binding history through retire and plain replacement" {
    var plain = try f.buildPlain(a);
    defer plain.deinit();
    var graph = try f.buildGraph(a, false);
    defer graph.deinit();
    const run = try Rig.create(&plain, graph.graph_profile.?);
    defer run.cleanup();
    try run.load(plain.bytes);
    const previous = try run.unload();
    const bound = try run.commit(previous, graph.bytes, .graph_resident_stinger, false);
    const install = try run.beginGraph(bound, true);
    const installed = try run.graphPhase(install, true);
    try run.owner.ackResidentGraphTransitionV1(install);
    try t.expect(!((try run.owner.residentGraphStageStatusV1()).explicit_ready));
    try t.expect(run.session.signalLost());
    try t.expect(!run.session.signalLost());
    try run.session.serviceDeviceLoss(.restart_at_bar);
    const loss = try run.session.lossStatus();
    try t.expect(loss.pending and loss.lost);
    try t.expectError(error.DrainPending, run.session.reopen(loss.epoch));
    try run.pump();
    try t.expect(run.owner.deviceEpochAcceptedV1(loss.epoch));
    try run.session.reopen(loss.epoch);
    const lost_status = try run.owner.residentGraphStageStatusV1();
    try t.expect(lost_status.loss_stopped and !lost_status.explicit_ready);
    try t.expectEqualDeep(bound, lost_status.last_loss_binding.?);
    const boundary = try run.session.acquireBoundary();
    try t.expectError(error.UnsupportedCapability, run.session.makeResidentRebindReadyV1(boundary, run.owner, bound));
    try run.session.releaseBoundary(boundary);
    try t.expectError(error.AcquisitionClosed, run.owner.submitV1(bound.bank, .{ .set_state = .{ .state = f.source_base.state_calm } }));
    const retired = try run.retire(bound);
    try t.expect(retired.effective_frame >= installed.effective_frame);
    const old = try run.unload();
    _ = try run.commit(old, plain.bytes, .plain, true);
    try t.expectEqualDeep(bound, (try run.owner.residentGraphStageStatusV1()).last_loss_binding.?);
    try run.start();
    _ = try run.stopUnload();
}

test "graph activation real allocator failure retains accepted terminal until acknowledgement and never opens music" {
    var plain = try f.buildPlain(a);
    defer plain.deinit();
    var graph = try f.buildGraph(a, false);
    defer graph.deinit();
    var failing = t.FailingAllocator.init(a, .{});
    const run = try Rig.createWithOwnerAllocator(&plain, graph.graph_profile.?, failing.allocator());
    defer {
        failing.fail_index = std.math.maxInt(usize);
        run.cleanup();
    }
    try run.load(plain.bytes);
    const previous = try run.unload();
    const bound = try run.commit(previous, graph.bytes, .graph_resident_stinger, false);
    failing.fail_index = failing.alloc_index;
    const ticket = try run.beginGraph(bound, true);
    var failed = false;
    for (0..32) |_| {
        const result = try run.owner.pollResidentGraphTransitionV1(ticket);
        if (result == .failed) {
            try t.expect(result.failed.phase == null);
            failed = true;
            break;
        }
        try t.expect(result == .pending);
        try run.step();
    }
    try t.expect(failed and failing.has_induced_failure);
    failing.fail_index = std.math.maxInt(usize);
    const status = try run.owner.residentGraphStageStatusV1();
    try t.expect(!status.explicit_ready and status.graph == null);
    try t.expectEqualDeep(bound, status.binding.?);
    try t.expectEqualDeep(ticket, status.transition.?);
    try t.expectError(error.InvalidState, run.owner.start(bound.bank, f.source_base.state_calm));
    try run.owner.ackResidentGraphTransitionV1(ticket);
    const release = try run.beginGraph(bound, false);
    var released = false;
    for (0..32) |_| {
        const result = try run.owner.pollResidentGraphTransitionV1(release);
        if (result == .released_without_install) {
            released = true;
            break;
        }
        try t.expect(result == .pending);
        try run.step();
    }
    try t.expect(released);
    try run.owner.ackResidentGraphTransitionV1(release);
    const old = try run.unload();
    _ = try run.commit(old, plain.bytes, .plain, true);
    try run.start();
    _ = try run.stopUnload();
}

fn advance(run: *Rig, frames: u32) !void {
    const pcm = try run.render(frames);
    defer a.free(pcm);
    for (pcm) |sample| try t.expect(std.math.isFinite(sample));
}
fn waitExecuted(run: *Rig, ticket: music.MusicRequestTicketV1, expected_diagnostic_phases: usize) !music.PhaseReceipt {
    var accepted: usize = 0;
    for (0..128) |_| {
        try run.pump();
        while (try run.owner.pollReceiptV1()) |receipt| {
            try t.expectEqualDeep(ticket, receipt.ticket);
            switch (receipt.event) {
                .accepted => accepted += 1,
                .terminal => |terminal| {
                    try t.expect(terminal == .executed);
                    try t.expectEqual(.executed, terminal.executed.outcome);
                    try t.expectEqual(@as(usize, 1), accepted);
                    var diagnostic_phases: usize = 0;
                    while (try run.owner.pollPhaseReceiptV1()) |phase| {
                        try t.expectEqualDeep(terminal.executed, phase);
                        diagnostic_phases += 1;
                    }
                    try t.expectEqual(expected_diagnostic_phases, diagnostic_phases);
                    try t.expect((try run.owner.pollReceiptV1()) == null);
                    return terminal.executed;
                },
            }
        }
        try advance(run, quantum);
    }
    return error.MissingActualExecutedReceipt;
}
fn adapterCreate(run: *Rig) !*music.RuntimeEventAdapterV1 {
    const choices = [_]music.RuntimeEventChoiceV1{.{ .sound_id = base.sound_sfx, .gain = 1 }};
    const events = [_]music.RuntimeEventV1{.{ .id = 71, .choices = &choices, .loop = true }};
    return music.RuntimeEventAdapterV1.create(a, run.owner, run.bank.?, &events, .{ .instance_capacity = 1 });
}
fn expectVoice(run: *Rig, instance: rt.InstanceHandle, present: bool) !void {
    const snapshot = run.control.acquireSnapshot();
    defer snapshot.release();
    var found = false;
    for (snapshot.snapshot.voices[0..snapshot.snapshot.voice_count]) |voice| if (voice.instance.eql(instance)) {
        found = true;
    };
    try t.expectEqual(present, found);
}
const Cleanup = struct {
    run: *Rig,
    adapter: ?*music.RuntimeEventAdapterV1 = null,
    instance: ?rt.InstanceHandle = null,
    fn finish(self: *Cleanup) !void {
        if (self.adapter) |adapter| {
            if (self.instance) |instance| adapter.stop(instance, 0) catch |err| {
                if (err != error.StaleInstance) return err;
            };
            for (0..4) |_| {
                try self.run.pump();
                try advance(self.run, quantum);
            }
            try self.run.pump();
            while (try adapter.pollCompletion()) |_| {}
            try adapter.destroy();
            self.adapter = null;
        }
        // Existing public fixture checks actual destroyQuiescent sample leases
        // and live instances are both zero; cleanup failure is never swallowed.
        try self.run.stop();
        const graph_status = try self.run.owner.residentGraphStageStatusV1();
        _ = try self.run.retire(graph_status.binding.?);
        const old = try self.run.unload();
        // Cleanup is real graph release and old Generation retirement, not just
        // ordinary music shutdown with a retained installed graph.
        _ = old;
        try self.run.finish();
    }
};
const Captured = struct {
    pcm: []f32,
    from: u64,
    music_start: u64,
    stinger_start: u64,
    detector_on: u64,
    detector_off: u64,
};
fn capture(built: *const f.Built, detector: bool) !Captured {
    var plain = try f.buildPlain(a);
    defer plain.deinit();
    try samePlatform(plain, built.*);
    const run = try Rig.create(&plain, built.graph_profile.?);
    var cleanup: Cleanup = .{ .run = run };
    defer cleanup.finish() catch @panic("sidechain/stinger public cleanup incomplete");
    try run.load(plain.bytes);
    try run.start();
    const previous = try run.stopUnload();
    const binding = try run.commit(previous, built.bytes, .graph_resident_stinger, false);
    _ = try run.activate(binding);
    const music_phase = try waitExecuted(run, try run.owner.start(run.bank.?, base.state_calm), 1);
    const trigger = try run.owner.submitV1(run.bank.?, .{ .trigger_stinger = stinger });
    // Policy plans publish the credit-backed request terminal and retained
    // lifetime.start_phase, not an extra diagnostic phase-queue copy. Ordinary
    // start above does emit one such copy. Check the actual separate contracts.
    const stinger_phase = try waitExecuted(run, trigger, 0);
    try t.expectEqual(base.state_calm, (try run.owner.snapshotV1()).committed_state);
    const adapter = try adapterCreate(run);
    cleanup.adapter = adapter;
    const from = run.session.renderer().renderFrame();
    const on = from + on_block * quantum;
    const off = from + off_block * quantum;
    // Keep the scalar source reference within the first actual Music segment.
    try t.expect(from + blocks * quantum < music_phase.effective_frame + base.segment_frames);
    const pcm = try a.alloc(f32, blocks * quantum * 2);
    errdefer a.free(pcm);
    var completions: usize = 0;
    for (0..blocks) |block| {
        try t.expectEqual(from + block * quantum, run.session.renderer().renderFrame());
        // Public frontier is the actual Control journal timestamp. With no
        // adapter tail, the next Render gate applies play/update/stop before
        // its first sample (runtime.delta/executeDelta), not at a guessed tick.
        try t.expectEqual(run.session.renderer().renderFrame(), try run.control.residentCaptureFrame());
        try t.expectEqual(@as(u64, 0), (try run.session.accountingSnapshot()).pending_frames);
        if (detector and block == on_block) {
            const instance = try adapter.postEvent(71);
            cleanup.instance = instance;
            // Ordinary SFX defaults to a 20 kHz one-pole lowpass. Define
            // this raw-WAV detector stimulus through the real public update:
            // Nyquist cutoff bypasses that filter; no scalar state is guessed.
            try adapter.update(instance, .{ .instance = instance, .params = .{ .pan = -1, .lowpass_hz = 24000 }, .ramp_frames = 0 });
        }
        if (detector and block == off_block) try adapter.stop(cleanup.instance.?, 0);
        try run.pump();
        const chunk = try run.render(quantum);
        defer a.free(chunk);
        @memcpy(pcm[block * quantum * 2 ..][0 .. quantum * 2], chunk);
        try run.pump();
        while (try adapter.pollCompletion()) |completion| {
            try t.expect(detector and block >= off_block);
            try t.expectEqual(@as(u64, 71), completion.event);
            try t.expect(completion.instance.eql(cleanup.instance.?));
            try t.expectEqual(.stopped, completion.reason);
            completions += 1;
        }
        if (detector and block == on_block + 1) try expectVoice(run, cleanup.instance.?, true);
        if (detector and block == off_block + 1) try expectVoice(run, cleanup.instance.?, false);
        try t.expect((try run.owner.pollReceiptV1()) == null);
    }
    try t.expectEqual(@as(usize, if (detector) 1 else 0), completions);
    cleanup.instance = null;
    // Prove the stinger was genuinely active during detector traffic, and let
    // its own finite source run to the natural terminal/physical retirement.
    var lifetime = try run.owner.stingerLifetimeV1(trigger);
    try t.expect(!lifetime.physical_drained);
    for (0..128) |_| {
        try run.pump();
        lifetime = try run.owner.stingerLifetimeV1(trigger);
        if (lifetime.physical_drained) break;
        try advance(run, quantum);
    }
    try t.expect(lifetime.physical_drained);
    try t.expectEqualDeep(stinger_phase, lifetime.start_phase.?);
    try t.expectEqual(.natural, lifetime.terminal.?.reason);
    try t.expectEqual(stinger_phase.effective_frame + base.segment_frames, lifetime.terminal.?.boundary_frame);
    try t.expectEqual(@as(?u64, lifetime.terminal.?.boundary_frame - 1), lifetime.terminal.?.last_sample_frame);
    try run.owner.acknowledgeStingerV1(trigger, lifetime.incarnation);
    return .{ .pcm = pcm, .from = from, .music_start = music_phase.effective_frame, .stinger_start = stinger_phase.effective_frame, .detector_on = on, .detector_off = off };
}
fn wave(index: usize, frame: u64, begin: u64) f32 {
    if (frame < begin or frame >= begin + base.segment_frames) return 0;
    return @as(f32, @floatFromInt(base.pcm16(base.pulses[index], @intCast(frame - begin), 0))) / 32768;
}
fn scalar(value: Captured, output_frame: u64, detector: bool) f32 {
    if (output_frame < latency) return 0;
    const program_frame = output_frame - latency;
    const detector_frame = output_frame - post_compressor_delay;
    const program = wave(0, program_frame, value.music_start) + wave(1, program_frame, value.music_start) + wave(4, program_frame, value.stinger_start);
    // Public EventAdapter normal-ingress voices start at zero gain and advance
    // by 1/128 after each sample. A zero-frame stop uses one release sample:
    // the off frame still contributes its current gain before retirement.
    const startup_gain: f32 = if (detector_frame >= value.detector_on)
        @min(@as(f32, 1), @as(f32, @floatFromInt(detector_frame - value.detector_on)) / 128)
    else
        0;
    const level = if (detector and detector_frame >= value.detector_on and detector_frame <= value.detector_off)
        @abs(wave(4, detector_frame, value.detector_on) * startup_gain * rt.channel_layout.half_power)
    else
        0;
    const reduction: f32 = if (level == 0) 0 else @min(@as(f32, 24), @max(@as(f32, 0), 20 * @log10(level) + 24) * 0.75);
    const gain = std.math.pow(f32, 10, -reduction / 20);
    return program * gain * rt.channel_layout.half_power;
}
test "stage installed graph zero envelope detector SFX and resident stinger preserve independent scalar PCM" {
    var built = try f.buildGraph(a, false);
    defer built.deinit();
    {
        var loaded = try bank.MusicBank.load(a, built.bytes);
        defer loaded.deinit();
        try t.expectEqual(@as(u32, latency), loaded.bus_graph.?.report.graph.latency_frames);
    }
    const off = try capture(&built, false);
    defer a.free(off.pcm);
    const on = try capture(&built, true);
    defer a.free(on.pcm);
    try t.expectEqual(off.from, on.from);
    try t.expectEqual(off.music_start, on.music_start);
    try t.expectEqual(off.stinger_start, on.stinger_start);
    var changed: usize = 0;
    var audible_before: usize = 0;
    var audible_after: usize = 0;
    for (on.pcm, off.pcm, 0..) |actual, reference, index| {
        const frame = on.from + index / 2;
        const expected = scalar(on, frame, true);
        const no_detector = scalar(off, frame, false);
        try t.expect(std.math.isFinite(actual) and std.math.isFinite(reference));
        try t.expect(@abs(expected) < 1 and @abs(no_detector) < 1);
        try t.expectApproxEqAbs(expected, actual, 0.000004);
        try t.expectApproxEqAbs(no_detector, reference, 0.000004);
        if (@abs(expected - no_detector) > 0.0001) {
            try t.expect(@abs(actual - reference) > 0.0001);
            changed += 1;
        }
        if (frame < on.detector_on and @abs(expected) > 0.001) audible_before += 1;
        if (frame >= on.detector_off + latency and @abs(expected) > 0.001) {
            try t.expectApproxEqAbs(reference, actual, 0.000004);
            audible_after += 1;
        }
    }
    try t.expect(changed >= 8 and audible_before >= 8 and audible_after >= 8);
}

// Independent mathematics for the declared 4/0/64 dB envelope. No production
// Compressor, smoothDb, requestedReduction, Graph, or meter drives this oracle.
// Its state is f64 throughout, unlike the production f32 retained state.
const EnvelopeReference = struct {
    reduction_db: f64 = 0,
    frames: usize = 0,
    fn advance(self: *EnvelopeReference, value: Captured, output_frame: u64) f64 {
        const detector_frame = output_frame - post_compressor_delay;
        var level: f64 = 0;
        if (detector_frame >= value.detector_on and detector_frame <= value.detector_off) {
            const age = detector_frame - value.detector_on;
            const startup = @min(@as(f64, 1), @as(f64, @floatFromInt(age)) / 128);
            level = @abs(@as(f64, wave(4, detector_frame, value.detector_on)) * startup * @as(f64, rt.channel_layout.half_power));
        }
        const target = if (level == 0) 0 else @min(@as(f64, 24), @max(@as(f64, 0), 20 * @log10(level) + 24) * 0.75);
        const tau: f64 = if (target >= self.reduction_db) 4 else 64;
        self.reduction_db = target + (self.reduction_db - target) * @exp(-1 / tau);
        self.frames += 1;
        const program_frame = output_frame - latency;
        const program = @as(f64, wave(0, program_frame, value.music_start)) + @as(f64, wave(1, program_frame, value.music_start)) + @as(f64, wave(4, program_frame, value.stinger_start));
        return program * std.math.pow(f64, 10, -self.reduction_db / 20) * @as(f64, rt.channel_layout.half_power);
    }
};

test "stage installed graph attack4 release64 preserves real cross quantum envelope and audible release tail" {
    var built = try f.buildGraph(a, true);
    defer built.deinit();
    {
        var loaded = try bank.MusicBank.load(a, built.bytes);
        defer loaded.deinit();
        try t.expectEqual(@as(u32, latency), loaded.bus_graph.?.report.graph.latency_frames);
    }
    const off = try capture(&built, false);
    defer a.free(off.pcm);
    const on = try capture(&built, true);
    defer a.free(on.pcm);
    try t.expectEqual(off.from, on.from);
    try t.expectEqual(off.music_start, on.music_start);
    try t.expectEqual(off.stinger_start, on.stinger_start);
    // The detector has never sounded before this interval. This proves the
    // mathematical initial state, rather than resetting a live production DSP.
    try t.expect(on.from >= latency and on.from - post_compressor_delay < on.detector_on);
    var continuous: EnvelopeReference = .{};
    var reset_each_quantum: EnvelopeReference = .{};
    var attack_witnesses: usize = 0;
    var release_witnesses: usize = 0;
    var release_blocks: u64 = 0;
    var continuity_blocks: u64 = 0;
    for (0..blocks * quantum) |index| {
        const frame = on.from + index;
        // Wrong-model negative control only: the SUT is never reset. Observable
        // disagreement with this model witnesses state carried across callbacks.
        if (index % quantum == 0) reset_each_quantum.reduction_db = 0;
        const expected64 = continuous.advance(on, frame);
        const reset64 = reset_each_quantum.advance(on, frame);
        const expected: f32 = @floatCast(expected64);
        const reset: f32 = @floatCast(reset64);
        const instantaneous = scalar(on, frame, true);
        const no_detector = scalar(off, frame, false);
        const distinguishes_attack = @abs(expected) - @abs(instantaneous) > 0.0001;
        const distinguishes_release = frame - post_compressor_delay > on.detector_off and @abs(no_detector) - @abs(expected) > 0.0001;
        const distinguishes_reset = @abs(expected - reset) > 0.0001;
        // Advance exactly once per audio frame, then reuse for both channels.
        for (0..2) |channel| {
            const actual = on.pcm[index * 2 + channel];
            const reference = off.pcm[index * 2 + channel];
            try t.expect(std.math.isFinite(actual) and std.math.isFinite(reference));
            try t.expect(@abs(expected) < 1 and @abs(no_detector) < 1);
            try t.expectApproxEqAbs(expected, actual, 0.000004);
            try t.expectApproxEqAbs(no_detector, reference, 0.000004);
            if (distinguishes_attack) try t.expect(@abs(actual) - @abs(instantaneous) > 0.00009);
            if (distinguishes_release) try t.expect(@abs(reference) - @abs(actual) > 0.00009);
            if (distinguishes_reset) try t.expect(@abs(actual - reset) > 0.00009);
        }
        const bit = @as(u64, 1) << @as(u6, @intCast(index / quantum));
        if (distinguishes_attack) attack_witnesses += 1;
        if (distinguishes_release) {
            release_witnesses += 1;
            release_blocks |= bit;
        }
        if (distinguishes_reset) continuity_blocks |= bit;
    }
    try t.expectEqual(@as(usize, blocks * quantum), continuous.frames);
    try t.expectEqual(@as(usize, blocks * quantum), reset_each_quantum.frames);
    try t.expect(attack_witnesses >= 1);
    try t.expect(release_witnesses >= 1 and @popCount(release_blocks) >= 2);
    try t.expect(@popCount(continuity_blocks) >= 2);
}

fn waitGraphTerminal(run: *Rig, ticket: GraphTicket) !music.MusicRuntime.ResidentGraphTransitionResultV1 {
    for (0..64) |_| {
        const result = try run.owner.pollResidentGraphTransitionV1(ticket);
        if (result != .pending) return result;
        try run.step();
    }
    return error.GraphTransitionDidNotComplete;
}
fn serviceStageLoss(run: *Rig) !void {
    try t.expect(run.session.signalLost());
    try run.session.serviceDeviceLoss(.restart_at_bar);
    const loss = try run.session.lossStatus();
    try t.expect(loss.pending and loss.lost);
    try run.pump();
    try t.expect(run.owner.deviceEpochAcceptedV1(loss.epoch));
    try run.session.reopen(loss.epoch);
}

test "premature graph unload refuses without stranding actual retirement or changing readiness" {
    var plain = try f.buildPlain(a);
    defer plain.deinit();
    var graph = try f.buildGraph(a, false);
    defer graph.deinit();
    const run = try Rig.create(&plain, graph.graph_profile.?);
    defer run.cleanup();
    try run.load(plain.bytes);
    const previous = try run.unload();
    const bound = try run.commit(previous, graph.bytes, .graph_resident_stinger, false);
    _ = try run.activate(bound);
    const before = try run.owner.residentGraphStageStatusV1();
    try t.expectError(error.DrainPending, run.owner.unloadBank(bound.bank));
    try t.expectEqualDeep(before, try run.owner.residentGraphStageStatusV1());
    try t.expect(!(try run.owner.drainStatusV1()).unloading);
    const ticket = try run.beginGraph(bound, false);
    const pending = try run.owner.residentGraphStageStatusV1();
    try t.expectError(error.DrainPending, run.owner.unloadBank(bound.bank));
    try t.expectEqualDeep(pending, try run.owner.residentGraphStageStatusV1());
    _ = try run.graphPhase(ticket, false);
    // Even an executed retire retains its bounded result until exact ack.
    try t.expectError(error.DrainPending, run.owner.unloadBank(bound.bank));
    try t.expect(!(try run.owner.drainStatusV1()).unloading);
    try run.owner.ackResidentGraphTransitionV1(ticket);
    _ = try run.unload();
}

test "loss before graph preparation preserves failed activation and permits actual never-installed cleanup" {
    var plain = try f.buildPlain(a);
    defer plain.deinit();
    var graph = try f.buildGraph(a, false);
    defer graph.deinit();
    const run = try Rig.create(&plain, graph.graph_profile.?);
    defer run.cleanup();
    try run.load(plain.bytes);
    const previous = try run.unload();
    const bound = try run.commit(previous, graph.bytes, .graph_resident_stinger, false);
    const activate = try run.beginGraph(bound, true);
    // No Control prepare or render occurs between acceptance and real loss.
    try serviceStageLoss(run);
    const terminal = try waitGraphTerminal(run, activate);
    try t.expect(terminal == .failed and terminal.failed.phase == null);
    const stopped = try run.owner.residentGraphStageStatusV1();
    try t.expect(stopped.loss_stopped and !stopped.explicit_ready and stopped.graph == null);
    try t.expectEqualDeep(bound, stopped.last_loss_binding.?);
    try run.owner.ackResidentGraphTransitionV1(activate);
    const retire = try run.beginGraph(bound, false);
    try t.expect((try waitGraphTerminal(run, retire)) == .released_without_install);
    try run.owner.ackResidentGraphTransitionV1(retire);
    const old = try run.unload();
    _ = try run.commit(old, plain.bytes, .plain, true);
    try t.expectEqualDeep(bound, (try run.owner.residentGraphStageStatusV1()).last_loss_binding.?);
    try run.start();
    _ = try run.stopUnload();
}

test "loss after retirement acceptance keeps installed graph until a new epoch retirement really executes" {
    var plain = try f.buildPlain(a);
    defer plain.deinit();
    var graph = try f.buildGraph(a, false);
    defer graph.deinit();
    const run = try Rig.create(&plain, graph.graph_profile.?);
    defer run.cleanup();
    try run.load(plain.bytes);
    const previous = try run.unload();
    const bound = try run.commit(previous, graph.bytes, .graph_resident_stinger, false);
    _ = try run.activate(bound);
    const actual_graph = (try run.owner.residentGraphStageStatusV1()).graph.?;
    const old_retire = try run.beginGraph(bound, false);
    // Loss is serviced before this retirement can prepare a schedule block.
    try serviceStageLoss(run);
    const terminal = try waitGraphTerminal(run, old_retire);
    try t.expect(terminal == .failed and terminal.failed.phase == null);
    const retained = try run.owner.residentGraphStageStatusV1();
    try t.expectEqualDeep(actual_graph, retained.graph.?);
    try t.expect(retained.loss_stopped and !retained.explicit_ready);
    try run.owner.ackResidentGraphTransitionV1(old_retire);
    const retired = try run.retire(bound);
    try t.expectEqual(.executed, retired.outcome);
    try t.expect((try run.owner.residentGraphStageStatusV1()).graph == null);
    _ = try run.unload();
}

test "undersized fixed graph stage envelope rejects real candidate while preserving prior tombstone and cleanup" {
    var plain = try f.buildPlain(a);
    defer plain.deinit();
    var graph = try f.buildGraph(a, false);
    defer graph.deinit();
    var small = graph.graph_profile.?;
    try t.expect(small.buses > 1);
    small.buses -= 1;
    try small.validate(); // Valid capacity profile, insufficient for this real bank.
    const run = try Rig.create(&plain, small);
    defer run.cleanup();
    try run.load(plain.bytes);
    const previous = try run.unload();
    const ticket = try run.prepare(previous, graph.bytes, .graph_resident_stinger);
    const failed = try run.owner.pollResidentRebindV1(ticket);
    try t.expect(failed == .failed);
    try t.expectEqual(error.ResourceLimitExceeded, failed.failed);
    try t.expectEqualDeep(previous, try run.owner.residentBindingIdentityV1());
    const status = try run.owner.residentGraphStageStatusV1();
    try t.expect(status.binding == null and status.graph == null and status.transition == null);
    try run.ack(ticket);
    // No fabricated reset or identity reuse: real shutdown owns final cleanup.
}

fn externalGroupCommand(run: *Rig, payload: rt.ScheduledPayload) !void {
    const snapshot = try run.owner.snapshotV1();
    const at = try run.control.earliestPlanFrame();
    const scheduler = &run.control.scheduled;
    // Public raw-plan pattern: only read current identity, never modify it.
    const command: rt.ScheduledCommand = .{ .identity = .{ .command_id = 1, .token = .{
        .context = @enumFromInt(run.bank.?.context),
        .asset_generation = @enumFromInt(run.bank.?.asset_generation),
        .transport_epoch = @enumFromInt(snapshot.transport_epoch),
        .plan_id = @enumFromInt(scheduler.latest_plan_id),
        .plan_epoch = @enumFromInt(try std.math.add(u64, scheduler.latest_plan_epoch, 1)),
        .phase_id = @enumFromInt(1),
    }, .phase_order = 0, .execute_frame = at, .group_id = 1 }, .payload = payload };
    const block = try run.control.prepareSchedule(at, try std.math.add(u64, at, 1), &.{command});
    try run.control.submitSchedule(block);
    for (0..32) |_| {
        try run.step();
        if (try run.control.scheduleResult(block)) |result| {
            try t.expectEqual(@as(u16, 1), result.count);
            try t.expectEqual(.none, result.receipts[0].reason);
            try t.expectEqual(.success, result.receipts[0].result);
            try run.control.releaseSchedule(block);
            return;
        }
    }
    return error.ForeignGroupScheduleDidNotComplete;
}

test "actual render rejects graph retirement for identified foreign Mixer group until original caller stops it" {
    var plain = try f.buildPlain(a);
    defer plain.deinit();
    var graph = try f.buildGraph(a, false);
    defer graph.deinit();
    const run = try Rig.create(&plain, graph.graph_profile.?);
    const sample_owner = a.create(rt.SampleOwner) catch |err| {
        run.cleanup();
        return err;
    };
    const samples = [_]f32{0.125} ** 1024;
    sample_owner.* = try rt.SampleOwner.init(&samples);
    var live = true;
    defer if (live) {
        sample_owner.retire();
        run.cleanup();
        if (sample_owner.canDestroy()) a.destroy(sample_owner);
    };
    try run.load(plain.bytes);
    const previous = try run.unload();
    const bound = try run.commit(previous, graph.bytes, .graph_resident_stinger, false);
    _ = try run.activate(bound);
    const graph_handle = (try run.owner.residentGraphStageStatusV1()).graph.?;
    const group = try run.control.prepareMusicGroup(.{ .segment = 9182, .generation = bound.bank.asset_generation, .layout = rt.channel_layout.mono, .segment_frames = samples.len, .loop = .{ .start = 0, .end = samples.len }, .layers = &.{.{ .owner = sample_owner, .layout = rt.channel_layout.mono, .generation = bound.bank.asset_generation }} }, rt.channel_layout.stereo, 48000);
    try externalGroupCommand(run, .{ .group_start = .{ .group = group } });
    const observed_group = try run.control.musicVoiceObservation(group);
    try t.expectEqual(.playing, observed_group.state);
    try t.expect(observed_group.group.eql(group));
    try t.expectEqual(bound.bank.asset_generation, observed_group.generation);
    {
        const snapshot = run.control.acquireSnapshot();
        defer snapshot.release();
        // Control snapshots include group plays, not just ordinary SFX. Read
        // the real prepared identity without mutating its custody or counters.
        const prepared = &run.control.prepared_groups[group.index];
        try t.expect(prepared.occupied and prepared.generation == group.generation);
        try t.expectEqual(@as(usize, 1), snapshot.snapshot.voice_count);
        const voice = snapshot.snapshot.voices[0];
        try t.expect(voice.owner == sample_owner);
        try t.expect(voice.instance.eql(prepared.plays[0].instance));
        try t.expectEqual(prepared.plays[0].reservation, voice.reservation);
    }
    const ticket = try run.beginGraph(bound, false);
    const rejected = try waitGraphTerminal(run, ticket);
    try t.expect(rejected == .failed);
    try t.expectEqual(.invalid_state, rejected.failed.reason);
    try t.expectEqualDeep(graph_handle, (try run.owner.residentGraphStageStatusV1()).graph.?);
    try t.expectEqual(.playing, (try run.control.musicVoiceObservation(group)).state);
    try t.expect(!sample_owner.canDestroy());
    try run.owner.ackResidentGraphTransitionV1(ticket);
    // Stage retirement does not stop or steal this foreign group. Its original
    // caller schedules the real stop and releases the actual group lifetime.
    try externalGroupCommand(run, .{ .group_stop = .{ .group = group, .release_frames = 0 } });
    var released = false;
    for (0..16) |_| {
        run.control.releaseMusicGroup(group) catch |err| switch (err) {
            error.DrainPending => {
                try run.step();
                continue;
            },
            else => return err,
        };
        released = true;
        break;
    }
    try t.expect(released);
    _ = try run.retire(bound);
    _ = try run.unload();
    sample_owner.retire();
    try run.finish();
    live = false;
    try t.expect(sample_owner.canDestroy());
    a.destroy(sample_owner);
}

test "queued graph activation lost before Render cannot publish activation and releases its real schedule custody" {
    var plain = try f.buildPlain(a);
    defer plain.deinit();
    var graph = try f.buildGraph(a, false);
    defer graph.deinit();
    const run = try Rig.create(&plain, graph.graph_profile.?);
    defer run.cleanup();
    try run.load(plain.bytes);
    const previous = try run.unload();
    const bound = try run.commit(previous, graph.bytes, .graph_resident_stinger, false);
    const ticket = try run.beginGraph(bound, true);
    const frame = run.session.renderer().renderFrame();
    for (0..8) |_| {
        try run.pump();
        const state = try run.owner.residentGraphStageStatusV1();
        if (state.progress == .queued) break;
    }
    const queued = try run.owner.residentGraphStageStatusV1();
    try t.expect(queued.progress == .queued and queued.graph != null);
    try t.expectEqual(frame, run.session.renderer().renderFrame());
    try serviceStageLoss(run);
    const result = try waitGraphTerminal(run, ticket);
    try t.expect(result == .failed);
    if (result.failed.phase) |phase| try t.expect(phase.outcome != .executed);
    const failed = try run.owner.residentGraphStageStatusV1();
    try t.expect(failed.graph == null and failed.activation == null and !failed.explicit_ready);
    try t.expectEqualDeep(bound, failed.last_loss_binding.?);
    try run.owner.ackResidentGraphTransitionV1(ticket);
    const cleanup_ticket = try run.beginGraph(bound, false);
    try t.expect((try waitGraphTerminal(run, cleanup_ticket)) == .released_without_install);
    try run.owner.ackResidentGraphTransitionV1(cleanup_ticket);
    _ = try run.unload();
}

test "loss during actual retirement pending release preserves foreign prepared batch and never reexecutes retire" {
    var plain = try f.buildPlain(a);
    defer plain.deinit();
    var graph = try f.buildGraph(a, false);
    defer graph.deinit();
    const run = try Rig.create(&plain, graph.graph_profile.?);
    defer run.cleanup();
    try run.load(plain.bytes);
    const previous = try run.unload();
    const bound = try run.commit(previous, graph.bytes, .graph_resident_stinger, false);
    _ = try run.activate(bound);
    const handle = (try run.owner.residentGraphStageStatusV1()).graph.?;
    const foreign = try run.control.prepareBusTargetBatch(handle, &.{.{ .target = .{ .target = .{ .bus_gain = 0 }, .value = 1 } }});
    var foreign_live = true;
    defer if (foreign_live) run.control.releaseBusTargetBatch(foreign) catch unreachable;
    const ticket = try run.beginGraph(bound, false);
    for (0..32) |_| {
        const state = try run.owner.pollResidentGraphTransitionV1(ticket);
        try t.expect(state == .pending);
        if (state.pending == .pending_release) break;
        try run.step();
    }
    const retired_waiting = try run.owner.pollResidentGraphTransitionV1(ticket);
    try t.expect(retired_waiting == .pending and retired_waiting.pending == .pending_release);
    // Graph has really detached, but the exact prepared batch slot still
    // belongs to its caller even if that slot holds no counted graph reference.
    const before_loss_frame = run.session.renderer().renderFrame();
    try serviceStageLoss(run);
    for (0..4) |_| {
        try run.step();
        const state = try run.owner.pollResidentGraphTransitionV1(ticket);
        try t.expect(state == .pending and state.pending == .pending_release);
    }
    try t.expectEqualDeep(handle, (try run.owner.residentGraphStageStatusV1()).graph.?);
    try run.control.releaseBusTargetBatch(foreign);
    foreign_live = false;
    const phase = try run.graphPhase(ticket, false);
    // Final result preserves original Render execution, before the loss, not a
    // newly issued retire against an already detached graph.
    try t.expect(phase.effective_frame <= before_loss_frame);
    try run.owner.ackResidentGraphTransitionV1(ticket);
    try t.expect((try run.owner.residentGraphStageStatusV1()).graph == null);
    _ = try run.unload();
}

const WrongThreadGraph = struct {
    run: *Rig,
    boundary: Session.Boundary,
    binding: Binding,
    activation_error: ?anyerror = null,
    retirement_error: ?anyerror = null,
    hook_error: ?anyerror = null,
    fn execute(self: *WrongThreadGraph) void {
        if (self.run.session.beginResidentGraphActivationV1(self.boundary, self.run.owner, self.binding)) |_| {} else |err| self.activation_error = err;
        if (self.run.session.beginResidentGraphRetirementV1(self.boundary, self.run.owner, self.binding)) |_| {} else |err| self.retirement_error = err;
        if (self.run.owner.beginResidentGraphTransitionOwnedV1(self.run.session, 0, self.binding, .activate)) |_| {} else |err| self.hook_error = err;
    }
};
test "typed graph bridge rejects foreign Control thread and unauthenticated owned hook before mutation" {
    var plain = try f.buildPlain(a);
    defer plain.deinit();
    var graph = try f.buildGraph(a, false);
    defer graph.deinit();
    const run = try Rig.create(&plain, graph.graph_profile.?);
    defer run.cleanup();
    try run.load(plain.bytes);
    const previous = try run.unload();
    const bound = try run.commit(previous, graph.bytes, .graph_resident_stinger, false);
    const boundary = try run.session.acquireBoundary();
    var held = true;
    defer if (held) run.session.releaseBoundary(boundary) catch unreachable;
    const before = try run.owner.residentGraphStageStatusV1();
    const frame = run.session.renderer().renderFrame();
    const call = run.session.renderer().callObservation();
    var worker: WrongThreadGraph = .{ .run = run, .boundary = boundary, .binding = bound };
    // This worker makes exactly three synchronous reject-before-claim calls:
    // no wait loop, borrowed object mutation, or background producer remains.
    const thread = try std.Thread.spawn(.{}, WrongThreadGraph.execute, .{&worker});
    thread.join();
    try t.expectEqual(error.WrongThread, worker.activation_error.?);
    try t.expectEqual(error.WrongThread, worker.retirement_error.?);
    try t.expectEqual(error.WrongThread, worker.hook_error.?);
    try t.expectError(error.InvalidState, run.owner.beginResidentGraphTransitionOwnedV1(run.session, 0, bound, .activate));
    try t.expectEqualDeep(before, try run.owner.residentGraphStageStatusV1());
    try t.expectEqual(frame, run.session.renderer().renderFrame());
    try t.expectEqualDeep(call, run.session.renderer().callObservation());
    try run.session.releaseBoundary(boundary);
    held = false;
    _ = try run.activate(bound);
    _ = try run.retire(bound);
    _ = try run.unload();
}

test "real graph owner constructor allocation failure before attachment permits successful retry and exact cleanup" {
    var plain = try f.buildPlain(a);
    defer plain.deinit();
    var graph = try f.buildGraph(a, false);
    defer graph.deinit();
    var attached = false;
    const control = try rt.ControlRuntime.create(a);
    errdefer if (!attached) a.destroy(control);
    try control.admitVoiceCapacityForContext(1, plain.platform, plain.profile);
    const session = Session.create(a, control, 48000, rt.channel_layout.stereo, quantum) catch |err| {
        try control.destroy();
        return err;
    };
    errdefer if (!attached) session.close() catch @panic("unattached constructor session cleanup failed");
    // Actual fixed allocation prefix: MusicRuntime, borrowed-sound Anchor,
    // ResidentGraphStages, policy.Storage. This is not an exhaustive sweep.
    for (0..4) |fail_index| {
        var failing = t.FailingAllocator.init(a, .{ .fail_index = fail_index });
        try t.expectError(error.OutOfMemory, music.MusicRuntime.createV1WithResidentGraphStages(failing.allocator(), control, session, config, .{ .profile = graph.graph_profile.?, .max_stingers = 4 }));
        try t.expect(failing.has_induced_failure);
        try t.expect(control.music_runtime == null);
        try t.expectEqual(@as(usize, 0), failing.allocated_bytes - failing.freed_bytes);
    }
    const rig = try a.create(Rig);
    errdefer if (!attached) a.destroy(rig);
    const owner = try music.MusicRuntime.createV1WithResidentGraphStages(a, control, session, config, .{ .profile = graph.graph_profile.?, .max_stingers = 4 });
    attached = true;
    rig.* = .{ .control = control, .session = session, .owner = owner };
    try rig.finish();
}

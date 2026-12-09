//! Installed public API: one owner/session plain -> graph -> plain.
//! Fixed zero-time compressor, detector-only SFX and resident stinger. No fixture
//! imports, test hooks, stream, optional+graph, native or full TASK022 claim.
//! On failure main returns nonzero; live owner/source custody is not freed early.
const std = @import("std");
const audio = @import("bugu_audio");
const rt = audio.runtime;
const music = audio.music;
const a = std.heap.page_allocator;
const Contract = struct {
    schema: u32,
    plain_bank_sha256: [32]u8,
    graph_bank_sha256: [32]u8,
    plain_content_hash: [32]u8,
    graph_content_hash: [32]u8,
    platform: @FieldType(rt.virtual_voice.Admission, "platform"),
    profile: rt.virtual_voice.VoiceCapacityProfile,
    graph_profile: rt.bus_runtime.bg.Profile,
    max_stingers: u16,
};
const Provenance = struct {
    schema: u32,
    source_commit_claim: []const u8,
    fixture_sha256: []const u8,
    plain_bank_sha256: [32]u8,
    graph_bank_sha256: [32]u8,
    plain_content_hash: [32]u8,
    graph_content_hash: [32]u8,
};
// Fixed authored source constants, not values fitted to actual output. These
// match the host compiler's PCM16 mono source definitions. No production DSP
// processing function, meter or rendered output is used as the scalar oracle.
const base = struct {
    const segment_frames: u64 = 4800;
    const state_calm = music.MusicStateId.fromName("early-calm") catch unreachable;
    const sound_sfx = music.hashName("early-sfx") catch unreachable;
    const Pulse = struct { period: u32, onset: u32, amplitude: i16 };
    const pulses = [_]Pulse{
        .{ .period = 480, .onset = 0, .amplitude = 2048 },
        .{ .period = 600, .onset = 24, .amplitude = 4096 },
        .{ .period = 300, .onset = 0, .amplitude = 4096 },
        .{ .period = 400, .onset = 40, .amplitude = 6144 },
        .{ .period = 96, .onset = 0, .amplitude = 8192 },
    };
    fn pcm16(pulse: Pulse, frame: usize, channel: usize) i16 {
        const phase = frame % pulse.period;
        const amplitude = @divTrunc(pulse.amplitude, @as(i16, @intCast(channel + 1)));
        return if (phase < pulse.onset or phase >= pulse.onset + 8) 0 else if (phase < pulse.onset + 4) amplitude else -amplitude;
    }
};
const quantum: u32 = 64;
const blocks = 48;
const on_block = 8;
const off_block = 32;
const latency = 10;
const post_compressor_delay = 7;
const half_power: f32 = 0.7071067811865476;
const stinger = music.StingerId.fromName("early-sfx-entry") catch unreachable;
const Session = audio.BoundOfflineSession;
const Identity = music.MusicRuntime.ResidentBindingIdentityV1;
const Binding = music.MusicRuntime.ResidentCommittedBindingV1;
const RebindTicket = music.MusicRuntime.ResidentRebindTicketV1;
const GraphTicket = music.MusicRuntime.ResidentGraphTransitionTicketV1;
const config: music.MusicRuntimeConfigV1 = .{ .kind = .offline, .control_driver = .integrated, .quantum_frames = quantum };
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
fn checkPhase(phase: music.PhaseReceipt, binding: Binding) !void {
    try t.expect(phase.outcome == .executed);
    try t.expectEqual(binding.bank.context, phase.token.context.value());
    try t.expectEqual(binding.bank.asset_generation, phase.token.asset_generation.value());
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

    fn create(contract: *const Contract) !*Rig {
        const self = try a.create(Rig);
        const control = try rt.ControlRuntime.create(a);
        try control.admitVoiceCapacityForContext(1, contract.platform, contract.profile);
        const session = try Session.create(a, control, 48000, rt.channel_layout.stereo, quantum);
        const owner = try music.MusicRuntime.createV1WithResidentGraphStages(a, control, session, config, .{ .profile = contract.graph_profile, .max_stingers = contract.max_stingers });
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
        const phase = try self.waitRequest(try self.owner.start(self.bank.?, base.state_calm));
        self.entry_frame = phase.effective_frame;
        try t.expectEqual(self.bank.?.asset_generation, phase.token.asset_generation.value());
        try t.expectEqual(base.state_calm, (try self.owner.snapshotV1()).committed_state);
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
        try t.expectError(error.InvalidState, self.owner.start(binding.bank, base.state_calm));
        try t.expectError(error.AcquisitionClosed, self.owner.submitV1(binding.bank, .{ .set_state = .{ .state = base.state_calm } }));
        try t.expectError(error.InvalidState, self.owner.acquireSoundV1(binding.bank, base.sound_sfx));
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
        if (ready) try t.expectError(error.StaleAssetGeneration, self.owner.start(previous.bank, base.state_calm));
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
        try t.expectError(error.InvalidState, self.owner.start(binding.bank, base.state_calm));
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
        const accounting = try self.session.accountingSnapshot();
        try t.expect(accounting.pending_frames == 0);
        try t.expect(accounting.generated_frames == try std.math.add(u64, accounting.submitted_frames, accounting.flushed_frames));
        try self.session.close();
        a.destroy(self.control);
        a.destroy(self);
    }
};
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
const Captured = struct {
    pcm: []f32,
    from: u64,
    music_start: u64,
    stinger_start: u64,
    detector_on: u64,
    detector_off: u64,
};
fn joint(run: *Rig, binding: Binding) !void {
    const music_phase = try waitExecuted(run, try run.owner.start(run.bank.?, base.state_calm), 1);
    try checkPhase(music_phase, binding);
    const trigger = try run.owner.submitV1(run.bank.?, .{ .trigger_stinger = stinger });
    // Policy plans publish the credit-backed request terminal and retained
    // lifetime.start_phase, not an extra diagnostic phase-queue copy. Ordinary
    // start above does emit one such copy. Check the actual separate contracts.
    const stinger_phase = try waitExecuted(run, trigger, 0);
    try checkPhase(stinger_phase, binding);
    try t.expectEqual(base.state_calm, (try run.owner.snapshotV1()).committed_state);
    const adapter = try adapterCreate(run);
    var instance: ?rt.InstanceHandle = null;
    const from = run.session.renderer().renderFrame();
    const on = from + on_block * quantum;
    const off = from + off_block * quantum;
    // Keep the scalar source reference within the first actual Music segment.
    try t.expect(from + blocks * quantum < music_phase.effective_frame + base.segment_frames);
    const pcm = try a.alloc(f32, blocks * quantum * 2);
    defer a.free(pcm);
    var completions: usize = 0;
    for (0..blocks) |block| {
        try t.expectEqual(from + block * quantum, run.session.renderer().renderFrame());
        // Public frontier is the actual Control journal timestamp. With no
        // adapter tail, the next Render gate applies play/update/stop before
        // its first sample (runtime.delta/executeDelta), not at a guessed tick.
        try t.expectEqual(run.session.renderer().renderFrame(), try run.control.residentCaptureFrame());
        try t.expectEqual(@as(u64, 0), (try run.session.accountingSnapshot()).pending_frames);
        if (block == on_block) {
            const started = try adapter.postEvent(71);
            instance = started;
            // Ordinary SFX defaults to a 20 kHz one-pole lowpass. Define
            // this raw-WAV detector stimulus through the real public update:
            // Nyquist cutoff bypasses that filter; no scalar state is guessed.
            try adapter.update(started, .{ .instance = started, .params = .{ .pan = -1, .lowpass_hz = 24000 }, .ramp_frames = 0 });
        }
        if (block == off_block) try adapter.stop(instance.?, 0);
        try run.pump();
        const chunk = try run.render(quantum);
        defer a.free(chunk);
        @memcpy(pcm[block * quantum * 2 ..][0 .. quantum * 2], chunk);
        try run.pump();
        while (try adapter.pollCompletion()) |completion| {
            try t.expect(block >= off_block);
            try t.expectEqual(@as(u64, 71), completion.event);
            try t.expect(completion.instance.eql(instance.?));
            try t.expectEqual(.stopped, completion.reason);
            completions += 1;
        }
        if (block == on_block + 1) try expectVoice(run, instance.?, true);
        if (block == off_block + 1) try expectVoice(run, instance.?, false);
        try t.expect((try run.owner.pollReceiptV1()) == null);
    }
    try t.expectEqual(@as(usize, 1), completions);
    instance = null;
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
    try adapter.destroy();
    const value: Captured = .{ .pcm = pcm, .from = from, .music_start = music_phase.effective_frame, .stinger_start = stinger_phase.effective_frame, .detector_on = on, .detector_off = off };
    var changed: usize = 0;
    var audible_before: usize = 0;
    var audible_after: usize = 0;
    for (pcm, 0..) |actual, index| {
        const frame = value.from + index / 2;
        const expected = scalar(value, frame, true);
        const no_detector = scalar(value, frame, false);
        try t.expect(std.math.isFinite(actual) and @abs(expected) < 1 and @abs(no_detector) < 1);
        try t.expectApproxEqAbs(expected, actual, 0.000004);
        if (@abs(expected - no_detector) > 0.0001) {
            try t.expect(@abs(actual - no_detector) > 0.0001);
            changed += 1;
        }
        if (frame < on and @abs(expected) > 0.001) audible_before += 1;
        if (frame >= off + latency and @abs(expected) > 0.001) {
            try t.expectApproxEqAbs(no_detector, actual, 0.000004);
            audible_after += 1;
        }
    }
    try t.expect(changed >= 8 and audible_before >= 8 and audible_after >= 8);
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
        @abs(wave(4, detector_frame, value.detector_on) * startup_gain * half_power)
    else
        0;
    const reduction: f32 = if (level == 0) 0 else @min(@as(f32, 24), @max(@as(f32, 0), 20 * @log10(level) + 24) * 0.75);
    const gain = std.math.pow(f32, 10, -reduction / 20);
    return program * gain * half_power;
}

pub fn main(init: std.process.Init) !void {
    var args = try std.process.Args.Iterator.initAllocator(init.minimal.args, a);
    defer args.deinit();
    _ = args.next();
    if (args.next() != null) return error.UnexpectedArgument;
    // These are caller inputs, not authenticated admission authorities. Parse
    // and bind decoded bytes before constructing any Control/session/owner.
    const parsed = try std.json.parseFromSlice(Contract, a, @embedFile("public-runtime/graph-stage-contract.json"), .{ .ignore_unknown_fields = false });
    const contract = parsed.value;
    const provenance_parsed = try std.json.parseFromSlice(Provenance, a, @embedFile("public-runtime/GRAPH-STAGE-PROVENANCE.json"), .{ .ignore_unknown_fields = false });
    const provenance = provenance_parsed.value;
    try t.expect(contract.schema == 1 and provenance.schema == 1);
    try hexIdentity(provenance.source_commit_claim, 40);
    try hexIdentity(provenance.fixture_sha256, 64);
    try t.expectEqualDeep(contract.plain_bank_sha256, provenance.plain_bank_sha256);
    try t.expectEqualDeep(contract.graph_bank_sha256, provenance.graph_bank_sha256);
    try t.expectEqualDeep(contract.plain_content_hash, provenance.plain_content_hash);
    try t.expectEqualDeep(contract.graph_content_hash, provenance.graph_content_hash);
    try t.expect(!std.meta.eql(contract.plain_bank_sha256, contract.graph_bank_sha256));
    try t.expect(!std.meta.eql(contract.plain_content_hash, contract.graph_content_hash));
    const plain = try decode("public-runtime/graph-stage-plain-bank.hex", contract.plain_bank_sha256);
    const graph = try decode("public-runtime/graph-stage-bank.hex", contract.graph_bank_sha256);
    _ = try rt.virtual_voice.admitWithPlatform(contract.platform, contract.profile);
    try contract.graph_profile.validate();
    const run = try Rig.create(&contract);
    const owner = run.owner;
    const control = run.control;
    const renderer = run.session.renderer();
    try run.load(plain);
    try t.expectEqualDeep(contract.plain_content_hash, (try owner.snapshotV1()).bank_content_hash);
    try run.start();
    const first_frame = renderer.renderFrame();
    const first_call = renderer.callObservation().sequence;
    const previous = try run.stopUnload();
    const binding = try run.commit(previous, graph, .graph_resident_stinger, false);
    try t.expectEqualDeep(contract.graph_content_hash, (try owner.snapshotV1()).bank_content_hash);
    const installation = try run.activate(binding);
    try t.expectEqualDeep(binding, (try owner.residentGraphStageStatusV1()).binding.?);
    try t.expectError(error.StaleAssetGeneration, owner.start(previous.bank, base.state_calm));
    try joint(run, binding);
    try run.stop();
    const retirement = try run.retire(binding);
    try t.expect(retirement.effective_frame > installation.effective_frame);
    const old_graph = try run.unload();
    try t.expectEqualDeep(binding.bank, old_graph.bank);
    const final_plain = try run.commit(old_graph, plain, .plain, true);
    try t.expect(final_plain.binding_serial > binding.binding_serial);
    try t.expectEqual(.plain, (try owner.residentGraphStageStatusV1()).kind);
    try t.expectEqualDeep(contract.plain_content_hash, (try owner.snapshotV1()).bank_content_hash);
    try run.start();
    try t.expect(run.owner == owner and run.control == control and run.session.renderer() == renderer);
    try t.expect(renderer.renderFrame() > first_frame and renderer.callObservation().sequence > first_call);
    _ = try run.stopUnload();
    try run.finish();
    // No live owner/session holds these inputs after the actual final teardown.
    a.free(plain);
    a.free(graph);
    parsed.deinit();
    provenance_parsed.deinit();
    std.debug.print("sme-public-resident-graph-stage-consumer: PASS\n", .{});
}

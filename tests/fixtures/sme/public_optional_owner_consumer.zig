//! Installed public API only: opted-in resident optional layers, not BoundSession.
//! Failure exits nonzero retaining live custody; no internal fixture/hook imports.
const std = @import("std");
const audio = @import("bugu_audio");
const rt = audio.runtime;
const music = audio.music;
const a = std.heap.page_allocator;
const Status = music.MusicRuntime.ResidentOptionalStatusV1;
const Ticket = music.MusicRequestTicketV1;
const Contract = struct {
    schema: u32,
    bank_sha256: [32]u8,
    content_hash: [32]u8,
    platform: @FieldType(rt.virtual_voice.Admission, "platform"),
    profile: rt.virtual_voice.VoiceCapacityProfile,
};
// Tiny local checks, NOT std.testing and no producer dependency in this program.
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
    fn expectApproxEqAbs(expected: f32, actual: f32, tolerance: f32) !void {
        try expect(std.math.isFinite(expected) and std.math.isFinite(actual) and @abs(expected - actual) <= tolerance);
    }
};
// Fixed source oracle/protocol constants, not a Runtime state or decoded DSP
// output. The host provenance records the matching original synthetic source.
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

const Rig = struct {
    control: *rt.ControlRuntime,
    renderer: *rt.RuntimeRenderer,
    owner: *music.MusicRuntime,
    backend: audio.RuntimeOfflineBackend,
    bank: ?music.MusicBankRefV1 = null,
    status: Status = .{},
    output: [128]f32 = undefined,
    rounds: usize = 0,
    entry_frame: u64 = 0,
    last_phase: ?music.PhaseReceipt = null,
    fn create(built: *const Contract) !*Rig {
        const self = try a.create(Rig);
        errdefer a.destroy(self);
        const control = try rt.ControlRuntime.create(a);
        errdefer a.destroy(control);
        try control.admitVoiceCapacityForContext(1, built.platform, built.profile);
        const renderer = try a.create(rt.RuntimeRenderer);
        errdefer a.destroy(renderer);
        renderer.* = rt.RuntimeRenderer.init(control, f.sample_rate);
        const bindings = f.bindings();
        const config: music.MusicRuntimeConfigV1 = .{ .kind = .offline, .control_driver = .integrated, .quantum_frames = f.quantum, .layer_gain = .{ .bindings = &bindings } };
        const backend = try audio.RuntimeOfflineBackend.init(renderer, f.quantum, 2);
        const owner = try music.MusicRuntime.createV1WithResidentOptionalLayers(a, control, renderer, config);
        self.* = .{ .control = control, .renderer = renderer, .owner = owner, .backend = backend };
        return self;
    }
    fn pump(self: *Rig) !void {
        _ = try self.control.controlTickV1(rt.max_control_drain);
    }
    fn step(self: *Rig) !void {
        if (self.rounds >= f.max_main_rounds) return error.MainFrameBudgetExceeded;
        try self.pump();
        try self.backend.adapter.renderChecked(&self.output, f.quantum);
        try self.pump();
        self.rounds += 1;
    }
    fn read(self: *Rig) !*const Status {
        try self.owner.residentOptionalStatusV1(&self.status);
        return &self.status;
    }
    fn load(self: *Rig, bytes: []const u8) !void {
        const ticket = try self.owner.loadBank(bytes);
        try t.expect(try self.owner.workerOneV1());
        const loaded = try self.owner.pollLoad(ticket);
        try t.expect(loaded == .ready);
        self.bank = loaded.ready.bank;
        try self.owner.acknowledgeLoad(ticket);
    }
    fn waitRequest(self: *Rig, ticket: Ticket, limit: usize) !u64 {
        var accepted: usize = 0;
        for (0..limit) |_| {
            while (try self.owner.pollReceiptV1()) |receipt| {
                try t.expectEqualDeep(ticket, receipt.ticket);
                switch (receipt.event) {
                    .accepted => accepted += 1,
                    .terminal => |terminal| {
                        try t.expectEqual(@as(usize, 1), accepted);
                        try t.expect(terminal == .executed);
                        try t.expect(terminal.executed.outcome == .executed);
                        try t.expect((try self.owner.pollReceiptV1()) == null);
                        self.last_phase = terminal.executed;
                        return terminal.executed.effective_frame;
                    },
                }
            }
            try self.step();
        }
        return error.RequestDidNotExecute;
    }
    fn gain(self: *Rig, value: f32) !u64 {
        const ticket = try self.owner.submitV1(self.bank.?, .{ .set_parameter = .{ .parameter = f.parameter, .value = value } });
        return self.waitRequest(ticket, 16);
    }
    fn startHigh(self: *Rig) !void {
        const start = try self.owner.start(self.bank.?, f.state);
        self.entry_frame = try self.waitRequest(start, 16);
        try t.expectEqual(f.state, (try self.owner.snapshotV1()).committed_state);
        const high = try self.gain(1);
        try self.waitState(.real, 0.25, high + f.ramp_frames + 64, 24);
    }
    fn waitState(self: *Rig, wanted: rt.virtual_voice.State, expected_gain: f32, after: u64, limit: usize) !void {
        for (0..limit) |_| {
            const s = try self.read();
            if (s.observation) |*o| {
                try t.expectEqual(@as(u16, 2), o.layer_count);
                try t.expect(o.layers[0].state == .real);
                try t.expect(o.dropped == 0 and o.stolen == 0);
                if (o.layers[1].state == wanted and @abs(o.layers[1].gain - expected_gain) < 0.000001 and o.frame >= after and s.pending == null and s.changes_returned == s.changes_started) return;
            }
            try self.step();
        }
        return error.OptionalStateDidNotSettle;
    }
    fn stablePcm(self: *Rig, expected_gain: f32, virtual: bool) !void {
        const begin = self.renderer.renderFrame();
        try self.step();
        for (0..f.quantum) |i| {
            const wanted = try f.expectedStereo(begin + i, self.entry_frame, expected_gain, virtual);
            for (0..2) |channel| {
                const actual = self.output[i * 2 + channel];
                try t.expect(std.math.isFinite(actual));
                try t.expectApproxEqAbs(wanted, actual, f.tolerance);
            }
        }
        const o = (try self.read()).observation orelse return error.MissingObservation;
        // The existing media compiler defaults this source to a full-segment
        // loop. This bounded oracle stays before its end, so linear source
        // position and the original loop epoch must remain exact.
        const loop = o.loop orelse return error.MissingAuthoredLoop;
        try t.expectEqual(@as(u64, 0), loop.start);
        try t.expectEqual(@as(u64, f.segment_frames), loop.end);
        try t.expect(!o.paused and o.cursor < loop.end);
        try t.expectEqual(@as(u64, 0), o.loop_epoch);
        try t.expectEqual(o.frame - self.entry_frame, o.cursor);
        try t.expectApproxEqAbs(@as(f32, 1), o.gain, 0.000001);
        try t.expectApproxEqAbs(@as(f32, 1), o.bus_gain, 0.000001);
    }
    fn stopUnload(self: *Rig) !void {
        const ticket = try self.owner.submitV1(self.bank.?, .{ .stop = .emergency_ramp });
        _ = try self.waitRequest(ticket, 16);
        if (self.owner.unloadBank(self.bank.?)) |_| return error.UnloadUnexpectedlyImmediate else |err| try t.expect(err == error.DrainPending);
        for (0..32) |_| {
            try self.step();
            const snapshot = try self.owner.snapshotV1();
            const s = try self.read();
            if (snapshot.state == .uninitialized and snapshot.bank == null and s.pending == null and s.changes_started == s.changes_returned) {
                self.bank = null;
                const drain = try self.owner.drainStatusV1();
                try t.expect(!drain.unloading and drain.layer_controller_lifetimes == 0 and drain.pending_plans == 0 and drain.active_music_groups == 0 and drain.retired_music_groups == 0);
                return;
            }
        }
        return error.UnloadDidNotComplete;
    }
    fn finish(self: *Rig) !void {
        try self.owner.shutdown();
        for (0..32) |_| {
            try self.pump();
            try self.backend.adapter.renderChecked(&self.output, f.quantum);
        }
        try self.pump();
        const account = self.backend.adapter.accounting();
        try t.expect(account.pending_frames == 0);
        try t.expectEqual(account.generated_frames, try std.math.add(u64, account.submitted_frames, account.flushed_frames));
        const report = try self.owner.destroyQuiescent();
        // Destroy succeeded; only now may backing Runtime storage be freed.
        defer {
            a.destroy(self.renderer);
            a.destroy(self.control);
            a.destroy(self);
        }
        try t.expectEqual(@as(u64, 0), report.sample_leases);
        try t.expectEqual(@as(u64, 0), report.live_instances);
    }
};

// Diagnostic retained facts, not a replay certificate. Automatic optional
// decisions mark authoritative history incomplete; this does not clear it or
// infer replay support from HistoryRequirementsV1.existing_contract.
fn checkVirtualGainProgram(run: *Rig, phase: music.PhaseReceipt, before: rt.MusicGroupObservation, expected_gain: f32) !void {
    // Match the runtime's existing bounded retained prefixes, on heap. No
    // production queue/capacity change and no large test-stack temporary.
    const inputs = try a.alloc(music.trace.Input, 4096);
    defer a.free(inputs);
    const schedule = try a.alloc(music.trace.ScheduleEntry, 4096);
    defer a.free(schedule);
    const provenance = try run.owner.copyAndDrainTraceWithProvenanceV1(inputs, schedule);
    try t.expectEqualDeep(try run.owner.historyRequirementsV1(), provenance.requirements);
    try t.expectEqual(@as(u64, 0), provenance.batch.inputs_dropped);
    try t.expectEqual(@as(u64, 0), provenance.batch.schedule_dropped);
    try t.expect(!provenance.batch.counter_exhausted);
    var installed: ?music.trace.LayerAutomationEvent = null;
    var completed: ?music.trace.LayerAutomationEvent = null;
    for (schedule[0..provenance.batch.schedule_count]) |entry| {
        if (entry != .layer_automation) continue;
        const event = entry.layer_automation;
        if (event.stable_layer_id != f.optional_layer.value() or
            event.context != phase.token.context.value() or
            event.asset_generation != phase.token.asset_generation.value() or
            event.transport_epoch != phase.token.transport_epoch.value() or
            event.plan_id != phase.token.plan_id.value() or
            event.plan_epoch != phase.token.plan_epoch.value() or
            event.phase_id != phase.token.phase_id.value()) continue;
        try event.validate();
        switch (event.operation) {
            .install => {
                try t.expect(installed == null);
                installed = event;
            },
            .terminal => {
                try t.expect(completed == null);
                completed = event;
            },
            .rejected_install => return error.GainProgramRejected,
        }
    }
    const install = installed orelse return error.MissingGainProgramInstall;
    const terminal = completed orelse return error.MissingGainProgramTerminal;
    try t.expectEqual(before.group.generation, install.group);
    try t.expectEqual(@as(u16, 1), install.ordinal);
    try t.expect(install.program_generation != 0 and install.binding_revision != 0);
    try t.expectEqual(phase.effective_frame, install.actual_frame);
    try t.expectEqual(install.actual_frame, install.planned_frame);
    try t.expectEqual(@as(u64, f.ramp_frames), install.source_endpoint);
    try t.expectEqual(install.program_generation, terminal.program_generation);
    try t.expectEqual(install.binding_revision, terminal.binding_revision);
    try t.expectEqualDeep(install.content_hash, terminal.content_hash);
    try t.expectEqualDeep(install.profile_hash, terminal.profile_hash);
    try t.expectEqual(install.command_id, terminal.command_id);
    try t.expectEqual(install.group, terminal.group);
    try t.expectEqual(install.ordinal, terminal.ordinal);
    try t.expectEqual(install.source_start_cursor, terminal.source_start_cursor);
    try t.expectEqual(install.source_start_loop_epoch, terminal.source_start_loop_epoch);
    try t.expectEqual(@as(u64, f.ramp_frames), terminal.source_endpoint);
    try t.expectEqual(terminal.source_endpoint, terminal.elapsed_source_frames);
    try t.expectEqual(phase.effective_frame + f.ramp_frames, terminal.actual_frame);
    try t.expectEqual(terminal.actual_frame + 1, terminal.release_frontier);
    try t.expectEqual(@as(u8, 0), terminal.terminal_reason); // serialized completed
    try t.expectEqual(@as(u32, @bitCast(expected_gain)), terminal.final_gain_bits);
    try t.expectApproxEqAbs(expected_gain, @as(f32, @bitCast(terminal.gain_bits)), 0.000001);
    try t.expect(!terminal.audible); // virtual layer emitted no captured sample
}

fn checkExecution(record: rt.scheduler.trace.ScheduleRecord, preparation: rt.MusicLayerChangePreparation) !void {
    try t.expect(record.kind == .executed and record.result == .success and record.plan_id != 0);
    try t.expectEqual(preparation.ticket.realize_frame, record.effective_frame);
    try t.expectEqual(preparation.ticket.generation, record.asset_generation);
    try t.expectEqual(preparation.ticket.transport_epoch, record.transport_epoch);
}

pub fn main() !void {
    // Validate caller-owned configuration and actual decoded-bank SHA BEFORE
    // constructing any Control/Renderer. This sidecar is not an authority token.
    const parsed = try std.json.parseFromSlice(Contract, a, @embedFile("public-runtime/optional-contract.json"), .{ .ignore_unknown_fields = false });
    const built = parsed.value;
    try t.expect(built.schema == 1);
    const hex = @embedFile("public-runtime/optional-bank.hex");
    if (hex.len % 2 != 0) return error.InvalidHexLength;
    const bytes = try a.alloc(u8, hex.len / 2);
    _ = try std.fmt.hexToBytes(bytes, hex);
    var hash: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &hash, .{});
    try t.expectEqualDeep(built.bank_sha256, hash);
    _ = try rt.virtual_voice.admitWithPlatform(built.platform, built.profile);
    // Retain parsed/source bytes and live owners on any failure: process exits
    // nonzero, never freeing Runtime storage while an owner might still use it.
    const run = try Rig.create(&built);
    try run.load(bytes);
    try t.expectEqualDeep(built.content_hash, (try run.owner.snapshotV1()).bank_content_hash);
    try run.startHigh();
    try run.stablePcm(0.25, false);
    const initial = (try run.read()).observation.?;
    const group = initial.group;
    const incarnation = initial.source_incarnation;
    const low = try run.gain(0);
    try run.waitState(.virtual, 0, low + f.ramp_frames, 32);
    const before = (try run.read()).observation.?;
    const before_started = run.status.changes_started;
    const before_returned = run.status.changes_returned;
    const returned = run.status.last_return orelse return error.MissingReturnReceipt;
    try t.expect(returned.reason == .postframe_reconciled);
    try t.expectEqualDeep(group, returned.preparation.group);
    try t.expectEqual(incarnation, returned.preparation.source_incarnation);
    try t.expect(before.frame > returned.preparation.ticket.realize_frame);
    const virtual_execution = run.status.last_execution orelse return error.MissingExecution;
    try checkExecution(virtual_execution, returned.preparation);
    const tiny = try run.gain(0.001);
    const tiny_phase = run.last_phase orelse return error.MissingInstallationPhase;
    // Public scalar requests use nearest ties-to-even Q16.16: 0.001f32 maps
    // to 66. The authored linear curve is input * 0.25. This independent
    // exact expectation does not call the production quantizer or read gain.
    const expected_tiny_gain: f32 = 66.0 / 65536.0 * 0.25;
    try run.waitState(.virtual, expected_tiny_gain, tiny + f.ramp_frames + 64, 16);
    for (0..4) |_| try run.stablePcm(expected_tiny_gain, true);
    const during = (try run.read()).observation.?;
    try t.expectEqual(before.layers[1].sample_reads, during.layers[1].sample_reads);
    try t.expect(during.layers[0].sample_reads > before.layers[0].sample_reads);
    try t.expect(during.cursor > before.cursor and during.cursor - before.cursor == during.frame - before.frame);
    // gain() required this exact request's real installation phase receipt.
    // A 32-frame program has completed by this settled 64-frame publication;
    // its live cursor is detached, so these fields are NOT history counters.
    // Prove virtual logical progress without claiming intermediate ramp samples.
    try t.expectEqualDeep(before.group, during.group);
    try t.expectEqual(before.source_incarnation, during.source_incarnation);
    try t.expectEqual(before.transport_epoch, during.transport_epoch);
    try t.expectEqual(before.loop_epoch, during.loop_epoch);
    try t.expectEqual(rt.virtual_voice.State.virtual, during.layers[1].state);
    try t.expect(during.frame >= tiny + f.ramp_frames);
    try t.expectApproxEqAbs(expected_tiny_gain, during.layers[1].gain, 0.000001);
    try t.expectEqual(before_started, run.status.changes_started);
    try t.expectEqual(before_returned, run.status.changes_returned);
    try t.expectEqual(@as(u64, 0), during.layers[1].automation_generation);
    try t.expectEqual(@as(u64, 0), during.layers[1].automation_revision);
    try t.expectEqual(@as(u64, 0), during.layers[1].automation_elapsed);
    try t.expect(during.layers[1].gain > before.layers[1].gain);
    try checkVirtualGainProgram(run, tiny_phase, before, expected_tiny_gain);
    const high = try run.gain(1);
    try run.waitState(.real, 0.25, high + f.ramp_frames + 64, 32);
    const realized = (try run.read()).observation.?;
    try t.expectEqualDeep(group, realized.group);
    try t.expectEqual(incarnation, realized.source_incarnation);
    try t.expectEqual(initial.transport_epoch, realized.transport_epoch);
    try t.expectEqual(initial.loop_epoch, realized.loop_epoch);
    try t.expect(realized.realized >= 1 and realized.virtualized >= 1);
    try t.expectEqual(@as(u64, 2), run.status.changes_started);
    try t.expectEqual(run.status.changes_started, run.status.changes_returned);
    const real_return = run.status.last_return.?;
    try t.expect(real_return.reason == .postframe_reconciled);
    try t.expectEqualDeep(group, real_return.preparation.group);
    try t.expectEqual(incarnation, real_return.preparation.source_incarnation);
    const real_execution = run.status.last_execution orelse return error.MissingExecution;
    try checkExecution(real_execution, real_return.preparation);
    try t.expect(real_execution.plan_id > virtual_execution.plan_id);
    const predicted = real_return.preparation.ticket;
    try t.expect(realized.frame > predicted.realize_frame);
    try t.expectEqual(predicted.cursor + realized.frame - predicted.realize_frame, realized.cursor);
    try t.expect(realized.layers[1].sample_reads > during.layers[1].sample_reads);
    const begin = run.renderer.renderFrame();
    try run.stablePcm(0.25, false);
    var distinct: usize = 0;
    for (0..f.quantum) |i| {
        const restarted = try f.expectedStereo(i, 0, 0.25, false);
        const continuous = try f.expectedStereo(begin + i, run.entry_frame, 0.25, false);
        if (@abs(continuous - restarted) > f.restart_separation) distinct += 1;
    }
    try t.expectEqual(@as(usize, f.quantum), distinct);
    try run.stopUnload();
    try run.finish();
    a.free(bytes);
    parsed.deinit();
    std.debug.print("sme-public-optional-owner-consumer: PASS\n", .{});
}

//! Narrow public-owner composition: signal-sidechain detector SFX is deliberately
//! inaudible (no dialogue->output edge). Not duck automation, wet-path, native,
//! stress, or full-capability qualification. All expected PCM is scalar/WAV based.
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
const quantum = 64;
const blocks = 48;
const on_block = 8;
const off_block = 32;
const latency = 10;
const post_compressor_delay = 7;

fn replaceOne(text: []const u8, from: []const u8, to: []const u8) ![]u8 {
    try t.expectEqual(@as(usize, 1), std.mem.count(u8, text, from));
    return std.mem.replaceOwned(u8, a, text, from, to);
}
fn build() !compiler.BuildResult {
    return buildEnvelope(false);
}
fn buildEnvelope(dynamic: bool) !compiler.BuildResult {
    const session = try pf.Session.create(a, false);
    defer session.deinit();
    const original = try base.stereoSource(a, rt.channel_layout.mono);
    defer a.free(original);
    const enabled = try replaceOne(original, "id=\"compressor\"\nkind=\"compressor\"\ndetector_bus=\"dialogue\"\npreset=\"dialogue-preset\"\nbypass=true\n", "id=\"compressor\"\nkind=\"compressor\"\ndetector_bus=\"dialogue\"\npreset=\"dialogue-preset\"\nbypass=false\n");
    defer a.free(enabled);
    // Zero authored send gain simplifies the independent scalar oracle. The
    // complete graph still has its declared longest 7-frame alignment path.
    const dry = try replaceOne(enabled, "id=\"send\"\nsource=\"early-mono\"\ndestination=\"wet\"\ngain=0.5\n", "id=\"send\"\nsource=\"early-mono\"\ndestination=\"wet\"\ngain=0\n");
    defer a.free(dry);
    const authored = if (dynamic) try replaceOne(dry, "attack_frames=0\nhold_frames=0\nrelease_frames=0\n", "attack_frames=4\nhold_frames=0\nrelease_frames=64\n") else try a.dupe(u8, dry);
    defer a.free(authored);
    const ast = try compiler.parse(a, authored);
    session.ast.deinit();
    session.ast = ast;
    session.ast.metadata.required_capabilities |= bank.schema.bit(.music_policy_v1);
    const cues = try session.ast.arena.allocator().dupe(bank.schema.Cue, session.ast.tables.cues);
    try t.expectEqual(@as(u32, 2), cues[4].segment);
    cues[4].kind = .stinger;
    session.ast.tables.cues = cues;
    const rows = [_]producer.source.Stinger{.{ .key = cues[4].key, .segment = 2, .cue = 4, .overrides = .{} }};
    try producer.attach(&session.ast, .{ .sample_rate = 48000, .max_stingers = 4, .platform = .{ .stinger = .{ .sync = .immediate, .conflict = .@"defer", .max_polyphony = 1, .repeat_frames = 0, .deadline_frames = 20000, .duck_preset = @as(?u64, null) } }, .stingers = &rows });
    return session.build();
}
fn advance(run: *f.Run, frames: u32) !void {
    const pcm = try run.render(frames);
    defer a.free(pcm);
    for (pcm) |sample| try t.expect(std.math.isFinite(sample));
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
            // Ready is reached through actual graph bootstrap Render execution.
            try t.expect(run.renderer.renderFrame() > 0);
            try t.expect((try run.owner.pollPhaseReceiptV1()) == null);
            return;
        }
        if ((try run.owner.loadProgressV1(ticket)).render_permitted) try advance(run, quantum);
    }
    return error.GraphBootstrapDidNotComplete;
}
fn waitExecuted(run: *f.Run, ticket: music.MusicRequestTicketV1, expected_diagnostic_phases: usize) !music.PhaseReceipt {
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
fn adapterCreate(run: *f.Run) !*music.RuntimeEventAdapterV1 {
    const choices = [_]music.RuntimeEventChoiceV1{.{ .sound_id = base.sound_sfx, .gain = 1 }};
    const events = [_]music.RuntimeEventV1{.{ .id = 71, .choices = &choices, .loop = true }};
    return music.RuntimeEventAdapterV1.create(a, run.owner, run.bank.?, &events, .{ .instance_capacity = 1 });
}
fn expectVoice(run: *f.Run, instance: rt.InstanceHandle, present: bool) !void {
    const snapshot = run.control.acquireSnapshot();
    defer snapshot.release();
    var found = false;
    for (snapshot.snapshot.voices[0..snapshot.snapshot.voice_count]) |voice| if (voice.instance.eql(instance)) {
        found = true;
    };
    try t.expectEqual(present, found);
}
const Cleanup = struct {
    run: *f.Run,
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
fn capture(bytes: []const u8, detector: bool) !Captured {
    const run = try f.Run.create(.{ .control_driver = .integrated, .policy_support = .resident_stinger_v1, .quantum_frames = quantum });
    var cleanup: Cleanup = .{ .run = run };
    defer cleanup.finish() catch @panic("sidechain/stinger public cleanup incomplete");
    try load(run, bytes);
    const music_phase = try waitExecuted(run, try run.owner.start(run.bank.?, base.state_calm), 1);
    const trigger = try run.owner.submitV1(run.bank.?, .{ .trigger_stinger = stinger });
    // Policy plans publish the credit-backed request terminal and retained
    // lifetime.start_phase, not an extra diagnostic phase-queue copy. Ordinary
    // start above does emit one such copy. Check the actual separate contracts.
    const stinger_phase = try waitExecuted(run, trigger, 0);
    try t.expectEqual(base.state_calm, (try run.owner.snapshotV1()).committed_state);
    const adapter = try adapterCreate(run);
    cleanup.adapter = adapter;
    const from = run.renderer.renderFrame();
    const on = from + on_block * quantum;
    const off = from + off_block * quantum;
    // Keep the scalar source reference within the first actual Music segment.
    try t.expect(from + blocks * quantum < music_phase.effective_frame + base.segment_frames);
    const pcm = try a.alloc(f32, blocks * quantum * 2);
    errdefer a.free(pcm);
    var completions: usize = 0;
    for (0..blocks) |block| {
        try t.expectEqual(from + block * quantum, run.renderer.renderFrame());
        // Public frontier is the actual Control journal timestamp. With no
        // adapter tail, the next Render gate applies play/update/stop before
        // its first sample (runtime.delta/executeDelta), not at a guessed tick.
        try t.expectEqual(run.renderer.renderFrame(), try run.control.residentCaptureFrame());
        try t.expectEqual(@as(u64, 0), run.backend.adapter.accounting().pending_frames);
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
test "public MusicRuntime graph signal detector SFX off on stop composes with real resident stinger PCM and lifetime" {
    var built = try build();
    defer built.deinit();
    {
        var loaded = try bank.MusicBank.load(a, built.bytes);
        defer loaded.deinit();
        try t.expectEqual(@as(u32, latency), loaded.bus_graph.?.report.graph.latency_frames);
    }
    const off = try capture(built.bytes, false);
    defer a.free(off.pcm);
    const on = try capture(built.bytes, true);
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

test "public same owner sidechain attack4 release64 crosses real quantum boundaries and retains audible release tail" {
    var built = try buildEnvelope(true);
    defer built.deinit();
    {
        var loaded = try bank.MusicBank.load(a, built.bytes);
        defer loaded.deinit();
        try t.expectEqual(@as(u32, latency), loaded.bus_graph.?.report.graph.latency_frames);
    }
    const off = try capture(built.bytes, false);
    defer a.free(off.pcm);
    const on = try capture(built.bytes, true);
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

//! Bounded public consumer: real compiler, Opus provider/Worker and same-owner
//! offline renderer. Expectations use independent decoded media and scalar math,
//! never the production TempoClock, scheduler, channel matrix or fade routines.
const std = @import("std");
const c = @import("sme-owned-scene-cycle-connected");
const f = c.f;
const Host = c.Host;
const t = std.testing;
const bank = @import("sme-bank");
const pair = [_]f.GraphEdge{ .{ .from = 0, .to = 1 }, .{ .from = 1, .to = 0 } };
const bpms = [_]u32{ 120, 125, 128, 144, 150 };
const bars = [_]u64{ 96000, 92160, 90000, 80000, 76800 };
fn spec(bpm: u32) f.GraphSpec {
    return .{ .counts = &.{ 4, 4 }, .edges = &pair, .constant_bpm = bpm };
}
fn finish(host: *Host, done: *bool) !void {
    try host.finish(); // actual Worker join, close/unbind, zero lease/instance
    done.* = true;
}
fn waitOverlay(host: *Host, ticket: f.Session.OverlayTicket) !f.Session.OverlayLifetime {
    for (0..800) |_| {
        const result = try host.session.overlayLifetime(ticket);
        if (result.physical_drained) return result;
        try host.step();
    }
    return error.OverlayDidNotActuallyDrain;
}
fn ack(host: *Host, ticket: f.Session.OverlayTicket) !void {
    try host.session.acknowledgeOverlay(ticket);
    host.overlay_ticket = null;
    try t.expectError(error.InvalidHandle, host.session.overlayLifetime(ticket));
    try t.expectError(error.InvalidHandle, host.session.acknowledgeOverlay(ticket));
}
// Frozen serial host frontier: 64 scheduler lead + 64 race budget. A musical
// boundary exactly at that frontier is legal; it is still after acceptance.
fn predictedOnset(origin: u64, accepted: u64, bar: u64, sync: f.Session.OverlaySync) u64 {
    const minimum = accepted + 128;
    const period = switch (sync) {
        .immediate => return minimum,
        .next_beat => bar / 4,
        .next_bar => bar,
    };
    return origin + ((minimum - origin + period - 1) / period) * period;
}
fn expectNatural(value: f.Session.OverlayLifetime, ticket: f.Session.OverlayTicket, submitted: u64, onset: u64, frames: usize) !void {
    try t.expect(value.physical_drained and value.preparation_failure == null);
    try t.expectEqualDeep(ticket, value.ticket);
    const position = value.accepted orelse return error.MissingAcceptedPosition;
    try t.expectEqual(submitted, position.accepted_control_frame);
    const phase = value.start_phase orelse return error.MissingActualPhase;
    try t.expectEqual(.executed, phase.outcome);
    try t.expectEqual(onset, phase.effective_frame);
    try t.expectEqual(ticket.binding.bank.context, phase.token.context.value());
    try t.expectEqual(ticket.binding.bank.asset_generation, phase.token.asset_generation.value());
    try t.expectEqual(ticket.transport_epoch, phase.token.transport_epoch.value());
    try t.expect(phase.token.plan_id.value() != 0 and phase.token.phase_id.value() != 0 and phase.token.plan_epoch.value() != 0);
    try t.expectEqual(.natural, value.terminal.?.reason);
    try t.expectEqual(onset + frames, value.terminal.?.boundary_frame);
    try t.expectEqual(@as(?u64, onset + frames - 1), value.terminal.?.last_sample_frame);
    try t.expect(value.scheduler_admission != null and value.scheduler_terminal != null);
    try t.expect(value.block_cancellation == null and value.cancellation_receipt == null);
}
const Mix = struct { origin: u64, stable_scene: usize = 0, transition: ?u64 = null, overlay_start: u64, overlay_frames: usize, overlay_value: f64 };
fn expectPcm(host: *Host, oracle: *const f.Oracle, first: u64, end: u64, mix: Mix) !void {
    try t.expect(first <= mix.overlay_start - 1 and end > mix.overlay_start + mix.overlay_frames);
    try t.expect(first >= mix.origin + 1024 and end <= host.frames);
    var overlay_frames: usize = 0;
    var fade_frames: usize = 0;
    for (first..end) |frame| {
        var scene: f64 = 0;
        if (mix.transition) |onset| {
            const target_gain: f64 = if (frame < onset) 0 else @min(@as(f64, 1), @as(f64, @floatFromInt(frame - onset)) / 6000.0);
            if (target_gain < 1) scene += (1 - target_gain) * try oracle.sum(0, (frame - mix.origin) % oracle.frames);
            if (target_gain > 0) scene += target_gain * try oracle.sum(1, (frame - onset) % oracle.frames);
            if (frame >= onset and frame < onset + 6000) fade_frames += 1;
        } else scene = try oracle.sum(mix.stable_scene, (frame - mix.origin) % oracle.frames);
        const active = frame >= mix.overlay_start and frame < mix.overlay_start + mix.overlay_frames;
        if (active) overlay_frames += 1;
        const expected: f32 = @floatCast(std.math.clamp(scene + (if (active) mix.overlay_value * @sqrt(@as(f64, 0.5)) else 0), -1, 1));
        try t.expectApproxEqAbs(expected, host.pcm[frame * 2], 0.00006);
        try t.expectApproxEqAbs(expected, host.pcm[frame * 2 + 1], 0.00006);
    }
    try t.expectEqual(mix.overlay_frames, overlay_frames);
    if (mix.transition != null) try t.expectEqual(@as(usize, 6000), fade_frames);
    std.debug.print("constant-stinger PCM compared_frames={d} overlay_frames={d} fade_frames={d} first={d} end={d} onset={d}\n", .{ end - first, overlay_frames, fade_frames, first, end, mix.overlay_start });
}

test "constant-tempo Stinger all five BPMs three sync modes predict exact onset and full independently decoded PCM" {
    try f.beginBudget();
    defer f.endBudget();
    for (bpms, bars) |bpm, bar| {
        var samples: [1024]f32 = @splat(0.25);
        var bindings = [_]u64{ f.graphTransition(1), f.graphTransition(0) };
        const host = try Host.createGraphConstantOverlayBytes(try f.buildGraph(spec(bpm)), spec(bpm), .{ .event_id = f.h.event_id, .mono_48k_samples = &samples }, &bindings);
        @memset(&samples, 0);
        @memset(&bindings, 0); // both caller-owned slices must be copied
        var done = false;
        defer if (!done) host.cleanup();
        var oracle = try f.Oracle.initConstantTempo(host.bytes, bpm);
        defer oracle.deinit();
        try host.load();
        const origin = (try host.start()).effective_frame;
        _ = try host.settled();
        try host.renderTo(origin + 1024);
        var stale_bank = host.bank.?;
        stale_bank.asset_generation += 1;
        try t.expectError(error.StaleAssetGeneration, host.session.triggerOverlay(stale_bank, f.h.event_id, .next_bar));
        try t.expect(!(try host.session.status()).overlay_occupied);
        var scene_origin = origin;
        var scene: usize = 0;
        for ([_]f.Session.OverlaySync{ .immediate, .next_beat, .next_bar }) |sync| {
            // Exercise copied, caller-zeroed bindings BEFORE the one authored
            // exit cue is missed. It repeats once per four-bar loop, not bar.
            if (sync == .next_bar) {
                const edge = try host.session.requestSceneState(host.bank.?, f.graphState(1));
                const entered = try host.wait(edge);
                try t.expect(entered == .executed);
                scene_origin = origin + bar;
                try t.expectEqual(scene_origin, entered.executed.effective_frame);
                _ = try host.settled();
                try host.renderTo(scene_origin + 6000 + 512);
                scene = 1;
            }
            // Quantized host acceptance straddles the exact 128-frame lead
            // boundary across these five differently aligned beat lengths.
            if (sync == .next_beat) try host.renderTo(origin + bar / 4 - 128);
            const submitted: u64 = host.frames;
            const expected = predictedOnset(scene_origin, submitted, bar, sync);
            const ticket = try host.session.triggerOverlay(host.bank.?, f.h.event_id, sync);
            host.overlay_ticket = ticket;
            try t.expectEqualDeep(try host.session.bindingIdentity(), ticket.binding);
            try t.expectError(error.RequestInProgress, host.session.triggerOverlay(host.bank.?, f.h.event_id, sync));
            try t.expectError(error.DrainPending, host.session.acknowledgeOverlay(ticket));
            var stale = ticket;
            stale.serial += 1;
            try t.expectError(error.InvalidHandle, host.session.stopOverlay(stale));
            const result = try waitOverlay(host, ticket);
            try expectNatural(result, ticket, submitted, expected, samples.len);
            try host.renderTo(expected + samples.len + 512);
            try expectPcm(host, &oracle, submitted, expected + samples.len + 512, .{ .origin = scene_origin, .stable_scene = scene, .overlay_start = expected, .overlay_frames = samples.len, .overlay_value = 0.25 });
            try t.expectError(error.RequestInProgress, host.session.triggerOverlay(host.bank.?, f.h.event_id, sync));
            try ack(host, ticket);
        }
        try t.expect(host.peak_instances <= 9 and host.peak_windows <= 8);
        try t.expectError(error.UnsupportedCapability, host.session.postEvent(f.h.event_id));
        try t.expectError(error.UnsupportedCapability, host.session.requestStreamCrossfadeState(host.bank.?, f.graphState(1)));
        try finish(host, &done);
    }
}

test "constant-tempo Stinger crosses real four plus four fade with independent full mixed PCM and Busy guard" {
    try f.beginBudget();
    defer f.endBudget();
    for ([_]u32{ 128, 150 }, [_]u64{ 90000, 76800 }) |bpm, bar| {
        const samples: [48000]f32 = @splat(0.125);
        const host = try Host.createGraphConstantOverlay(spec(bpm), .{ .event_id = f.h.event_id, .mono_48k_samples = &samples });
        var done = false;
        defer if (!done) host.cleanup();
        var oracle = try f.Oracle.initConstantTempo(host.bytes, bpm);
        defer oracle.deinit();
        try host.load();
        const origin = (try host.start()).effective_frame;
        _ = try host.settled();
        try host.renderTo(origin + bar - 16000);
        const submitted: u64 = host.frames;
        const expected = predictedOnset(origin, submitted, bar, .immediate);
        const ticket = try host.session.triggerOverlay(host.bank.?, f.h.event_id, .immediate);
        host.overlay_ticket = ticket;
        const edge = try host.session.requestSceneState(host.bank.?, f.graphState(1));
        const target = try host.wait(edge);
        try t.expect(target == .executed);
        try t.expectEqual(origin + bar, target.executed.effective_frame);
        try t.expect(!(try host.session.sceneProgress(host.bank.?)).settled);
        try t.expectError(error.RequestInProgress, host.session.triggerOverlay(host.bank.?, f.h.event_id, .next_bar));
        _ = try host.settled();
        const result = try waitOverlay(host, ticket);
        try expectNatural(result, ticket, submitted, expected, samples.len);
        try host.renderTo(expected + samples.len + 512);
        try expectPcm(host, &oracle, origin + 1024, expected + samples.len + 512, .{ .origin = origin, .transition = origin + bar, .overlay_start = expected, .overlay_frames = samples.len, .overlay_value = 0.125 });
        try t.expectEqual(@as(u32, 9), host.peak_instances);
        try t.expectEqual(@as(u32, 8), host.peak_windows);
        try ack(host, ticket);
        try finish(host, &done);
    }
}

test "constant-tempo future Stinger acquired cancellation preserves unchanged PCM and returns sample pins" {
    try f.beginBudget();
    defer f.endBudget();
    for (bpms, bars) |bpm, bar| {
        const samples: [48000]f32 = @splat(0.5);
        const host = try Host.createGraphConstantOverlay(spec(bpm), .{ .event_id = f.h.event_id, .mono_48k_samples = &samples });
        var done = false;
        defer if (!done) host.cleanup();
        var oracle = try f.Oracle.initConstantTempo(host.bytes, bpm);
        defer oracle.deinit();
        try host.load();
        const origin = (try host.start()).effective_frame;
        _ = try host.settled();
        const before = (try host.session.status()).sample_references;
        const ticket = try host.session.triggerOverlay(host.bank.?, f.h.event_id, .next_bar);
        host.overlay_ticket = ticket;
        try host.tick();
        try host.step(); // genuine scheduler acquisition, still before onset
        const acquired = try host.session.overlayLifetime(ticket);
        try t.expect(acquired.start_phase == null and acquired.scheduler_admission != null);
        try t.expectEqual(.admitted, acquired.scheduler_admission.?.disposition);
        try t.expect(host.frames < origin + bar);
        try host.session.stopOverlay(ticket);
        const result = try waitOverlay(host, ticket);
        try t.expect(result.start_phase == null and result.terminal == null);
        try t.expectEqual(.cancelled, result.preparation_failure.?);
        try t.expectEqual(.cancelled, result.scheduler_terminal.?);
        const cancelled = result.block_cancellation.?;
        try t.expectEqual(.acquired, cancelled.state_before);
        try t.expectEqual(.all_unexecuted, cancelled.cancellation_scope);
        try t.expectEqual(@as(u32, 0), cancelled.executed_prefix_count);
        try t.expectEqual(@as(u32, 1), cancelled.cancelled_suffix_count);
        try t.expectEqualDeep(cancelled, result.cancellation_receipt.?.receipt);
        for (0..f.rt.snapshot_count + 1) |_| {
            const status = try host.session.status();
            try t.expectEqual(before + status.sample_snapshot_pins, status.sample_references);
            if (status.sample_references == before) break;
            try host.tick();
        } else return error.OverlaySnapshotPinsDidNotDrain;
        try ack(host, ticket);
        try host.renderTo(origin + bar + 1024);
        try oracle.expectStable(host.pcm[0 .. host.frames * 2], 0, origin, origin + 1024, host.frames);
        try finish(host, &done);
    }
}

fn awaitStarted(host: *Host, ticket: f.Session.OverlayTicket) !void {
    for (0..32) |_| {
        if ((try host.session.overlayLifetime(ticket)).start_phase != null) return;
        try host.step();
    }
    return error.OverlayNeverStarted;
}

test "constant-tempo active Stop unload and pending shutdown retain real terminal custody" {
    try f.beginBudget();
    defer f.endBudget();
    for ([_]u32{ 128, 150 }) |bpm| {
        const bytes = try f.buildGraph(spec(bpm));
        defer f.a.free(bytes);
        const samples: [48000]f32 = @splat(0.125);
        for (0..3) |mode| {
            const host = try Host.createGraphConstantOverlayBytes(try f.a.dupe(u8, bytes), spec(bpm), .{ .event_id = f.h.event_id, .mono_48k_samples = &samples }, null);
            var done = false;
            defer if (!done) host.cleanup();
            try host.load();
            _ = try host.start();
            _ = try host.settled();
            const ticket = try host.session.triggerOverlay(host.bank.?, f.h.event_id, if (mode == 2) .next_bar else .immediate);
            host.overlay_ticket = ticket;
            if (mode < 2) try awaitStarted(host, ticket);
            if (mode == 0) {
                const stop = try host.session.stop(host.bank.?);
                try t.expect((try host.wait(stop)) == .executed);
                const stopped = try host.session.overlayLifetime(ticket);
                try t.expect(stopped.physical_drained);
                try t.expectEqual(.stopped, stopped.terminal.?.reason);
                for (0..8) |_| try host.step();
                try t.expect((try host.pair(stop)).? == .executed); // rejects duplicate terminal
            } else if (mode == 1) {
                try t.expectError(error.DrainPending, host.session.unload(host.bank.?));
                try t.expect((try host.session.status()).binding.?.current != null);
                const stopped = try waitOverlay(host, ticket);
                try t.expect(stopped.terminal != null);
            } else {
                // A trigger not yet collected still owns its generation lease.
                try host.session.beginShutdown();
                const stopped = try waitOverlay(host, ticket);
                try t.expect(stopped.start_phase == null and stopped.terminal == null);
                try t.expect(stopped.preparation_failure != null);
            }
            try ack(host, ticket);
            try finish(host, &done);
        }
    }
}

fn overlayAdmission(bytes: []const u8) !f.rt.virtual_voice.Admission {
    const original = try f.base.admissionFromBank(f.a, bytes);
    var voice = original.voice;
    voice.max_real_voices = 9;
    voice.max_groups = 3;
    voice.max_stingers = 1;
    return f.rt.virtual_voice.admitWithPlatform(original.platform, voice);
}

test "constant-tempo Stinger constructor rejects budgets modes BPM samples and ambiguous bindings before publication" {
    try f.beginBudget();
    defer f.endBudget();
    const bytes = try f.buildGraph(spec(128));
    defer f.a.free(bytes);
    const admission = try overlayAdmission(bytes);
    const samples = [_]f32{0.25};
    const input: f.Session.OverlayInput = .{ .event_id = f.h.event_id, .mono_48k_samples = &samples };
    const ids = [_]u64{ f.graphTransition(0), f.graphTransition(1) };
    for (0..3) |case| {
        var voice = admission.voice;
        switch (case) {
            0 => voice.max_real_voices = 8,
            1 => voice.max_groups = 2,
            2 => voice.max_stingers = 0,
            else => unreachable,
        }
        const less = try f.rt.virtual_voice.admitWithPlatform(admission.platform, voice);
        try t.expectError(error.VoiceBudgetExceeded, f.Session.createSceneConstantTempoStingerStreamCrossfadeV3(f.a, f.config, less, input, &ids, 128));
    }
    for ([_]u32{ 0, 119, 121, 126, 129, 145, 151, std.math.maxInt(u32) }) |bpm| {
        try t.expectError(error.UnsupportedCapability, f.Session.createSceneConstantTempoStingerStreamCrossfadeV3(f.a, f.config, admission, input, &ids, bpm));
    }
    for ([_]@TypeOf(f.config.kind){ .shipping_game, .authoring, .debug }) |kind| {
        var live = f.config;
        live.kind = kind;
        for (bpms) |bpm| try t.expectError(error.UnsupportedCapability, f.Session.createSceneConstantTempoStingerStreamCrossfadeV3(f.a, live, admission, input, &ids, bpm));
    }
    const huge: [48001]f32 = @splat(0);
    const nan = [_]f32{std.math.nan(f32)};
    const infinity = [_]f32{std.math.inf(f32)};
    for ([_][]const f32{ &.{}, &huge, &nan, &infinity }) |bad| try t.expectError(error.InvalidArgument, f.Session.createSceneConstantTempoStingerStreamCrossfadeV3(f.a, f.config, admission, .{ .event_id = f.h.event_id, .mono_48k_samples = bad }, &ids, 128));
    try t.expectError(error.InvalidArgument, f.Session.createSceneConstantTempoStingerStreamCrossfadeV3(f.a, f.config, admission, .{ .event_id = 0, .mono_48k_samples = &samples }, &ids, 128));
    for ([_][]const u64{ &.{}, &.{0}, &.{ ids[0], ids[0] } }) |bad| try t.expectError(error.UnsupportedCapability, f.Session.createSceneConstantTempoStingerStreamCrossfadeV3(f.a, f.config, admission, input, bad, 128));
}

fn failedLoad(host: *Host, bytes: []const u8) !void {
    const ticket = try host.session.loadDirectStreamCrossfade(bytes, host.provider.api());
    host.load_ticket = ticket;
    for (0..64) |_| {
        _ = try host.worker.one();
        const result = try host.session.pollLoad(ticket);
        if (result == .pending) continue;
        try t.expect(result == .failed);
        try host.session.acknowledgeLoad(ticket);
        host.load_ticket = null;
        try t.expectEqual(@as(usize, 0), host.actual.counts.bind_attempts);
        try t.expectEqual(@as(usize, 0), host.actual.counts.open_attempts);
        return;
    }
    return error.FixedFailedLoadBudgetExceeded;
}

test "constant-tempo Stinger rejects wrong bank identity and provenance while old constructors stay closed" {
    try f.beginBudget();
    defer f.endBudget();
    const bytes = try f.buildGraph(spec(128));
    defer f.a.free(bytes);
    const samples = [_]f32{0.25};
    const input: f.Session.OverlayInput = .{ .event_id = f.h.event_id, .mono_48k_samples = &samples };
    const wrong = try Host.createGraphConstantOverlayBytes(try f.a.dupe(u8, bytes), spec(125), input, null);
    var wrong_done = false;
    defer if (!wrong_done) wrong.cleanup();
    try failedLoad(wrong, bytes);
    try finish(wrong, &wrong_done);
    const host = try Host.createGraphConstantOverlayBytes(try f.a.dupe(u8, bytes), spec(128), input, null);
    var done = false;
    defer if (!done) host.cleanup();
    var loaded = try bank.MusicBank.load(f.a, bytes);
    defer loaded.deinit();
    @constCast(loaded.tables.import_reports)[loaded.tables.sounds[0].import_report].source_format = .pcm_f32le;
    const invalid = try bank.build(f.a, .{ .metadata = loaded.metadata, .tables = loaded.tables });
    defer f.a.free(invalid);
    try failedLoad(host, invalid);
    try finish(host, &done);
    const legacy = try Host.createGraphOverlay(spec(128), input);
    var legacy_done = false;
    defer if (!legacy_done) legacy.cleanup();
    try failedLoad(legacy, legacy.bytes);
    try finish(legacy, &legacy_done);
    const ordinary = try Host.createGraphBytes(try f.a.dupe(u8, bytes), spec(128), .constant_v3, null);
    var ordinary_done = false;
    defer if (!ordinary_done) ordinary.cleanup();
    try ordinary.load();
    _ = try ordinary.start();
    _ = try ordinary.settled();
    try t.expectError(error.UnsupportedCapability, ordinary.session.triggerOverlay(ordinary.bank.?, f.h.event_id, .next_beat));
    try finish(ordinary, &ordinary_done);
}

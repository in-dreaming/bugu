//! Bounded offline composition lifecycle tests. No device/performance claim.
//! PCM qualification is intentionally separate from these custody receipts.
const std = @import("std");
const c = @import("sme-owned-scene-cycle-connected");
const f = c.f;
const Host = c.Host;
const t = std.testing;
const pair = [_]f.GraphEdge{ .{ .from = 0, .to = 1 }, .{ .from = 1, .to = 0 } };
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
fn stopUnload(host: *Host) !void {
    const stop = try host.session.stop(host.bank.?);
    try t.expect((try host.wait(stop)) == .executed);
    try host.stopped();
    // A successful unload request reports DrainPending while the real Worker
    // still owns provider handles. Observe their actual close/unbind below.
    host.session.unload(host.bank.?) catch |err| if (err != error.DrainPending) return err;
    for (0..96) |_| {
        if (host.actual.counts.live == 0 and host.actual.counts.closed == 16 and host.actual.counts.unbound == 1) break;
        try host.step();
    } else return error.SourcesNotActuallyReturned;
    try t.expectEqual(@as(usize, 16), host.actual.counts.opened);
    try t.expectEqual(@as(usize, 16), host.actual.counts.closed);
    try t.expectEqual(@as(usize, 0), host.actual.counts.live);
    try host.provider.inner.expectReturned();
}
fn overlayAdmission(bytes: []const u8) !f.rt.virtual_voice.Admission {
    const original = try f.base.admissionFromBank(f.a, bytes);
    var voice = original.voice;
    voice.max_real_voices = 9;
    voice.max_groups = 3;
    voice.max_stingers = 1;
    return f.rt.virtual_voice.admitWithPlatform(original.platform, voice);
}

test "constant Stinger sidechain all five BPM constructors reserve without installing" {
    try f.beginBudget();
    defer f.endBudget();
    const samples = [_]f32{0.25};
    for ([_]u32{ 120, 125, 128, 144, 150 }) |bpm| {
        const host = try Host.createGraphConstantSidechain(spec(bpm), .{ .event_id = f.h.event_id, .mono_48k_samples = &samples }, .{});
        var done = false;
        defer if (!done) host.cleanup();
        const before = try host.session.fixedSidechainStatus();
        try t.expect(before.configured and !before.installed and !before.install_submitted and before.install_phase == null);
        try t.expect(before.reserved_bytes > 0);
        try t.expectEqual(@as(usize, 0), before.graphs + before.routes + before.batches);
        try finish(host, &done);
    }
}

test "constant Stinger sidechain 128 and 150 nine voices Stop restart and actual graph retirement" {
    try f.beginBudget();
    defer f.endBudget();
    const samples: [48000]f32 = @splat(0.125);
    for ([_]u32{ 128, 150 }, [_]u64{ 90000, 76800 }) |bpm, bar| {
        const host = try Host.createGraphConstantSidechain(spec(bpm), .{ .event_id = f.h.event_id, .mono_48k_samples = &samples }, .{});
        var done = false;
        defer if (!done) host.cleanup();
        try host.load();
        const installed = try host.session.fixedSidechainStatus();
        try t.expect(installed.installed and installed.install_phase.?.outcome == .executed);
        const start = try host.start();
        _ = try host.settled();
        try t.expect(start.effective_frame > installed.install_phase.?.effective_frame);
        try host.renderTo(start.effective_frame + bar - 16000);
        const submitted = host.frames;
        const overlay = try host.session.triggerOverlay(host.bank.?, f.h.event_id, .immediate);
        host.overlay_ticket = overlay;
        try t.expectError(error.RequestInProgress, host.session.requestSceneEvent(host.bank.?, 1, f.graphState(1), f.h.event_id, .immediate));
        try t.expectEqual(@as(u32, 0), (try host.session.shutdownStatus()).queued_requests);
        // Accept the overlay before requesting the transition, never inside it.
        try host.tick();
        const accepted = try host.session.overlayLifetime(overlay);
        try t.expect(accepted.accepted != null);
        const edge = try host.session.requestSceneState(host.bank.?, f.graphState(1));
        const target = try host.wait(edge);
        try t.expect(target == .executed);
        try t.expectEqual(start.effective_frame + bar, target.executed.effective_frame);
        _ = try host.settled();
        const life = try waitOverlay(host, overlay);
        try t.expect(life.physical_drained and life.preparation_failure == null);
        try t.expectEqual(submitted, life.accepted.?.accepted_control_frame);
        try t.expectEqual(.executed, life.start_phase.?.outcome);
        try t.expectEqual(submitted + 128, life.start_phase.?.effective_frame);
        try t.expect(life.start_phase.?.effective_frame < target.executed.effective_frame);
        try t.expectEqual(.natural, life.terminal.?.reason);
        try t.expectEqual(life.start_phase.?.effective_frame + samples.len, life.terminal.?.boundary_frame);
        try t.expect(life.terminal.?.boundary_frame > target.executed.effective_frame + 6000);
        try t.expectEqual(@as(u32, 9), host.peak_instances);
        try t.expectEqual(@as(u32, 8), host.peak_windows);
        try ack(host, overlay);
        const stop = try host.session.stop(host.bank.?);
        try t.expect((try host.wait(stop)) == .executed);
        try host.stopped();
        const idle = try host.session.fixedSidechainStatus();
        try t.expect(idle.installed and idle.graphs == 1 and idle.routes == 1 and idle.reserved_bytes == installed.reserved_bytes);
        try t.expectEqualDeep(installed.install_phase, idle.install_phase);
        _ = try host.start();
        _ = try host.settled();
        try t.expectEqualDeep(installed.install_phase, (try host.session.fixedSidechainStatus()).install_phase);
        try stopUnload(host);
        for (0..64) |_| {
            if ((try host.session.fixedSidechainStatus()).reserved_bytes == 0) break;
            try host.step();
        } else return error.SidechainNotActuallyReleased;
        const retired = try host.session.fixedSidechainStatus();
        try t.expect(!retired.installed);
        try t.expectEqual(@as(usize, 0), retired.graph_dsp_charged_bytes);
        try t.expectEqual(@as(usize, 0), retired.graphs + retired.routes + retired.batches + retired.reserved_bytes);
        try t.expectEqual(.executed, retired.retire_phase.?.outcome);
        try t.expectEqual(.scheduled, retired.retirement.?.kind);
        try t.expectEqual(retired.retire_phase.?.effective_frame, retired.retirement.?.frame);
        try finish(host, &done);
    }
}

test "constant Stinger sidechain rejects invalid gain voice and resident budget and live mode" {
    try f.beginBudget();
    defer f.endBudget();
    const bytes = try f.buildGraph(spec(128));
    defer f.a.free(bytes);
    const admission = try overlayAdmission(bytes);
    const samples = [_]f32{0.25};
    const input: f.Session.OverlayInput = .{ .event_id = f.h.event_id, .mono_48k_samples = &samples };
    const ids = [_]u64{ f.graphTransition(0), f.graphTransition(1) };
    for ([_]i8{ -61, 1 }) |gain| try t.expectError(error.InvalidArgument, f.Session.createSceneConstantTempoStingerSidechainV1(f.a, f.config, admission, input, &ids, 128, .{ .music_gain_db = gain }));
    for (0..3) |i| {
        var voice = admission.voice;
        switch (i) {
            0 => voice.max_real_voices = 8,
            1 => voice.max_groups = 2,
            2 => voice.max_stingers = 0,
            else => unreachable,
        }
        const less = try f.rt.virtual_voice.admitWithPlatform(admission.platform, voice);
        try t.expectError(error.VoiceBudgetExceeded, f.Session.createSceneConstantTempoStingerSidechainV1(f.a, f.config, less, input, &ids, 128, .{}));
    }
    var less = admission;
    less.voice.resident_budget_bytes = 0;
    try t.expectError(error.VoiceBudgetExceeded, f.Session.createSceneConstantTempoStingerSidechainV1(f.a, f.config, less, input, &ids, 128, .{}));
    for ([_]@TypeOf(f.config.kind){ .shipping_game, .authoring, .debug }) |kind| {
        var live = f.config;
        live.kind = kind;
        try t.expectError(error.UnsupportedCapability, f.Session.createSceneConstantTempoStingerSidechainV1(f.a, live, admission, input, &ids, 128, .{}));
    }
    for ([_]u32{ 0, 119, 121, 151 }) |bpm| try t.expectError(error.UnsupportedCapability, f.Session.createSceneConstantTempoStingerSidechainV1(f.a, f.config, admission, input, &ids, bpm, .{}));
}

test "constant Stinger sidechain owner returns its whole reservation after actual preparation OOM" {
    try f.beginBudget();
    defer f.endBudget();
    const samples: [64]f32 = @splat(0.5);
    for ([_]f.Session.FixedSidechainTests.Exhaust{ .before_graph, .before_route }) |point| {
        const host = try Host.createGraphConstantSidechain(spec(128), .{ .event_id = f.h.event_id, .mono_48k_samples = &samples }, .{});
        var finished = false;
        defer if (!finished) host.cleanup();
        const reserved = (try host.session.fixedSidechainStatus()).reserved_bytes;
        const initial_memory = try host.session.memoryUsage();
        try t.expect(reserved > 0 and initial_memory.owner.control_state_bytes >= reserved);
        try f.Session.FixedSidechainTests.exhaustAt(host.session, point);
        const load = try host.session.loadDirectStreamCrossfade(host.bytes, host.provider.api());
        host.load_ticket = load;
        for (0..64) |_| {
            _ = try host.worker.one();
            try host.tick();
            if ((try host.session.fixedSidechainStatus()).failure != null) break;
        } else return error.ExpectedRealAllocatorFailure;
        const failure = try host.session.fixedSidechainStatus();
        try t.expectEqual(.out_of_memory, failure.failure.?);
        try t.expect(failure.install_phase == null and !failure.installed);
        try t.expectEqual(@as(usize, if (point == .before_route) 1 else 0), failure.graphs);
        try t.expectEqual(@as(usize, 0), failure.routes);
        try t.expect((try host.session.pollLoad(load)) == .failed);
        try host.session.acknowledgeLoad(load);
        host.load_ticket = null;
        try host.session.beginShutdown();
        for (0..96) |_| {
            const status = try host.session.status();
            if ((try host.session.fixedSidechainStatus()).reserved_bytes == 0 and status.binding != null and status.binding.?.current == null and host.actual.counts.live == 0) break;
            try host.step();
        } else return error.FailedGraphOwnerDidNotDrain;
        const after = try host.session.fixedSidechainStatus();
        try t.expectEqual(@as(usize, 0), after.graphs + after.routes + after.batches + after.reserved_bytes);
        try t.expect(after.install_phase == null and after.retirement == null);
        // Count the backing allocation once, not again for nested graph/manager
        // objects. Once generation custody is gone the original control ledger
        // differs by exactly this reservation, before final owner destruction.
        const final_memory = try host.session.memoryUsage();
        try t.expectEqual(initial_memory.owner.control_state_bytes - reserved, final_memory.owner.control_state_bytes);
        try finish(host, &finished);
    }
}

test "constant Stinger original entry has no implicit sidechain graph" {
    try f.beginBudget();
    defer f.endBudget();
    const samples = [_]f32{0.25};
    const host = try Host.createGraphConstantOverlay(spec(128), .{ .event_id = f.h.event_id, .mono_48k_samples = &samples });
    var done = false;
    defer if (!done) host.cleanup();
    try t.expectError(error.UnsupportedCapability, host.session.fixedSidechainStatus());
    try finish(host, &done);
}

// No foreign-manager test is claimed: the public opaque Session has no legal
// injection API and its existing test seam only exhausts its own allocator.
test "constant Stinger sidechain prepared future overlay cancellation retains installed idle graph" {
    try f.beginBudget();
    defer f.endBudget();
    const samples: [1024]f32 = @splat(0.5);
    const host = try Host.createGraphConstantSidechain(spec(128), .{ .event_id = f.h.event_id, .mono_48k_samples = &samples }, .{});
    var done = false;
    defer if (!done) host.cleanup();
    try host.load();
    const start = try host.start();
    _ = try host.settled();
    const installed = try host.session.fixedSidechainStatus();
    const overlay = try host.session.triggerOverlay(host.bank.?, f.h.event_id, .next_bar);
    host.overlay_ticket = overlay;
    try host.tick();
    try host.step(); // Actual scheduler acquisition, not a fabricated ready flag.
    const prepared = try host.session.overlayLifetime(overlay);
    try t.expect(prepared.accepted != null and prepared.start_phase == null);
    try t.expectEqual(.admitted, prepared.scheduler_admission.?.disposition);
    try t.expect(host.frames < start.effective_frame + 90000);
    try host.session.stopOverlay(overlay);
    const cancelled = try waitOverlay(host, overlay);
    try t.expect(cancelled.physical_drained and cancelled.start_phase == null and cancelled.terminal == null);
    try t.expectEqual(.cancelled, cancelled.preparation_failure.?);
    try t.expectEqual(.cancelled, cancelled.scheduler_terminal.?);
    const receipt = cancelled.cancellation_receipt.?;
    try t.expectEqual(.admitted, receipt.admission.disposition);
    try t.expectEqual(.cancel_effective, receipt.receipt.kind);
    try t.expectEqual(.all_unexecuted, receipt.receipt.cancellation_scope);
    try t.expectEqual(@as(u32, 0), receipt.receipt.executed_prefix_count);
    try t.expectEqual(@as(u32, 1), receipt.receipt.cancelled_suffix_count);
    try t.expectEqualDeep(cancelled.block_cancellation.?, receipt.receipt);
    try ack(host, overlay);
    const idle = try host.session.fixedSidechainStatus();
    try t.expect(idle.installed and idle.graphs == 1 and idle.routes == 1);
    try t.expectEqual(installed.reserved_bytes, idle.reserved_bytes);
    try t.expectEqualDeep(installed.install_phase, idle.install_phase);
    try t.expect(idle.retirement == null and idle.retire_phase == null);
    try finish(host, &done);
}

test "constant Stinger sidechain installed graph render shutdown releases real route and charges" {
    try f.beginBudget();
    defer f.endBudget();
    const samples: [1024]f32 = @splat(0.5);
    const host = try Host.createGraphConstantSidechain(spec(150), .{ .event_id = f.h.event_id, .mono_48k_samples = &samples }, .{});
    var done = false;
    defer if (!done) host.cleanup();
    try host.load();
    const installed = try host.session.fixedSidechainStatus();
    try t.expect(installed.installed and installed.install_phase.?.outcome == .executed);
    try t.expect(installed.graphs == 1 and installed.routes == 1 and installed.reserved_bytes > 0);
    const start = try host.start();
    _ = try host.settled();
    try host.session.beginShutdown();
    for (0..96) |_| {
        if ((try host.session.fixedSidechainStatus()).reserved_bytes == 0) break;
        try host.step();
    } else return error.ConstantSidechainShutdownNotActuallyReleased;
    const retired = try host.session.fixedSidechainStatus();
    try t.expect(!retired.installed and retired.retire_phase == null);
    try t.expectEqual(.render_shutdown, retired.retirement.?.kind);
    try t.expect(retired.retirement.?.frame >= start.effective_frame);
    try t.expectEqual(@as(usize, 0), retired.graphs + retired.routes + retired.batches + retired.reserved_bytes);
    try t.expectEqual(@as(usize, 0), retired.graph_dsp_charged_bytes);
    try finish(host, &done); // Actual provider retirement, Worker join and final zero leases.
}

// Causal game-host witness: the Runtime sees the room-clear event through the
// same public scene/overlay API a host would call. Times below are test input
// delivery windows, never an authoring/preview trigger baked into the bank.
const RoomClear = struct {
    accepted: bool = false,
    fn onClear(self: *RoomClear, host: *Host) !?f.Ticket {
        if (self.accepted) return null; // duplicate game event for this room
        const event = try host.session.requestSceneEvent(host.bank.?, 1, f.graphState(0), f.h.event_id, .next_beat);
        host.overlay_ticket = event.overlay;
        self.accepted = true;
        return event.scene;
    }
};

test "gameplay clear absent early late and bypass drive real PCM and scene receipts on identical compiled media" {
    try f.beginBudget();
    defer f.endBudget();
    const shape = spec(120);
    const bytes = try f.buildGraph(shape);
    defer f.a.free(bytes);
    var oracle = try f.Oracle.initConstantTempo(bytes, 120);
    defer oracle.deinit();
    const accent: [48000]f32 = @splat(0.4);
    const modes = [_]struct { clear: ?u64, sidechain: bool, retry: bool = false }{
        .{ .clear = null, .sidechain = true },
        .{ .clear = 18000, .sidechain = true },
        .{ .clear = 66000, .sidechain = true },
        .{ .clear = 66000, .sidechain = true, .retry = true },
        .{ .clear = 66000, .sidechain = false },
    };
    var common_entry: ?u64 = null;
    var common_return: ?u64 = null;
    var late_onset: ?u64 = null;
    var single_pcm: ?[32]u8 = null;
    var single_event: ?f.Session.SceneEventTicket = null;
    var single_life: ?f.Session.OverlayLifetime = null;
    for (modes) |mode| {
        const host = try Host.createGraphConstantSidechainBytes(try f.a.dupe(u8, bytes), shape, .{ .event_id = f.h.event_id, .mono_48k_samples = &accent }, .{ .sidechain_enabled = mode.sidechain });
        var done = false;
        defer if (!done) host.cleanup();
        try host.load();
        const bank_ref = host.bank.?;
        const start = (try host.start()).effective_frame;
        _ = try host.settled();
        try host.renderTo(start + 16000);
        const engage = try host.session.requestSceneState(bank_ref, f.graphState(1));
        const battle = try host.wait(engage);
        try t.expect(battle == .executed);
        const combat = battle.executed.effective_frame;
        try t.expectEqual(start + 96000, combat);
        if (common_entry) |entry| try t.expectEqual(entry, combat) else common_entry = combat;
        const stable = try host.settled();
        try t.expectEqual(f.graphState(1), stable.state);
        try t.expectEqual(@as(u32, 4), stable.window_count);
        // Both invalid sibling cases must leave the same stable source and no
        // overlay reservation. Rejecting an occurrence does not consume its ID.
        try t.expectError(error.InvalidState, host.session.requestSceneEvent(bank_ref, 1, f.graphState(1), f.h.event_id, .next_beat));
        try t.expectError(error.InvalidArgument, host.session.requestSceneEvent(bank_ref, 1, f.graphState(0), 0, .next_beat));
        try t.expect(!(try host.session.status()).overlay_occupied);
        try t.expectEqual(@as(u32, 0), (try host.session.shutdownStatus()).queued_requests);
        var submitted: ?u64 = null;
        var returned: ?u64 = null;
        var onset: ?u64 = null;
        var terminal: ?u64 = null;
        if (mode.clear) |offset| {
            try host.renderTo(combat + offset);
            submitted = host.frames;
            const event = try host.session.requestSceneEvent(bank_ref, 1, f.graphState(0), f.h.event_id, .next_beat);
            host.overlay_ticket = event.overlay;
            if (mode.retry) {
                try t.expectEqualDeep(event, try host.session.requestSceneEvent(bank_ref, 1, f.graphState(0), f.h.event_id, .next_beat));
                try t.expectError(error.SceneEventConflict, host.session.requestSceneEvent(bank_ref, 1, f.graphState(0), f.h.event_id, .next_bar));
                try t.expectError(error.SceneEventConflict, host.session.requestSceneEvent(bank_ref, 1, f.graphState(1), f.h.event_id, .next_beat));
                try t.expectError(error.SceneEventConflict, host.session.requestSceneEvent(bank_ref, 1, f.graphState(0), 0, .next_beat));
                // Cross the real original beat boundary before inspecting either
                // ticket outcome. The original must not be re-quantized.
                try host.renderTo(combat + 72000 + 256);
                try t.expectEqualDeep(event, try host.session.requestSceneEvent(bank_ref, 1, f.graphState(0), f.h.event_id, .next_beat));
                try t.expectEqualDeep(single_event.?, event);
                try t.expectError(error.RequestInProgress, host.session.requestSceneEvent(bank_ref, 2, f.graphState(0), f.h.event_id, .next_beat));
            }
            const result = try host.wait(event.scene);
            try t.expect(result == .executed);
            returned = result.executed.effective_frame;
            try t.expectEqual(combat + 96000, returned.?);
            if (common_return) |entry| try t.expectEqual(entry, returned.?) else common_return = returned;
            try t.expectEqual(f.graphState(0), (try host.settled()).state);
            const life = try waitOverlay(host, host.overlay_ticket.?);
            try t.expect(life.preparation_failure == null and life.physical_drained);
            try t.expectEqual(submitted.?, life.accepted.?.accepted_control_frame);
            try t.expectEqual(.executed, life.start_phase.?.outcome);
            onset = life.start_phase.?.effective_frame;
            terminal = life.terminal.?.boundary_frame;
            const minimum = submitted.? + 128;
            const expected = start + ((minimum - start + 23999) / 24000) * 24000;
            try t.expectEqual(expected, onset.?);
            try t.expectEqual(combat + @as(u64, if (offset == 18000) 24000 else 72000), onset.?);
            try t.expectEqual(onset.? + accent.len, terminal.?);
            try t.expectEqual(.natural, life.terminal.?.reason);
            if (offset == 66000) {
                if (late_onset) |prior| try t.expectEqual(prior, onset.?) else late_onset = onset;
                try t.expect(onset.? < returned.? and terminal.? >= returned.? + 6000);
            }
            if (offset == 66000 and mode.sidechain) {
                if (mode.retry) try t.expectEqualDeep(single_life.?.start_phase, life.start_phase) else {
                    single_event = event;
                    single_life = life;
                }
            }
            try ack(host, host.overlay_ticket.?);
            // Retry after acknowledgement still returns the original identities;
            // it must not resurrect the drained overlay or enqueue a new edge.
            if (mode.retry) try t.expectEqualDeep(event, try host.session.requestSceneEvent(bank_ref, 1, f.graphState(0), f.h.event_id, .next_beat));
            try t.expect(!(try host.session.status()).overlay_occupied);
        }
        try host.renderTo(combat + 144000);
        try t.expectEqual(if (mode.clear == null) f.graphState(1) else f.graphState(0), (try host.session.sceneProgress(bank_ref)).state);
        // Independently decode each authored stem; derive actual active scene
        // from executed receipts, and apply the frozen peak compressor formula
        // to the known center-panned overlay. No production mixer/DSP imported.
        var compared: usize = 0;
        var compressed: usize = 0;
        var overlay_frames: usize = 0;
        var fade_count: usize = 0;
        var overlap_count: usize = 0;
        var max_error: f64 = 0;
        var frame = start + 1024;
        while (frame < host.frames) : (frame += 1) {
            var music: f64 = undefined;
            var fade = false;
            if (frame < combat) {
                music = try oracle.sum(0, frame - start);
            } else if (frame < combat + 6000) {
                const mix = @as(f64, @floatFromInt(frame - combat)) / 6000.0;
                music = (1 - mix) * try oracle.sum(0, frame - start) + mix * try oracle.sum(1, frame - combat);
                fade = true;
            } else if (returned != null and frame >= returned.?) {
                const return_frame = returned.?;
                if (frame < return_frame + 6000) {
                    const mix = @as(f64, @floatFromInt(frame - return_frame)) / 6000.0;
                    music = (1 - mix) * try oracle.sum(1, frame - combat) + mix * try oracle.sum(0, frame - return_frame);
                    fade = true;
                } else music = try oracle.sum(0, frame - return_frame);
            } else music = try oracle.sum(1, frame - combat);
            if (fade) fade_count += 1;
            const active = onset != null and frame >= onset.? and frame < terminal.?;
            const add: f64 = if (active) @as(f64, accent[0]) * @sqrt(@as(f64, 0.5)) else 0;
            if (active) overlay_frames += 1;
            if (active and fade) overlap_count += 1;
            const reduction = if (mode.sidechain and active) @min(@as(f64, 12), @max(@as(f64, 0), (20 * @log10(@abs(add)) + 18) * 0.75)) else 0;
            if (reduction > 0) compressed += 1;
            const expected = @min(@as(f64, 1), @max(@as(f64, -1), music * std.math.pow(f64, 10, -reduction / 20) + add));
            for (0..2) |channel| {
                const actual: f64 = host.pcm[frame * 2 + channel];
                max_error = @max(max_error, @abs(expected - actual));
                try t.expectApproxEqAbs(expected, actual, 0.00006);
                compared += 1;
            }
        }
        try t.expectEqual(@as(usize, if (mode.clear == null) 0 else accent.len), overlay_frames);
        try t.expectEqual(@as(usize, if (mode.clear != null and mode.sidechain) accent.len else 0), compressed);
        try t.expectEqual(@as(usize, if (mode.clear == null) 6000 else 12000), fade_count);
        try t.expectEqual(@as(usize, if (mode.clear != null and mode.clear.? == 66000) 6000 else 0), overlap_count);
        if (mode.clear != null and mode.clear.? == 66000 and mode.sidechain) {
            var hash: [32]u8 = undefined;
            std.crypto.hash.sha2.Sha256.hash(std.mem.sliceAsBytes(host.pcm[0 .. host.frames * 2]), &hash, .{});
            if (mode.retry) {
                try t.expectEqual(single_pcm.?, hash);
                std.debug.print("cross-boundary retry identical scene+overlay tickets, start receipt and {d} PCM samples\n", .{host.frames * 2});
            } else single_pcm = hash;
        }
        std.debug.print("gameplay-room-clear offset={any} sidechain={} combat={d} event={any} return={any} accent={any} terminal={any} PCM={d} fade={d} overlay={d} compressed={d} overlap={d} max_error={d}\n", .{ mode.clear, mode.sidechain, combat, submitted, returned, onset, terminal, compared, fade_count, overlay_frames, compressed, overlap_count, max_error });
        if (mode.retry) {
            // Same room, a second genuine encounter. The new occurrence must
            // produce a fresh transition and accent; old occurrence cannot replay.
            const engage_again = try host.session.requestSceneState(bank_ref, f.graphState(1));
            const battle_again = try host.wait(engage_again);
            try t.expect(battle_again == .executed);
            _ = try host.settled();
            try host.renderTo(battle_again.executed.effective_frame + 18000);
            const second = try host.session.requestSceneEvent(bank_ref, 2, f.graphState(0), f.h.event_id, .next_beat);
            host.overlay_ticket = second.overlay;
            try t.expect(second.scene.request_id > single_event.?.scene.request_id and second.overlay.serial > single_event.?.overlay.serial);
            try t.expectError(error.StaleSceneEvent, host.session.requestSceneEvent(bank_ref, 1, f.graphState(0), f.h.event_id, .next_beat));
            const second_return = try host.wait(second.scene);
            try t.expect(second_return == .executed);
            const second_life = try waitOverlay(host, second.overlay);
            try t.expectEqual(.executed, second_life.start_phase.?.outcome);
            try t.expectEqual(battle_again.executed.effective_frame + 24000, second_life.start_phase.?.effective_frame);
            try t.expectEqual(f.graphState(0), (try host.settled()).state);
            try ack(host, second.overlay);
            std.debug.print("second encounter scene={d} accent={d} onset={d} return={d}; stale prior occurrence rejected\n", .{ second.scene.request_id, second.overlay.serial, second_life.start_phase.?.effective_frame, second_return.executed.effective_frame });
        }
        try stopUnload(host);
        try finish(host, &done);
    }
}

test "paired scene target preparation failure cancels unplayed accent but preserves executed accent" {
    try f.beginBudget();
    defer f.endBudget();
    const shape = spec(120);
    const bytes = try f.buildGraph(shape);
    defer f.a.free(bytes);
    var oracle = try f.Oracle.initConstantTempo(bytes, 120);
    defer oracle.deinit();
    const accent: [48000]f32 = @splat(0.4);
    const target_sound = try @import("sme-bank").schema.music.hashName("scene-sound-3");
    for ([_]bool{ false, true }) |late| {
        const host = try Host.createGraphConstantSidechainBytes(try f.a.dupe(u8, bytes), shape, .{ .event_id = f.h.event_id, .mono_48k_samples = &accent }, .{});
        var done = false;
        defer if (!done) host.cleanup();
        try host.load();
        const reference = host.bank.?;
        const start = (try host.start()).effective_frame;
        _ = try host.settled();
        try host.renderTo(start + 16000);
        const battle = try host.wait(try host.session.requestSceneState(reference, f.graphState(1)));
        try t.expect(battle == .executed);
        const combat = battle.executed.effective_frame;
        _ = try host.settled();
        const onset = combat + 72000;
        const old_target = combat + 96000;
        try host.renderTo(combat + 66000);
        const submitted = host.frames;
        if (!late) host.provider.fail_sound_once = target_sound;
        const event = try host.session.requestSceneEvent(reference, 1, f.graphState(0), f.h.event_id, .next_beat);
        host.overlay_ticket = event.overlay;
        if (late) {
            // Delay actual target Worker preparation, not the Render clock or
            // accent. Source has its existing high-water window; no fake ready.
            const calls = host.worker.calls;
            try host.tick();
            while (host.frames < onset + 256) {
                try host.session.renderInto(host.pcm[host.frames * 2 ..][0..512], 256);
                host.frames += 256;
                host.quanta += 1;
                try host.tick();
            }
            try t.expectEqual(calls, host.worker.calls);
            const played = try host.session.overlayLifetime(event.overlay);
            try t.expectEqual(onset, played.start_phase.?.effective_frame);
            try t.expect((try host.pair(event.scene)) == null);
            host.provider.fail_sound_once = target_sound;
        }
        // A real provider read must fail and the ordinary request must receive
        // its source_io terminal, not a test-authored receipt.
        var failure_frame: ?u64 = null;
        for (0..80) |_| {
            host.step() catch |err| {
                try t.expectEqual(error.SourceReadFailed, err);
                failure_frame = host.frames;
                try host.collect();
            };
            if (failure_frame != null and (try host.pair(event.scene)) != null) break;
        } else return error.MissingPairedTargetFailure;
        const failed = (try host.pair(event.scene)) orelse return error.MissingPairedSceneTerminal;
        try t.expect(failed == .rejected and failed.rejected == .source_io);
        try t.expectEqual(@as(usize, 1), host.provider.failures);
        try t.expect(failure_frame.? < old_target);
        try t.expectEqual(late, failure_frame.? >= onset);
        const life = try waitOverlay(host, event.overlay);
        try t.expectEqual(.source_io, life.paired_scene_failure.?);
        if (late) {
            try t.expectEqual(.executed, life.start_phase.?.outcome);
            try t.expectEqual(onset, life.start_phase.?.effective_frame);
            try t.expectEqual(.natural, life.terminal.?.reason);
            try t.expectEqual(onset + accent.len, life.terminal.?.boundary_frame);
            try t.expect(life.preparation_failure == null and life.cancellation_receipt == null);
        } else {
            try t.expect(life.start_phase == null and life.terminal == null);
            try t.expectEqual(.cancelled, life.preparation_failure.?);
            try t.expectEqual(.cancelled, life.scheduler_terminal.?);
            try t.expectEqual(@as(u32, 0), life.block_cancellation.?.executed_prefix_count);
            try t.expectEqual(@as(u32, 1), life.block_cancellation.?.cancelled_suffix_count);
        }
        try ack(host, event.overlay);
        try host.renderTo(onset + accent.len + 1024);
        const stable = try host.settled();
        try t.expectEqual(f.graphState(1), stable.state);
        try t.expectEqual(@as(u32, 4), stable.window_count);
        try t.expectEqual(@as(u64, 0), (try host.session.snapshot()).stream_fault_count);
        // Actual battle PCM must be uninterrupted, with no returned scene.
        // In the late failure the already audible accent/duck is preserved;
        // the early failure must have neither.
        var compared: usize = 0;
        var max_error: f64 = 0;
        var frame = combat + 6000;
        while (frame < host.frames) : (frame += 1) {
            const music = try oracle.sum(1, frame - combat);
            const active = late and frame >= onset and frame < onset + accent.len;
            const add: f64 = if (active) @as(f64, accent[0]) * @sqrt(@as(f64, 0.5)) else 0;
            const reduction = if (active) @min(@as(f64, 12), @max(@as(f64, 0), (20 * @log10(@abs(add)) + 18) * 0.75)) else 0;
            const expected = @min(@as(f64, 1), @max(@as(f64, -1), music * std.math.pow(f64, 10, -reduction / 20) + add));
            for (0..2) |channel| {
                const actual: f64 = host.pcm[frame * 2 + channel];
                max_error = @max(max_error, @abs(expected - actual));
                try t.expectApproxEqAbs(expected, actual, 0.00006);
                compared += 1;
            }
        }
        std.debug.print("paired target failure late={} submitted={d} failure={d} accent={d} old_target={d} PCM={d} max_error={d} windows={d}\n", .{ late, submitted, failure_frame.?, onset, old_target, compared, max_error, stable.window_count });
        try stopUnload(host);
        try finish(host, &done);
    }
}

fn gainRamp(initial: f64, target: f64, install: u64, frame: u64) f64 {
    const fraction = @as(f64, @floatFromInt(@min(frame -| install, 512))) / 512.0;
    return initial + (target - initial) * fraction;
}
fn layerSum(oracle: *const f.Oracle, scene: usize, cursor: u64, gains: [4]f64) f64 {
    var sum: f64 = 0;
    for (0..oracle.active_counts[scene]) |i| sum += @as(f64, oracle.samples[oracle.active_sounds[scene][i]][@intCast(cursor)]) * gains[i];
    return sum * @sqrt(@as(f64, 0.5));
}
test "owned scene accepted-only dynamic layer handoff with actual accent and sidechain" {
    try f.beginBudget();
    defer f.endBudget();
    var shape = spec(120);
    shape.dynamic_gain = true;
    const bytes = try f.buildGraph(shape);
    defer f.a.free(bytes);
    var oracle = try f.Oracle.initConstantTempo(bytes, 120);
    defer oracle.deinit();
    const accent: [48000]f32 = @splat(0.4);
    // The old profile has no gain opt-in. The identical compiled bank must
    // fail before provider binding/opens, rather than play unmodulated stems.
    {
        const host = try Host.createGraphConstantSidechainBytes(try f.a.dupe(u8, bytes), shape, .{ .event_id = f.h.event_id, .mono_48k_samples = &accent }, .{});
        var done = false;
        defer if (!done) host.cleanup();
        const ticket = try host.session.loadDirectStreamCrossfade(host.bytes, host.provider.api());
        host.load_ticket = ticket;
        for (0..64) |_| {
            _ = try host.worker.one();
            const result = try host.session.pollLoad(ticket);
            if (result == .pending) continue;
            try t.expect(result == .failed);
            try t.expectEqual(.unsupported_capability, result.failed);
            try host.session.acknowledgeLoad(ticket);
            host.load_ticket = null;
            break;
        } else return error.OldProfileAdmittedGainBank;
        try t.expectEqual(@as(usize, 0), host.actual.counts.binds);
        try t.expectEqual(@as(usize, 0), host.actual.counts.opened);
        try finish(host, &done);
    }
    for ([_]bool{ true, false }) |enabled| {
        for ([_]bool{ false, true }) |resend| {
            const host = try Host.createGraphLayerSidechainBytes(try f.a.dupe(u8, bytes), shape, .{ .event_id = f.h.event_id, .mono_48k_samples = &accent }, .{ .sidechain_enabled = enabled });
            var done = false;
            defer if (!done) host.cleanup();
            try host.load();
            const bank_ref = host.bank.?;
            const start = (try host.start()).effective_frame;
            _ = try host.settled();
            try host.renderTo(start + 16000);
            const battle = try host.wait(try host.session.requestSceneState(bank_ref, f.graphState(1)));
            try t.expect(battle == .executed);
            const combat = battle.executed.effective_frame;
            _ = try host.settled();
            try t.expectEqual(@as(u32, 1), (try host.session.shutdownStatus()).layer_controller_lifetimes);
            try host.renderTo(combat + 16000);
            try t.expectError(error.InvalidArgument, host.session.setSceneParameter(bank_ref, .invalid, 0.5));
            try t.expectError(error.InvalidArgument, host.session.setSceneParameter(bank_ref, f.graph_gain_parameter, 1.01));
            const stable = try host.wait(try host.session.setSceneParameter(bank_ref, f.graph_gain_parameter, 0.75));
            try t.expect(stable == .executed);
            const stable_install = stable.executed.effective_frame;
            try host.renderTo(combat + 66000);
            const event = try host.session.requestSceneEvent(bank_ref, 1, f.graphState(0), f.h.event_id, .next_beat);
            host.overlay_ticket = event.overlay;
            const target = combat + 96000;
            const accent_onset = combat + 72000;
            try host.renderTo(target - 384);
            try t.expectEqual(@as(u32, 2), (try host.session.shutdownStatus()).layer_controller_lifetimes);
            try t.expect((try host.session.shutdownStatus()).pending_plans != 0);
            try t.expect((try host.pair(event.scene)) == null);
            const changed = try host.wait(try host.session.setSceneParameter(bank_ref, f.graph_gain_parameter, 0.5));
            try t.expect(changed == .executed);
            const outgoing_install = changed.executed.effective_frame;
            try t.expect(outgoing_install < target and target - outgoing_install < 512);
            const returned = try host.wait(event.scene);
            try t.expect(returned == .executed);
            try t.expectEqual(target, returned.executed.effective_frame);
            var incoming_install: ?u64 = null;
            if (resend) {
                const incoming = try host.wait(try host.session.setSceneParameter(bank_ref, f.graph_gain_parameter, 0.5));
                try t.expect(incoming == .executed);
                incoming_install = incoming.executed.effective_frame;
                try t.expect(incoming_install.? > target and incoming_install.? < target + 6000);
            }
            _ = try host.settled();
            try t.expectEqual(@as(u32, 1), (try host.session.shutdownStatus()).layer_controller_lifetimes);
            const life = try waitOverlay(host, event.overlay);
            try t.expectEqual(accent_onset, life.start_phase.?.effective_frame);
            try t.expectEqual(accent_onset + accent.len, life.terminal.?.boundary_frame);
            try t.expect(life.paired_scene_failure == null and life.preparation_failure == null);
            try ack(host, event.overlay);
            try host.renderTo(accent_onset + accent.len + 1024);
            // Independent per-stem decoded Opus, actual gain installation and
            // scalar 512-frame ramps. Stop the source gain clock at target
            // onset, not the crossfade end. Same-value target resend installs a
            // separate program; absent resend retains target authored gain.
            var compared: usize = 0;
            var authored_visible: usize = 0;
            var target_changed: usize = 0;
            var max_error: f64 = 0;
            var frame = combat + 6000;
            while (frame < host.frames) : (frame += 1) {
                var source_gains: [4]f64 = undefined;
                var target_gains: [4]f64 = @splat(1);
                for (f.gain_curve_max, 0..) |maximum, i| {
                    const prior = gainRamp(1, 0.75 * maximum, stable_install, frame);
                    source_gains[i] = if (frame < outgoing_install) prior else gainRamp(0.75 * maximum, 0.5 * maximum, outgoing_install, @min(frame, target));
                    if (incoming_install) |install| target_gains[i] = gainRamp(1, 0.5 * maximum, install, frame);
                }
                const mix = @as(f64, @floatFromInt(@min(frame -| target, 6000))) / 6000.0;
                var music = (1 - mix) * layerSum(&oracle, 1, frame - combat, source_gains);
                if (frame >= target) {
                    const authored = layerSum(&oracle, 0, frame - target, @splat(1));
                    const modulated = layerSum(&oracle, 0, frame - target, target_gains);
                    music += mix * modulated;
                    if (mix > 0 and (incoming_install == null or frame < incoming_install.?)) authored_visible += @intFromBool(@abs(authored * mix) > 0.00006);
                    if (mix > 0 and @abs((authored - modulated) * mix) > 0.00006) target_changed += 1;
                }
                const active = frame >= accent_onset and frame < life.terminal.?.boundary_frame;
                const add: f64 = if (active) @as(f64, accent[0]) * @sqrt(@as(f64, 0.5)) else 0;
                const reduction = if (enabled and active) @min(@as(f64, 12), @max(@as(f64, 0), (20 * @log10(@abs(add)) + 18) * 0.75)) else 0;
                const expected = @min(@as(f64, 1), @max(@as(f64, -1), music * std.math.pow(f64, 10, -reduction / 20) + add));
                for (0..2) |channel| {
                    const actual: f64 = host.pcm[frame * 2 + channel];
                    max_error = @max(max_error, @abs(expected - actual));
                    try t.expectApproxEqAbs(expected, actual, 0.00006);
                    compared += 1;
                }
            }
            try t.expect(authored_visible > 0);
            if (resend) try t.expect(target_changed > 100) else try t.expectEqual(@as(usize, 0), target_changed);
            try t.expectEqual(@as(u64, 0), (try host.session.snapshot()).stream_fault_count);
            // Re-enter another scene after a modulated target: the next
            // stable-source proof must still authenticate its own live group.
            const next = try host.wait(try host.session.requestSceneState(bank_ref, f.graphState(1)));
            try t.expect(next == .executed);
            _ = try host.settled();
            try stopUnload(host);
            try t.expectEqual(@as(u32, 0), (try host.session.shutdownStatus()).layer_controller_lifetimes);
            std.debug.print("dynamic layer sidechain={} resend={} stable={d} source_install={d} target={d} target_install={any} accent={d} PCM={d} authored_visible={d} target_changed={d} max_error={d}\n", .{ enabled, resend, stable_install, outgoing_install, target, incoming_install, accent_onset, compared, authored_visible, target_changed, max_error });
            try finish(host, &done);
        }
    }
}

test "explicit mixed rolling return Fill, direct fade and audible Stinger sidechain" {
    try mixedFill(false);
}
test "independent authored rolling bridge with distinct stems, direct fade and audible Stinger sidechain" {
    try mixedFill(true);
}
fn mixedFill(independent: bool) !void {
    try f.beginBudget();
    defer f.endBudget();
    var shape = spec(120);
    shape.rolling_fill_edge = 1;
    shape.independent_bridge = independent;
    if (independent) shape.counts = &.{ 4, 4, 4 };
    const bridge_segment: usize = if (independent) 2 else 1;
    const bytes = try f.buildGraph(shape);
    defer f.a.free(bytes);
    var oracle = try f.Oracle.initConstantTempo(bytes, 120);
    defer oracle.deinit();
    const accent: [48000]f32 = @splat(0.4);
    for ([_]bool{ true, false }) |enabled| {
        const host = try Host.createGraphRollingFillSidechainBytes(try f.a.dupe(u8, bytes), shape, .{ .event_id = f.h.event_id, .mono_48k_samples = &accent }, .{ .sidechain_enabled = enabled });
        var done = false;
        defer if (!done) host.cleanup();
        try host.load();
        const reference = host.bank.?;
        const start = (try host.start()).effective_frame;
        _ = try host.settled();
        try host.renderTo(start + 16000);
        const battle = try host.wait(try host.session.requestSceneState(reference, f.graphState(1)));
        try t.expect(battle == .executed);
        const combat = battle.executed.effective_frame;
        try t.expectEqual(start + 96000, combat);
        _ = try host.settled();
        try host.renderTo(combat + 66000);
        var room: RoomClear = .{};
        const returned = (try room.onClear(host)) orelse return error.ClearNotAdmitted;
        const bridge = combat + 96000;
        // The logical state must not commit at the first actual fill entry.
        try host.renderTo(bridge + 4096);
        const during = try host.session.sceneProgress(reference);
        try t.expect(!during.settled);
        try t.expectEqual(f.graphState(1), during.state);
        try t.expect((try host.pair(returned)) == null);
        try t.expectError(error.RequestInProgress, host.session.requestSceneState(reference, f.graphState(0)));
        // The full 96000-frame bridge far exceeds the 8192-frame ring.
        try host.renderTo(bridge + 64000);
        const result = try host.wait(returned);
        try t.expect(result == .executed);
        const target = result.executed.effective_frame;
        try t.expectEqual(bridge + 96000, target);
        const target_token = result.executed.token;
        var actual_hops: usize = 0;
        for (host.phase_receipts[0..host.phase_count]) |phase| {
            if (phase.token.plan_id != target_token.plan_id) continue;
            try t.expectEqual(.executed, phase.outcome);
            try t.expectEqual(@as(u64, if (actual_hops == 0) bridge else target), phase.effective_frame);
            try t.expectEqual(@as(u64, actual_hops + 1), @as(u64, phase.token.phase_id.value()));
            actual_hops += 1;
        }
        try t.expectEqual(@as(usize, 2), actual_hops);
        try t.expectEqual(f.graphState(0), (try host.settled()).state);
        const life = try waitOverlay(host, host.overlay_ticket.?);
        try t.expect(life.preparation_failure == null and life.physical_drained);
        const onset = life.start_phase.?.effective_frame;
        const end = life.terminal.?.boundary_frame;
        try t.expectEqual(combat + 72000, onset);
        try t.expectEqual(onset + accent.len, end);
        try ack(host, host.overlay_ticket.?);
        try host.renderTo(target + 16000);
        var max_error: f64 = 0;
        var samples: usize = 0;
        var mixed_fill: usize = 0;
        var wrong_source_samples: usize = 0;
        var frame = start + 1024;
        while (frame < host.frames) : (frame += 1) {
            const music = if (frame < combat) try oracle.sum(0, frame - start) else if (frame < combat + 6000) mixed: {
                const mix = @as(f64, @floatFromInt(frame - combat)) / 6000.0;
                break :mixed (1 - mix) * try oracle.sum(0, frame - start) + mix * try oracle.sum(1, frame - combat);
            } else if (frame < bridge) try oracle.sum(1, frame - combat) else if (frame < target) try oracle.sum(bridge_segment, frame - bridge) else try oracle.sum(0, frame - target);
            const active = frame >= onset and frame < end;
            if (active and frame >= bridge and frame < target) mixed_fill += 1;
            if (independent and frame >= bridge and frame < target and
                @abs(music - try oracle.sum(1, frame - bridge)) > 0.00006) wrong_source_samples += 1;
            const add: f64 = if (active) @as(f64, accent[0]) * @sqrt(@as(f64, 0.5)) else 0;
            const reduction = if (enabled and active) @min(@as(f64, 12), @max(@as(f64, 0), (20 * @log10(@abs(add)) + 18) * 0.75)) else 0;
            const expected = @min(@as(f64, 1), @max(@as(f64, -1), music * std.math.pow(f64, 10, -reduction / 20) + add));
            for (0..2) |channel| {
                const actual: f64 = host.pcm[frame * 2 + channel];
                max_error = @max(max_error, @abs(expected - actual));
                try t.expectApproxEqAbs(expected, actual, 0.00006);
                samples += 1;
            }
        }
        try t.expectEqual(@as(usize, 24000), mixed_fill);
        if (independent) try t.expect(wrong_source_samples > 48000);
        try t.expect(host.peak_windows >= 12);
        std.debug.print("mixed rolling fill independent={} sidechain={} combat={d} bridge={d} target={d} accent={d} PCM={d} overlay-fill={d} distinguish-source={d} max_error={d} peak_windows={d}\n", .{ independent, enabled, combat, bridge, target, onset, samples, mixed_fill, wrong_source_samples, max_error, host.peak_windows });
        try stopUnload(host);
        try finish(host, &done);
    }
}

test "independent rolling bridge fault preserves executed prefix and blocks stale target with late Control collection" {
    try f.beginBudget();
    defer f.endBudget();
    var shape = spec(120);
    shape.rolling_fill_edge = 1;
    shape.independent_bridge = true;
    shape.counts = &.{ 4, 4, 4 };
    const bytes = try f.buildGraph(shape);
    defer f.a.free(bytes);
    const accent: [48000]f32 = @splat(0.4);
    const FaultMode = enum { withheld_after_entry, failed_read, withheld_before_entry };
    for (std.enums.values(FaultMode)) |mode| {
        const fail_read = mode == .failed_read;
        const late_entry = mode == .withheld_before_entry;
        const host = try Host.createGraphRollingFillSidechainBytes(try f.a.dupe(u8, bytes), shape, .{ .event_id = f.h.event_id, .mono_48k_samples = &accent }, .{});
        var done = false;
        defer if (!done) host.cleanup();
        try host.load();
        const reference = host.bank.?;
        const start = (try host.start()).effective_frame;
        _ = try host.settled();
        try host.renderTo(start + 16000);
        const combat = (try host.wait(try host.session.requestSceneState(reference, f.graphState(1)))).executed.effective_frame;
        _ = try host.settled();
        try host.renderTo(combat + 66000);
        var room: RoomClear = .{};
        const returned = (try room.onClear(host)) orelse return error.ClearNotAdmitted;
        const bridge = combat + 96000;
        const target = bridge + 96000;
        try host.renderTo(if (late_entry) bridge - 512 else bridge + 8256);
        if (late_entry) {
            try t.expect(host.frames < bridge);
            try t.expect((try host.session.shutdownStatus()).pending_plans != 0);
        } else {
            const entered = host.phase_receipts[host.phase_count - 1];
            try t.expectEqual(.executed, entered.outcome);
            try t.expectEqual(bridge, entered.effective_frame);
            try t.expectEqual(f.graphSegment(2).value(), (try host.session.sceneProgress(reference)).segment);
        }
        try t.expect((try host.pair(returned)) == null);
        if (fail_read) {
            host.provider.fail_sound_once = try @import("sme-bank").schema.music.hashName("scene-sound-11");
            for (0..64) |_| {
                host.step() catch |err| if (err != error.SourceReadFailed) return err;
                if (host.provider.failures != 0) break;
            } else return error.NoActualBridgeReadFailure;
            try t.expectEqual(@as(usize, 1), host.provider.failures);
        }
        const calls = host.worker.calls;
        const begin = host.frames;
        try t.expect(begin < bridge + 24000);
        // Deliberately withhold both Worker and Control; the already-published
        // successor must be rejected by Render even before Control can cancel.
        while (host.frames < target + 1024) {
            try host.session.renderInto(host.pcm[host.frames * 2 ..][0..512], 256);
            host.frames += 256;
            host.quanta += 1;
        }
        try t.expectEqual(calls, host.worker.calls);
        for (host.pcm[target * 2 .. host.frames * 2]) |sample| try t.expectEqual(@as(f32, 0), sample);
        host.tick() catch |err| if (err != error.SourceReadFailed) return err;
        const result = try host.wait(returned);
        try t.expect(result == .rejected);
        try host.stopped();
        const snapshot = try host.session.snapshot();
        try t.expectEqual(@as(u64, 1), snapshot.stream_fault_count);
        const fault = snapshot.stream_fault orelse return error.MissingActualFault;
        try t.expectEqual(f.graphSegment(2), fault.segment);
        try t.expect(fault.boundary_frame > bridge and fault.boundary_frame < target);
        if (!late_entry) try t.expect(fault.boundary_frame > bridge + 8192);
        try t.expectEqual(f.graphState(1), snapshot.committed_state);
        const current = try host.session.sceneProgress(reference);
        try t.expectEqual(@as(u32, 0), current.window_count);
        const planned = for (host.phase_receipts[0..host.phase_count]) |phase| {
            if (phase.outcome == .executed and phase.effective_frame == bridge) break phase;
        } else return error.MissingActualBridgeEntry;
        var executed: usize = 0;
        var cancelled: usize = 0;
        for (host.phase_receipts[0..host.phase_count]) |phase| {
            if (phase.token.plan_id != planned.token.plan_id) continue;
            switch (phase.outcome) {
                .executed => {
                    try t.expectEqual(bridge, phase.effective_frame);
                    executed += 1;
                },
                .cancelled => cancelled += 1,
            }
        }
        try t.expectEqual(@as(usize, 1), executed);
        try t.expectEqual(@as(usize, 1), cancelled);
        if (!fail_read) {
            // The independently scheduled resident accent is still audible
            // after music starves; after its natural terminal all PCM is zero.
            const accent_end = combat + 120000;
            try t.expect(fault.boundary_frame + 512 < accent_end);
            const add: f32 = 0.4 * @sqrt(@as(f32, 0.5));
            for (host.pcm[(fault.boundary_frame + 512) * 2 .. accent_end * 2]) |sample| try t.expectApproxEqAbs(add, sample, 0.00006);
            for (host.pcm[accent_end * 2 .. target * 2]) |sample| try t.expectEqual(@as(f32, 0), sample);
        }
        std.debug.print("bridge late failure mode={s} provider_failures={d} bridge={d} fault={d} old_target={d} executed={d} cancelled={d} windows=0\n", .{ @tagName(mode), host.provider.failures, bridge, fault.boundary_frame, target, executed, cancelled });
        try finish(host, &done);
    }
}

test "music Stop during independent bridge also stops active Stinger before terminal acknowledgement" {
    try f.beginBudget();
    defer f.endBudget();
    var shape = spec(120);
    shape.rolling_fill_edge = 1;
    shape.independent_bridge = true;
    shape.counts = &.{ 4, 4, 4 };
    const accent: [48000]f32 = @splat(0.4);
    const host = try Host.createGraphRollingFillSidechainBytes(try f.buildGraph(shape), shape, .{ .event_id = f.h.event_id, .mono_48k_samples = &accent }, .{});
    var done = false;
    defer if (!done) host.cleanup();
    try host.load();
    const reference = host.bank.?;
    const start = (try host.start()).effective_frame;
    _ = try host.settled();
    try host.renderTo(start + 16000);
    const combat = (try host.wait(try host.session.requestSceneState(reference, f.graphState(1)))).executed.effective_frame;
    _ = try host.settled();
    try host.renderTo(combat + 66000);
    var room: RoomClear = .{};
    const returned = (try room.onClear(host)) orelse return error.ClearNotAdmitted;
    const bridge = combat + 96000;
    const target = bridge + 96000;
    try host.renderTo(bridge + 4096);
    const overlay = host.overlay_ticket.?;
    const active = try host.session.overlayLifetime(overlay);
    try t.expect(active.start_phase != null and active.terminal == null and !active.physical_drained);
    const entered = host.phase_receipts[host.phase_count - 1];
    try t.expectEqual(.executed, entered.outcome);
    try t.expectEqual(bridge, entered.effective_frame);
    const stop = try host.session.stop(reference);
    const stopped = try host.wait(stop);
    try t.expect(stopped == .executed);
    // The facade's music stop may not acknowledge while the actual active
    // resident overlay still owns its group or scheduled plan.
    const drained = try host.session.overlayLifetime(overlay);
    try t.expect(drained.physical_drained and drained.terminal != null);
    try t.expectEqual(.stopped, drained.terminal.?.reason);
    try t.expect(drained.terminal.?.boundary_frame < active.start_phase.?.effective_frame + accent.len);
    const terminal = (try host.pair(returned)) orelse return error.MissingCancelledReturn;
    try t.expect(terminal == .rejected or terminal == .cancelled_before_entry);
    if (terminal == .rejected) try t.expectEqual(f.music.MusicRuntimeFailureV1.cancelled, terminal.rejected);
    try ack(host, overlay);
    try host.stopped();
    const silent_from = host.frames;
    try host.renderTo(target + 1024);
    for (host.pcm[silent_from * 2 .. host.frames * 2]) |sample| try t.expectEqual(@as(f32, 0), sample);
    const snapshot = try host.session.snapshot();
    try t.expectEqual(f.graphState(1), snapshot.committed_state);
    try t.expectEqual(@as(u64, 0), snapshot.stream_fault_count);
    try t.expectEqual(@as(u32, 0), (try host.session.sceneProgress(reference)).window_count);
    var executed: usize = 0;
    var cancelled: usize = 0;
    for (host.phase_receipts[0..host.phase_count]) |phase| {
        if (phase.token.plan_id != entered.token.plan_id) continue;
        switch (phase.outcome) {
            .executed => {
                try t.expectEqual(bridge, phase.effective_frame);
                executed += 1;
            },
            .cancelled => cancelled += 1,
        }
    }
    try t.expectEqual(@as(usize, 1), executed);
    try t.expectEqual(@as(usize, 1), cancelled);
    std.debug.print("bridge active overlay Stop bridge={d} stop={d} overlay_end={d} natural_end={d} silence={d} old_target={d}\n", .{ bridge, stopped.executed.effective_frame, drained.terminal.?.boundary_frame, active.start_phase.?.effective_frame + accent.len, silent_from, target });
    try finish(host, &done);
}

test "short independent continuous bridge uses two real linear ramps with gap and touching" {
    try f.beginBudget();
    defer f.endBudget();
    const accent: [48000]f32 = @splat(0.4);
    for ([_]u64{ 120, 80 }) |ticks| {
        var shape = spec(120);
        shape.rolling_fill_edge = 1;
        shape.independent_bridge = true;
        shape.continuous_fill_ticks = ticks;
        shape.counts = &.{ 4, 4, 4 };
        const bytes = try f.buildGraph(shape);
        defer f.a.free(bytes);
        var oracle = try f.Oracle.initConstantTempo(bytes, 120);
        defer oracle.deinit();
        for ([_]bool{ true, false }) |enabled| {
            const host = try Host.createGraphRollingFillSidechainBytes(try f.a.dupe(u8, bytes), shape, .{ .event_id = f.h.event_id, .mono_48k_samples = &accent }, .{ .sidechain_enabled = enabled });
            var done = false;
            defer if (!done) host.cleanup();
            try host.load();
            const reference = host.bank.?;
            const start = (try host.start()).effective_frame;
            _ = try host.settled();
            try host.renderTo(start + 16000);
            const battle = try host.wait(try host.session.requestSceneState(reference, f.graphState(1)));
            try t.expect(battle == .executed);
            const combat = battle.executed.effective_frame;
            _ = try host.settled();
            try host.renderTo(combat + 66000);
            var room: RoomClear = .{};
            const returned = (try room.onClear(host)) orelse return error.ClearNotAdmitted;
            const bridge = combat + 96000;
            const target = bridge + ticks * 25;
            try host.renderTo(bridge + 512);
            try t.expectEqual(f.graphState(1), (try host.session.sceneProgress(reference)).state);
            try t.expect((try host.pair(returned)) == null);
            const result = try host.wait(returned);
            try t.expect(result == .executed);
            try t.expectEqual(target, result.executed.effective_frame);
            var hops: usize = 0;
            for (host.phase_receipts[0..host.phase_count]) |phase| {
                if (phase.token.plan_id != result.executed.token.plan_id) continue;
                try t.expectEqual(.executed, phase.outcome);
                try t.expectEqual(if (hops == 0) bridge else target, phase.effective_frame);
                try t.expectEqual(@as(u64, if (hops == 0) 2 else 5), phase.token.phase_id.value());
                hops += 1;
            }
            try t.expectEqual(@as(usize, 2), hops);
            try t.expectEqual(f.graphState(0), (try host.settled()).state);
            const life = try waitOverlay(host, host.overlay_ticket.?);
            const onset = life.start_phase.?.effective_frame;
            const end = life.terminal.?.boundary_frame;
            try ack(host, host.overlay_ticket.?);
            try host.renderTo(@max(target + 16000, end + 1024));
            var max_error: f64 = 0;
            var samples: usize = 0;
            var frame = start + 1024;
            while (frame < host.frames) : (frame += 1) {
                const music = if (frame < combat) try oracle.sum(0, frame - start) else if (frame < combat + 6000) mixed: {
                    const mix = @as(f64, @floatFromInt(frame - combat)) / 6000.0;
                    break :mixed (1 - mix) * try oracle.sum(0, frame - start) + mix * try oracle.sum(1, frame - combat);
                } else if (frame < bridge) try oracle.sum(1, frame - combat) else if (frame < bridge + 2000) mixed: {
                    const mix = @as(f64, @floatFromInt(frame - bridge)) / 2000.0;
                    break :mixed (1 - mix) * try oracle.sum(1, frame - combat) + mix * try oracle.sum(2, frame - bridge);
                } else if (frame < target) try oracle.sum(2, frame - bridge) else if (frame < target + 1500) mixed: {
                    const mix = @as(f64, @floatFromInt(frame - target)) / 1500.0;
                    break :mixed (1 - mix) * try oracle.sum(2, frame - bridge) + mix * try oracle.sum(0, frame - target);
                } else try oracle.sum(0, frame - target);
                const add: f64 = if (frame >= onset and frame < end) @as(f64, accent[0]) * @sqrt(@as(f64, 0.5)) else 0;
                const reduction = if (enabled and add != 0) @min(@as(f64, 12), @max(@as(f64, 0), (20 * @log10(@abs(add)) + 18) * 0.75)) else 0;
                const expected = @min(@as(f64, 1), @max(@as(f64, -1), music * std.math.pow(f64, 10, -reduction / 20) + add));
                for (0..2) |channel| {
                    const actual: f64 = host.pcm[frame * 2 + channel];
                    max_error = @max(max_error, @abs(expected - actual));
                    try t.expectApproxEqAbs(expected, actual, 0.00006);
                    samples += 1;
                }
            }
            try t.expect(host.peak_windows >= 12);
            std.debug.print("continuous bridge ticks={d} sidechain={} bridge={d} target={d} PCM={d} max_error={d} peak_windows={d}\n", .{ ticks, enabled, bridge, target, samples, max_error, host.peak_windows });
            try stopUnload(host);
            try finish(host, &done);
        }
    }
}

test "continuous bridge rejects real authored triple overlap before opening provider" {
    try f.beginBudget();
    defer f.endBudget();
    var shape = spec(120);
    shape.rolling_fill_edge = 1;
    shape.independent_bridge = true;
    shape.continuous_fill_ticks = 79; // legal 1975 frames, overlaps first fade by 25
    shape.counts = &.{ 4, 4, 4 };
    const accent = [_]f32{0.4};
    const host = try Host.createGraphRollingFillSidechainBytes(try f.buildGraph(shape), shape, .{ .event_id = f.h.event_id, .mono_48k_samples = &accent }, .{});
    var done = false;
    defer if (!done) host.cleanup();
    const ticket = try host.session.loadDirectStreamCrossfade(host.bytes, host.provider.api());
    host.load_ticket = ticket;
    for (0..64) |_| {
        _ = try host.worker.one();
        const result = try host.session.pollLoad(ticket);
        if (result == .pending) continue;
        try t.expect(result == .failed);
        try t.expectEqual(.unsupported_capability, result.failed);
        try host.session.acknowledgeLoad(ticket);
        host.load_ticket = null;
        try t.expectEqual(@as(usize, 0), host.actual.counts.bind_attempts);
        try t.expectEqual(@as(usize, 0), host.actual.counts.open_attempts);
        break;
    } else return error.FillAdmissionDidNotTerminate;
    try finish(host, &done);
}

test "continuous bridge Stop inside either ramp retains only real executed prefix and drains active accent" {
    try f.beginBudget();
    defer f.endBudget();
    var shape = spec(120);
    shape.rolling_fill_edge = 1;
    shape.independent_bridge = true;
    shape.continuous_fill_ticks = 120;
    shape.counts = &.{ 4, 4, 4 };
    const bytes = try f.buildGraph(shape);
    defer f.a.free(bytes);
    const accent: [48000]f32 = @splat(0.4);
    for ([_]bool{ false, true }) |second_hop| {
        const host = try Host.createGraphRollingFillSidechainBytes(try f.a.dupe(u8, bytes), shape, .{ .event_id = f.h.event_id, .mono_48k_samples = &accent }, .{});
        var done = false;
        defer if (!done) host.cleanup();
        try host.load();
        const reference = host.bank.?;
        const start = (try host.start()).effective_frame;
        _ = try host.settled();
        try host.renderTo(start + 16000);
        const battle = try host.wait(try host.session.requestSceneState(reference, f.graphState(1)));
        try t.expect(battle == .executed);
        const combat = battle.executed.effective_frame;
        _ = try host.settled();
        try host.renderTo(combat + 66000);
        var room: RoomClear = .{};
        const returned = (try room.onClear(host)) orelse return error.ClearNotAdmitted;
        const bridge = combat + 96000;
        const target = bridge + 3000;
        try host.renderTo((if (second_hop) target else bridge) + 256);
        try t.expect(host.frames < if (second_hop) target + 1500 else bridge + 2000);
        const overlay = host.overlay_ticket.?;
        const lifetime = try host.session.overlayLifetime(overlay);
        try t.expect(lifetime.start_phase != null and lifetime.terminal == null);
        const entered = for (host.phase_receipts[0..host.phase_count]) |phase| {
            if (phase.outcome == .executed and phase.effective_frame == bridge) break phase;
        } else return error.MissingActualBridgeEntry;
        const stop = try host.session.stop(reference);
        const stopped = try host.wait(stop);
        try t.expect(stopped == .executed);
        const final_overlay = try host.session.overlayLifetime(overlay);
        try t.expect(final_overlay.physical_drained and final_overlay.terminal != null);
        try t.expectEqual(.stopped, final_overlay.terminal.?.reason);
        try ack(host, overlay);
        const result = (try host.pair(returned)) orelse return error.MissingReturnTerminal;
        if (second_hop) {
            try t.expect(result == .executed);
            try t.expectEqual(target, result.executed.effective_frame);
        } else {
            try t.expect(result == .rejected or result == .cancelled_before_entry);
            if (result == .rejected) try t.expectEqual(.cancelled, result.rejected);
            try t.expect(stopped.executed.effective_frame < target);
        }
        try host.stopped();
        const silent_from = host.frames;
        try host.renderTo(target + 20000);
        for (host.pcm[silent_from * 2 .. host.frames * 2]) |sample| try t.expectEqual(@as(f32, 0), sample);
        const snapshot = try host.session.snapshot();
        try t.expectEqual(f.graphState(if (second_hop) 0 else 1), snapshot.committed_state);
        try t.expectEqual(@as(u64, 0), snapshot.stream_fault_count);
        try t.expectEqual(@as(u32, 0), (try host.session.sceneProgress(reference)).window_count);
        var executed: usize = 0;
        var cancelled: usize = 0;
        for (host.phase_receipts[0..host.phase_count]) |phase| {
            if (phase.token.plan_id != entered.token.plan_id) continue;
            switch (phase.outcome) {
                .executed => {
                    try t.expectEqual(if (executed == 0) bridge else target, phase.effective_frame);
                    executed += 1;
                },
                .cancelled => cancelled += 1,
            }
        }
        try t.expectEqual(@as(usize, if (second_hop) 2 else 1), executed);
        try t.expectEqual(@as(usize, if (second_hop) 0 else 1), cancelled);
        std.debug.print("continuous Stop second_hop={} bridge={d} target={d} stop={d} overlay_end={d} silent_from={d} executed={d} cancelled={d}\n", .{ second_hop, bridge, target, stopped.executed.effective_frame, final_overlay.terminal.?.boundary_frame, silent_from, executed, cancelled });
        try finish(host, &done);
    }
}

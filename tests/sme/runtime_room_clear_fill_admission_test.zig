//! Boundary witness, not an implementation of general Fill composition:
//! the same bounded two-scene bank is valid with a reachable positive-duration
//! fill, yet the current combined sidechain profile must fail closed at load.
const std = @import("std");
const c = @import("sme-owned-scene-cycle-connected");
const bank = @import("sme-bank");
const f = c.f;
const Host = c.Host;
const t = std.testing;

test "valid continuous return Fill cannot silently pass as zero-step scene sidechain" {
    try f.beginBudget();
    defer f.endBudget();
    const edges = [_]f.GraphEdge{ .{ .from = 0, .to = 1 }, .{ .from = 1, .to = 0 } };
    const shape: f.GraphSpec = .{ .counts = &.{ 4, 4 }, .edges = &edges, .constant_bpm = 120 };
    const bytes = try f.buildGraph(shape);
    defer f.a.free(bytes);
    var loaded = try bank.MusicBank.load(f.a, bytes);
    defer loaded.deinit();
    var ir: bank.schema.ValidatedIR = .{ .metadata = loaded.metadata, .tables = loaded.tables };
    // Make the previously unused route executable, using the actual combat
    // segment once more as a finite bridge. Every hop has the same authored
    // continuous overlap and both existing cue identities; no fabricated row
    // or invalid index is used to manufacture UnsupportedCapability.
    try t.expectEqual(@as(usize, 1), ir.tables.fills.len);
    try t.expectEqual(@as(u32, 3), ir.tables.fills[0].source_exit);
    try t.expectEqual(@as(u32, 0), ir.tables.fills[0].target_entry);
    const step = [_]bank.schema.FillStep{.{ .segment = 1, .entry = 2, .exit = 3, .overlap_frames = 6000 }};
    ir.tables.fill_steps = &step;
    @constCast(ir.tables.fills)[0].steps = .{ .first = 0, .count = 1 };
    const transition = &@constCast(ir.tables.transitions)[1];
    try t.expectEqual(@as(u32, 1), transition.from);
    try t.expectEqual(@as(u32, 0), transition.to);
    transition.fill = 0;
    const path = &@constCast(ir.tables.transition_paths)[transition.paths.first];
    path.fill = 0;
    try bank.transition_validation.validate(f.a, ir.tables, ir.tables.platforms[0], true);
    const composed = try bank.build(f.a, ir);
    defer f.a.free(composed);
    var checked = try bank.MusicBank.load(f.a, composed);
    defer checked.deinit();
    try t.expectEqual(@as(usize, 1), checked.tables.fill_steps.len);
    try t.expectEqual(@as(u32, 1), checked.tables.fills[0].steps.count);
    try t.expectEqual(@as(u32, 0), checked.tables.transitions[1].fill);
    try t.expectEqual(@as(u32, 0), checked.tables.transition_paths[transition.paths.first].fill);

    const accent = [_]f32{0.4};
    const host = try Host.createGraphConstantSidechainBytes(try f.a.dupe(u8, composed), shape, .{ .event_id = f.h.event_id, .mono_48k_samples = &accent }, .{});
    var finished = false;
    defer if (!finished) host.cleanup();
    const ticket = try host.session.loadDirectStreamCrossfade(host.bytes, host.provider.api());
    host.load_ticket = ticket;
    for (0..64) |_| {
        _ = try host.worker.one();
        const result = try host.session.pollLoad(ticket);
        if (result == .pending) continue;
        try t.expect(result == .failed);
        try t.expectEqual(f.music.MusicRuntimeFailureV1.unsupported_capability, result.failed);
        try host.session.acknowledgeLoad(ticket);
        host.load_ticket = null;
        try t.expectEqual(@as(usize, 0), host.actual.counts.bind_attempts);
        try t.expectEqual(@as(usize, 0), host.actual.counts.open_attempts);
        try t.expect(host.bank == null);
        std.debug.print("room-clear-fill: independently valid bank with one reachable step rejected at load, unsupported_capability, provider binds=0 opens=0\n", .{});
        try host.finish();
        finished = true;
        return;
    }
    return error.FillAdmissionDidNotTerminate;
}

test "mixed rolling fill Stop cancels only the unexecuted prefix or suffix and never commits a stale target" {
    try cancelMixed(false);
}
test "independent authored rolling bridge stops without committing a stale target" {
    try cancelMixed(true);
}
fn cancelMixed(independent: bool) !void {
    try f.beginBudget();
    defer f.endBudget();
    const edges = [_]f.GraphEdge{ .{ .from = 0, .to = 1 }, .{ .from = 1, .to = 0 } };
    const shape: f.GraphSpec = .{ .counts = if (independent) &.{ 4, 4, 4 } else &.{ 4, 4 }, .edges = &edges, .constant_bpm = 120, .rolling_fill_edge = 1, .independent_bridge = independent };
    const bytes = try f.buildGraph(shape);
    defer f.a.free(bytes);
    const accent = [_]f32{0.4};
    for ([_]bool{ false, true }) |during_fill| {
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
        try host.renderTo(combat + 48000);
        const return_ticket = try host.session.requestSceneState(reference, f.graphState(0));
        // snapshot.pending includes accepted-but-not-prepared requests. Wait
        // for the real published schedule owner, not just the ingress ticket.
        for (0..64) |_| {
            if ((try host.session.shutdownStatus()).pending_plans != 0) break;
            try host.step();
        } else return error.NoPublishedFillPlan;
        const bridge = combat + 96000;
        try t.expect(host.frames < bridge);
        if (during_fill) try host.renderTo(bridge + 16000);
        const before_stop = host.phase_count;
        const stop = try host.session.stop(reference);
        try t.expect((try host.wait(stop)) == .executed);
        const cancelled = (try host.pair(return_ticket)) orelse return error.MissingCancelledReturn;
        try t.expect(cancelled == .rejected or cancelled == .cancelled_before_entry);
        if (cancelled == .rejected) try t.expectEqual(f.music.MusicRuntimeFailureV1.cancelled, cancelled.rejected);
        try host.stopped();
        try host.renderTo(bridge + 96000 + 1024);
        const final = try host.session.sceneProgress(reference);
        try t.expectEqual(f.graphState(1), final.state);
        try t.expectEqual(@as(u32, 0), final.window_count);
        // Look for actual cancelled phases on a common plan; during-fill has
        // one earlier executed entry and an unexecuted target suffix.
        var cut_plan: ?f.music.PhaseReceipt = null;
        var cancelled_count: usize = 0;
        for (host.phase_receipts[before_stop..host.phase_count]) |phase| {
            if (phase.outcome != .cancelled) continue;
            if (cut_plan) |prior| try t.expectEqual(prior.token.plan_id, phase.token.plan_id) else cut_plan = phase;
            cancelled_count += 1;
        }
        try t.expectEqual(@as(usize, if (during_fill) 1 else 2), cancelled_count);
        const cancelled_plan = cut_plan.?.token.plan_id;
        var executed_count: usize = 0;
        for (host.phase_receipts[0..before_stop]) |phase| if (phase.token.plan_id == cancelled_plan and phase.outcome == .executed) {
            try t.expectEqual(bridge, phase.effective_frame);
            executed_count += 1;
        };
        try t.expectEqual(@as(usize, if (during_fill) 1 else 0), executed_count);
        // After all stop ramps and the original target time, real PCM is zero.
        for (host.pcm[(bridge + 96000) * 2 .. host.frames * 2]) |sample| try t.expectEqual(@as(f32, 0), sample);
        std.debug.print("mixed-fill stop independent={} during={} actual-executed={d} cancelled={d} old-target={d} windows=0\n", .{ independent, during_fill, executed_count, cancelled_count, bridge + 96000 });
        try host.finish();
        done = true;
    }
}

test "independent bridge requires the explicit mixed profile and sole unselected segment ownership" {
    try f.beginBudget();
    defer f.endBudget();
    const edges = [_]f.GraphEdge{ .{ .from = 0, .to = 1 }, .{ .from = 1, .to = 0 } };
    const shape: f.GraphSpec = .{ .counts = &.{ 4, 4, 4 }, .edges = &edges, .constant_bpm = 120, .rolling_fill_edge = 1, .independent_bridge = true };
    const bytes = try f.buildGraph(shape);
    defer f.a.free(bytes);
    var loaded = try bank.MusicBank.load(f.a, bytes);
    defer loaded.deinit();
    try t.expectEqual(@as(usize, 2), loaded.tables.states.len);
    try t.expectEqual(@as(usize, 3), loaded.tables.segments.len);
    try t.expectEqual(@as(u32, 2), loaded.tables.fill_steps[0].segment);
    // A second bank is structurally valid but leaves the third segment
    // orphaned by directing the Fill back to combat. Mixed admission must not
    // implicitly accept arbitrary unselected segments.
    var ir: bank.schema.ValidatedIR = .{ .metadata = loaded.metadata, .tables = loaded.tables };
    const step = [_]bank.schema.FillStep{.{ .segment = 1, .entry = 2, .exit = 3 }};
    ir.tables.fill_steps = &step;
    try bank.transition_validation.validate(f.a, ir.tables, ir.tables.platforms[0], true);
    const orphaned = try bank.build(f.a, ir);
    defer f.a.free(orphaned);
    const accent = [_]f32{0.4};
    for ([_]bool{ false, true }) |mixed| {
        const host = if (mixed)
            try Host.createGraphRollingFillSidechainBytes(try f.a.dupe(u8, orphaned), shape, .{ .event_id = f.h.event_id, .mono_48k_samples = &accent }, .{})
        else
            try Host.createGraphConstantSidechainBytes(try f.a.dupe(u8, bytes), shape, .{ .event_id = f.h.event_id, .mono_48k_samples = &accent }, .{});
        var finished = false;
        defer if (!finished) host.cleanup();
        const ticket = try host.session.loadDirectStreamCrossfade(host.bytes, host.provider.api());
        host.load_ticket = ticket;
        for (0..64) |_| {
            _ = try host.worker.one();
            const result = try host.session.pollLoad(ticket);
            if (result == .pending) continue;
            try t.expect(result == .failed);
            // The old facade binds both rules as linear; the zero-fade
            // second rule fails validateTables with InvalidBinding (source_io
            // public mapping). The explicit mixed facade instead admits the
            // correct binding but rejects the unused segment ownership.
            const expected: f.music.MusicRuntimeFailureV1 = if (mixed) .unsupported_capability else .source_io;
            try t.expectEqual(expected, result.failed);
            std.debug.print("independent bridge admission mixed={} failure={s} binds={d} opens={d}\n", .{ mixed, @tagName(result.failed), host.actual.counts.bind_attempts, host.actual.counts.open_attempts });
            try host.session.acknowledgeLoad(ticket);
            host.load_ticket = null;
            try t.expectEqual(@as(usize, 0), host.actual.counts.bind_attempts);
            try t.expectEqual(@as(usize, 0), host.actual.counts.open_attempts);
            break;
        } else return error.FillAdmissionDidNotTerminate;
        try host.finish();
        finished = true;
    }
}

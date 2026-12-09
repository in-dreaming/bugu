//! Explicit V3 graph facade through the real compiler, provider, Worker, mixer
//! and decoder. No synthetic readiness, source incarnation or retirement proof.
const std = @import("std");
const c = @import("sme-owned-scene-cycle-connected");
const f = c.f;
const Host = c.Host;
const t = std.testing;
const bank = @import("sme-bank");
const s = bank.schema;
const pair = [_]f.GraphEdge{ .{ .from = 0, .to = 1 }, .{ .from = 1, .to = 0 } };
const branch = [_]f.GraphEdge{ .{ .from = 1, .to = 0 }, .{ .from = 1, .to = 2 } };
const chain = [_]f.GraphEdge{ .{ .from = 0, .to = 1 }, .{ .from = 1, .to = 2 }, .{ .from = 2, .to = 3 } };
const diamond = [_]f.GraphEdge{ .{ .from = 0, .to = 1 }, .{ .from = 0, .to = 2 }, .{ .from = 1, .to = 3 }, .{ .from = 2, .to = 3 } };
fn finish(host: *Host, finished: *bool) !void {
    try host.finish();
    finished.* = true;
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
        try t.expectEqual(@as(usize, 0), host.actual.counts.binds);
        try t.expectEqual(@as(usize, 0), host.actual.counts.opened);
        return;
    }
    return error.FixedFailedLoadBudgetExceeded;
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
fn traverse(host: *Host, route: []const usize) !void {
    var oracle = try f.Oracle.init(host.bytes);
    defer oracle.deinit();
    try host.load();
    const reference = host.bank.?;
    var entry = (try host.start()).effective_frame;
    var progress = try host.settled();
    try t.expectEqual(f.graphState(route[0]), progress.state);
    try t.expectEqual(@as(u64, 1), progress.source_incarnation);
    for (route[1..], 0..) |target, i| {
        const source = route[i];
        const ticket = try host.session.requestSceneState(reference, f.graphState(target));
        try t.expectError(error.RequestInProgress, host.session.requestSceneState(reference, f.graphState(target)));
        const terminal = try host.wait(ticket);
        try t.expect(terminal == .executed);
        const onset = terminal.executed.effective_frame;
        try t.expectEqual(entry + f.exit_frame, onset);
        try t.expect(!(try host.session.sceneProgress(reference)).settled);
        // The onset receipt never grants a second edge while real outgoing
        // voices/windows still exist, including when the target is a sink.
        try t.expectError(error.RequestInProgress, host.session.requestSceneState(reference, f.graphState(source)));
        progress = try host.settled();
        try t.expectEqual(f.graphState(target), progress.state);
        try t.expectEqual(f.graphSegment(target).value(), progress.segment);
        try t.expectEqual(host.layer_counts[target], progress.window_count);
        try t.expectEqual(@as(u64, 1), progress.source_incarnation);
        try t.expect(progress.render_frame >= onset + f.fade_frames);
        try host.renderTo(onset + f.fade_frames + 512);
        try oracle.expectTransition(host.pcm[0 .. host.frames * 2], source, target, entry, onset, entry + (if (i == 0) @as(u64, 1024) else f.fade_frames), onset + f.fade_frames + 512);
        try t.expectEqualDeep(reference, (try host.session.bindingIdentity()).bank);
        try t.expectEqual(@as(usize, 16), host.actual.counts.opened);
        entry = onset;
    }
    try t.expect(host.peak_instances <= 8);
    try t.expect(host.peak_windows <= 8);
}

test "V3 two states both directions use explicit nonfirst initial and copied unordered bindings" {
    try f.beginBudget();
    defer f.endBudget();
    var ids = [_]u64{ f.graphTransition(1), f.graphTransition(0) };
    const host = try Host.createGraph(.{ .counts = &.{ 4, 4 }, .edges = &pair, .initial = 1 }, .v3, &ids);
    @memset(&ids, 0); // Public constructor must not retain caller storage.
    var finished = false;
    defer if (!finished) host.cleanup();
    try traverse(host, &.{ 1, 0, 1, 0 });
    try t.expectEqual(@as(u32, 8), host.peak_instances);
    try t.expectEqual(@as(u32, 8), host.peak_windows);
    try t.expectError(error.InvalidState, host.session.start(host.bank.?, f.graphState(0)));
    try t.expectError(error.UnsupportedCapability, host.session.postEvent(f.h.event_id));
    try t.expectError(error.UnsupportedCapability, host.session.requestStreamCrossfadeState(host.bank.?, f.graphState(1)));
    try t.expectError(error.UnsupportedCapability, host.session.setStreamCrossfadeContextBool(host.bank.?, @enumFromInt(1), true));
    try t.expectError(error.UnsupportedCapability, host.session.prepareStream(try host.session.bindingIdentity(), host.bytes, host.provider.api()));
    try stopUnload(host);
    try finish(host, &finished);
}

test "V3 three-state branch reaches either real sink without invented return edges" {
    try f.beginBudget();
    defer f.endBudget();
    const spec: f.GraphSpec = .{ .counts = &.{ 1, 3, 2 }, .edges = &branch, .initial = 1, .reverse_edges = true };
    const bytes = try f.buildGraph(spec);
    defer f.a.free(bytes);
    for ([_]usize{ 0, 2 }) |sink| {
        const host = try Host.createGraphBytes(try f.a.dupe(u8, bytes), spec, .v3, null);
        var finished = false;
        defer if (!finished) host.cleanup();
        const route = [_]usize{ 1, sink };
        try traverse(host, &route);
        for (0..3) |target| try t.expectError(error.InvalidState, host.session.requestSceneState(host.bank.?, f.graphState(target)));
        try stopUnload(host);
        try finish(host, &finished);
    }
}

test "V3 four-state chain is not an implicit cycle and old V1 V2 reject the new shape" {
    try f.beginBudget();
    defer f.endBudget();
    const spec: f.GraphSpec = .{ .counts = &.{ 4, 4, 4, 4 }, .edges = &chain, .reverse_edges = true };
    const bytes = try f.buildGraph(spec);
    defer f.a.free(bytes);
    const ids = [_]u64{ f.graphTransition(0), f.graphTransition(1), f.graphTransition(2), f.graphTransition(3) };
    for ([_]Host.GraphProfile{ .v1, .v2 }) |profile| {
        const old = try Host.createGraphBytes(try f.a.dupe(u8, bytes), spec, profile, &ids);
        var finished = false;
        defer if (!finished) old.cleanup();
        try failedLoad(old, old.bytes);
        try finish(old, &finished);
    }
    const host = try Host.createGraphBytes(try f.a.dupe(u8, bytes), spec, .v3, null);
    var finished = false;
    defer if (!finished) host.cleanup();
    try traverse(host, &.{ 0, 1, 2, 3 });
    try t.expectError(error.InvalidState, host.session.requestSceneState(host.bank.?, f.graphState(0)));
    try stopUnload(host);
    try finish(host, &finished);
}

test "V3 eight states eight reordered edges branch join sink and sixteen active tracks stay within eight voices" {
    try f.beginBudget();
    defer f.endBudget();
    const edges = [_]f.GraphEdge{ .{ .from = 7, .to = 0 }, .{ .from = 0, .to = 1 }, .{ .from = 1, .to = 2 }, .{ .from = 2, .to = 3 }, .{ .from = 3, .to = 4 }, .{ .from = 4, .to = 5 }, .{ .from = 5, .to = 6 }, .{ .from = 2, .to = 6 } };
    const host = try Host.createGraphV3(.{ .counts = &.{ 4, 4, 1, 1, 1, 1, 1, 3 }, .edges = &edges, .initial = 7, .reverse_edges = true });
    var finished = false;
    defer if (!finished) host.cleanup();
    try traverse(host, &.{ 7, 0, 1, 2, 3, 4, 5, 6 });
    try t.expectEqual(@as(u32, 8), host.peak_instances);
    try t.expectEqual(@as(u32, 8), host.peak_windows);
    try t.expectError(error.InvalidState, host.session.requestSceneState(host.bank.?, f.graphState(7)));
    const memory = try host.session.memoryUsage();
    std.debug.print("V3 eight-state retained owner memory={any}; facade={d}; unchanged Service/voice limits\n", .{ memory.owner, memory.facade_storage_bytes });
    try stopUnload(host);
    try finish(host, &finished);
}

fn rewire(tables: *s.Tables, index: usize, from: u32, to: u32) void {
    const rule = &@constCast(tables.transitions)[index];
    rule.from = from;
    rule.to = to;
    rule.selector = tables.states[to].selector;
    rule.source_exit = from * 2 + 1;
    rule.target_entry = to * 2;
    const path = &@constCast(tables.transition_paths)[rule.paths.first];
    path.source_exit = rule.source_exit;
    path.target_entry = rule.target_entry;
}

test "V3 rejects duplicate pairs self unreachable aliases sound reuse and sentinel mismatch before provider bind" {
    try f.beginBudget();
    defer f.endBudget();
    const spec: f.GraphSpec = .{ .counts = &.{ 4, 4, 4, 4 }, .edges = &diamond };
    const bytes = try f.buildGraph(spec);
    defer f.a.free(bytes);
    const host = try Host.createGraphBytes(try f.a.dupe(u8, bytes), spec, .v3, null);
    var finished = false;
    defer if (!finished) host.cleanup();
    const Bad = enum { pair, self_edge, unreachable_state, selector_alias, candidate_alias, segment_alias, sound_alias, sentinel_target, weighted_candidate, nonfixed, path_out_of_range, path_owner, rule_source_mismatch, hard_cut, fallback };
    inline for (std.meta.tags(Bad)) |bad| {
        var loaded = try bank.MusicBank.load(f.a, bytes);
        defer loaded.deinit();
        var ir: s.ValidatedIR = .{ .metadata = loaded.metadata, .tables = loaded.tables };
        switch (bad) {
            .pair => rewire(&ir.tables, 3, 1, 3),
            .self_edge => rewire(&ir.tables, 1, 0, 0),
            .unreachable_state => {
                rewire(&ir.tables, 2, 1, 2);
                rewire(&ir.tables, 3, 2, 1);
            },
            .selector_alias => @constCast(ir.tables.states)[1].selector = 0,
            .candidate_alias => @constCast(ir.tables.selectors)[1].candidates.first = 0,
            .segment_alias => @constCast(ir.tables.candidates)[1].segment = 0,
            .sound_alias => @constCast(ir.tables.layers)[1].sound = 0,
            .sentinel_target => @constCast(ir.tables.fills)[0].target_entry = 2,
            .weighted_candidate => @constCast(ir.tables.candidates)[1].weight = 2,
            .nonfixed => @constCast(ir.tables.selectors)[1].kind = .sequence,
            .path_out_of_range => @constCast(ir.tables.transitions)[0].paths.first = 4,
            .path_owner => @constCast(ir.tables.transition_paths)[0].transition = 1,
            .rule_source_mismatch => @constCast(ir.tables.transitions)[0].source_exit = 3,
            .hard_cut => @constCast(ir.tables.transition_paths)[0].handoff = .hard_cut,
            .fallback => @constCast(ir.tables.transitions)[0].fallback = .next_boundary,
        }
        const invalid = try bank.build(f.a, ir);
        defer f.a.free(invalid);
        try failedLoad(host, invalid);
    }
    try finish(host, &finished);
    // Same-size branch/join graph remains outside both legacy cycle contracts.
    for ([_]Host.GraphProfile{ .v1, .v2 }) |profile| {
        const old = try Host.createGraphBytes(try f.a.dupe(u8, bytes), spec, profile, null);
        var closed = false;
        defer if (!closed) old.cleanup();
        try failedLoad(old, old.bytes);
        try finish(old, &closed);
    }
}

test "V3 constructor bounds bindings and bank boundaries reject malformed references and paths" {
    try f.beginBudget();
    defer f.endBudget();
    const spec: f.GraphSpec = .{ .counts = &.{ 1, 1 }, .edges = &pair };
    const bytes = try f.buildGraph(spec);
    defer f.a.free(bytes);
    const admission = try f.base.admissionFromBank(f.a, bytes);
    const silence = [_]f32{0};
    const sfx: f.Session.SfxInput = .{ .event_id = f.h.event_id, .mono_48k_samples = &silence };
    try t.expectError(error.UnsupportedCapability, f.Session.createSceneStreamCrossfadeV3(f.a, f.config, admission, sfx, &.{}));
    try t.expectError(error.UnsupportedCapability, f.Session.createSceneStreamCrossfadeV3(f.a, f.config, admission, sfx, &.{0}));
    try t.expectError(error.UnsupportedCapability, f.Session.createSceneStreamCrossfadeV3(f.a, f.config, admission, sfx, &.{ 1, 1 }));
    try t.expectError(error.UnsupportedCapability, f.Session.createSceneStreamCrossfadeV3(f.a, f.config, admission, sfx, &.{ 1, 2, 3, 4, 5, 6, 7, 8, 9 }));
    const Binding = @typeInfo(@TypeOf(f.config.crossfade.bindings)).pointer.child;
    const existing = [_]Binding{.{ .transition_id = f.graphTransition(0), .curve = .linear }};
    var config = f.config;
    config.crossfade = .{ .bindings = &existing };
    try t.expectError(error.UnsupportedCapability, f.Session.createSceneStreamCrossfadeV3(f.a, config, admission, sfx, &.{f.graphTransition(0)}));
    config = f.config;
    config.quantum_frames = 128;
    try t.expectError(error.UnsupportedCapability, f.Session.createSceneStreamCrossfadeV3(f.a, config, admission, sfx, &.{f.graphTransition(0)}));
    const bad_ids = [_]u64{ f.graphTransition(0), f.graphTransition(9) };
    const host = try Host.createGraphBytes(try f.a.dupe(u8, bytes), spec, .v3, &bad_ids);
    var finished = false;
    defer if (!finished) host.cleanup();
    try failedLoad(host, bytes);
    try finish(host, &finished);
    var loaded = try bank.MusicBank.load(f.a, bytes);
    defer loaded.deinit();
    const original = loaded.tables.transitions[0];
    const rule = &@constCast(loaded.tables.transitions)[0];
    var ir: s.ValidatedIR = .{ .metadata = loaded.metadata, .tables = loaded.tables };
    rule.from = 2;
    try t.expectError(error.InvalidReference, bank.validateIR(f.a, ir));
    rule.* = original;
    rule.paths.first = 2;
    try t.expectError(error.InvalidReference, bank.transition_validation.validate(f.a, ir.tables, ir.tables.platforms[0], true));
    rule.* = original;
    ir.metadata.initial_state = 2;
    try t.expectError(error.InvalidReference, bank.validateIR(f.a, ir));
    ir.metadata.initial_state = 0;
    const state = &@constCast(ir.tables.states)[1];
    const saved_key = state.key;
    state.key = ir.tables.states[0].key;
    try t.expectError(error.IdCollision, bank.validateIR(f.a, ir));
    state.key = saved_key;
    @constCast(ir.tables.transition_paths)[0].transition = 1;
    try t.expectError(error.InvalidMusicGraph, bank.transition_validation.validate(f.a, ir.tables, ir.tables.platforms[0], true));
}

test "V3 failed sixteenth provider open returns all fifteen actual handles" {
    try f.beginBudget();
    defer f.endBudget();
    const host = try Host.createGraphV3(.{ .counts = &.{ 1, 1 }, .edges = &pair });
    var finished = false;
    defer if (!finished) host.cleanup();
    host.provider.inner.fault = .{ .operation = .open, .attempt = 16 };
    const ticket = try host.session.loadDirectStreamCrossfade(host.bytes, host.provider.api());
    host.load_ticket = ticket;
    for (0..64) |_| {
        _ = try host.worker.one();
        const result = try host.session.pollLoad(ticket);
        if (result == .pending) continue;
        try t.expect(result == .failed);
        try t.expectEqual(.source_unavailable, result.failed);
        try host.session.acknowledgeLoad(ticket);
        host.load_ticket = null;
        break;
    } else return error.FixedFailedLoadBudgetExceeded;
    try t.expectEqual(@as(usize, 15), host.actual.counts.opened);
    try t.expectEqual(@as(usize, 15), host.actual.counts.closed);
    try t.expectEqual(@as(usize, 0), host.actual.counts.live);
    try host.provider.inner.expectReturned();
    try finish(host, &finished);
}

test "V3 lower bound admits one real edge and rejects a one-state graph" {
    try f.beginBudget();
    defer f.endBudget();
    const spec: f.GraphSpec = .{ .counts = &.{ 1, 1 }, .edges = pair[0..1] };
    const bytes = try f.buildGraph(spec);
    defer f.a.free(bytes);
    const host = try Host.createGraphBytes(try f.a.dupe(u8, bytes), spec, .v3, null);
    var finished = false;
    defer if (!finished) host.cleanup();
    try traverse(host, &.{ 0, 1 });
    try t.expectEqual(@as(u32, 2), host.peak_instances);
    try stopUnload(host);
    try finish(host, &finished);
    var loaded = try bank.MusicBank.load(f.a, bytes);
    defer loaded.deinit();
    var ir: s.ValidatedIR = .{ .metadata = loaded.metadata, .tables = loaded.tables };
    ir.tables.states = ir.tables.states[0..1];
    ir.tables.selectors = ir.tables.selectors[0..1];
    ir.tables.candidates = ir.tables.candidates[0..1];
    ir.tables.segments = ir.tables.segments[0..1];
    ir.tables.layers = ir.tables.layers[0..1];
    ir.tables.cues = ir.tables.cues[0..2];
    rewire(&ir.tables, 0, 0, 0);
    @constCast(ir.tables.fills)[0].source_exit = 1;
    const invalid = try bank.build(f.a, ir);
    const rejected = try Host.createGraphBytes(invalid, .{ .counts = &.{1}, .edges = pair[0..1] }, .v3, null);
    var closed = false;
    defer if (!closed) rejected.cleanup();
    try failedLoad(rejected, rejected.bytes);
    try finish(rejected, &closed);
}

test "V3 rejects nine states nine edges and five layers before source custody" {
    try f.beginBudget();
    defer f.endBudget();
    const nine_states = [_]f.GraphEdge{ .{ .from = 0, .to = 1 }, .{ .from = 1, .to = 2 }, .{ .from = 2, .to = 3 }, .{ .from = 3, .to = 4 }, .{ .from = 4, .to = 5 }, .{ .from = 5, .to = 6 }, .{ .from = 6, .to = 7 }, .{ .from = 7, .to = 8 } };
    const nine_edges = [_]f.GraphEdge{ .{ .from = 0, .to = 1 }, .{ .from = 0, .to = 2 }, .{ .from = 0, .to = 3 }, .{ .from = 1, .to = 0 }, .{ .from = 1, .to = 2 }, .{ .from = 1, .to = 3 }, .{ .from = 2, .to = 0 }, .{ .from = 2, .to = 1 }, .{ .from = 2, .to = 3 } };
    const specs = [_]f.GraphSpec{
        .{ .counts = &.{ 1, 1, 1, 1, 1, 1, 1, 1, 1 }, .edges = &nine_states },
        .{ .counts = &.{ 1, 1, 1, 1 }, .edges = &nine_edges },
        .{ .counts = &.{ 5, 1 }, .edges = &pair },
    };
    var ids: [8]u64 = undefined;
    for (&ids, 0..) |*id, i| id.* = f.graphTransition(i);
    for (specs) |spec| {
        const host = try Host.createGraph(spec, .v3, if (spec.edges.len > 8) &ids else null);
        var finished = false;
        defer if (!finished) host.cleanup();
        try failedLoad(host, host.bytes);
        try finish(host, &finished);
    }
}

test "explicit Cue runtime uses nonquantized exits through real transitions and decoded PCM" {
    try f.beginBudget();
    defer f.endBudget();
    const edges = [_]f.GraphEdge{ .{ .from = 0, .to = 1 }, .{ .from = 1, .to = 2 } };
    const ticks = [_]u64{ 3001, 4608, 2880 };
    const host = try Host.createGraph(.{ .counts = &.{ 1, 2, 1 }, .edges = &edges, .exit_ticks = &ticks }, .cue_v3, null);
    var finished = false;
    defer if (!finished) host.cleanup();
    var oracle = try f.Oracle.init(host.bytes);
    defer oracle.deinit();
    try host.load();
    var entry = (try host.start()).effective_frame;
    _ = try host.settled();
    for (0..2) |source| {
        const target = source + 1;
        const request = try host.session.requestSceneState(host.bank.?, f.graphState(target));
        const terminal = try host.wait(request);
        try t.expect(terminal == .executed);
        const onset = terminal.executed.effective_frame;
        try t.expectEqual(entry + ticks[source] * 25, onset);
        _ = try host.settled();
        try host.renderTo(onset + f.fade_frames + 512);
        try oracle.expectTransition(host.pcm[0 .. host.frames * 2], source, target, entry, onset, entry + (if (source == 0) @as(u64, 1024) else f.fade_frames), onset + f.fade_frames + 512);
        entry = onset;
    }
    try t.expect(host.peak_instances <= 8 and host.peak_windows <= 8);
    try stopUnload(host);
    try finish(host, &finished);
}

test "Cue bank preserves legacy low level admission and fixed V3 rejects before provider binding" {
    try f.beginBudget();
    defer f.endBudget();
    const cycle = [_]f.GraphEdge{ .{ .from = 0, .to = 1 }, .{ .from = 1, .to = 2 }, .{ .from = 2, .to = 3 }, .{ .from = 3, .to = 0 } };
    const spec: f.GraphSpec = .{ .counts = &.{ 4, 4, 4, 4 }, .edges = &cycle, .exit_ticks = &.{ 3001, 3840, 3840, 3840 } };
    const bytes = try f.buildGraph(spec);
    defer f.a.free(bytes);
    // V1/V2 low-level cycle admission historically permits coherent authored
    // exit times. This does not grant them the new V3 authoring profile.
    // Do not tighten these old runtime contracts to satisfy a new-profile test.
    for ([_]Host.GraphProfile{ .v1, .v2 }) |profile| {
        std.debug.print("Cue legacy admission profile={s}\n", .{@tagName(profile)});
        const legacy = try Host.createGraphBytes(try f.a.dupe(u8, bytes), spec, profile, null);
        var finished = false;
        defer if (!finished) legacy.cleanup();
        try legacy.load();
        try t.expectEqual(@as(usize, 1), legacy.actual.counts.binds);
        try t.expectEqual(@as(usize, 16), legacy.actual.counts.opened);
        try finish(legacy, &finished);
    }
    {
        std.debug.print("Cue fixed V3 rejection before provider\n", .{});
        const fixed = try Host.createGraphBytes(try f.a.dupe(u8, bytes), spec, .v3, null);
        var finished = false;
        defer if (!finished) fixed.cleanup();
        try failedLoad(fixed, bytes);
        try finish(fixed, &finished);
    }
    // The opt-in constructor still rejects out-of-bounds or inconsistent
    // compiled tick/frame pairs. All original provider guards remain active.
    const host = try Host.createGraphBytes(try f.a.dupe(u8, bytes), spec, .cue_v3, null);
    var finished = false;
    defer if (!finished) host.cleanup();
    for ([_]u64{ 2879, 4609, 3002 }) |bad_tick| {
        std.debug.print("Cue invalid timing tick={d}\n", .{bad_tick});
        var loaded = try bank.MusicBank.load(f.a, bytes);
        defer loaded.deinit();
        const cue = &@constCast(loaded.tables.cues)[1];
        cue.tick = bad_tick;
        if (bad_tick != 3002) cue.frame = bad_tick * 25;
        // Generic bank admission rejects an inconsistent musical tick/frame
        // before a runtime bank exists. Keep that stronger earlier boundary;
        // the coherent but profile-out-of-range banks below reach the runtime.
        if (bad_tick == 3002) {
            try t.expectError(error.InvalidTempo, bank.build(f.a, .{ .metadata = loaded.metadata, .tables = loaded.tables }));
            continue;
        }
        const invalid = try bank.build(f.a, .{ .metadata = loaded.metadata, .tables = loaded.tables });
        defer f.a.free(invalid);
        try failedLoad(host, invalid);
    }
    try finish(host, &finished);
}

fn waitOverlay(host: *Host, ticket: f.Session.OverlayTicket) !f.Session.OverlayLifetime {
    for (0..800) |_| {
        const value = try host.session.overlayLifetime(ticket);
        if (value.physical_drained) return value;
        try host.step();
    }
    return error.OverlayDidNotActuallyDrain;
}
fn acknowledgeOverlay(host: *Host, ticket: f.Session.OverlayTicket) !void {
    try host.session.acknowledgeOverlay(ticket);
    host.overlay_ticket = null;
    try t.expectError(error.InvalidHandle, host.session.overlayLifetime(ticket));
}

test "explicit resident overlay rejects eight-voice and zero-stinger contracts and legacy profile remains closed" {
    try f.beginBudget();
    defer f.endBudget();
    const spec: f.GraphSpec = .{ .counts = &.{ 4, 4 }, .edges = &pair };
    const host = try Host.createGraphV3(spec);
    var finished = false;
    defer if (!finished) host.cleanup();
    const samples = [_]f32{0.25};
    const input: f.Session.OverlayInput = .{ .event_id = f.h.event_id, .mono_48k_samples = &samples };
    var admission = try f.base.admissionFromBank(f.a, host.bytes);
    const ids = [_]u64{ f.graphTransition(0), f.graphTransition(1) };
    try t.expectError(error.VoiceBudgetExceeded, f.Session.createSceneStingerStreamCrossfadeV3(f.a, f.config, admission, input, &ids));
    var voice = admission.voice;
    voice.max_real_voices = 9;
    admission = try f.rt.virtual_voice.admitWithPlatform(admission.platform, voice);
    try t.expectError(error.VoiceBudgetExceeded, f.Session.createSceneStingerStreamCrossfadeV3(f.a, f.config, admission, input, &ids));
    voice.max_stingers = 1;
    voice.max_groups = 2;
    admission = try f.rt.virtual_voice.admitWithPlatform(admission.platform, voice);
    try t.expectError(error.VoiceBudgetExceeded, f.Session.createSceneStingerStreamCrossfadeV3(f.a, f.config, admission, input, &ids));
    voice.max_groups = 3;
    admission = try f.rt.virtual_voice.admitWithPlatform(admission.platform, voice);
    const invalid = [_]f32{std.math.nan(f32)};
    try t.expectError(error.InvalidArgument, f.Session.createSceneStingerStreamCrossfadeV3(f.a, f.config, admission, .{ .event_id = f.h.event_id, .mono_48k_samples = &invalid }, &ids));
    try host.load();
    _ = try host.start();
    _ = try host.settled();
    try t.expectError(error.UnsupportedCapability, host.session.triggerOverlay(host.bank.?, f.h.event_id, .next_beat));
    try finish(host, &finished);
}

test "resident scene overlay copies PCM and executes real immediate beat bar phases with natural terminal" {
    try f.beginBudget();
    defer f.endBudget();
    const spec: f.GraphSpec = .{ .counts = &.{ 4, 4 }, .edges = &pair };
    // Independent scene-only render is the PCM reference, not a fabricated mix.
    const baseline = try Host.createGraphV3(spec);
    var baseline_finished = false;
    defer if (!baseline_finished) baseline.cleanup();
    try baseline.load();
    const baseline_start = try baseline.start();
    try baseline.renderTo(baseline_start.effective_frame + 120_000);
    const reference = try f.a.dupe(f32, baseline.pcm[0 .. baseline.frames * 2]);
    defer f.a.free(reference);
    try finish(baseline, &baseline_finished);

    var samples: [1024]f32 = @splat(0.25);
    const host = try Host.createGraphOverlay(spec, .{ .event_id = f.h.event_id, .mono_48k_samples = &samples });
    @memset(&samples, 0); // Caller memory must not be retained by the runtime.
    var finished = false;
    defer if (!finished) host.cleanup();
    try host.load();
    const start = try host.start();
    try t.expectEqual(baseline_start.effective_frame, start.effective_frame);
    _ = try host.settled();
    for ([_]f.Session.OverlaySync{ .immediate, .next_beat, .next_bar }) |sync| {
        const ticket = try host.session.triggerOverlay(host.bank.?, f.h.event_id, sync);
        host.overlay_ticket = ticket;
        try t.expectEqualDeep(try host.session.bindingIdentity(), ticket.binding);
        try t.expect((try host.session.overlayLifetime(ticket)).start_phase == null);
        try t.expectError(error.RequestInProgress, host.session.triggerOverlay(host.bank.?, f.h.event_id, sync));
        try t.expectError(error.DrainPending, host.session.acknowledgeOverlay(ticket));
        var stale = ticket;
        stale.serial += 1;
        try t.expectError(error.InvalidHandle, host.session.stopOverlay(stale));
        const value = try waitOverlay(host, ticket);
        try t.expect(value.preparation_failure == null);
        const phase = value.start_phase.?;
        try t.expect(phase.outcome == .executed);
        try t.expectEqual(.natural, value.terminal.?.reason);
        try t.expectEqual(phase.effective_frame + 1024, value.terminal.?.boundary_frame);
        try t.expectEqual(@as(?u64, phase.effective_frame + 1023), value.terminal.?.last_sample_frame);
        try t.expect(phase.effective_frame > value.accepted.?.accepted_control_frame);
        if (sync != .immediate) try t.expectEqual(@as(u64, 0), (phase.effective_frame - start.effective_frame) % (if (sync == .next_beat) @as(u64, 24_000) else @as(u64, 96_000)));
        const at: usize = @intCast(phase.effective_frame * 2);
        // Unity mono overlay must actually alter both channels. The source was
        // zeroed after construction, so this also proves independent PCM custody.
        try t.expect(@abs(host.pcm[at] - reference[at]) > 0.05);
        try t.expect(@abs(host.pcm[at + 1] - reference[at + 1]) > 0.05);
        try acknowledgeOverlay(host, ticket);
    }
    try t.expect(host.peak_instances <= 9);
    try t.expectError(error.UnsupportedCapability, host.session.postEvent(f.h.event_id));
    try finish(host, &finished);
}

test "resident overlay cancellation unload and shutdown preserve terminal and drain ownership" {
    try f.beginBudget();
    defer f.endBudget();
    const samples: [48_000]f32 = @splat(0.125);
    const host = try Host.createGraphOverlay(.{ .counts = &.{ 4, 4 }, .edges = &pair }, .{ .event_id = f.h.event_id, .mono_48k_samples = &samples });
    var finished = false;
    defer if (!finished) host.cleanup();
    try host.load();
    _ = try host.start();
    _ = try host.settled();
    const queued = try host.session.triggerOverlay(host.bank.?, f.h.event_id, .next_bar);
    host.overlay_ticket = queued;
    try host.tick(); // Real prepared future schedule; no Render has executed it.
    try host.session.stopOverlay(queued);
    const cancelled = try waitOverlay(host, queued);
    try t.expect(cancelled.start_phase == null);
    try t.expect(cancelled.terminal == null);
    try t.expect(cancelled.preparation_failure != null);
    try acknowledgeOverlay(host, queued);
    const live = try host.session.triggerOverlay(host.bank.?, f.h.event_id, .immediate);
    host.overlay_ticket = live;
    for (0..32) |_| {
        if ((try host.session.overlayLifetime(live)).start_phase != null) break;
        try host.step();
    } else return error.OverlayNeverStarted;
    try t.expectError(error.DrainPending, host.session.unload(host.bank.?));
    try t.expect((try host.session.status()).binding.?.current != null);
    const stopped = try waitOverlay(host, live);
    try t.expect(stopped.terminal != null);
    try acknowledgeOverlay(host, live);
    try finish(host, &finished);

    // Unpublished trigger is also a genuine retained generation lease. Native
    // shutdown must cancel it, then permit copied-result acknowledgment/close.
    const pending = try Host.createGraphOverlay(.{ .counts = &.{ 4, 4 }, .edges = &pair }, .{ .event_id = f.h.event_id, .mono_48k_samples = &samples });
    var pending_finished = false;
    defer if (!pending_finished) pending.cleanup();
    try pending.load();
    _ = try pending.start();
    _ = try pending.settled();
    pending.overlay_ticket = try pending.session.triggerOverlay(pending.bank.?, f.h.event_id, .next_bar);
    try finish(pending, &pending_finished);
}

test "four plus four crossfade retains a ninth real resident stinger voice" {
    try f.beginBudget();
    defer f.endBudget();
    const samples: [48_000]f32 = @splat(0.125);
    const host = try Host.createGraphOverlay(.{ .counts = &.{ 4, 4 }, .edges = &pair }, .{ .event_id = f.h.event_id, .mono_48k_samples = &samples });
    var finished = false;
    defer if (!finished) host.cleanup();
    try host.load();
    const start = try host.start();
    _ = try host.settled();
    try host.renderTo(start.effective_frame + 80_000);
    const overlay = try host.session.triggerOverlay(host.bank.?, f.h.event_id, .immediate);
    host.overlay_ticket = overlay;
    const edge = try host.session.requestSceneState(host.bank.?, f.graphState(1));
    try t.expect((try host.wait(edge)) == .executed);
    _ = try host.settled();
    const value = try waitOverlay(host, overlay);
    try t.expect(value.preparation_failure == null);
    try t.expectEqual(.natural, value.terminal.?.reason);
    try t.expectEqual(@as(u32, 9), host.peak_instances);
    try t.expectEqual(@as(u32, 8), host.peak_windows);
    try acknowledgeOverlay(host, overlay);
    try finish(host, &finished);
}

test "main scene Stop does not publish completion before resident overlay physical drain" {
    try f.beginBudget();
    defer f.endBudget();
    const samples: [48_000]f32 = @splat(0.125);
    const host = try Host.createGraphOverlay(.{ .counts = &.{ 4, 4 }, .edges = &pair }, .{ .event_id = f.h.event_id, .mono_48k_samples = &samples });
    var finished = false;
    defer if (!finished) host.cleanup();
    try host.load();
    _ = try host.start();
    _ = try host.settled();
    const overlay = try host.session.triggerOverlay(host.bank.?, f.h.event_id, .immediate);
    host.overlay_ticket = overlay;
    for (0..32) |_| {
        if ((try host.session.overlayLifetime(overlay)).start_phase != null) break;
        try host.step();
    } else return error.OverlayNeverStarted;
    const stop = try host.session.stop(host.bank.?);
    try t.expect((try host.wait(stop)) == .executed);
    const result = try host.session.overlayLifetime(overlay);
    try t.expect(result.physical_drained);
    try t.expect(result.terminal != null);
    try t.expectEqual(.stopped, result.terminal.?.reason);
    try acknowledgeOverlay(host, overlay);
    try finish(host, &finished);
}

test "published future resident overlay cancels after Render admission with no PCM and no retained credit" {
    try f.beginBudget();
    defer f.endBudget();
    const spec: f.GraphSpec = .{ .counts = &.{ 4, 4 }, .edges = &pair };
    const baseline = try Host.createGraphV3(spec);
    var baseline_finished = false;
    defer if (!baseline_finished) baseline.cleanup();
    try baseline.load();
    const initial = try baseline.start();
    try baseline.renderTo(initial.effective_frame + 100_000);
    const reference = try f.a.dupe(f32, baseline.pcm[0 .. baseline.frames * 2]);
    defer f.a.free(reference);
    try finish(baseline, &baseline_finished);
    const samples: [48_000]f32 = @splat(0.5);
    const host = try Host.createGraphOverlay(spec, .{ .event_id = f.h.event_id, .mono_48k_samples = &samples });
    var finished = false;
    defer if (!finished) host.cleanup();
    try host.load();
    const start = try host.start();
    _ = try host.settled();
    try t.expectEqual(initial.effective_frame, start.effective_frame);
    const initial_status = try host.session.status();
    const before = initial_status.sample_references;
    try t.expectEqual(@as(u32, 0), initial_status.sample_snapshot_pins);
    const ticket = try host.session.triggerOverlay(host.bank.?, f.h.event_id, .next_bar);
    host.overlay_ticket = ticket;
    try host.tick(); // Full Control collect/accept/prepare/publish, not preparation-only.
    try t.expect((try host.session.status()).sample_references > before);
    try host.step(); // Render actually dequeues the published future block.
    const published = try host.session.overlayLifetime(ticket);
    try t.expect(published.accepted != null and published.start_phase == null and !published.physical_drained);
    try t.expect(published.preparation_failure == null);
    const admission = published.scheduler_admission orelse return error.MissingRenderAdmission;
    try t.expectEqual(.admitted, admission.disposition);
    try t.expect(admission.frame <= host.frames and admission.commit_horizon <= host.frames);
    try t.expect(published.scheduler_terminal == null and published.block_cancellation == null and published.cancellation_receipt == null);
    try t.expect(host.frames < start.effective_frame + 96_000);
    try host.session.stopOverlay(ticket);
    const cancelled = try waitOverlay(host, ticket);
    try t.expect(cancelled.start_phase == null and cancelled.terminal == null);
    try t.expectEqual(.cancelled, cancelled.preparation_failure orelse return error.MissingCancellationFailure);
    try t.expectEqual(.cancelled, cancelled.scheduler_terminal orelse return error.MissingSchedulerTerminal);
    const block_cancel = cancelled.block_cancellation orelse return error.MissingBlockCancellation;
    const cancel_receipt = cancelled.cancellation_receipt orelse return error.MissingCancellationReceipt;
    try t.expectEqual(.admitted, cancel_receipt.admission.disposition);
    try t.expectEqual(.cancel_effective, block_cancel.kind);
    try t.expectEqual(.cancelled, block_cancel.result);
    try t.expectEqual(.acquired, block_cancel.state_before);
    try t.expectEqual(.all_unexecuted, block_cancel.cancellation_scope);
    try t.expectEqual(@as(u32, 0), block_cancel.executed_prefix_count);
    try t.expectEqual(@as(u32, 1), block_cancel.cancelled_suffix_count);
    try t.expect(std.meta.eql(block_cancel, cancel_receipt.receipt));
    try t.expect(std.meta.eql(admission, cancelled.scheduler_admission.?));
    // Physical group/plan drain returns its own references. Old immutable
    // snapshots still own separate sample pins until real Control publication
    // rotates their slots; account for every remaining reference exactly.
    for (0..f.rt.snapshot_count + 1) |_| {
        const status = try host.session.status();
        try t.expect(status.overlay_physical_drained);
        try t.expectEqual(before + status.sample_snapshot_pins, status.sample_references);
        if (status.sample_references == before) {
            try t.expectEqual(@as(u32, 0), status.sample_snapshot_pins);
            break;
        }
        try host.tick(); // Real collection/publication, never manual pin release.
    } else return error.OverlaySnapshotReferencesDidNotDrain;
    try t.expectEqual(before, (try host.session.status()).sample_references);
    try acknowledgeOverlay(host, ticket);
    try host.renderTo(start.effective_frame + 100_000);
    try t.expectEqualSlices(f32, reference, host.pcm[0 .. host.frames * 2]);
    try finish(host, &finished);
}

test "overlay cancel and main Stop interleave once and natural unacknowledged result does not block Stop" {
    try f.beginBudget();
    defer f.endBudget();
    const samples: [1024]f32 = @splat(0.25);
    for ([_]bool{ false, true }) |natural| {
        const host = try Host.createGraphOverlay(.{ .counts = &.{ 4, 4 }, .edges = &pair }, .{ .event_id = f.h.event_id, .mono_48k_samples = &samples });
        var finished = false;
        defer if (!finished) host.cleanup();
        try host.load();
        _ = try host.start();
        _ = try host.settled();
        const ticket = try host.session.triggerOverlay(host.bank.?, f.h.event_id, if (natural) .immediate else .next_bar);
        host.overlay_ticket = ticket;
        if (natural) {
            const result = try waitOverlay(host, ticket);
            try t.expectEqual(.natural, result.terminal.?.reason);
            try t.expect((try host.session.status()).overlay_occupied);
            try t.expectError(error.RequestInProgress, host.session.triggerOverlay(host.bank.?, f.h.event_id, .immediate));
        } else {
            try host.tick();
            try host.step();
            try host.session.stopOverlay(ticket);
        }
        const stop = try host.session.stop(host.bank.?);
        try t.expect((try host.wait(stop)) == .executed);
        const result = try host.session.overlayLifetime(ticket);
        try t.expect(result.physical_drained);
        if (!natural) try t.expect(result.start_phase == null and result.preparation_failure != null);
        for (0..8) |_| try host.step();
        // pair() rejects a second terminal in the retained receipt ledger.
        try t.expect((try host.pair(stop)).? == .executed);
        var accepted: usize = 0;
        var terminals: usize = 0;
        for (host.receipts[0..host.receipt_count]) |receipt| if (std.meta.eql(receipt.ticket, stop)) {
            switch (receipt.event) {
                .accepted => accepted += 1,
                .terminal => terminals += 1,
            }
        };
        try t.expectEqual(@as(usize, 1), accepted);
        try t.expectEqual(@as(usize, 1), terminals);
        try acknowledgeOverlay(host, ticket);
        try t.expectError(error.InvalidHandle, host.session.acknowledgeOverlay(ticket));
        try finish(host, &finished);
    }
}

test "fixed sidechain reads real post-pan detector PCM with bypass and music bus gain" {
    try f.beginBudget();
    defer f.endBudget();
    const samples: [1024]f32 = @splat(0.5);
    for ([_]f.Session.FixedSidechainConfig{ .{ .sidechain_enabled = false }, .{}, .{ .music_gain_db = -6 } }) |config| {
        const host = try Host.createGraphSidechain(.{ .counts = &.{ 4, 4 }, .edges = &pair }, .{ .event_id = f.h.event_id, .mono_48k_samples = &samples }, config);
        var finished = false;
        defer if (!finished) host.cleanup();
        var oracle = try f.Oracle.init(host.bytes);
        defer oracle.deinit();
        try host.load();
        const installed = try host.session.fixedSidechainStatus();
        try t.expect(installed.installed and installed.install_phase != null);
        try t.expectEqual(.executed, installed.install_phase.?.outcome);
        try t.expectEqual(@as(usize, 1), installed.graphs);
        try t.expectEqual(@as(usize, 1), installed.routes);
        try t.expectEqual(@as(usize, 0), installed.batches);
        try t.expect(installed.reserved_bytes >= installed.bus_metadata_bytes + installed.graph_allocation_bytes);
        const entry = try host.start();
        try t.expect(entry.effective_frame > installed.install_phase.?.effective_frame);
        try host.renderTo(entry.effective_frame + 2048);
        _ = try host.settled();
        const ticket = try host.session.triggerOverlay(host.bank.?, f.h.event_id, .immediate);
        host.overlay_ticket = ticket;
        const lifetime = try waitOverlay(host, ticket);
        try t.expect(lifetime.preparation_failure == null);
        const onset = lifetime.start_phase.?.effective_frame;
        try t.expectEqual(onset + samples.len, lifetime.terminal.?.boundary_frame);
        try t.expectEqual(@as(?u64, onset + samples.len - 1), lifetime.terminal.?.last_sample_frame);
        try host.renderTo(onset + samples.len + 512);
        // Decode bank sources independently. The detector sees stereo Stinger
        // after the canonical mono matrix, not the original mono amplitude.
        const overlay = 0.5 * @sqrt(@as(f64, 0.5));
        const detector_db = 20 * @log10(overlay);
        const reduction = @min(@as(f64, 12), @max(@as(f64, 0), (detector_db + 18) * (1 - @as(f64, 1) / 4)));
        const bus_gain = std.math.pow(f64, 10, @as(f64, @floatFromInt(config.music_gain_db)) / 20);
        for (entry.effective_frame + 1024..onset + samples.len + 512) |frame| {
            const active = frame >= onset and frame < onset + samples.len;
            const compression = if (active and config.sidechain_enabled) std.math.pow(f64, 10, -reduction / 20) else 1;
            const raw = (try oracle.sum(0, (frame - entry.effective_frame) % oracle.frames)) * bus_gain * compression + (if (active) overlay else 0);
            const expected: f32 = @floatCast(std.math.clamp(raw, -1, 1));
            try t.expectApproxEqAbs(expected, host.pcm[frame * 2], 0.00006);
            try t.expectApproxEqAbs(expected, host.pcm[frame * 2 + 1], 0.00006);
        }
        try acknowledgeOverlay(host, ticket);
        const stop = try host.session.stop(host.bank.?);
        try t.expect((try host.wait(stop)) == .executed);
        try host.stopped();
        const idle = try host.session.fixedSidechainStatus();
        try t.expect(idle.installed and idle.graphs == 1 and idle.routes == 1 and idle.reserved_bytes == installed.reserved_bytes);
        try t.expectEqualDeep(installed.install_phase, idle.install_phase);
        _ = try host.start();
        _ = try host.settled();
        try t.expectEqualDeep(installed.install_phase, (try host.session.fixedSidechainStatus()).install_phase);
        try t.expectError(error.UnsupportedCapability, host.session.signalLost());
        try stopUnload(host);
        for (0..64) |_| {
            if ((try host.session.fixedSidechainStatus()).reserved_bytes == 0) break;
            try host.step();
        } else return error.SidechainNotActuallyReleased;
        const retired = try host.session.fixedSidechainStatus();
        try t.expect(!retired.installed and retired.graphs == 0 and retired.routes == 0);
        try t.expectEqual(.executed, retired.retire_phase.?.outcome);
        try t.expectEqual(.scheduled, retired.retirement.?.kind);
        try t.expectEqual(retired.retire_phase.?.effective_frame, retired.retirement.?.frame);
        try finish(host, &finished);
    }
}

test "fixed sidechain future cancellation retains idle route until real graph retirement" {
    try f.beginBudget();
    defer f.endBudget();
    const samples: [1024]f32 = @splat(0.5);
    const host = try Host.createGraphSidechain(.{ .counts = &.{ 4, 4 }, .edges = &pair }, .{ .event_id = f.h.event_id, .mono_48k_samples = &samples }, .{});
    var finished = false;
    defer if (!finished) host.cleanup();
    try host.load();
    const start = try host.start();
    _ = try host.settled();
    const ticket = try host.session.triggerOverlay(host.bank.?, f.h.event_id, .next_bar);
    host.overlay_ticket = ticket;
    try host.tick();
    try host.step();
    const admitted = try host.session.overlayLifetime(ticket);
    try t.expectEqual(.admitted, admitted.scheduler_admission.?.disposition);
    try t.expect(admitted.start_phase == null);
    try host.session.stopOverlay(ticket);
    const cancelled = try waitOverlay(host, ticket);
    try t.expectEqual(.cancelled, cancelled.preparation_failure.?);
    try t.expectEqual(.cancelled, cancelled.scheduler_terminal.?);
    const receipt = cancelled.cancellation_receipt.?;
    try t.expectEqual(.admitted, receipt.admission.disposition);
    try t.expectEqual(.cancel_effective, receipt.receipt.kind);
    try t.expectEqual(.all_unexecuted, receipt.receipt.cancellation_scope);
    try t.expectEqual(@as(u32, 0), receipt.receipt.executed_prefix_count);
    // Scheduler suffix counts phases, not the two commands inside the phase.
    try t.expectEqual(@as(u32, 1), receipt.receipt.cancelled_suffix_count);
    try t.expectEqualDeep(cancelled.block_cancellation.?, receipt.receipt);
    try acknowledgeOverlay(host, ticket);
    const idle = try host.session.fixedSidechainStatus();
    try t.expect(idle.installed and idle.routes == 1);
    var oracle = try f.Oracle.init(host.bytes);
    defer oracle.deinit();
    try host.renderTo(start.effective_frame + 4096);
    try oracle.expectStable(host.pcm[0 .. host.frames * 2], 0, start.effective_frame, start.effective_frame + 1024, start.effective_frame + 4096);
    // Shutdown is an independent actual Render retirement, not a fabricated
    // graph_retire command receipt. Keep the facade alive to inspect it.
    try host.session.beginShutdown();
    for (0..96) |_| {
        if ((try host.session.fixedSidechainStatus()).reserved_bytes == 0) break;
        try host.step();
    } else return error.SidechainShutdownNotActuallyReleased;
    const retired = try host.session.fixedSidechainStatus();
    try t.expect(retired.retire_phase == null);
    try t.expectEqual(.render_shutdown, retired.retirement.?.kind);
    try t.expect(retired.retirement.?.frame >= start.effective_frame);
    try t.expectEqual(@as(usize, 0), retired.graphs + retired.routes + retired.batches + retired.reserved_bytes);
    try finish(host, &finished);
}

test "fixed sidechain shutdown before install execution never publishes load ready" {
    try f.beginBudget();
    defer f.endBudget();
    const samples: [64]f32 = @splat(0.5);
    const host = try Host.createGraphSidechain(.{ .counts = &.{ 4, 4 }, .edges = &pair }, .{ .event_id = f.h.event_id, .mono_48k_samples = &samples }, .{});
    var finished = false;
    defer if (!finished) host.cleanup();
    const ticket = try host.session.loadDirectStreamCrossfade(host.bytes, host.provider.api());
    host.load_ticket = ticket;
    // Control and Worker may prepare/publish the real install, but Render has
    // not run once. The explicit profile must keep load pending throughout.
    for (0..64) |_| {
        _ = try host.worker.one();
        try t.expect((try host.session.pollLoad(ticket)) == .pending);
        try host.tick();
        const graph = try host.session.fixedSidechainStatus();
        if (graph.install_submitted) {
            try t.expect(graph.install_phase == null and !graph.installed);
            try t.expectEqual(@as(usize, 1), graph.graphs);
            try t.expectEqual(@as(usize, 1), graph.routes);
            break;
        }
    } else return error.InstallWasNeverPublished;
    try host.session.beginShutdown();
    for (0..96) |_| {
        if ((try host.session.fixedSidechainStatus()).reserved_bytes == 0) break;
        try host.step();
    } else return error.UnexecutedInstallRetainedCustody;
    const graph = try host.session.fixedSidechainStatus();
    try t.expect(graph.install_phase == null and graph.retire_phase == null and graph.retirement == null);
    try t.expect(!graph.installed and graph.graphs == 0 and graph.routes == 0);
    const result = try host.session.pollLoad(ticket);
    try t.expect(result == .failed);
    try host.session.acknowledgeLoad(ticket);
    host.load_ticket = null;
    for (host.pcm[0 .. host.frames * 2]) |sample| try t.expectEqual(@as(f32, 0), sample);
    try finish(host, &finished);
}

test "fixed sidechain compresses both real crossfade groups under the ninth overlay voice" {
    try f.beginBudget();
    defer f.endBudget();
    const samples: [48_000]f32 = @splat(0.5);
    const host = try Host.createGraphSidechain(.{ .counts = &.{ 4, 4 }, .edges = &pair }, .{ .event_id = f.h.event_id, .mono_48k_samples = &samples }, .{});
    var finished = false;
    defer if (!finished) host.cleanup();
    var oracle = try f.Oracle.init(host.bytes);
    defer oracle.deinit();
    try host.load();
    const entry = try host.start();
    _ = try host.settled();
    try host.renderTo(entry.effective_frame + 80_000);
    const overlay = try host.session.triggerOverlay(host.bank.?, f.h.event_id, .immediate);
    host.overlay_ticket = overlay;
    const edge = try host.session.requestSceneState(host.bank.?, f.graphState(1));
    const edge_result = try host.wait(edge);
    try t.expect(edge_result == .executed);
    const fade_start = edge_result.executed.effective_frame;
    try t.expectEqual(entry.effective_frame + f.exit_frame, fade_start);
    _ = try host.settled();
    const lifetime = try waitOverlay(host, overlay);
    try t.expect(lifetime.preparation_failure == null and lifetime.physical_drained);
    try t.expectEqual(.natural, lifetime.terminal.?.reason);
    const accepted_frame = lifetime.accepted.?.accepted_control_frame;
    const scheduler = f.rt.scheduler.default_profile;
    const overlay_start = accepted_frame + scheduler.min_plan_lead_frames + scheduler.late_race_budget_frames;
    try t.expectEqual(overlay_start, lifetime.start_phase.?.effective_frame);
    const overlay_end = overlay_start + samples.len;
    try t.expectEqual(overlay_end, lifetime.terminal.?.boundary_frame);
    try t.expectEqual(@as(?u64, overlay_end - 1), lifetime.terminal.?.last_sample_frame);
    try t.expect(overlay_start < fade_start and fade_start + f.fade_frames < overlay_end);
    try host.renderTo(overlay_end + 512);
    const panned_overlay = 0.5 * @sqrt(@as(f64, 0.5));
    const reduction_db = @min(@as(f64, 12), @max(@as(f64, 0), (20 * @log10(panned_overlay) + 18) * 0.75));
    const sidechain_gain = std.math.pow(f64, 10, -reduction_db / 20);
    var different_from_bypass: usize = 0;
    for (overlay_start - 256..overlay_end + 512) |frame| {
        // Source and target come from independent real decoders. The linear
        // fade is applied to their source-time PCM before shared Music DSP.
        const target_gain: f64 = if (frame < fade_start) 0 else @min(@as(f64, 1), @as(f64, @floatFromInt(frame - fade_start)) / @as(f64, @floatFromInt(f.fade_frames)));
        const source_gain = 1 - target_gain;
        var music: f64 = 0;
        if (source_gain > 0) music += source_gain * try oracle.sum(0, (frame - entry.effective_frame) % oracle.frames);
        if (target_gain > 0) music += target_gain * try oracle.sum(1, (frame - fade_start) % oracle.frames);
        const active = frame >= overlay_start and frame < overlay_end;
        const raw = music * (if (active) sidechain_gain else 1) + (if (active) panned_overlay else 0);
        const expected: f32 = @floatCast(std.math.clamp(raw, -1, 1));
        for (0..2) |channel| try t.expectApproxEqAbs(expected, host.pcm[frame * 2 + channel], 0.00006);
        if (frame >= fade_start and frame < fade_start + f.fade_frames) {
            const bypass: f32 = @floatCast(std.math.clamp(music + panned_overlay, -1, 1));
            if (@abs(bypass - expected) > 0.001) different_from_bypass += 1;
        }
    }
    try t.expect(different_from_bypass > 1000);
    try t.expectEqual(@as(u32, 9), host.peak_instances);
    try t.expectEqual(@as(u32, 8), host.peak_windows);
    try acknowledgeOverlay(host, overlay);
    const installed = try host.session.fixedSidechainStatus();
    try t.expect(installed.installed and installed.graphs == 1 and installed.routes == 1);
    try finish(host, &finished);
}

test "fixed sidechain owner returns its whole reservation after actual preparation OOM" {
    try f.beginBudget();
    defer f.endBudget();
    const samples: [64]f32 = @splat(0.5);
    for ([_]f.Session.FixedSidechainTests.Exhaust{ .before_graph, .before_route }) |point| {
        const host = try Host.createGraphSidechain(.{ .counts = &.{ 4, 4 }, .edges = &pair }, .{ .event_id = f.h.event_id, .mono_48k_samples = &samples }, .{});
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

test "explicit constant tempo V3 compiles and streams every admitted BPM without widening legacy timing" {
    try f.beginBudget();
    defer f.endBudget();
    for ([_]u32{ 120, 125, 128, 144, 150 }) |bpm| {
        const bar_frames: u64 = switch (bpm) {
            120 => 96000,
            125 => 92160,
            128 => 90000,
            144 => 80000,
            150 => 76800,
            else => unreachable,
        };
        const spec: f.GraphSpec = .{ .counts = &.{ 4, 4 }, .edges = &pair, .constant_bpm = bpm };
        const bytes = try f.buildGraph(spec);
        defer f.a.free(bytes);
        const host = try Host.createGraphBytes(try f.a.dupe(u8, bytes), spec, .constant_v3, null);
        var finished = false;
        defer if (!finished) host.cleanup();
        var oracle = try f.Oracle.initConstantTempo(bytes, bpm);
        defer oracle.deinit();
        try host.load();
        var entry = (try host.start()).effective_frame;
        _ = try host.settled();
        for ([_]usize{ 1, 0 }, 0..) |target, index| {
            const source: usize = if (index == 0) 0 else 1;
            const request = try host.session.requestSceneState(host.bank.?, f.graphState(target));
            const terminal = try host.wait(request);
            try t.expect(terminal == .executed);
            const onset = terminal.executed.effective_frame;
            try t.expectEqual(entry + bar_frames, onset);
            _ = try host.settled();
            try host.renderTo(onset + 6000 + 512);
            try oracle.expectTransition(host.pcm[0 .. host.frames * 2], source, target, entry, onset, entry + (if (index == 0) @as(u64, 1024) else 6000), onset + 6000 + 512);
            entry = onset;
        }
        try t.expectEqual(@as(u32, 8), host.peak_instances);
        try t.expectEqual(@as(u32, 8), host.peak_windows);
        try stopUnload(host);
        try finish(host, &finished);
        if (bpm != 120) for ([_]Host.GraphProfile{ .v3, .cue_v3 }) |legacy| {
            const old = try Host.createGraphBytes(try f.a.dupe(u8, bytes), spec, legacy, null);
            var closed = false;
            defer if (!closed) old.cleanup();
            try failedLoad(old, bytes);
            try finish(old, &closed);
        };
    }
}

test "constant tempo constructor rejects unsupported BPM and non-offline authoring even at 120 before allocation" {
    try f.beginBudget();
    defer f.endBudget();
    const bytes = try f.buildGraph(.{ .counts = &.{ 1, 1 }, .edges = &pair });
    defer f.a.free(bytes);
    const admission = try f.base.admissionFromBank(f.a, bytes);
    const silence = [_]f32{0};
    const sfx: f.Session.SfxInput = .{ .event_id = f.h.event_id, .mono_48k_samples = &silence };
    const ids = [_]u64{ f.graphTransition(0), f.graphTransition(1) };
    for ([_]u32{ 0, 119, 121, 126, 129, 145, 151, std.math.maxInt(u32) }) |bpm| {
        try t.expectError(error.UnsupportedCapability, f.Session.createSceneConstantTempoStreamCrossfadeV3(f.a, f.config, admission, sfx, &ids, bpm));
    }
    var live = f.config;
    live.kind = .authoring;
    for ([_]u32{ 120, 125, 128, 144, 150 }) |bpm| {
        try t.expectError(error.UnsupportedCapability, f.Session.createSceneConstantTempoStreamCrossfadeV3(f.a, live, admission, sfx, &ids, bpm));
    }
}

test "constant tempo bank and runtime reject mismatched provenance before provider custody" {
    try f.beginBudget();
    defer f.endBudget();
    const spec: f.GraphSpec = .{ .counts = &.{ 1, 1 }, .edges = &pair, .constant_bpm = 128 };
    const bytes = try f.buildGraph(spec);
    defer f.a.free(bytes);
    var wrong_selection = spec;
    wrong_selection.constant_bpm = 125;
    const wrong = try Host.createGraphBytes(try f.a.dupe(u8, bytes), wrong_selection, .constant_v3, null);
    var wrong_closed = false;
    defer if (!wrong_closed) wrong.cleanup();
    try failedLoad(wrong, bytes);
    try finish(wrong, &wrong_closed);
    const host = try Host.createGraphBytes(try f.a.dupe(u8, bytes), spec, .constant_v3, null);
    var finished = false;
    defer if (!finished) host.cleanup();
    for (0..3) |mutation| {
        var loaded = try bank.MusicBank.load(f.a, bytes);
        defer loaded.deinit();
        const report = &@constCast(loaded.tables.import_reports)[loaded.tables.sounds[0].import_report];
        switch (mutation) {
            0 => report.source_frames += 1,
            1 => report.source_sample_rate = 44100,
            2 => report.source_format = .pcm_f32le,
            else => unreachable,
        }
        if (mutation < 2) {
            // Source length/rate contradict the unchanged target/import mapping.
            // The structural bank validator rejects these before runtime input
            // exists; do not forge a serialized bank to bypass that boundary.
            try t.expectError(error.AudioReportMismatch, bank.build(f.a, .{ .metadata = loaded.metadata, .tables = loaded.tables }));
        } else {
            // Float PCM provenance is structurally valid, but this explicit
            // product profile requires original PCM16. Exercise real runtime
            // rejection before provider custody, as with the BPM case above.
            const invalid = try bank.build(f.a, .{ .metadata = loaded.metadata, .tables = loaded.tables });
            defer f.a.free(invalid);
            try failedLoad(host, invalid);
        }
    }
    try finish(host, &finished);
}

test "fixed 6/8 constructor keeps offline and explicit graph binding gates" {
    try f.beginBudget();
    defer f.endBudget();
    const bytes = try f.buildGraph(.{ .counts = &.{ 1, 1 }, .edges = &pair });
    defer f.a.free(bytes);
    const admission = try f.base.admissionFromBank(f.a, bytes);
    const silence = [_]f32{0};
    const sfx: f.Session.SfxInput = .{ .event_id = f.h.event_id, .mono_48k_samples = &silence };
    const ids = [_]u64{ f.graphTransition(0), f.graphTransition(1) };
    var live = f.config;
    live.kind = .authoring;
    try t.expectError(error.UnsupportedCapability, f.Session.createSceneFixedMeterStreamCrossfadeV1(f.a, live, admission, sfx, &ids));
    try t.expectError(error.UnsupportedCapability, f.Session.createSceneFixedMeterStreamCrossfadeV1(f.a, f.config, admission, sfx, &.{}));
    try t.expectError(error.UnsupportedCapability, f.Session.createSceneFixedMeterStreamCrossfadeV1(f.a, f.config, admission, sfx, &.{ ids[0], ids[0] }));
}

test "fixed 6/8 real Runtime plays 72000-frame bars with independent PCM and rejects old roles" {
    try f.beginBudget();
    defer f.endBudget();
    const spec: f.GraphSpec = .{ .counts = &.{ 4, 4 }, .edges = &pair, .fixed_meter_6_8 = true };
    const bytes = try f.buildGraph(spec);
    defer f.a.free(bytes);
    const host = try Host.createGraphBytes(try f.a.dupe(u8, bytes), spec, .fixed_meter_v1, null);
    var finished = false;
    defer if (!finished) host.cleanup();
    var oracle = try f.Oracle.initFixedMeter(bytes);
    defer oracle.deinit();
    try host.load();
    const entry = (try host.start()).effective_frame;
    _ = try host.settled();
    const request = try host.session.requestSceneState(host.bank.?, f.graphState(1));
    const terminal = try host.wait(request);
    try t.expect(terminal == .executed);
    const onset = terminal.executed.effective_frame;
    try t.expectEqual(entry + 72000, onset);
    _ = try host.settled();
    try host.renderTo(onset + 6000 + 512);
    try oracle.expectTransition(host.pcm[0 .. host.frames * 2], 0, 1, entry, onset, entry + 1024, onset + 6000 + 512);
    try stopUnload(host);
    try finish(host, &finished);
    for ([_]Host.GraphProfile{ .v3, .cue_v3, .constant_v3 }) |legacy| {
        var old_spec = spec;
        old_spec.constant_bpm = 120;
        const old = try Host.createGraphBytes(try f.a.dupe(u8, bytes), old_spec, legacy, null);
        var closed = false;
        defer if (!closed) old.cleanup();
        try failedLoad(old, bytes);
        try finish(old, &closed);
    }
}

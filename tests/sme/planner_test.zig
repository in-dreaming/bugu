const std = @import("std");
const planner = @import("sme-planner");
const music = @import("music");
const a = std.testing.allocator;
fn token(plan: u64, phase: u64) music.PhaseToken {
    return .{ .context = @enumFromInt(1), .transport_epoch = @enumFromInt(1), .plan_id = @enumFromInt(plan), .plan_epoch = @enumFromInt(1), .phase_id = @enumFromInt(phase), .asset_generation = @enumFromInt(1) };
}
test "eight-column planner score has no hidden ninth tie-break" {
    const Score = struct { sync_penalty: u64 = 0, readiness_penalty: u64 = 0, authored_rank: u64 = 0, audible_frame: u64 = 0, source_cue_id: u64 = 0, fill_route_id: u64 = 0, target_cue_id: u64 = 0, target_segment_id: u64 = 0 };
    inline for (planner.score_fields, 0..) |name, column| {
        var best: Score = .{};
        var worse: Score = .{};
        @field(worse, name) = 1;
        inline for (planner.score_fields[column + 1 ..]) |later| @field(best, later) = std.math.maxInt(u64);
        try std.testing.expect(planner.scoreLess(best, worse));
        try std.testing.expect(!planner.scoreLess(worse, best));
        try std.testing.expectEqual(@as(u8, column + 1), planner.scoreDifference(best, worse));
    }
    const same: Score = .{};
    try std.testing.expect(!planner.scoreLess(same, same));
    try std.testing.expectEqual(@as(u8, 0), planner.scoreDifference(same, same));
}
test "rolling streamed fill configuration is explicit and requires integrated ownership" {
    const Config = music.MusicRuntimeConfigV1;
    try std.testing.expectEqual(.full_span, (Config{}).streamed_fill_mode);
    try (Config{}).validate();
    try std.testing.expectError(error.InvalidMode, (Config{ .streamed_fill_mode = .rolling_high_watermark }).validate());
    try (Config{ .streamed_fill_mode = .rolling_high_watermark, .control_driver = .integrated }).validate();
    try std.testing.expectError(error.UnsupportedCapability, (Config{ .streamed_fill_mode = @enumFromInt(255), .control_driver = .integrated }).validate());
}
test "planner receipt ledger retains executed prefix after cancellation request" {
    var phases: planner.BoundedTransitionPhases = .{ .count = 3 };
    for (phases.items[0..3], 0..) |*phase, i| phase.* = .{ .token = token(1, i + 1), .kind = if (i == 2) .target_entry else .fill_entry, .segment = 100 + i, .cue = 200 + i, .execute_frame = 100 + i * 100, .end_frame = 200 + i * 100, .source_cursor = 0, .tempo_span = 0 };
    var cursor = try planner.PlanCursor.init(phases);
    try cursor.receipt(.{ .token = token(1, 1), .outcome = .executed, .effective_frame = 100 });
    try cursor.requestCancel(150);
    try std.testing.expectEqual(@as(u16, 1), cursor.executedCount());
    try std.testing.expect(!cursor.isTerminal());
    try cursor.receipt(.{ .token = token(1, 2), .outcome = .cancelled, .effective_frame = 150 });
    try cursor.receipt(.{ .token = token(1, 3), .outcome = .cancelled, .effective_frame = 150 });
    try std.testing.expect(cursor.isTerminal());
    try std.testing.expectEqual(@as(u16, 1), cursor.executedCount());
    try std.testing.expectError(error.InvalidState, cursor.receipt(.{ .token = token(1, 2), .outcome = .executed, .effective_frame = 200 }));
    try std.testing.expectError(error.InvalidState, cursor.receipt(.{ .token = token(2, 1), .outcome = .executed, .effective_frame = 100 }));
}
test "direct source-tail phases obey the selected build-time phase quota" {
    var tempo = try @import("sme-tempo").compile(a, .{ .header = .{ .key = .{ .id = 1 }, .ppq = 24 }, .regions = &.{.{ .start_tick = 0, .end_tick = 192 }} }, .{});
    defer tempo.deinit();
    var t = tempo.tables;
    t.segments = &.{ .{ .key = .{ .id = 10 }, .frames = 192000, .layers = .{ .first = 0, .count = 1 } }, .{ .key = .{ .id = 11 }, .frames = 192000, .layers = .{ .first = 1, .count = 1 } } };
    t.sounds = &.{.{ .key = .{ .id = 70 }, .frames = 192000 }};
    t.layers = &.{ .{ .key = .{ .id = 80 }, .segment = 0 }, .{ .key = .{ .id = 81 }, .segment = 1 } };
    t.cues = &.{ .{ .key = .{ .id = 20 }, .segment = 0, .kind = .exit, .tick = 24, .frame = 24000, .tail_frames = 100 }, .{ .key = .{ .id = 21 }, .segment = 1, .kind = .entry } };
    t.states = &.{ .{ .key = .{ .id = 30 } }, .{ .key = .{ .id = 31 } } };
    t.selectors = &.{.{ .key = .{ .id = 40 } }};
    t.transitions = &.{.{ .key = .{ .id = 50 }, .from = 0, .to = 1, .source_exit = 0, .target_entry = 1, .paths = .{ .count = 1 } }};
    t.transition_paths = &.{.{ .key = .{ .id = 60 }, .source_exit = 0, .target_entry = 1 }};
    try std.testing.expectError(error.ResourceLimitExceeded, bank.transition_validation.validate(a, t, .{ .max_planner_phases = 1 }, true));
    try bank.transition_validation.validate(a, t, .{ .max_planner_phases = 2 }, true);
    try std.testing.expectEqual(@as(u16, 2), try bank.transition_validation.phaseCount(t, t.transition_paths[0], .{}));
}

const bank = @import("sme-bank");
const s = bank.schema;
const director = @import("sme-director");
const selectors = @import("sme-selector");
const trace = @import("sme-trace").schema;
const fallback_tables: s.Tables = .{
    .states = &.{ .{ .key = .{ .id = 10 } }, .{ .key = .{ .id = 11 } } },
    .segments = &.{ .{ .key = .{ .id = 100 } }, .{ .key = .{ .id = 101 } }, .{ .key = .{ .id = 102 } }, .{ .key = .{ .id = 103 } } },
    .selectors = &.{.{ .key = .{ .id = 20 }, .kind = .sequence, .candidates = .{ .count = 2 }, .history_capacity = 2, .exhaustion = .reset }},
    .candidates = &.{ .{ .segment = 1, .weight = 1, .authored_order = 0 }, .{ .segment = 2, .weight = 1, .authored_order = 1 } },
    .transitions = &.{ .{ .key = .{ .id = 30 }, .from = 0, .to = 1, .fallback = .segment, .fallback_segment = 3 }, .{ .key = .{ .id = 31 }, .from = 1, .to = 0, .fallback = .segment, .fallback_segment = 3 } },
};
fn newDirector(t: s.Tables) !*director.Director {
    const d = try a.create(director.Director);
    errdefer a.destroy(d);
    try d.init(a, .{ .tables = t, .bank_build_id = 1, .seed = 17, .initial_state = 10, .initial_segment = 100, .context = 1 });
    return d;
}
fn desire(d: *director.Director, id: u64, to: u64, log: *selectors.Trace) !director.TransitionIntent {
    const input: trace.Input = .{ .position = .{ .accepted_control_frame = id, .control_tick = id, .input_order = 0 }, .payload = .{ .request = .{ .request_id = id, .producer = 1, .producer_order = id, .context = 1, .payload = .{ .set_state = .{ .state = to, .priority = 1 } } } } };
    try d.accept(&.{input}, 0, log);
    return (try d.resolve(id, 0, log)).?;
}
test "rule fallback replaces only current unbound intent and receipt commits actual segment" {
    const d = try newDirector(fallback_tables);
    defer a.destroy(d);
    var rows: [32]trace.ScheduleRecord = undefined;
    var log: selectors.Trace = .{ .records = &rows, .base = .{ .kind = .rule_candidate, .context = 1, .asset_generation = 1, .transport_epoch = 1 } };
    const original = try desire(d, 1, 11, &log);
    const replacement = try d.authorizeRuleFallback(original, &log);
    try std.testing.expectEqual(@as(u64, 103), replacement.resolved_segment);
    try std.testing.expectEqual(original.to, replacement.to);
    try std.testing.expectEqual(original.selector_epoch + 1, replacement.selector_epoch);
    try std.testing.expectEqual(director.IntentProvenance.rule_fallback, try d.intentProvenance(replacement));
    try std.testing.expectEqual(@as(u16, 0), d.selectors[0].history_len);
    try std.testing.expectEqual(@as(u64, 0), d.selectors[0].revision);
    try std.testing.expectError(error.InvalidState, d.bindTargetEntry(original, token(1, 1)));
    try std.testing.expectError(error.InvalidState, d.authorizeRuleFallback(original, &log));
    try std.testing.expectError(error.InvalidState, d.authorizeRuleFallback(replacement, &log));
    try d.bindTargetEntry(replacement, token(2, 1));
    try d.advance(2, 0);
    try d.targetEntryReceipt(.{ .token = token(2, 1), .outcome = .executed, .effective_frame = 2 }, 0);
    try std.testing.expectEqual(@as(u32, 1), d.committed_state);
    try std.testing.expectEqual(@as(u32, 3), d.committed_segment);
    try std.testing.expectEqual(@as(u16, 1), d.selectors[0].history_len);
    try std.testing.expectEqual(@as(u64, 103), d.selectors[0].history[0]);
    try std.testing.expectEqual(@as(u64, 1), d.selectors[0].revision);
    try std.testing.expectEqual(@as(u32, 0), d.selectors[0].sequence_cursor);
    var saw = false;
    for (rows[0..log.count]) |row| {
        try row.validate();
        saw = saw or row.reason == .rule_fallback;
    }
    try std.testing.expect(saw);
}
test "rule fallback cancellation and bound replacement rejection are atomic" {
    const d = try newDirector(fallback_tables);
    defer a.destroy(d);
    var log = selectors.Trace.disabled(.{ .kind = .rule_candidate, .context = 1, .asset_generation = 1, .transport_epoch = 1 });
    const original = try desire(d, 1, 11, &log);
    try d.bindTargetEntry(original, token(1, 1));
    const epoch = d.selectors[0].epoch;
    try std.testing.expectError(error.InvalidState, d.authorizeRuleFallback(original, &log));
    try std.testing.expectEqual(epoch, d.selectors[0].epoch);
    try d.targetEntryReceipt(.{ .token = token(1, 1), .outcome = .cancelled, .effective_frame = 1 }, 0);
    const next = (try d.resolve(1, 0, &log)).?;
    const fallback = try d.authorizeRuleFallback(next, &log);
    try d.bindTargetEntry(fallback, token(2, 1));
    try d.targetEntryReceipt(.{ .token = token(2, 1), .outcome = .cancelled, .effective_frame = 1 }, 0);
    try std.testing.expectEqual(@as(u64, 0), d.selectors[0].revision);
    try std.testing.expectEqual(@as(u32, 0), d.committed_state);
}
test "snapshot V1 remains usable before fallback V2 resumes provenance and rejects owner rollback" {
    const d = try newDirector(fallback_tables);
    defer a.destroy(d);
    const other = try newDirector(fallback_tables);
    defer a.destroy(other);
    const v1 = try a.create(director.DirectorSelectorSnapshotV1);
    defer a.destroy(v1);
    const v2 = try a.create(director.DirectorSelectorSnapshotV2);
    defer a.destroy(v2);
    var log = selectors.Trace.disabled(.{ .kind = .rule_candidate, .context = 1, .asset_generation = 1, .transport_epoch = 1 });
    const original = try desire(d, 1, 11, &log);
    try d.capture(v1);
    try other.restore(a, v1);
    const fallback = try d.authorizeRuleFallback(original, &log);
    try std.testing.expectError(error.UnsupportedCapability, d.capture(v1));
    try std.testing.expectError(error.UnsupportedCapability, d.restore(a, v1));
    try d.captureV2(v2);
    try other.restoreV2(a, v2);
    try std.testing.expectEqual(director.IntentProvenance.rule_fallback, try other.intentProvenance(fallback));
    try other.bindTargetEntry(fallback, token(1, 1));
    try other.advance(2, 0);
    try other.targetEntryReceipt(.{ .token = token(1, 1), .outcome = .executed, .effective_frame = 2 }, 0);
    try std.testing.expectError(error.InvalidState, other.restoreV2(a, v2));
    try other.captureV2(v2);
    const fresh = try newDirector(fallback_tables);
    defer a.destroy(fresh);
    try fresh.restoreV2(a, v2);
    try std.testing.expectEqual(@as(u32, 3), fresh.committed_segment);
    try std.testing.expectEqual(@as(u64, 103), fresh.selectors[0].history[0]);
}
test "all selector kinds commit rule fallback without advancing cursor or resetting history" {
    inline for (std.meta.fields(s.SelectorKind)) |field| {
        var definition = fallback_tables.selectors[0];
        definition.kind = @enumFromInt(field.value);
        if (definition.kind == .fixed) definition.candidates.count = 1;
        if (definition.kind == .history or definition.kind == .no_repeat) definition.no_repeat_window = 1;
        var t = fallback_tables;
        t.selectors = (&definition)[0..1];
        const d = try newDirector(t);
        defer a.destroy(d);
        var log = selectors.Trace.disabled(.{ .kind = .rule_candidate, .context = 1, .asset_generation = 1, .transport_epoch = 1 });
        const original = try desire(d, 1, 11, &log);
        try d.bindTargetEntry(original, token(1, 1));
        try d.targetEntryReceipt(.{ .token = token(1, 1), .outcome = .executed, .effective_frame = 1 }, 0);
        const prior = d.selectors[0];
        const next = try desire(d, 2, 10, &log);
        const fallback = try d.authorizeRuleFallback(next, &log);
        try std.testing.expectEqual(prior.revision, d.selectors[0].revision);
        try d.bindTargetEntry(fallback, token(2, 1));
        try d.targetEntryReceipt(.{ .token = token(2, 1), .outcome = .executed, .effective_frame = 2 }, 0);
        try std.testing.expectEqual(prior.sequence_cursor, d.selectors[0].sequence_cursor);
        try std.testing.expectEqual(prior.revision + 1, d.selectors[0].revision);
        if (definition.kind == .shuffle) {
            try std.testing.expectEqual(prior.history_len, d.selectors[0].history_len);
            try std.testing.expectEqualSlices(u64, prior.history[0..prior.history_len], d.selectors[0].history[0..d.selectors[0].history_len]);
        } else try std.testing.expectEqual(@as(u64, 103), d.selectors[0].history[d.selectors[0].history_len - 1]);
    }
}

const tempo_compiler = @import("sme-tempo");
const clock = @import("sme-clock");
const streaming = @import("sme-streaming");
const media_fixture = @import("sme-planner-media-fixture");
const Graph = struct {
    tempo: tempo_compiler.Compiled,
    media: s.Tables,
    segments: [4]s.Segment = undefined,
    layers: [4]s.Layer = undefined,
    cues: [7]s.Cue = undefined,
    rules: [1]s.Transition = undefined,
    paths: [1]s.TransitionPath = undefined,
    fills: [1]s.Fill = undefined,
    steps: [2]s.FillStep = undefined,
    pub fn create(media: s.Tables, fill_count: u32) !*Graph {
        const g = try a.create(Graph);
        errdefer a.destroy(g);
        g.* = .{ .tempo = try tempo_compiler.compile(a, .{ .header = .{ .key = .{ .id = 90 }, .ppq = 9600, .loop_present = 1, .loop_start_tick = 0, .loop_end_tick = 268800 }, .regions = &.{.{ .start_tick = 0, .end_tick = media_fixture.ticks_120_bpm_ppq_9600 }} }, .{}), .media = media };
        for (&g.segments, 0..) |*segment, i| segment.* = .{ .key = .{ .id = 100 + i }, .frames = media_fixture.frames, .layers = .{ .first = @intCast(i), .count = 1 }, .storage = .streaming };
        for (&g.layers, 0..) |*layer, i| layer.* = .{ .key = .{ .id = 110 + i }, .segment = @intCast(i), .sound = 0 };
        g.cues = .{
            .{ .key = .{ .id = 200 }, .segment = 0, .kind = .exit, .tick = 38400, .frame = 96000 },
            .{ .key = .{ .id = 201 }, .segment = 1, .kind = .entry },
            .{ .key = .{ .id = 202 }, .segment = 1, .kind = .exit, .tick = 800, .frame = 2000 },
            .{ .key = .{ .id = 203 }, .segment = 2, .kind = .entry },
            .{ .key = .{ .id = 204 }, .segment = 2, .kind = .exit, .tick = 1200, .frame = 3000 },
            .{ .key = .{ .id = 205 }, .segment = 3, .kind = .entry },
            .{ .key = .{ .id = 206 }, .segment = 0, .kind = .exit, .tick = 268800, .frame = 672000 },
        };
        g.rules = .{.{ .key = .{ .id = 30 }, .from = 0, .to = 1, .source_exit = 0, .target_entry = 5, .fill = if (fill_count == 0) s.none else 0, .sync = .next_cue, .fallback = .next_boundary, .paths = .{ .count = 1 } }};
        g.paths = .{.{ .key = .{ .id = 300 }, .source_exit = 0, .target_entry = 5, .fill = if (fill_count == 0) s.none else 0 }};
        g.fills = .{.{ .key = .{ .id = 400 }, .source_exit = 0, .target_entry = 5, .steps = .{ .count = fill_count } }};
        g.steps = .{ .{ .segment = 1, .entry = 1, .exit = 2 }, .{ .segment = 2, .entry = 3, .exit = 4 } };
        return g;
    }
    pub fn destroy(self: *Graph) void {
        self.tempo.deinit();
        a.destroy(self);
    }
    pub fn tables(self: *Graph) s.Tables {
        var t = self.tempo.tables;
        t.sounds = self.media.sounds;
        t.codecs = self.media.codecs;
        t.chunks = self.media.chunks;
        t.seeks = self.media.seeks;
        t.blob = self.media.blob;
        t.segments = &self.segments;
        t.layers = &self.layers;
        t.cues = &self.cues;
        t.transitions = &self.rules;
        t.transition_paths = &self.paths;
        t.fills = &self.fills;
        t.fill_steps = &self.steps;
        t.states = fallback_tables.states;
        t.selectors = &.{.{ .key = .{ .id = 20 }, .candidates = .{ .count = 1 }, .history_capacity = 1 }};
        t.candidates = &.{.{ .segment = 3 }};
        return t;
    }
};
test "real long Opus Service windows drive zero one and two fill absolute plans" {
    const service = try streaming.Service.create(a, media_fixture.profile());
    defer service.destroy() catch unreachable;
    const media = try media_fixture.LongMedia.create(a, service);
    defer media.destroy() catch unreachable;
    var handles: [3]streaming.Handle = undefined;
    var positions: media_fixture.Positions = .{ .frame = 1 };
    for (&handles, 0..) |*handle, i| {
        handle.* = try media.open(service, .{ .generation = 1, .transport_epoch = 1, .group = 10 + i, .layer = 20 + i });
        _ = try media_fixture.fillUnattached(service, handle.*, &positions);
    }
    defer media_fixture.closeUnattached(service, &handles, &positions) catch unreachable;
    const observations = try a.create(planner.ReadinessSnapshot);
    defer a.destroy(observations);
    const bindings = [_]planner.StreamBinding{
        .{ .sound = media.sound().key.id, .layer = 111, .segment = 101, .cue = 201, .source_cursor = 0, .handle = handles[0] },
        .{ .sound = media.sound().key.id, .layer = 112, .segment = 102, .cue = 203, .source_cursor = 0, .handle = handles[1] },
        .{ .sound = media.sound().key.id, .layer = 113, .segment = 103, .cue = 205, .source_cursor = 0, .handle = handles[2] },
    };
    const observed_position = positions.next();

    for (0..3) |fill_count| {
        const g = try Graph.create(media.tables(), @intCast(fill_count));
        defer g.destroy();
        const t = g.tables();
        const d = try newDirector(t);
        defer a.destroy(d);
        var decisions = selectors.Trace.disabled(.{ .kind = .rule_candidate, .context = 1, .asset_generation = 1, .transport_epoch = 1 });
        const intent = try desire(d, 1, 11, &decisions);
        try observations.collect(service, &bindings, observed_position, 1, intent.request_epoch);
        const solver = try a.create(planner.Planner);
        defer a.destroy(solver);
        try solver.init(a, t, .{}, 1, 1);
        defer solver.deinit();
        const plan = try a.create(planner.TransitionPlan);
        defer a.destroy(plan);
        var rows: [4]trace.ScheduleEntry = undefined;
        var log: planner.PlannerTrace = .{ .records = &rows };
        const q: planner.Query = .{ .intent = intent, .source_segment = 100, .source_clock = clock.Clock.init(try g.tempo.map(), 0), .request_position = .{ .accepted_control_frame = 1, .control_tick = 1, .input_order = 0 }, .position = observed_position, .frontier = .{ .earliest_submit_frame = 2 }, .context = 1, .asset_generation = 1, .transport_epoch = 1, .plan_id = 1, .plan_epoch = 1, .readiness = observations };
        try solver.plan(q, plan, &log);
        try solver.verifyPcm(q, plan);
        try std.testing.expectEqual(@as(u64, 96000), plan.execute_frame);
        try std.testing.expectEqual(@as(u64, 96000 + (if (fill_count >= 1) @as(u64, 2000) else 0) + (if (fill_count == 2) @as(u64, 3000) else 0)), plan.target_start_frame);
        try std.testing.expectEqual(@as(u16, @intCast(fill_count + 1)), plan.phases.count);
        try std.testing.expectEqual(@as(u16, @intCast(fill_count + 1)), plan.readiness_count);
        try std.testing.expect(!plan.requires_pcm_recheck);
        try std.testing.expect(plan.required_chunks.count > 0);
        try std.testing.expectEqual(@as(usize, 1), log.count);
        try rows[0].planner_candidate.validate();
        for (plan.phases.slice(), 0..) |phase, i| {
            try std.testing.expectEqual(@as(u64, i + 1), phase.token.phase_id.value());
            try std.testing.expectEqual(if (i == fill_count) planner.PhaseKind.target_entry else planner.PhaseKind.fill_entry, phase.kind);
        }
        try std.testing.expectEqual(@as(u64, 0), d.selectors[0].revision);
        try d.bindTargetEntry(intent, try plan.targetToken());
        try d.advance(plan.target_start_frame, 0);
        try d.targetEntryReceipt(.{ .token = try plan.targetToken(), .outcome = .executed, .effective_frame = plan.target_start_frame }, 0);
        try std.testing.expectEqual(@as(u32, 3), d.committed_segment);
    }
    try exerciseRollingAdmission(media, service, &positions, handles[2]);
    try exerciseAuthoredScores(media, service, &positions, handles);
    try exerciseLedger(media, service, &positions, handles[2]);
    try exerciseSyncModes(media, service, &positions, handles[2]);
    try exerciseDenseIndices(media, service, &positions, handles[2]);
    try exerciseTempoMeterHandoffs(media, service, &positions, handles);
    try exerciseExactQueryTie(media, service, &positions, handles[2]);
}

/// Reuse the same authentic long Opus asset and genuine Worker/Control facts.
/// This tests only the new admission/proof contract, not another media loader.
fn exerciseRollingAdmission(media: *media_fixture.LongMedia, service: *streaming.Service, positions: *media_fixture.Positions, target: streaming.Handle) !void {
    const fill_frames: u64 = 28_800;
    const fill = try media.open(service, .{ .generation = 1, .transport_epoch = 1, .group = 70, .layer = 111 });
    defer media_fixture.closeUnattached(service, &.{fill}, positions) catch unreachable;
    const g = try Graph.create(media.tables(), 1);
    defer g.destroy();
    g.paths[0].handoff = .hard_cut;
    g.cues[2].frame = fill_frames;
    g.cues[2].tick = fill_frames * 2 / 5;
    const tables = g.tables();
    const d = try newDirector(tables);
    defer a.destroy(d);
    var decisions = selectors.Trace.disabled(.{ .kind = .rule_candidate, .context = 1, .asset_generation = 1, .transport_epoch = 1 });
    const intent = try desire(d, 1, 11, &decisions);
    const snapshot = try a.create(planner.ReadinessSnapshot);
    defer a.destroy(snapshot);
    const bindings = [_]planner.StreamBinding{
        .{ .sound = media.sound().key.id, .layer = 111, .segment = 101, .cue = 201, .source_cursor = 0, .handle = fill },
        .{ .sound = media.sound().key.id, .layer = 113, .segment = 103, .cue = 205, .source_cursor = 0, .handle = target },
    };
    const solver = try a.create(planner.Planner);
    defer a.destroy(solver);
    try solver.init(a, tables, .{ .planner_minimum_window_frames = 256 }, 1, 1);
    defer solver.deinit();
    const plan = try a.create(planner.TransitionPlan);
    defer a.destroy(plan);
    const modified = try a.create(planner.TransitionPlan);
    defer a.destroy(modified);
    var log = planner.PlannerTrace.disabled();
    try snapshot.collect(service, &bindings, positions.next(), 1, intent.request_epoch);
    var q: planner.Query = .{ .intent = intent, .source_segment = 100, .source_clock = clock.Clock.init(try g.tempo.map(), 0), .request_position = .{ .accepted_control_frame = 1, .control_tick = 1, .input_order = 0 }, .position = snapshot.observations[0].position, .frontier = .{ .earliest_submit_frame = 2 }, .context = 1, .asset_generation = 1, .transport_epoch = 1, .plan_id = 1, .plan_epoch = 1, .readiness = snapshot };
    try std.testing.expectError(error.TargetNotResident, solver.plan(q, plan, &log));
    q.fill_pcm_mode = .rolling_high_watermark;
    try std.testing.expectError(error.TargetNotResident, solver.plan(q, plan, &log));

    // A real critical/target-playable prefix is deliberately insufficient for
    // long-fill entry, regardless of its measured readiness/ETA projection.
    const job = (try service.request(fill)).?;
    try std.testing.expectEqual(job, (try service.workerOne()).?);
    const accepted = (try service.acceptCompleted(positions.next())).?;
    try std.testing.expectEqual(.ready, accepted.input.payload.worker.state);
    try snapshot.collect(service, &bindings, positions.next(), 1, intent.request_epoch);
    q.position = snapshot.observations[0].position;
    try std.testing.expect(snapshot.observations[0].payload.readiness_snapshot.expected.ready);
    try std.testing.expect(snapshot.observations[0].payload.readiness_snapshot.facts.available_frames < service.profile.high_frames);
    try std.testing.expectError(error.TargetNotResident, solver.plan(q, plan, &log));
    try std.testing.expectEqual(@as(u64, 0), solver.last_plan_id);

    _ = try media_fixture.fillUnattached(service, fill, positions);
    try snapshot.collect(service, &bindings, positions.next(), 1, intent.request_epoch);
    q.position = snapshot.observations[0].position;
    try std.testing.expectEqual(@as(u64, service.profile.high_frames), snapshot.observations[0].payload.readiness_snapshot.facts.available_frames);
    q.fill_pcm_mode = .full_span;
    try std.testing.expectError(error.TargetNotResident, solver.plan(q, plan, &log));
    q.fill_pcm_mode = .rolling_high_watermark;
    try solver.plan(q, plan, &log);
    try solver.verifyPcm(q, plan);
    try std.testing.expectEqual(.rolling_high_watermark, plan.fill_pcm_mode);
    try std.testing.expect(!plan.requires_pcm_recheck);
    try std.testing.expectEqual(plan.execute_frame + fill_frames, plan.target_start_frame);
    try std.testing.expectEqual(@as(u64, service.profile.high_frames), plan.readiness[0].required_pcm_frames);
    try std.testing.expectEqual(@as(u64, 256), plan.readiness[1].required_pcm_frames);
    var covered: u64 = 0;
    for (plan.required_chunks.slice()) |chunk| if (chunk.phase_mask & 1 != 0) {
        try std.testing.expect(chunk.first_frame <= covered);
        covered = @max(covered, chunk.end_frame);
    };
    try std.testing.expect(covered >= fill_frames);
    try std.testing.expectEqual(@as(u64, 0), d.selectors[0].revision);

    var wrong_mode = q;
    wrong_mode.fill_pcm_mode = .full_span;
    try std.testing.expectError(error.InvalidState, solver.verifyPcm(wrong_mode, plan));
    inline for (0..3) |variant| {
        modified.* = plan.*;
        switch (variant) {
            0 => modified.fill_pcm_mode = .full_span,
            1 => modified.readiness[0].required_pcm_frames -= 1,
            2 => modified.readiness[0].required_pcm_frames += 1,
            else => unreachable,
        }
        try std.testing.expectError(error.InvalidState, solver.verifyPcm(q, modified));
    }
    // A failed verification never damages the issued plan or creates a new ID.
    try solver.verifyPcm(q, plan);
    try std.testing.expectEqual(@as(u64, 1), solver.last_plan_id);
}

const audio = @import("bugu_audio");
const runtime = audio.runtime;
const channels = @import("sme-channels");
const scheduler = @import("sme-scheduler");
fn tick(control: *runtime.ControlRuntime) !void {
    _ = try control.controlTick(runtime.max_control_drain);
}
fn runTo(renderer: *runtime.RuntimeRenderer, frame: u64) void {
    var pcm: [256 * 6]f32 = undefined;
    while (renderer.renderFrame() < frame) {
        const count: u32 = @intCast(@min(256, frame - renderer.renderFrame()));
        renderer.render(pcm[0 .. count * 6], count, 6);
    }
}
fn command(phase: planner.Phase, id: u64, order: u32, payload: runtime.ScheduledPayload) runtime.ScheduledCommand {
    return .{ .identity = .{ .command_id = id, .token = phase.token, .phase_order = order, .execute_frame = phase.execute_frame, .group_id = phase.token.phase_id.value() }, .payload = payload };
}
fn realGroup(control: *runtime.ControlRuntime, service: *streaming.Service, handle: streaming.Handle, segment: u64, owner: *runtime.SampleOwner, loop_end: u64) !runtime.GroupHandle {
    return control.prepareMusicGroup(.{ .segment = segment, .generation = 1, .layout = channels.surround_5_1, .layers = &.{.{ .owner = owner, .layout = channels.surround_5_1, .generation = 1, .stream = try service.renderSource(handle) }}, .loop = .{ .start = 0, .end = loop_end } }, channels.surround_5_1, 48000);
}
test "actual scheduler gates retain first fill cursor cancel suffix and execute a fresh continuation" {
    const producer_service = try streaming.Service.create(a, media_fixture.profile());
    defer producer_service.destroy() catch unreachable;
    const media = try media_fixture.LongMedia.create(a, producer_service);
    defer media.destroy() catch unreachable;
    for (0..28) |scenario| {
        const service = try streaming.Service.create(a, media_fixture.profile());
        defer service.destroy() catch unreachable;
        const overlap = scenario == 1;
        const rule_fallback = scenario == 26;
        const short_loop = scenario == 27;
        const complete = (scenario >= 2 and scenario < 5) or rule_fallback or short_loop;
        const fill_count: u32 = if (scenario == 2 or rule_fallback or short_loop) 0 else if (scenario == 3 or overlap) 1 else 2;
        const control = try runtime.ControlRuntime.create(a);
        defer a.destroy(control);
        const input_ring = try a.create(runtime.StreamingInputRing);
        defer a.destroy(input_ring);
        input_ring.* = .{};
        try control.attachStreaming(service, input_ring);
        var handles: [4]streaming.Handle = undefined;
        var owners: [4]runtime.SampleOwner = undefined;
        var groups: [4]runtime.GroupHandle = undefined;
        for (&handles, &owners, &groups, 0..) |*handle, *owner, *group, i| {
            handle.* = try media.open(service, .{ .generation = 1, .transport_epoch = 1, .group = 1000 + i, .layer = 110 + i, .loop = .{ .start = 0, .end = if (short_loop) 360 else 672000 } });
            owner.* = runtime.SampleOwner.initStreamToken();
            group.* = try realGroup(control, service, handle.*, 100 + i, owner, if (short_loop) 360 else 672000);
            while (try service.request(handle.*) != null) {
                _ = (try service.workerOne()).?;
                try tick(control);
            }
        }
        const bootstrap: runtime.ScheduledCommand = .{ .identity = .{ .command_id = 1, .token = token(1, 1), .phase_order = 0, .execute_frame = 0, .group_id = 1 }, .payload = .{ .group_start = .{ .group = groups[0] } } };
        const start_block = try control.prepareSchedule(0, 2, &.{bootstrap});
        try control.submitSchedule(start_block);
        try tick(control);
        const renderer = try a.create(runtime.RuntimeRenderer);
        defer a.destroy(renderer);
        renderer.* = try runtime.RuntimeRenderer.initWithLayout(control, 48000, channels.surround_5_1);
        runTo(renderer, 2);
        try std.testing.expectEqual(@as(u64, 2), renderer.musicGroup(groups[0]).?.cursor);
        try control.releaseSchedule(start_block);
        try tick(control);
        const g = try Graph.create(media.tables(), fill_count);
        defer g.destroy();
        for (&g.segments) |*segment| segment.loop_end = 672000;
        g.cues[0].tick = 80;
        g.cues[0].frame = 200;
        if (short_loop) {
            const compiled = try tempo_compiler.compile(a, .{ .header = .{ .key = .{ .id = 90 }, .ppq = 9600, .loop_present = 1, .loop_end_tick = 1200 }, .regions = &.{.{ .end_tick = 2336000, .start_milli_bpm = 1000000, .end_milli_bpm = 1000000 }}, .meters = &.{.{ .numerator = 1, .denominator = 32, .beat_groups = &.{1} }} }, .{});
            g.tempo.deinit();
            g.tempo = compiled;
            g.cues[0].tick = 1200;
            g.cues[6].tick = 1200;
            const short_map = try g.tempo.map();
            for (&g.cues) |*cue| cue.frame = try short_map.frameAtTick(cue.tick);
            for (&g.segments) |*segment| segment.loop_end = 360;
        }
        if (overlap) {
            g.cues[0].tail_frames = 1000;
            g.cues[2].tail_frames = 100;
            g.rules[0].overlap_frames = 500;
            g.steps[0].overlap_frames = 50;
            g.paths[0].handoff = .tail_overlap;
        }
        if (rule_fallback) {
            g.rules[0].fallback = .segment;
            g.rules[0].fallback_segment = 3;
        }
        var t = g.tables();
        if (rule_fallback) t.candidates = &.{.{ .segment = 1 }};
        const paths = [_]s.TransitionPath{ g.paths[0], .{ .key = .{ .id = 301 }, .source_exit = 2, .target_entry = 5 } };
        g.rules[0].paths.count = if (overlap) 1 else 2;
        t.transition_paths = if (overlap) &g.paths else &paths;
        const d = try newDirector(t);
        defer a.destroy(d);
        var decision_log = selectors.Trace.disabled(.{ .kind = .rule_candidate, .context = 1, .asset_generation = 1, .transport_epoch = 1 });
        var intent = try desire(d, 1, 11, &decision_log);
        const solver = try a.create(planner.Planner);
        defer a.destroy(solver);
        if (short_loop) {
            try std.testing.expectError(error.InvalidMusicGraph, solver.init(a, t, .{}, 1, 1));
            // Admission-only resident specimen: this check supplies no readiness
            // and performs no resident playback or media-admission claim.
            var resident_sound = t.sounds[0];
            resident_sound.storage = .resident;
            var resident_tables = t;
            resident_tables.sounds = (&resident_sound)[0..1];
            try bank.transition_validation.validate(a, resident_tables, .{}, true);
            g.segments[3].loop_end = 720;
            try std.testing.expectError(error.InvalidMusicGraph, solver.init(a, t, .{ .planner_minimum_window_frames = 256 }, 1, 1));
            g.segments[3].loop_end = 360;
            g.cues[5].tick = 2400;
            g.cues[5].frame = 720;
            try std.testing.expectError(error.InvalidMusicGraph, bank.transition_validation.validate(a, resident_tables, .{}, true));
            g.cues[5].tick = 0;
            g.cues[5].frame = 0;
            g.layers[3].source_start = 100;
            try std.testing.expectError(error.InvalidMusicGraph, bank.transition_validation.requiredChunkCount(t, g.paths[0], .{}));
            _ = try bank.transition_validation.requiredChunkCount(t, g.paths[0], .{ .planner_minimum_window_frames = 256 });
            g.layers[3].source_start = 0;
            g.cues[0].tail_frames = 1;
            try std.testing.expectError(error.InvalidMusicGraph, bank.transition_validation.requiredChunkCount(t, g.paths[0], .{ .planner_minimum_window_frames = 256 }));
            g.cues[0].tail_frames = 0;
            g.fills[0].steps.count = 1;
            g.cues[2].tail_frames = 121;
            var filled_path = g.paths[0];
            filled_path.fill = 0;
            try std.testing.expectError(error.InvalidMusicGraph, bank.transition_validation.requiredChunkCount(t, filled_path, .{ .planner_minimum_window_frames = 256 }));
            g.cues[2].tail_frames = 0;
            g.fills[0].steps.count = 0;
        }
        try solver.init(a, t, .{ .planner_minimum_window_frames = if (short_loop) 256 else 512 }, 1, 1);
        defer solver.deinit();
        const readiness = try a.create(planner.ReadinessSnapshot);
        defer a.destroy(readiness);
        const bindings = [_]planner.StreamBinding{
            .{ .sound = media.sound().key.id, .layer = 111, .segment = 101, .cue = 201, .source_cursor = 0, .handle = handles[1] },
            .{ .sound = media.sound().key.id, .layer = 112, .segment = 102, .cue = 203, .source_cursor = 0, .handle = handles[2] },
            .{ .sound = media.sound().key.id, .layer = 113, .segment = 103, .cue = 205, .source_cursor = 0, .handle = handles[3] },
            .{ .sound = media.sound().key.id, .layer = 110, .segment = 100, .cue = 200, .source_cursor = 0, .handle = handles[0] },
        };
        try readiness.collectControl(control, &bindings, 1, intent.request_epoch);
        const plan = try a.create(planner.TransitionPlan);
        defer a.destroy(plan);
        var log = planner.PlannerTrace.disabled();
        var q: planner.Query = .{ .intent = intent, .source_segment = 100, .source_group = 1000, .source_clock = clock.Clock.init(try g.tempo.map(), 0), .request_position = .{ .accepted_control_frame = 1, .control_tick = 1, .input_order = 0 }, .position = readiness.observations[0].position, .frontier = .{ .earliest_submit_frame = try control.earliestPlanFrame() }, .context = 1, .asset_generation = 1, .transport_epoch = 1, .plan_id = 2, .plan_epoch = 1, .readiness = readiness };
        if (rule_fallback) {
            try std.testing.expectError(error.TransitionNotFound, solver.plan(q, plan, &log));
            const replaced = intent;
            intent = try d.authorizeRuleFallback(intent, &decision_log);
            try std.testing.expect(!d.isCurrent(replaced));
            try std.testing.expectEqual(director.IntentProvenance.rule_fallback, try d.intentProvenance(intent));
            q.intent = intent;
        }
        try solver.plan(q, plan, &log);
        try solver.verifyPcm(q, plan);
        try std.testing.expectEqual(@as(u64, if (short_loop) 360 else 200), plan.execute_frame);
        try std.testing.expectEqual(@as(u64, if (short_loop) 360 else if (overlap) 2750 else 200 + (if (fill_count >= 1) @as(u64, 2000) else 0) + (if (fill_count == 2) @as(u64, 3000) else 0)), plan.target_start_frame);
        var cursor = try planner.PlanCursor.init(plan.phases);
        var commands: [12]runtime.ScheduledCommand = undefined;
        var command_count: usize = 0;
        var target_index: usize = 0;
        for (plan.phases.slice(), 0..) |phase, i| {
            const group_index: usize = @intCast(phase.segment - 100);
            switch (phase.kind) {
                .fill_entry, .target_entry => {
                    try cursor.bindGroup(phase.token, groups[group_index], 1000 + group_index);
                    if (phase.kind == .target_entry) target_index = i;
                    if (phase.stop_segment != 0) {
                        commands[command_count] = command(phase, command_count + 2, @intCast(i), .{ .group_stop = .{ .group = groups[@intCast(phase.stop_segment - 100)], .release_frames = 0 } });
                        command_count += 1;
                    }
                    commands[command_count] = command(phase, command_count + 2, @intCast(i), .{ .group_start = .{ .group = groups[group_index] } });
                },
                .source_stop, .fill_stop => commands[command_count] = command(phase, command_count + 2, @intCast(i), .{ .group_stop = .{ .group = groups[group_index], .release_frames = 0 } }),
                .source_tail, .fill_tail => commands[command_count] = command(phase, command_count + 2, @intCast(i), .{ .group_gain = .{ .group = groups[group_index], .gain = 1, .ramp_frames = 0 } }),
            }
            command_count += 1;
        }
        const block = try control.prepareSchedule(q.frontier.earliest_submit_frame, 6000, commands[0..command_count]);
        const ledger = try control.schedulePlan(block);
        try d.bindTargetEntry(intent, try plan.targetToken());
        if (scenario >= 5 and scenario < 26) {
            try exerciseGateInvalidation(control, renderer, block, ledger, &cursor, d, groups, target_index, (scenario - 5) / 7, (scenario - 5) % 7);
            for (groups) |group| try control.releaseMusicGroup(group);
            _ = media_fixture.drainVisibilityReceipts(service);
            for (handles) |handle| try service.close(handle);
            try control.destroy();
            for (&owners) |*owner| {
                owner.retire();
                try std.testing.expect(owner.canDestroy());
            }
            continue;
        }
        try control.submitSchedule(block);
        try tick(control);
        if (complete) {
            const before_reads = media.source.read_calls;
            runTo(renderer, plan.target_start_frame + 128);
            try std.testing.expectEqual(before_reads, media.source.read_calls);
            var at: u16 = 0;
            while (try control.pollPlanPhase(ledger, &at)) |receipt| try cursor.receipt(receipt);
            try std.testing.expect(cursor.isTerminal());
            try std.testing.expectEqual(@as(u16, @intCast(fill_count + 1)), cursor.executedCount());
            try std.testing.expectEqual(@as(u64, 0), d.selectors[0].revision);
            try d.advance(renderer.renderFrame(), 0);
            try d.targetEntryReceipt(try cursor.terminalReceipt(target_index), 0);
            try std.testing.expectEqual(@as(u32, 3), d.committed_segment);
            try std.testing.expectEqual(@as(u64, 1), d.selectors[0].revision);
            try std.testing.expectEqual(@as(u64, 128), renderer.musicGroup(groups[3]).?.cursor);
            try std.testing.expectError(error.InvalidState, d.targetEntryReceipt(try cursor.terminalReceipt(target_index), 0));
            try control.releaseSchedule(block);
            try tick(control);
            const stop_frame = try control.earliestPlanFrame();
            const phase: planner.Phase = .{ .token = token(3, 1), .kind = .source_stop, .segment = 103, .cue = 205, .execute_frame = stop_frame, .end_frame = stop_frame, .source_cursor = 128, .tempo_span = 0 };
            const stop = try control.prepareSchedule(stop_frame, stop_frame + 64, &.{command(phase, 100, 0, .{ .group_stop = .{ .group = groups[3], .release_frames = 0 } })});
            try control.submitSchedule(stop);
            try tick(control);
            runTo(renderer, stop_frame + 2);
            try control.releaseSchedule(stop);
            try tick(control);
            for (groups) |group| try control.releaseMusicGroup(group);
            _ = media_fixture.drainVisibilityReceipts(service);
            for (handles) |handle| try service.close(handle);
            try control.destroy();
            for (&owners) |*owner| {
                owner.retire();
                try std.testing.expect(owner.canDestroy());
            }
            continue;
        }
        const reads = media.source.read_calls;
        const cancel_frame: u64 = if (overlap) 800 else 300;
        runTo(renderer, cancel_frame);
        try std.testing.expectEqual(reads, media.source.read_calls);
        var receipt_cursor: u16 = 0;
        while (try control.pollPlanPhase(ledger, &receipt_cursor)) |receipt| try cursor.receipt(receipt);
        try std.testing.expectEqual(@as(u16, if (overlap) 2 else 1), cursor.executedCount());
        try std.testing.expectError(error.InvalidState, cursor.continuationQuiescent(solver, renderer, groups[1]));
        try cursor.requestCancel(cancel_frame);
        const cancellation = (try control.cancelSchedule(.{ .target = block, .requested_frame = cancel_frame })).?;
        try tick(control);
        runTo(renderer, cancel_frame + 64);
        const cancelled = (try control.cancellationResult(cancellation)).?;
        try cursor.cancellation(cancelled.receipt);
        try std.testing.expect(cursor.isTerminal());
        try std.testing.expectEqual(@as(u64, 164), renderer.musicGroup(groups[1]).?.snapshot().cursor);
        try d.targetEntryReceipt(try cursor.terminalReceipt(target_index), 0);
        try std.testing.expectEqual(@as(u64, 0), d.selectors[0].revision);
        if (overlap) {
            try std.testing.expectEqual(audio.mixer.music_group.State.playing, renderer.musicGroup(groups[0]).?.state);
            try std.testing.expectEqual(@as(u64, 864), renderer.musicGroup(groups[0]).?.cursor);
            try std.testing.expectError(error.TransitionNotFound, cursor.continuationQuiescent(solver, renderer, groups[1]));
            try control.releaseSchedule(block);
            try tick(control);
            const stop_frame = try control.earliestPlanFrame();
            const stop_phase: planner.Phase = .{ .token = token(3, 1), .kind = .source_stop, .segment = 101, .cue = 201, .execute_frame = stop_frame, .end_frame = stop_frame, .source_cursor = 164, .tempo_span = 0 };
            const stop_commands = [_]runtime.ScheduledCommand{ command(stop_phase, 100, 0, .{ .group_stop = .{ .group = groups[0], .release_frames = 0 } }), command(stop_phase, 101, 0, .{ .group_stop = .{ .group = groups[1], .release_frames = 0 } }) };
            const stop_block = try control.prepareSchedule(stop_frame, stop_frame + 64, &stop_commands);
            try control.submitSchedule(stop_block);
            try tick(control);
            runTo(renderer, stop_frame + 2);
            try control.releaseSchedule(stop_block);
            try tick(control);
            for (groups) |group| try control.releaseMusicGroup(group);
            _ = media_fixture.drainVisibilityReceipts(service);
            for (handles) |handle| try service.close(handle);
            try control.destroy();
            for (&owners) |*owner| {
                owner.retire();
                try std.testing.expect(owner.canDestroy());
            }
            continue;
        }
        const proof = try cursor.continuationQuiescent(solver, renderer, groups[1]);
        try std.testing.expectEqual(@as(u64, 101), proof.source_segment);
        try std.testing.expectEqual(@as(u64, 164), try proof.source_clock.elapsedAt(364));
        try control.releaseSchedule(block);
        try tick(control);
        try control.releaseMusicGroup(groups[0]);
        try control.releaseMusicGroup(groups[2]);
        try control.releaseMusicGroup(groups[3]);
        try service.close(handles[3]);
        handles[3] = try media.open(service, .{ .generation = 1, .transport_epoch = 1, .group = 2003, .layer = 113, .loop = .{ .start = 0, .end = 672000 } });
        groups[3] = try realGroup(control, service, handles[3], 103, &owners[3], 672000);
        while (try service.request(handles[3]) != null) {
            _ = (try service.workerOne()).?;
            try tick(control);
        }
        const next = (try d.resolve(364, 0, &decision_log)).?;
        var continued_binding = bindings[2];
        continued_binding.handle = handles[3];
        try readiness.collectControl(control, &.{continued_binding}, 1, next.request_epoch);
        q.intent = next;
        q.source_segment = proof.source_segment;
        q.source_group = proof.source_group;
        q.source_clock = proof.source_clock;
        q.position = readiness.observations[0].position;
        q.frontier.earliest_submit_frame = try control.earliestPlanFrame();
        q.plan_id = 3;
        q.plan_epoch = 2;
        const replacement = try a.create(planner.TransitionPlan);
        defer a.destroy(replacement);
        try solver.planContinuation(q, proof, replacement, &log);
        try solver.verifyPcm(q, replacement);
        try std.testing.expectEqual(@as(u64, 2200), replacement.target_start_frame);
        try std.testing.expectEqual(@as(u16, 1), replacement.phases.count);
        const entry = replacement.phases.items[0];
        const continued_commands = [_]runtime.ScheduledCommand{ command(entry, 100, 0, .{ .group_stop = .{ .group = groups[1], .release_frames = 0 } }), command(entry, 101, 0, .{ .group_start = .{ .group = groups[3] } }) };
        const continued = try control.prepareSchedule(q.frontier.earliest_submit_frame, 2400, &continued_commands);
        const continued_ledger = try control.schedulePlan(continued);
        try d.bindTargetEntry(next, try replacement.targetToken());
        try control.submitSchedule(continued);
        try tick(control);
        runTo(renderer, 2328);
        var next_receipt_cursor: u16 = 0;
        const receipt = (try control.pollPlanPhase(continued_ledger, &next_receipt_cursor)).?;
        try d.advance(2328, 0);
        try d.targetEntryReceipt(receipt, 0);
        try std.testing.expectEqual(@as(u32, 3), d.committed_segment);
        try std.testing.expectEqual(@as(u64, 1), d.selectors[0].revision);
        try std.testing.expectEqual(@as(u64, 128), renderer.musicGroup(groups[3]).?.snapshot().cursor);
        try std.testing.expect((try control.pollPlanPhase(continued_ledger, &next_receipt_cursor)) == null);
        try control.releaseSchedule(continued);
        try tick(control);
        const stop_frame = try control.earliestPlanFrame();
        const stop_phase: planner.Phase = .{ .token = token(4, 1), .kind = .source_stop, .segment = 103, .cue = 205, .execute_frame = stop_frame, .end_frame = stop_frame, .source_cursor = 128, .tempo_span = 0 };
        const stop = try control.prepareSchedule(stop_frame, stop_frame + 64, &.{command(stop_phase, 200, 0, .{ .group_stop = .{ .group = groups[3], .release_frames = 0 } })});
        try control.submitSchedule(stop);
        try tick(control);
        runTo(renderer, stop_frame + 2);
        try control.releaseSchedule(stop);
        try tick(control);
        try control.releaseMusicGroup(groups[1]);
        try control.releaseMusicGroup(groups[3]);
        _ = media_fixture.drainVisibilityReceipts(service);
        for (handles) |handle| try service.close(handle);
        try control.destroy();
        for (&owners) |*owner| {
            owner.retire();
            try std.testing.expect(owner.canDestroy());
        }
    }
}

fn exerciseAuthoredScores(media: *media_fixture.LongMedia, service: *streaming.Service, positions: *media_fixture.Positions, handles: [3]streaming.Handle) !void {
    const duplicate_target = try media.open(service, .{ .generation = 1, .transport_epoch = 1, .group = 50, .layer = 113 });
    _ = try media_fixture.fillUnattached(service, duplicate_target, positions);
    defer media_fixture.closeUnattached(service, &.{duplicate_target}, positions) catch unreachable;
    const source_tail = try media.open(service, .{ .generation = 1, .transport_epoch = 1, .group = 51, .layer = 110, .start_cursor = 96000 });
    _ = try media_fixture.fillUnattached(service, source_tail, positions);
    defer media_fixture.closeUnattached(service, &.{source_tail}, positions) catch unreachable;
    for ([_]u8{ 1, 3, 4, 4, 5, 6, 7 }, 0..) |column, variant| {
        const g = try Graph.create(media.tables(), if (column == 6) 1 else 0);
        defer g.destroy();
        g.rules[0].sync = .authored_exit_cue;
        g.rules[0].paths.count = 2;
        var t = g.tables();
        var cues: [9]s.Cue = undefined;
        @memcpy(cues[0..7], &g.cues);
        cues[7] = cues[0];
        cues[7].key.id = 190;
        cues[8] = cues[5];
        cues[8].key.id = 195;
        var paths = [_]s.TransitionPath{ g.paths[0], g.paths[0] };
        paths[1].key.id = 301;
        var fills = [_]s.Fill{ g.fills[0], g.fills[0] };
        fills[1].key.id = 399;
        switch (column) {
            1 => paths[0].sync_penalty = 1,
            3 => paths[0].authored_rank = 1,
            4 => {
                if (variant == 3) {
                    cues[0].tail_frames = 100;
                    paths[1].handoff = .hard_cut;
                } else {
                    paths[1].source_exit = 7;
                    cues[7].frame = 48000;
                    cues[7].tick = 19200;
                }
            },
            5 => paths[1].source_exit = 7,
            6 => paths[1].fill = 1,
            7 => paths[1].target_entry = 8,
            else => unreachable,
        }
        t.cues = &cues;
        t.transition_paths = &paths;
        t.fills = &fills;
        const d = try newDirector(t);
        defer a.destroy(d);
        var decisions = selectors.Trace.disabled(.{ .kind = .rule_candidate, .context = 1, .asset_generation = 1, .transport_epoch = 1 });
        const intent = try desire(d, 1, 11, &decisions);
        const snapshot = try a.create(planner.ReadinessSnapshot);
        defer a.destroy(snapshot);
        const bindings = [_]planner.StreamBinding{
            .{ .sound = media.sound().key.id, .layer = 111, .segment = 101, .cue = 201, .source_cursor = 0, .handle = handles[0] },
            .{ .sound = media.sound().key.id, .layer = 113, .segment = 103, .cue = 205, .source_cursor = 0, .handle = handles[2] },
            .{ .sound = media.sound().key.id, .layer = 113, .segment = 103, .cue = 195, .source_cursor = 0, .handle = duplicate_target },
            .{ .sound = media.sound().key.id, .layer = 110, .segment = 100, .cue = 200, .source_cursor = 96000, .handle = source_tail },
        };
        const position = positions.next();
        try snapshot.collect(service, &bindings, position, 1, intent.request_epoch);
        const solver = try a.create(planner.Planner);
        defer a.destroy(solver);
        try solver.init(a, t, .{}, 1, 1);
        defer solver.deinit();
        const result = try a.create(planner.TransitionPlan);
        defer a.destroy(result);
        var rows: [2]trace.ScheduleEntry = undefined;
        var log: planner.PlannerTrace = .{ .records = &rows };
        const q: planner.Query = .{ .intent = intent, .source_segment = 100, .source_clock = clock.Clock.init(try g.tempo.map(), 0), .request_position = .{ .accepted_control_frame = 1, .control_tick = 1, .input_order = 0 }, .position = position, .frontier = .{ .earliest_submit_frame = 2 }, .context = 1, .asset_generation = 1, .transport_epoch = 1, .plan_id = 1, .plan_epoch = 1, .readiness = snapshot };
        try solver.plan(q, result, &log);
        try std.testing.expectEqual(@as(u64, 301), result.path_id);
        try std.testing.expectEqual(trace.Reason.score_lost, rows[0].planner_candidate.reason);
        try std.testing.expectEqual(column, rows[0].planner_candidate.score_loser_column);
        try std.testing.expectEqual(trace.Result.success, rows[1].planner_candidate.result);
    }
}
test "rule fallback commit rejects impossible generated choices and preserves older real attempts" {
    var state = selectors.State.init(fallback_tables.selectors[0]);
    state.epoch = 2;
    state.revision = 2;
    var choice: selectors.Choice = .{ .segment = 3, .candidate = s.none, .epoch = 2, .history_revision = 2, .reset_history = false, .fallback = true };
    const before = state;
    try std.testing.expectError(error.InvalidMusicGraph, selectors.commitRuleFallback(fallback_tables, 0, &state, choice, 0, .rule_fallback));
    try std.testing.expectEqualDeep(before, state);
    state.epoch = 4;
    choice.history_revision = 0;
    // The old attempt may execute after newer entries. Receipt ownership, not
    // numeric attempt order, decides whether this terminal entry is genuine.
    try selectors.commitRuleFallback(fallback_tables, 0, &state, choice, 0, .rule_fallback);
    try std.testing.expectEqual(@as(u64, 3), state.revision);
    const stable = state;
    inline for (0..5) |variant| {
        var bad = choice;
        if (variant == 0) bad.segment = 1;
        if (variant == 1) bad.candidate = 0;
        if (variant == 2) bad.reset_history = true;
        try std.testing.expectError(error.InvalidMusicGraph, selectors.commitRuleFallback(fallback_tables, 0, &state, bad, if (variant == 3) 99 else 0, if (variant == 4) .selector else .rule_fallback));
        try std.testing.expectEqualDeep(stable, state);
    }
}

test "real measured ETA defers to a later loop but cannot certify EOF or a longer fill" {
    var profile = media_fixture.profile();
    profile.critical_frames = 1024;
    const service = try streaming.Service.create(a, profile);
    defer service.destroy() catch unreachable;
    const media = try media_fixture.LongMedia.create(a, service);
    defer media.destroy() catch unreachable;
    const sparse = try media.open(service, .{ .generation = 1, .transport_epoch = 1, .group = 30, .layer = 113 });
    const ready = try media.open(service, .{ .generation = 1, .transport_epoch = 1, .group = 31, .layer = 113 });
    const short_loop = try media.open(service, .{ .generation = 1, .transport_epoch = 1, .group = 32, .layer = 113, .loop = .{ .start = 0, .end = 768 } });
    var positions: media_fixture.Positions = .{ .frame = 1 };
    defer media_fixture.closeUnattached(service, &.{ sparse, ready, short_loop }, &positions) catch unreachable;
    const g = try Graph.create(media.tables(), 0);
    defer g.destroy();
    g.cues[0].tick = 1;
    g.cues[0].frame = 2;
    const t = g.tables();
    const d = try newDirector(t);
    defer a.destroy(d);
    var decisions = selectors.Trace.disabled(.{ .kind = .rule_candidate, .context = 1, .asset_generation = 1, .transport_epoch = 1 });
    const intent = try desire(d, 1, 11, &decisions);
    const snapshot = try a.create(planner.ReadinessSnapshot);
    defer a.destroy(snapshot);
    const sparse_binding: planner.StreamBinding = .{ .sound = media.sound().key.id, .layer = 113, .segment = 103, .cue = 205, .source_cursor = 0, .handle = sparse };
    try snapshot.collect(service, &.{sparse_binding}, positions.next(), 1, intent.request_epoch);
    try std.testing.expectEqual(@as(?u64, null), snapshot.observations[0].payload.readiness_snapshot.expected.estimated_ready_frame);
    const solver = try a.create(planner.Planner);
    defer a.destroy(solver);
    try solver.init(a, t, .{ .planner_minimum_window_frames = 1024 }, 1, 1);
    defer solver.deinit();
    const result = try a.create(planner.TransitionPlan);
    defer a.destroy(result);
    var log = planner.PlannerTrace.disabled();
    var q: planner.Query = .{ .intent = intent, .source_segment = 100, .source_clock = clock.Clock.init(try g.tempo.map(), 0), .request_position = .{ .accepted_control_frame = 1, .control_tick = 1, .input_order = 0 }, .position = snapshot.observations[0].position, .frontier = .{ .earliest_submit_frame = 2 }, .context = 1, .asset_generation = 1, .transport_epoch = 1, .plan_id = 1, .plan_epoch = 1, .readiness = snapshot };
    try std.testing.expectError(error.TargetNotResident, solver.plan(q, result, &log));
    try std.testing.expectEqual(@as(u64, 0), solver.last_plan_id);
    _ = try media_fixture.fillUnattached(service, ready, &positions);
    _ = (try service.request(sparse)).?;
    _ = (try service.workerOne()).?;
    _ = (try service.acceptCompleted(positions.next())).?;
    try snapshot.collect(service, &.{sparse_binding}, positions.next(), 1, intent.request_epoch);
    q.position = snapshot.observations[0].position;
    const estimate = snapshot.observations[0].payload.readiness_snapshot.expected.estimated_ready_frame.?;
    try std.testing.expect(estimate > 2);
    try solver.plan(q, result, &log);
    const delta = estimate - 2;
    const expected = 2 + (delta / 672000 + @intFromBool(delta % 672000 != 0)) * 672000;
    try std.testing.expectEqual(expected, result.execute_frame);
    try std.testing.expectEqual(@as(u64, 65536), result.score.sync_penalty);
    try std.testing.expectEqual(@as(u64, 1), result.score.readiness_penalty);
    try std.testing.expect(result.requires_pcm_recheck);
    try std.testing.expectError(error.TargetNotResident, solver.verifyPcm(q, result));

    // Both paths meet the same late authored cue. Ready PCM must beat a
    // forecast before the forecast's better authored rank or target cue ID.
    const ranked = try Graph.create(media.tables(), 0);
    defer ranked.destroy();
    ranked.rules[0].sync = .authored_exit_cue;
    ranked.rules[0].paths.count = 2;
    ranked.cues[0].tick = 268800;
    ranked.cues[0].frame = 672000;
    var ranked_tables = ranked.tables();
    var ranked_cues: [8]s.Cue = undefined;
    @memcpy(ranked_cues[0..7], &ranked.cues);
    ranked_cues[7] = ranked_cues[5];
    ranked_cues[7].key.id = 195;
    ranked_tables.cues = &ranked_cues;
    ranked_tables.transition_paths = &.{ .{ .key = .{ .id = 300 }, .source_exit = 0, .target_entry = 5, .authored_rank = 10 }, .{ .key = .{ .id = 301 }, .source_exit = 0, .target_entry = 7 } };
    const ranked_solver = try a.create(planner.Planner);
    defer a.destroy(ranked_solver);
    try ranked_solver.init(a, ranked_tables, .{ .planner_minimum_window_frames = 1024 }, 1, 1);
    defer ranked_solver.deinit();
    var actual_binding = sparse_binding;
    actual_binding.handle = ready;
    var predicted_binding = sparse_binding;
    predicted_binding.cue = 195;
    const ranked_snapshot = try a.create(planner.ReadinessSnapshot);
    defer a.destroy(ranked_snapshot);
    try ranked_snapshot.collect(service, &.{ actual_binding, predicted_binding }, positions.next(), 1, intent.request_epoch);
    var ranked_query = q;
    ranked_query.source_clock = clock.Clock.init(try ranked.tempo.map(), 0);
    ranked_query.position = ranked_snapshot.observations[0].position;
    ranked_query.readiness = ranked_snapshot;
    var score_rows: [2]trace.ScheduleEntry = undefined;
    var score_log: planner.PlannerTrace = .{ .records = &score_rows };
    const ranked_result = try a.create(planner.TransitionPlan);
    defer a.destroy(ranked_result);
    try ranked_solver.plan(ranked_query, ranked_result, &score_log);
    try std.testing.expectEqual(@as(u64, 300), ranked_result.path_id);
    try std.testing.expectEqual(@as(u8, 2), score_rows[1].planner_candidate.score_loser_column);

    const longer_fill = try Graph.create(media.tables(), 1);
    defer longer_fill.destroy();
    const fill_solver = try a.create(planner.Planner);
    defer a.destroy(fill_solver);
    try fill_solver.init(a, longer_fill.tables(), .{ .planner_minimum_window_frames = 1024 }, 1, 1);
    defer fill_solver.deinit();
    var fill_binding = sparse_binding;
    fill_binding.layer = 111;
    fill_binding.segment = 101;
    fill_binding.cue = 201;
    try ranked_snapshot.collect(service, &.{ fill_binding, actual_binding }, positions.next(), 1, intent.request_epoch);
    ranked_query.position = ranked_snapshot.observations[0].position;
    ranked_query.source_clock = clock.Clock.init(try longer_fill.tempo.map(), 0);
    try std.testing.expectError(error.TargetNotResident, fill_solver.plan(ranked_query, ranked_result, &log));

    const differing = try Graph.create(media.tables(), 1);
    defer differing.destroy();
    differing.cues[2].tick = 50;
    differing.cues[2].frame = 125;
    differing.cues[2].tail_frames = 500;
    differing.rules[0].paths.count = 2;
    var differing_tables = differing.tables();
    differing_tables.transition_paths = &.{ differing.paths[0], .{ .key = .{ .id = 301 }, .source_exit = 0, .target_entry = 5, .fill = 0, .handoff = .hard_cut } };
    const differing_solver = try a.create(planner.Planner);
    defer a.destroy(differing_solver);
    try differing_solver.init(a, differing_tables, .{}, 1, 1);
    defer differing_solver.deinit();
    try ranked_snapshot.collect(service, &.{ fill_binding, actual_binding }, positions.next(), 1, intent.request_epoch);
    ranked_query.source_clock = clock.Clock.init(try differing.tempo.map(), 0);
    ranked_query.position = ranked_snapshot.observations[0].position;
    var differing_rows: [2]trace.ScheduleEntry = undefined;
    var differing_log: planner.PlannerTrace = .{ .records = &differing_rows };
    try differing_solver.plan(ranked_query, ranked_result, &differing_log);
    try std.testing.expectEqual(@as(u64, 301), ranked_result.path_id);
    try std.testing.expectEqual(@as(u64, 96000), ranked_result.score.audible_frame);
    try std.testing.expectEqual(@as(u8, 2), differing_rows[0].planner_candidate.score_loser_column);
    try std.testing.expectEqual(@as(u64, 1), differing_rows[0].planner_candidate.score.?.readiness_penalty);
    try std.testing.expectEqual(@as(u64, 0), differing_rows[1].planner_candidate.score.?.readiness_penalty);
    try differing_solver.verifyPcm(ranked_query, ranked_result);

    _ = (try service.request(short_loop)).?;
    _ = (try service.workerOne()).?;
    _ = (try service.acceptCompleted(positions.next())).?;
    var short_binding = sparse_binding;
    short_binding.handle = short_loop;
    try ranked_snapshot.collect(service, &.{short_binding}, positions.next(), 1, intent.request_epoch);
    try std.testing.expect(ranked_snapshot.observations[0].payload.readiness_snapshot.expected.estimated_ready_frame != null);
    ranked_query.position = ranked_snapshot.observations[0].position;
    ranked_query.source_clock = q.source_clock;
    ranked_query.plan_id = 2;
    // A real shorter looping preparation is also not the authored nonloop
    // segment identity, independent of its finite measured readiness estimate.
    try std.testing.expectError(error.InvalidState, solver.plan(ranked_query, ranked_result, &log));

    _ = try media_fixture.fillUnattached(service, sparse, &positions);
    try snapshot.collect(service, &.{sparse_binding}, positions.next(), 1, intent.request_epoch);
    q.position = snapshot.observations[0].position;
    try solver.verifyPcm(q, result);
    try std.testing.expectEqual(@as(u64, 1), solver.last_plan_id);
}

fn plannerAllocationProbe(allocator: std.mem.Allocator, tables: s.Tables) !void {
    var solver: planner.Planner = undefined;
    try solver.init(allocator, tables, .{}, 1, 1);
    defer solver.deinit();
}
fn exerciseLedger(media: *media_fixture.LongMedia, service: *streaming.Service, positions: *media_fixture.Positions, handle: streaming.Handle) !void {
    const g = try Graph.create(media.tables(), 0);
    defer g.destroy();
    g.rules[0].paths.count = 2;
    var t = g.tables();
    t.transition_paths = &.{ g.paths[0], .{ .key = .{ .id = 301 }, .source_exit = 0, .target_entry = 5, .authored_rank = 1 } };
    try std.testing.checkAllAllocationFailures(a, plannerAllocationProbe, .{t});
    const solver = try a.create(planner.Planner);
    defer a.destroy(solver);
    try std.testing.expectError(error.ResourceLimitExceeded, solver.initWithConfig(std.testing.failing_allocator, t, .{}, 1, 1, .{ .issued_plan_capacity = 0 }));
    try std.testing.expectError(error.ResourceLimitExceeded, solver.initWithConfig(std.testing.failing_allocator, t, .{}, 1, 1, .{ .issued_plan_capacity = 65 }));
    try solver.initWithConfig(a, t, .{}, 1, 1, .{ .issued_plan_capacity = 2 });
    defer solver.deinit();
    solver.allocator = std.testing.failing_allocator;
    defer solver.allocator = a;
    const d = try newDirector(t);
    defer a.destroy(d);
    var decisions = selectors.Trace.disabled(.{ .kind = .rule_candidate, .context = 1, .asset_generation = 1, .transport_epoch = 1 });
    const intent = try desire(d, 1, 11, &decisions);
    const snapshot = try a.create(planner.ReadinessSnapshot);
    defer a.destroy(snapshot);
    try snapshot.collect(service, &.{.{ .sound = media.sound().key.id, .layer = 113, .segment = 103, .cue = 205, .source_cursor = 0, .handle = handle }}, positions.next(), 1, intent.request_epoch);
    var q: planner.Query = .{ .intent = intent, .source_segment = 100, .source_clock = clock.Clock.init(try g.tempo.map(), 0), .request_position = .{ .accepted_control_frame = 1, .control_tick = 1, .input_order = 0 }, .position = snapshot.observations[0].position, .frontier = .{ .earliest_submit_frame = 2 }, .context = 1, .asset_generation = 1, .transport_epoch = 1, .plan_id = 1, .plan_epoch = 1, .readiness = snapshot };
    const first = try a.create(planner.TransitionPlan);
    defer a.destroy(first);
    const second = try a.create(planner.TransitionPlan);
    defer a.destroy(second);
    const modified = try a.create(planner.TransitionPlan);
    defer a.destroy(modified);
    var log = planner.PlannerTrace.disabled();
    try solver.plan(q, first, &log);
    try solver.verifyPcm(q, first);
    inline for (0..9) |variant| {
        modified.* = first.*;
        switch (variant) {
            0 => {
                modified.path_id = 301;
                modified.score.authored_rank = 1;
            },
            1 => modified.score.sync_penalty = 1,
            2 => modified.score.authored_rank = 1,
            3 => modified.phases.items[0].execute_frame += 1,
            4 => modified.required_chunks.items[0].deadline_frame += 1,
            5 => modified.readiness[0].layer += 1,
            6 => modified.source_anchor_elapsed += 1,
            7 => modified.fill_pcm_mode = .rolling_high_watermark,
            8 => modified.readiness[0].required_pcm_frames += 1,
            else => unreachable,
        }
        try std.testing.expectError(error.InvalidState, solver.verifyPcm(q, modified));
    }
    var stale = q;
    stale.source_clock.transport_epoch += 1;
    try std.testing.expectError(error.InvalidState, solver.verifyPcm(stale, first));
    stale = q;
    stale.source_clock.paused = true;
    try std.testing.expectError(error.ClockPaused, solver.verifyPcm(stale, first));
    stale = q;
    stale.asset_generation += 1;
    try std.testing.expectError(error.StaleAssetGeneration, solver.verifyPcm(stale, first));
    q.plan_id = 2;
    try solver.plan(q, second, &log);
    q.plan_id = 3;
    try std.testing.expectError(error.ResourceLimitExceeded, solver.plan(q, modified, &log));
    try std.testing.expectEqual(@as(u64, 2), solver.last_plan_id);
    try solver.forgetPlan(1, 1);
    var original = q;
    original.plan_id = 1;
    try std.testing.expectError(error.InvalidState, solver.verifyPcm(original, first));
    try std.testing.expectError(error.InvalidState, solver.plan(original, modified, &log));
    try solver.plan(q, modified, &log);
    try std.testing.expectEqual(@as(u64, 3), solver.last_plan_id);
    try solver.forgetPlan(2, 1);
    q.plan_id = std.math.maxInt(u64);
    try solver.plan(q, modified, &log);
    try solver.verifyPcm(q, modified);
    try solver.forgetPlan(q.plan_id, 1);
    q.plan_id = 1;
    try std.testing.expectError(error.ResourceLimitExceeded, solver.plan(q, modified, &log));
    try std.testing.expectEqual(std.math.maxInt(u64), solver.last_plan_id);
    std.debug.print("TASK009 owned bounds: planner={d} plan={d} readiness={d} cursor={d} retained_fixture={d}\n", .{ @sizeOf(planner.Planner), @sizeOf(planner.TransitionPlan), @sizeOf(planner.ReadinessSnapshot), @sizeOf(planner.PlanCursor), solver.retainedBytes() });
}

fn exerciseSyncModes(media: *media_fixture.LongMedia, service: *streaming.Service, positions: *media_fixture.Positions, handle: streaming.Handle) !void {
    const modes = [_]s.Sync{ .immediate, .immediate, .next_beat, .next_bar, .next_cue, .segment_end, .authored_exit_cue };
    for (modes, 0..) |mode, variant| {
        const g = try Graph.create(media.tables(), 0);
        defer g.destroy();
        g.rules[0].sync = mode;
        if (variant == 0) {
            g.cues[0].tick = 1;
            g.cues[0].frame = 2;
        }
        if (variant == 1) g.paths[0].handoff = .hard_cut;
        if (mode == .segment_end) {
            g.rules[0].source_exit = 6;
            g.paths[0].source_exit = 6;
        }
        const t = g.tables();
        const d = try newDirector(t);
        defer a.destroy(d);
        var decisions = selectors.Trace.disabled(.{ .kind = .rule_candidate, .context = 1, .asset_generation = 1, .transport_epoch = 1 });
        const intent = try desire(d, 1, 11, &decisions);
        const snapshot = try a.create(planner.ReadinessSnapshot);
        defer a.destroy(snapshot);
        const binding: planner.StreamBinding = .{ .sound = media.sound().key.id, .layer = 113, .segment = 103, .cue = 205, .source_cursor = 0, .handle = handle };
        try snapshot.collect(service, &.{binding}, positions.next(), 1, intent.request_epoch);
        const solver = try a.create(planner.Planner);
        defer a.destroy(solver);
        try solver.init(a, t, .{}, 1, 1);
        defer solver.deinit();
        const plan = try a.create(planner.TransitionPlan);
        defer a.destroy(plan);
        var log = planner.PlannerTrace.disabled();
        var q: planner.Query = .{ .intent = intent, .source_segment = 100, .source_clock = clock.Clock.init(try g.tempo.map(), 0), .request_position = .{ .accepted_control_frame = 1, .control_tick = 1, .input_order = 0 }, .position = snapshot.observations[0].position, .frontier = .{ .earliest_submit_frame = 2 }, .context = 1, .asset_generation = 1, .transport_epoch = 1, .plan_id = 1, .plan_epoch = 1, .readiness = snapshot };
        try solver.plan(q, plan, &log);
        try solver.verifyPcm(q, plan);
        try std.testing.expectEqual(@as(u64, if (mode == .immediate) 2 else if (mode == .segment_end) 672000 else 96000), plan.execute_frame);
        try std.testing.expectEqual(@as(u64, if (mode == .next_beat) 65536 else 0), plan.score.sync_penalty);
        if (mode == .segment_end) {
            q.plan_id = 2;
            q.frontier.earliest_submit_frame = 672001;
            try std.testing.expectError(error.TransitionNotFound, solver.plan(q, plan, &log));
            try std.testing.expectEqual(@as(u64, 1), solver.last_plan_id);
        }
    }
}

fn exerciseDenseIndices(media: *media_fixture.LongMedia, service: *streaming.Service, positions: *media_fixture.Positions, handle: streaming.Handle) !void {
    const g = try Graph.create(media.tables(), 0);
    defer g.destroy();
    const segments = try a.alloc(s.Segment, s.Limits.records);
    defer a.free(segments);
    for (segments, 0..) |*segment, i| segment.* = .{ .key = .{ .id = 1000 + i }, .frames = media_fixture.frames };
    @memcpy(segments[0..3], g.segments[0..3]);
    segments[segments.len - 1] = g.segments[3];
    g.cues[5].segment = @intCast(segments.len - 1);
    g.layers[3].segment = @intCast(segments.len - 1);
    var t = g.tables();
    t.segments = segments;
    t.candidates = &.{.{ .segment = s.Limits.records - 1 }};
    const d = try newDirector(t);
    defer a.destroy(d);
    var decisions = selectors.Trace.disabled(.{ .kind = .rule_candidate, .context = 1, .asset_generation = 1, .transport_epoch = 1 });
    const intent = try desire(d, 1, 11, &decisions);
    const snapshot = try a.create(planner.ReadinessSnapshot);
    defer a.destroy(snapshot);
    try snapshot.collect(service, &.{.{ .sound = media.sound().key.id, .layer = 113, .segment = 103, .cue = 205, .source_cursor = 0, .handle = handle }}, positions.next(), 1, intent.request_epoch);
    const solver = try a.create(planner.Planner);
    defer a.destroy(solver);
    const init_start = std.Io.Clock.awake.now(std.testing.io);
    try solver.init(a, t, .{}, 1, 1);
    defer solver.deinit();
    const init_end = std.Io.Clock.awake.now(std.testing.io);
    solver.allocator = std.testing.failing_allocator;
    defer solver.allocator = a;
    const result = try a.create(planner.TransitionPlan);
    defer a.destroy(result);
    var log = planner.PlannerTrace.disabled();
    var q: planner.Query = .{ .intent = intent, .source_segment = 100, .source_clock = clock.Clock.init(try g.tempo.map(), 0), .request_position = .{ .accepted_control_frame = 1, .control_tick = 1, .input_order = 0 }, .position = snapshot.observations[0].position, .frontier = .{ .earliest_submit_frame = 2 }, .context = 1, .asset_generation = 1, .transport_epoch = 1, .plan_id = 1, .plan_epoch = 1, .readiness = snapshot };
    const query_start = std.Io.Clock.awake.now(std.testing.io);
    for (1..129) |id| {
        q.plan_id = id;
        try solver.plan(q, result, &log);
        try solver.verifyPcm(q, result);
        try std.testing.expectEqual(@as(u64, 103), result.target_segment);
        try solver.forgetPlan(id, 1);
    }
    const query_end = std.Io.Clock.awake.now(std.testing.io);
    std.debug.print("TASK009 maximum-density: 65536 segments; init={d} ns; 128 plan+verify+forget={d} ns; retained={d} bytes\n", .{ init_start.durationTo(init_end).nanoseconds, query_start.durationTo(query_end).nanoseconds, solver.retainedBytes() });
    const paths = try a.alloc(s.TransitionPath, s.Limits.planner_paths);
    defer a.free(paths);
    for (paths, 0..) |*path, i| path.* = .{ .key = .{ .id = 10000 + i }, .source_exit = 0, .target_entry = 5, .authored_rank = @intCast(i) };
    var max_rule = g.rules[0];
    max_rule.paths.count = @intCast(paths.len);
    var dense_tables = t;
    dense_tables.transitions = (&max_rule)[0..1];
    dense_tables.transition_paths = paths;
    const maximum = try a.create(planner.Planner);
    defer a.destroy(maximum);
    try maximum.init(a, dense_tables, .{}, 1, 1);
    defer maximum.deinit();
    maximum.allocator = std.testing.failing_allocator;
    defer maximum.allocator = a;
    const max_start = std.Io.Clock.awake.now(std.testing.io);
    try maximum.plan(q, result, &log);
    try maximum.verifyPcm(q, result);
    const max_end = std.Io.Clock.awake.now(std.testing.io);
    try std.testing.expectEqual(@as(u64, 10000), result.path_id);
    try std.testing.expectEqual(@as(u64, 0), result.score.authored_rank);
    std.debug.print("TASK009 maximum candidates: 4096 paths; 65536 segments; allocation-disabled plan+verify={d} ns; retained={d} bytes\n", .{ max_start.durationTo(max_end).nanoseconds, maximum.retainedBytes() });
}

test "planner rejects reused tempo work and selected record overflows before allocation" {
    const tempos = try a.alloc(s.Tempo, 257);
    defer a.free(tempos);
    const queries = try a.alloc(s.TempoQuery, 65536);
    defer a.free(queries);
    @memset(tempos, .{ .queries = .{ .count = 65536 } });
    @memset(queries, .{});
    var solver: planner.Planner = undefined;
    const before = std.Io.Clock.awake.now(std.testing.io);
    try std.testing.expectError(error.ResourceLimitExceeded, solver.init(std.testing.failing_allocator, .{ .tempos = tempos, .tempo_queries = queries }, .{}, 1, 1));
    const after = std.Io.Clock.awake.now(std.testing.io);
    try std.testing.expectError(error.ResourceLimitExceeded, solver.init(std.testing.failing_allocator, .{ .segments = &.{ .{}, .{} } }, .{ .max_table_records = 1 }, 1, 1));
    std.debug.print("TASK009 reused-tempo work quota: rejected before allocation in {d} ns\n", .{before.durationTo(after).nanoseconds});
}

const GateInvalidation = struct {
    control: *runtime.ControlRuntime,
    block: scheduler.Handle,
    mode: usize,
    stage: scheduler.GateStage,
    after_groups: usize = 0,
    groups: usize = 0,
    fired: bool = false,
    failure: bool = false,
    intent: ?scheduler.Handle = null,
    fn cancel(self: *@This(), frame: u64) !?scheduler.Handle {
        return self.control.cancelSchedule(.{ .target = self.block, .requested_frame = frame, .emergency_stop_music = self.mode == 0, .next_transport_epoch = if (self.mode == 1) 2 else 0, .next_asset_generation = if (self.mode == 2) 2 else 0 });
    }
    fn hook(raw: *anyopaque, stage: scheduler.GateStage) void {
        const self: *@This() = @ptrCast(@alignCast(raw));
        if (stage == .after_group) self.groups += 1;
        if (self.fired or stage != self.stage or self.groups < self.after_groups) return;
        self.fired = true;
        self.intent = self.cancel(2) catch {
            self.failure = true;
            return;
        };
        tick(self.control) catch {
            self.failure = true;
        };
    }
};
// This deliberately exercises the existing scheduler's test gate, with real
// prepared streaming groups and planner-issued tokens. It does not infer a
// phase outcome from the cancellation request or the acquisition hook.
fn exerciseGateInvalidation(control: *runtime.ControlRuntime, renderer: *runtime.RuntimeRenderer, block: scheduler.Handle, ledger: scheduler.Handle, cursor: *planner.PlanCursor, d: *director.Director, groups: [4]runtime.GroupHandle, target_index: usize, mode: usize, point: usize) !void {
    var gate: GateInvalidation = .{ .control = control, .block = block, .mode = mode, .stage = if (point == 2) .acquired else if (point == 3) .before_group else .after_group, .after_groups = if (point >= 4 and point < 6) point - 3 else 0 };
    var cancel_handle: ?scheduler.Handle = null;
    if (point == 0) {
        cancel_handle = try gate.cancel(2);
        try std.testing.expectEqual(@as(?scheduler.Handle, null), cancel_handle);
    } else {
        try control.submitSchedule(block);
        try tick(control);
        if (point == 1) {
            cancel_handle = try gate.cancel(2);
            try tick(control);
        } else if (point < 6) control.scheduled.test_hook = .{ .context = &gate, .call = GateInvalidation.hook };
    }
    const end: u64 = if (point <= 2) 66 else if (point <= 4) 328 else if (point == 5) 2328 else 5328;
    runTo(renderer, end);
    control.scheduled.test_hook = null;
    try std.testing.expect(!gate.failure);
    if (point >= 2 and point < 6) try std.testing.expect(gate.fired);
    if (gate.intent) |handle| cancel_handle = handle;
    if (point == 6) {
        cancel_handle = try gate.cancel(end);
        try tick(control);
        runTo(renderer, end + 64);
    }
    var at: u16 = 0;
    while (try control.pollPlanPhase(ledger, &at)) |receipt| try cursor.receipt(receipt);
    const expected: u16 = if (point < 4) 0 else if (point == 4) 1 else if (point == 5) 2 else 3;
    try std.testing.expectEqual(expected, cursor.executedCount());
    const result = (try control.scheduleResult(block)).?;
    if (point < 6) {
        try cursor.cancellation(result.cancellation.?);
        try std.testing.expectEqual(@as(u32, expected), result.cancellation.?.executed_prefix_count);
        try std.testing.expectEqual(@as(u32, 3 - expected), result.cancellation.?.cancelled_suffix_count);
    }
    if (cancel_handle) |handle| {
        const receipt = (try control.cancellationResult(handle)).?;
        try std.testing.expectEqual(if (point == 6) trace.Result.too_late else trace.Result.cancelled, receipt.receipt.result);
    }
    try std.testing.expect(cursor.isTerminal());
    for (0..3) |i| try std.testing.expectEqual(if (i < expected) music.PhaseOutcome.executed else music.PhaseOutcome.cancelled, (try cursor.terminalReceipt(i)).outcome);
    try d.advance(renderer.renderFrame(), 0);
    try std.testing.expectEqual(@as(u64, 0), d.selectors[0].revision);
    try d.targetEntryReceipt(try cursor.terminalReceipt(target_index), 0);
    try std.testing.expectEqual(@as(u64, if (point == 6) 1 else 0), d.selectors[0].revision);
    try std.testing.expectEqual(@as(u32, if (point == 6) 3 else 0), d.committed_segment);
    try std.testing.expectError(error.InvalidState, d.targetEntryReceipt(try cursor.terminalReceipt(target_index), 0));
    try control.releaseSchedule(block);
    try tick(control);
    // Cancellation fences never imply release of an already audible group.
    // Stop any actual retained group using a fresh plan and current fence IDs.
    var stops: [4]runtime.ScheduledCommand = undefined;
    var count: usize = 0;
    const stop_frame = try control.earliestPlanFrame();
    for (groups) |group| if (renderer.musicGroup(group)) |current| {
        if (current.state != .playing) continue;
        var phase_token = token(3, 1);
        phase_token.transport_epoch = @enumFromInt(control.scheduled.transport_epoch);
        phase_token.asset_generation = @enumFromInt(control.scheduled.asset_generation);
        stops[count] = .{ .identity = .{ .command_id = 100 + count, .token = phase_token, .phase_order = 0, .execute_frame = stop_frame, .group_id = 1 }, .payload = .{ .group_stop = .{ .group = group, .release_frames = 0 } } };
        count += 1;
    };
    if (count > 0) {
        const stop_block = try control.prepareSchedule(stop_frame, stop_frame + 64, stops[0..count]);
        try control.submitSchedule(stop_block);
        try tick(control);
        runTo(renderer, stop_frame + 2);
        const stopped = (try control.scheduleResult(stop_block)).?;
        for (stopped.receipts[0..stopped.count]) |receipt| try std.testing.expectEqual(trace.Result.success, receipt.result);
        try control.releaseSchedule(stop_block);
        try tick(control);
    }
}

fn exerciseTempoMeterHandoffs(media: *media_fixture.LongMedia, service: *streaming.Service, positions: *media_fixture.Positions, handles: [3]streaming.Handle) !void {
    for (0..3) |variant| {
        const g = try Graph.create(media.tables(), 2);
        defer g.destroy();
        const changed_tempo = variant != 1;
        const changed_meter = variant != 0;
        const compiled = try tempo_compiler.compile(a, .{
            .header = .{ .key = .{ .id = 90 }, .ppq = 9600 },
            .regions = &.{
                .{ .start_tick = 0, .end_tick = 38400 },
                .{ .start_tick = 38400, .end_tick = media_fixture.ticks_120_bpm_ppq_9600, .start_milli_bpm = if (changed_tempo) 240000 else 120000, .end_milli_bpm = if (changed_tempo) 240000 else 120000 },
            },
            .meters = if (changed_meter) &.{ .{}, .{ .tick = 38400, .numerator = 3 } } else &.{.{}},
        }, .{});
        g.tempo.deinit();
        g.tempo = compiled;
        const map = try g.tempo.map();
        // Each segment is the admitted prefix of the genuine longer Sound.
        // Its physical extent matches this compiled tempo, including handoff.
        for (&g.segments) |*segment| segment.frames = map.tempo.total_frames;
        for (&g.cues) |*cue| cue.frame = try map.frameAtTick(cue.tick);
        const solver = try a.create(planner.Planner);
        defer a.destroy(solver);
        try std.testing.expectError(error.InvalidMusicGraph, solver.init(a, g.tables(), .{}, 1, 1));
        g.paths[0].handoff = .tempo_handoff;
        const t = g.tables();
        try solver.init(a, t, .{}, 1, 1);
        defer solver.deinit();
        const d = try newDirector(t);
        defer a.destroy(d);
        var decisions = selectors.Trace.disabled(.{ .kind = .rule_candidate, .context = 1, .asset_generation = 1, .transport_epoch = 1 });
        const intent = try desire(d, 1, 11, &decisions);
        const snapshot = try a.create(planner.ReadinessSnapshot);
        defer a.destroy(snapshot);
        try snapshot.collect(service, &.{
            .{ .sound = media.sound().key.id, .layer = 111, .segment = 101, .cue = 201, .source_cursor = 0, .handle = handles[0] },
            .{ .sound = media.sound().key.id, .layer = 112, .segment = 102, .cue = 203, .source_cursor = 0, .handle = handles[1] },
            .{ .sound = media.sound().key.id, .layer = 113, .segment = 103, .cue = 205, .source_cursor = 0, .handle = handles[2] },
        }, positions.next(), 1, intent.request_epoch);
        const result = try a.create(planner.TransitionPlan);
        defer a.destroy(result);
        var log = planner.PlannerTrace.disabled();
        const q: planner.Query = .{ .intent = intent, .source_segment = 100, .source_clock = clock.Clock.init(map, 0), .request_position = .{ .accepted_control_frame = 1, .control_tick = 1, .input_order = 0 }, .position = snapshot.observations[0].position, .frontier = .{ .earliest_submit_frame = 2 }, .context = 1, .asset_generation = 1, .transport_epoch = 1, .plan_id = 1, .plan_epoch = 1, .readiness = snapshot };
        try solver.plan(q, result, &log);
        try solver.verifyPcm(q, result);
        try std.testing.expectEqual(@as(u64, 96000), result.execute_frame);
        try std.testing.expectEqual(@as(u64, 101000), result.target_start_frame);
        try std.testing.expectEqual(@as(u16, 3), result.phases.count);
        try std.testing.expectEqual(@as(u64, 0), d.selectors[0].revision);
    }
}

fn exerciseExactQueryTie(media: *media_fixture.LongMedia, service: *streaming.Service, positions: *media_fixture.Positions, handle: streaming.Handle) !void {
    const g = try Graph.create(media.tables(), 0);
    defer g.destroy();
    g.rules[0].paths.count = 2;
    var t = g.tables();
    t.transition_paths = &.{ g.paths[0], .{ .key = .{ .id = 301 }, .source_exit = 0, .target_entry = 5, .handoff = .hard_cut } };
    const d = try newDirector(t);
    defer a.destroy(d);
    var decisions = selectors.Trace.disabled(.{ .kind = .rule_candidate, .context = 1, .asset_generation = 1, .transport_epoch = 1 });
    const intent = try desire(d, 1, 11, &decisions);
    const snapshot = try a.create(planner.ReadinessSnapshot);
    defer a.destroy(snapshot);
    try snapshot.collect(service, &.{.{ .sound = media.sound().key.id, .layer = 113, .segment = 103, .cue = 205, .source_cursor = 0, .handle = handle }}, positions.next(), 1, intent.request_epoch);
    const solver = try a.create(planner.Planner);
    defer a.destroy(solver);
    try solver.init(a, t, .{}, 1, 1);
    defer solver.deinit();
    const result = try a.create(planner.TransitionPlan);
    defer a.destroy(result);
    var log = planner.PlannerTrace.disabled();
    const q: planner.Query = .{ .intent = intent, .source_segment = 100, .source_clock = clock.Clock.init(try g.tempo.map(), 0), .request_position = .{ .accepted_control_frame = 1, .control_tick = 1, .input_order = 0 }, .position = snapshot.observations[0].position, .frontier = .{ .earliest_submit_frame = 2 }, .context = 1, .asset_generation = 1, .transport_epoch = 1, .plan_id = 1, .plan_epoch = 1, .readiness = snapshot };
    try std.testing.expectError(error.InvalidMusicGraph, solver.plan(q, result, &log));
    try std.testing.expectEqual(@as(u64, 0), solver.last_plan_id);
    try std.testing.expectEqual(@as(u64, 0), d.selectors[0].revision);
}

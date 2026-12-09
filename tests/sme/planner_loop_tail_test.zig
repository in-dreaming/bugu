//! Pure Planner contract tests. These value fixtures exercise rejection and
//! canonical proof identity; real Worker/Control/Render evidence is separate.
const std = @import("std");
const planner = @import("sme-planner");
const bank = @import("sme-bank");
const tempo = @import("sme-tempo");
const clock = @import("sme-clock");
const streaming = @import("sme-streaming");
const s = bank.schema;
const a = std.testing.allocator;
const t = std.testing;

const Fixture = struct {
    compiled: tempo.Compiled,
    segments: [2]s.Segment,
    sounds: [8]s.Sound,
    layers: [8]s.Layer,
    chunks: [16]s.Chunk,
    cues: [2]s.Cue,
    rules: [1]s.Transition,
    paths: [1]s.TransitionPath,
    snapshot: planner.LiveSourceTailSnapshot,
    readiness: planner.ReadinessSnapshot,
    fn create(interior: bool, crossing: bool) !*Fixture {
        const f = try a.create(Fixture);
        errdefer a.destroy(f);
        const first: u64 = if (interior) 1200 else 0;
        const end: u64 = if (interior) 3600 else 4800;
        const exit: u64 = if (interior) 3200 else 4480;
        const fade: u32 = if (crossing) 640 else @intCast(end - exit);
        f.compiled = try tempo.compile(a, .{
            .header = .{ .key = .{ .id = 90 }, .ppq = 960, .loop_present = 1, .loop_start_tick = first / 5, .loop_end_tick = end / 5 },
            .regions = &.{.{ .start_tick = 0, .end_tick = 960, .start_milli_bpm = 600000, .end_milli_bpm = 600000 }},
            .meters = &.{.{ .numerator = 1, .denominator = 16 }},
        }, .{});
        errdefer f.compiled.deinit();
        for (&f.segments, 0..) |*segment, i| segment.* = .{ .key = .{ .id = 100 + i }, .frames = 4800, .loop_start = first, .loop_end = end, .storage = .streaming, .layers = .{ .first = @intCast(i * 4), .count = 4 } };
        for (&f.sounds, &f.layers, 0..) |*sound, *layer, i| {
            sound.* = .{ .key = .{ .id = 200 + i }, .frames = 4800, .storage = .streaming, .audio_hash = @splat(@intCast(i + 1)), .chunks = .{ .first = @intCast(i * 2), .count = 2 } };
            layer.* = .{ .key = .{ .id = 300 + i }, .segment = @intCast(i / 4), .sound = @intCast(i) };
            f.chunks[i * 2] = .{ .sound = @intCast(i), .first_frame = 0, .frame_count = 2400 };
            f.chunks[i * 2 + 1] = .{ .sound = @intCast(i), .first_frame = 2400, .frame_count = 2400 };
        }
        f.cues = .{ .{ .key = .{ .id = 400 }, .segment = 0, .kind = .exit, .tick = exit / 5, .frame = exit, .tail_frames = fade }, .{ .key = .{ .id = 401 }, .segment = 1, .kind = .entry } };
        f.rules = .{.{ .key = .{ .id = 500 }, .from = 0, .to = 1, .source_exit = 0, .target_entry = 1, .paths = .{ .count = 1 }, .sync = .authored_exit_cue, .fade_ticks = fade / 5, .overlap_frames = fade }};
        f.paths = .{.{ .key = .{ .id = 600 }, .source_exit = 0, .target_entry = 1 }};
        const cursor = exit - 80;
        const epoch: u64 = 3;
        const consumed = cursor + epoch * (end - first);
        f.snapshot = .{ .complete = true, .count = 4, .context = 1, .asset_generation = 1, .transport_epoch = 1, .source_segment = 100, .group = .{ .index = 2, .generation = 7, .stable_id = 7 }, .source_incarnation = 1, .position = .{ .accepted_control_frame = consumed, .control_tick = 10, .input_order = 9 }, .observed_frame = consumed, .cursor = cursor, .loop_epoch = epoch, .loop = .{ .start = first, .end = end }, .observation_sequence = 12, .playing = true };
        f.readiness = .{ .complete = true, .count = 8 };
        for (0..8) |i| {
            const identity: streaming.SourceIdentity = .{ .asset = 200 + i, .asset_generation = 1, .transport_epoch = 1, .stream_generation = i + 1, .profile_id = 1, .profile_hash = streaming.release_profile.hash(), .encoded_hash = f.sounds[i].audio_hash, .start_cursor = 0, .start_loop_epoch = 0, .frame_count = 4800, .channels = 1, .minimum_playable_frames = 512, .loop = .{ .start = first, .end = end } };
            const handle: streaming.Handle = .{ .index = @intCast(i), .generation = i + 1 };
            f.readiness.bindings[i] = .{ .sound = 200 + i, .layer = 300 + i, .segment = 100 + i / 4, .cue = 400 + i / 4, .source_cursor = 0, .handle = handle };
            f.readiness.identities[i] = identity;
            f.readiness.failures[i] = .none;
            const pcm_start = if (i < 4) cursor else 0;
            f.readiness.observations[i] = .{ .position = f.snapshot.position, .payload = .{ .readiness_snapshot = .{
                .facts = .{ .context = 1, .asset = 200 + i, .generation = 1, .transport_epoch = 1, .control_epoch = 1, .snapshot_version = 1, .profile = 1, .profile_hash = streaming.release_profile.hash(), .resident_chunk_first = 0, .resident_chunk_count = 0, .pcm_start = pcm_start, .pcm_end = end, .available_frames = end - pcm_start, .queued_bytes = 0, .queued_frames = 0, .backlog_frames = 0, .backlog_jobs = 0, .throughput_pcm_frames_per_second = null, .measurement_version = 1 },
                .expected = .{ .estimated_ready_frame = consumed, .watermark_frames = end - pcm_start, .deadline_frame = consumed, .ready = true },
            } } };
            if (i < 4) f.snapshot.layers[i] = .{ .layer = 300 + i, .sound = 200 + i, .handle = handle, .identity = identity, .consumed = consumed, .control_consumed = consumed, .visible_produced = consumed + 80 + fade, .capacity_frames = 8192, .real = true, .gated = true, .stopped = false, .references = 1, .failure = .none };
        }
        return f;
    }
    fn destroy(f: *Fixture) void {
        f.compiled.deinit();
        a.destroy(f);
    }
    fn tables(f: *Fixture) s.Tables {
        var value = f.compiled.tables;
        value.segments = &f.segments;
        value.sounds = &f.sounds;
        value.layers = &f.layers;
        value.chunks = &f.chunks;
        value.cues = &f.cues;
        value.transitions = &f.rules;
        value.transition_paths = &f.paths;
        value.states = &.{ .{ .key = .{ .id = 10 } }, .{ .key = .{ .id = 11 } } };
        value.selectors = &.{.{ .key = .{ .id = 20 } }};
        return value;
    }
    fn query(f: *Fixture, live: bool) !planner.Query {
        return .{ .intent = .{ .request_id = 1, .from = 10, .to = 11, .selector = 20, .resolved_segment = 101, .priority = 1, .rule_id = 500, .request_epoch = 1, .selector_epoch = 1 }, .source_segment = 100, .source_group = 7, .source_clock = clock.Clock.init(try f.compiled.map(), 0), .request_position = f.snapshot.position, .position = f.snapshot.position, .frontier = .{ .earliest_submit_frame = f.snapshot.observed_frame + 1 }, .context = 1, .asset_generation = 1, .transport_epoch = 1, .plan_id = 1, .plan_epoch = 1, .readiness = &f.readiness, .source_tail_pcm_mode = if (live) .live_one_loop else .contiguous, .live_source_tail = if (live) &f.snapshot else null };
    }
};
fn issue(solver: *planner.Planner, q: planner.Query, out: *planner.TransitionPlan) !void {
    var rows: [4]planner.trace.ScheduleEntry = undefined;
    var log: planner.PlannerTrace = .{ .records = &rows };
    try solver.plan(q, out, &log);
}
fn rejected(result: anyerror!void) !void {
    if (result) |_| return error.ExpectedRejection else |_| {}
}

test "live one-loop proof covers four original handles and two physical chunk spans" {
    for ([_]bool{ false, true }) |interior| {
        const f = try Fixture.create(interior, true);
        defer f.destroy();
        var solver: planner.Planner = undefined;
        try solver.init(a, f.tables(), .{}, 1, 1);
        defer solver.deinit();
        const plan = try a.create(planner.TransitionPlan);
        defer a.destroy(plan);
        const q = try f.query(true);
        try issue(&solver, q, plan);
        try solver.verifyPcm(q, plan);
        const obligation = plan.source_tail_obligation.?;
        try t.expectEqual(@as(u16, 4), plan.readiness_count);
        try t.expectEqual(@as(u16, 12), plan.required_chunks.count);
        try t.expectEqual(@as(u16, 3), plan.phases.count);
        try t.expectEqual(@as(u64, 640), plan.fade_frames);
        try t.expectEqual(@as(u64, 3), obligation.onset.loop_epoch);
        try t.expectEqual(@as(u64, 4), obligation.terminal.loop_epoch);
        try t.expectEqual(if (interior) @as(u64, 1440) else 320, obligation.terminal.cursor);
        try t.expect(obligation.layers[0].consumed > 8192);
        for (obligation.layers, 0..) |layer, i| {
            try t.expectEqualDeep(f.snapshot.layers[i].handle, layer.handle);
            try t.expectEqual(layer.consumed + 80, layer.onset_ordinal);
            try t.expectEqual(layer.onset_ordinal + 640, layer.end_ordinal);
        }
        for (plan.phases.slice()) |phase| if (phase.kind == .source_stop) try t.expectEqual(obligation.terminal.cursor, phase.source_cursor);
        try t.expect(@sizeOf(planner.LiveSourceTailObligation) <= 512);
        try t.expectEqual(@as(usize, 72), @sizeOf(planner.ReadinessReference));
    }
}

test "live proof rejects mutated issued coordinates identities and newer snapshot" {
    const f = try Fixture.create(true, true);
    defer f.destroy();
    var solver: planner.Planner = undefined;
    try solver.init(a, f.tables(), .{}, 1, 1);
    defer solver.deinit();
    const plan = try a.create(planner.TransitionPlan);
    defer a.destroy(plan);
    const changed = try a.create(planner.TransitionPlan);
    defer a.destroy(changed);
    const q = try f.query(true);
    try issue(&solver, q, plan);
    var changed_query = q;
    changed_query.position.input_order += 1;
    try t.expectError(error.InvalidState, solver.verifyPcm(changed_query, plan));
    inline for (.{ "version", "count", "source_incarnation", "observed_frame" }) |field| {
        changed.* = plan.*;
        @field(changed.source_tail_obligation.?, field) += 1;
        try rejected(solver.verifyPcm(q, changed));
    }
    inline for (.{ "observed", "onset", "terminal" }) |coordinate| inline for (.{ "cursor", "loop_epoch" }) |field| {
        changed.* = plan.*;
        @field(@field(changed.source_tail_obligation.?, coordinate), field) += 1;
        try rejected(solver.verifyPcm(q, changed));
    };
    inline for (.{ "index", "generation", "stable_id" }) |field| {
        changed.* = plan.*;
        @field(changed.source_tail_obligation.?.group, field) += 1;
        try rejected(solver.verifyPcm(q, changed));
    }
    inline for (.{ "layer", "sound", "consumed", "onset_ordinal", "end_ordinal" }) |field| {
        changed.* = plan.*;
        @field(changed.source_tail_obligation.?.layers[3], field) += 1;
        try rejected(solver.verifyPcm(q, changed));
    }
    changed.* = plan.*;
    changed.source_tail_obligation.?.layers[3].handle.generation += 1;
    try rejected(solver.verifyPcm(q, changed));
    changed.* = plan.*;
    changed.source_tail_obligation.?.snapshot_digest[0] ^= 1;
    try rejected(solver.verifyPcm(q, changed));
    const original = f.snapshot;
    f.snapshot.layers[3].visible_produced += 1;
    try rejected(solver.verifyPcm(q, plan));
    f.snapshot = original;
    f.snapshot.position.input_order += 1;
    try rejected(solver.verifyPcm(q, plan));
    f.snapshot = original;
    f.snapshot.layers[3].identity.profile_hash[0] ^= 1;
    try rejected(solver.verifyPcm(q, plan));
    f.snapshot = original;
    f.snapshot.layers[3].identity.encoded_hash[0] ^= 1;
    try rejected(solver.verifyPcm(q, plan));
    f.snapshot = original;
    inline for (.{ "context", "asset_generation", "transport_epoch", "source_segment", "source_incarnation", "observed_frame", "cursor", "loop_epoch" }) |field| {
        @field(f.snapshot, field) += 1;
        try rejected(solver.verifyPcm(q, plan));
        f.snapshot = original;
    }
    // A different, still-even observation generation is a newer snapshot,
    // even if all its coordinates and playable ordinals happen to be equal.
    f.snapshot.observation_sequence += 2;
    try rejected(solver.verifyPcm(q, plan));
    f.snapshot = original;
    inline for (.{ "index", "generation", "stable_id" }) |field| {
        @field(f.snapshot.group, field) += 1;
        try rejected(solver.verifyPcm(q, plan));
        f.snapshot = original;
    }
    inline for (.{ "layer", "sound", "consumed", "control_consumed", "capacity_frames", "references" }) |field| {
        @field(f.snapshot.layers[3], field) += 1;
        try rejected(solver.verifyPcm(q, plan));
        f.snapshot = original;
    }
    inline for (.{ "real", "gated", "stopped" }) |field| {
        @field(f.snapshot.layers[3], field) = !@field(f.snapshot.layers[3], field);
        try rejected(solver.verifyPcm(q, plan));
        f.snapshot = original;
    }
    inline for (.{ "asset", "asset_generation", "transport_epoch", "stream_generation", "profile_id", "start_cursor", "start_loop_epoch", "frame_count", "channels", "minimum_playable_frames" }) |field| {
        @field(f.snapshot.layers[3].identity, field) += 1;
        try t.expect(!std.mem.eql(u8, &(try original.digest()), &(try f.snapshot.digest())));
        try rejected(solver.verifyPcm(q, plan));
        f.snapshot = original;
    }
    f.snapshot.layers[3].identity.loop.?.start += 1;
    try rejected(solver.verifyPcm(q, plan));
    f.snapshot = original;
    f.snapshot.layers[3].identity.loop.?.end -= 1;
    try rejected(solver.verifyPcm(q, plan));
    f.snapshot = original;
    try solver.verifyPcm(q, plan);
}

test "source tail needs visible post-seam PCM and cannot use an ETA or later epoch" {
    const f = try Fixture.create(true, true);
    defer f.destroy();
    var solver: planner.Planner = undefined;
    try solver.init(a, f.tables(), .{}, 1, 1);
    defer solver.deinit();
    const plan = try a.create(planner.TransitionPlan);
    defer a.destroy(plan);
    var q = try f.query(true);
    f.snapshot.layers[3].visible_produced -= 1;
    try t.expectError(error.TargetNotResident, issue(&solver, q, plan));
    f.snapshot.layers[3].visible_produced += 1;
    f.snapshot.layers[3].control_consumed -= 1;
    try t.expectError(error.TargetNotResident, issue(&solver, q, plan));
    f.snapshot.layers[3].control_consumed += 1;
    f.snapshot.count = 3;
    try rejected(issue(&solver, q, plan));
    f.snapshot.count = 4;
    f.snapshot.loop_epoch += 1;
    try rejected(issue(&solver, q, plan));
    f.snapshot.loop_epoch -= 1;
    q.source_tail_pcm_mode = .contiguous;
    q.live_source_tail = null;
    try rejected(issue(&solver, q, plan));
    q.source_tail_pcm_mode = .live_one_loop;
    try rejected(issue(&solver, q, plan));
    q.live_source_tail = &f.snapshot;
    q.source_tail_pcm_mode = @enumFromInt(255);
    try t.expectError(error.UnsupportedCapability, issue(&solver, q, plan));
}

// Move a pure observation fixture coherently without changing stream identity.
fn moveSnapshot(f: *Fixture, cursor: u64, epoch: u64) void {
    const length = f.snapshot.loop.?.end - f.snapshot.loop.?.start;
    const frame = cursor + epoch * length;
    const advance = frame - f.snapshot.observed_frame;
    f.snapshot.cursor = cursor;
    f.snapshot.loop_epoch = epoch;
    f.snapshot.observed_frame = frame;
    f.snapshot.position.accepted_control_frame = frame;
    f.snapshot.position.control_tick += 1;
    f.snapshot.observation_sequence += 2;
    for (&f.snapshot.layers) |*layer| {
        layer.consumed += advance;
        layer.control_consumed = layer.consumed;
        layer.visible_produced = layer.consumed + 6000;
    }
    for (f.readiness.observations[0..f.readiness.count], 0..) |*input, i| {
        input.position = f.snapshot.position;
        if (i < 4) {
            const facts = &input.payload.readiness_snapshot.facts;
            facts.pcm_start = cursor;
            facts.available_frames = facts.pcm_end - cursor;
        }
    }
}
test "legal next-epoch onset waits then same request succeeds with fresh source observation" {
    inline for (.{ false, true }) |after_exit| {
        const f = try Fixture.create(true, true);
        defer f.destroy();
        var solver: planner.Planner = undefined;
        try solver.init(a, f.tables(), .{}, 1, 1);
        defer solver.deinit();
        const plan = try a.create(planner.TransitionPlan);
        defer a.destroy(plan);
        if (after_exit) {
            moveSnapshot(f, 3280, 3);
        } else {
            for (&f.snapshot.layers) |*layer| layer.visible_produced = layer.consumed + 6000;
        }
        var q = try f.query(true);
        if (!after_exit) q.frontier.earliest_submit_frame = f.snapshot.observed_frame + 81;
        try t.expectError(error.TargetNotResident, issue(&solver, q, plan));
        try t.expectEqual(@as(u64, 0), solver.last_plan_id);
        try t.expect(solver.scratch.source_tail_obligation == null);
        // A corrupt fourth source cannot hide behind the first three sources'
        // otherwise retryable future-epoch candidate.
        f.snapshot.layers[3].consumed += 1;
        f.snapshot.layers[3].control_consumed += 1;
        try t.expectError(error.InvalidState, issue(&solver, q, plan));
        f.snapshot.layers[3].consumed -= 1;
        f.snapshot.layers[3].control_consumed -= 1;
        f.snapshot.loop_epoch += 1;
        try t.expectError(error.InvalidState, issue(&solver, q, plan));
        f.snapshot.loop_epoch -= 1;
        const original_request = q.request_position;
        moveSnapshot(f, 1280, 4);
        q = try f.query(true);
        q.request_position = original_request;
        try issue(&solver, q, plan);
        try solver.verifyPcm(q, plan);
        try t.expectEqual(@as(u64, 4), plan.source_tail_obligation.?.onset.loop_epoch);
        try t.expectEqual(@as(u64, 5), plan.source_tail_obligation.?.terminal.loop_epoch);
        try t.expectEqual(@as(u64, 12800), plan.execute_frame);
    }
}

// Independent legacy byte traversal: intentionally unaware of extension values.
fn legacyHash(h: *std.crypto.hash.sha2.Sha256, value: anytype) void {
    const T = @TypeOf(value);
    switch (@typeInfo(T)) {
        .int => {
            var bytes: [@sizeOf(T)]u8 = undefined;
            std.mem.writeInt(T, &bytes, value, .little);
            h.update(&bytes);
        },
        .bool => h.update(&.{@intFromBool(value)}),
        .@"enum" => legacyHash(h, @intFromEnum(value)),
        .optional => {
            legacyHash(h, value != null);
            if (value) |inner| legacyHash(h, inner);
        },
        .@"struct" => inline for (std.meta.fields(T)) |field| legacyHash(h, @field(value, field.name)),
        .array => for (value) |item| legacyHash(h, item),
        else => @compileError("unexpected legacy field"),
    }
}
fn legacyDigest(value: *const planner.TransitionPlan) [32]u8 {
    var h = std.crypto.hash.sha2.Sha256.init(.{});
    inline for (std.meta.fields(planner.TransitionPlan)) |field| {
        if (comptime !std.mem.eql(u8, field.name, "phases") and !std.mem.eql(u8, field.name, "required_chunks") and !std.mem.eql(u8, field.name, "readiness") and !std.mem.eql(u8, field.name, "source_tail_pcm_mode") and !std.mem.eql(u8, field.name, "source_tail_obligation")) legacyHash(&h, @field(value.*, field.name));
    }
    legacyHash(&h, value.phases.count);
    for (value.phases.slice()) |phase| legacyHash(&h, phase);
    legacyHash(&h, value.required_chunks.count);
    for (value.required_chunks.slice()) |chunk| legacyHash(&h, chunk);
    for (value.readiness[0..value.readiness_count]) |reference| legacyHash(&h, reference);
    var result: [32]u8 = undefined;
    h.final(&result);
    return result;
}
test "default exact seam preserves old stop cursor and exact legacy digest bytes" {
    const f = try Fixture.create(true, false);
    defer f.destroy();
    var solver: planner.Planner = undefined;
    try solver.init(a, f.tables(), .{}, 1, 1);
    defer solver.deinit();
    const plan = try a.create(planner.TransitionPlan);
    defer a.destroy(plan);
    const q = try f.query(false);
    try issue(&solver, q, plan);
    try solver.verifyPcm(q, plan);
    try t.expectEqual(planner.SourceTailPcmMode.contiguous, plan.source_tail_pcm_mode);
    try t.expect(plan.source_tail_obligation == null);
    try t.expectEqual(@as(u16, 8), plan.readiness_count);
    for (plan.phases.slice()) |phase| if (phase.kind == .source_stop) try t.expectEqual(@as(u64, 3600), phase.source_cursor);
    try t.expectEqualSlices(u8, &legacyDigest(plan), &solver.issued[0].digest);
}

test "checked source coordinates reject epoch overflow and invalid loop" {
    const f = try Fixture.create(true, true);
    defer f.destroy();
    var identity = f.snapshot.layers[0].identity;
    identity.start_loop_epoch = std.math.maxInt(u64);
    identity.start_cursor = 3200;
    try t.expectError(error.ArithmeticOverflow, planner.sourceTailCoordinate(identity, 400));
    identity.loop.?.start = identity.loop.?.end;
    try t.expectError(error.InvalidState, planner.sourceTailCoordinate(identity, 0));
    f.snapshot.count = 5;
    try t.expectError(error.InvalidState, f.snapshot.digest());
}

// Baseline fields are explicit so the measurement includes actual compiler
// padding without depending on the removed Zig 0.16 @Type builtin.
const LegacyQuery = struct {
    intent: @FieldType(planner.Query, "intent"),
    source_segment: @FieldType(planner.Query, "source_segment"),
    source_group: @FieldType(planner.Query, "source_group"),
    source_clock: @FieldType(planner.Query, "source_clock"),
    request_position: @FieldType(planner.Query, "request_position"),
    position: @FieldType(planner.Query, "position"),
    frontier: @FieldType(planner.Query, "frontier"),
    context: @FieldType(planner.Query, "context"),
    asset_generation: @FieldType(planner.Query, "asset_generation"),
    transport_epoch: @FieldType(planner.Query, "transport_epoch"),
    plan_id: @FieldType(planner.Query, "plan_id"),
    plan_epoch: @FieldType(planner.Query, "plan_epoch"),
    plan_id_floor: @FieldType(planner.Query, "plan_id_floor"),
    readiness: @FieldType(planner.Query, "readiness"),
    fill_pcm_mode: @FieldType(planner.Query, "fill_pcm_mode"),
};
const LegacyPlan = struct {
    version: @FieldType(planner.TransitionPlan, "version"),
    bank_build_id: @FieldType(planner.TransitionPlan, "bank_build_id"),
    request_position: @FieldType(planner.TransitionPlan, "request_position"),
    planning_position: @FieldType(planner.TransitionPlan, "planning_position"),
    planning_frontier: @FieldType(planner.TransitionPlan, "planning_frontier"),
    source_anchor_render: @FieldType(planner.TransitionPlan, "source_anchor_render"),
    source_anchor_elapsed: @FieldType(planner.TransitionPlan, "source_anchor_elapsed"),
    source_device_epoch: @FieldType(planner.TransitionPlan, "source_device_epoch"),
    source_tempo_id: @FieldType(planner.TransitionPlan, "source_tempo_id"),
    plan_id: @FieldType(planner.TransitionPlan, "plan_id"),
    plan_epoch: @FieldType(planner.TransitionPlan, "plan_epoch"),
    request_id: @FieldType(planner.TransitionPlan, "request_id"),
    request_epoch: @FieldType(planner.TransitionPlan, "request_epoch"),
    selector_epoch: @FieldType(planner.TransitionPlan, "selector_epoch"),
    rule_id: @FieldType(planner.TransitionPlan, "rule_id"),
    from_state: @FieldType(planner.TransitionPlan, "from_state"),
    to_state: @FieldType(planner.TransitionPlan, "to_state"),
    source_group: @FieldType(planner.TransitionPlan, "source_group"),
    source_segment: @FieldType(planner.TransitionPlan, "source_segment"),
    target_segment: @FieldType(planner.TransitionPlan, "target_segment"),
    source_exit_cue: @FieldType(planner.TransitionPlan, "source_exit_cue"),
    target_entry_cue: @FieldType(planner.TransitionPlan, "target_entry_cue"),
    fill_route: @FieldType(planner.TransitionPlan, "fill_route"),
    path_id: @FieldType(planner.TransitionPlan, "path_id"),
    execute_frame: @FieldType(planner.TransitionPlan, "execute_frame"),
    target_start_frame: @FieldType(planner.TransitionPlan, "target_start_frame"),
    fill_start_frame: @FieldType(planner.TransitionPlan, "fill_start_frame"),
    fill_end_frame: @FieldType(planner.TransitionPlan, "fill_end_frame"),
    fade_frames: @FieldType(planner.TransitionPlan, "fade_frames"),
    asset_generation: @FieldType(planner.TransitionPlan, "asset_generation"),
    transport_epoch: @FieldType(planner.TransitionPlan, "transport_epoch"),
    sync: @FieldType(planner.TransitionPlan, "sync"),
    score: @FieldType(planner.TransitionPlan, "score"),
    phases: @FieldType(planner.TransitionPlan, "phases"),
    required_chunks: @FieldType(planner.TransitionPlan, "required_chunks"),
    readiness_count: @FieldType(planner.TransitionPlan, "readiness_count"),
    readiness: @FieldType(planner.TransitionPlan, "readiness"),
    requires_pcm_recheck: @FieldType(planner.TransitionPlan, "requires_pcm_recheck"),
    fill_pcm_mode: @FieldType(planner.TransitionPlan, "fill_pcm_mode"),
};
test "one-loop fixed layouts report actual compiler sizes and bounded deltas" {
    const plan_delta = @sizeOf(planner.TransitionPlan) - @sizeOf(LegacyPlan);
    try t.expect(@sizeOf(planner.LiveSourceTailObligation) <= 512);
    try t.expect(plan_delta <= 512);
    try t.expectEqual(@as(usize, 72), @sizeOf(planner.ReadinessReference));
    std.debug.print("\nloop-tail sizeof bytes: Query={d} (legacy={d}, delta={d}), Snapshot={d}, Obligation={d}, TransitionPlan={d} (legacy={d}, delta={d}), Planner={d}, two retained plans delta={d}\n", .{
        @sizeOf(planner.Query),                  @sizeOf(LegacyQuery),                      @sizeOf(planner.Query) - @sizeOf(LegacyQuery),
        @sizeOf(planner.LiveSourceTailSnapshot), @sizeOf(planner.LiveSourceTailObligation), @sizeOf(planner.TransitionPlan),
        @sizeOf(LegacyPlan),                     plan_delta,                                @sizeOf(planner.Planner),
        2 * plan_delta,
    });
}

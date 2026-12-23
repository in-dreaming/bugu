const std = @import("std");
const p = @import("sme-runtime-crossfade-projection");
const planner = @import("sme-planner");
const music = @import("music");
const s = @import("sme-bank").schema;
const t = std.testing;

const onset: u64 = 1000;
const duration: u32 = 120;
const exit_cursor: u64 = 480;
const target_frames: u64 = 10000;

fn token(phase: u64) music.PhaseToken {
    return .{ .context = @enumFromInt(11), .asset_generation = @enumFromInt(12), .transport_epoch = @enumFromInt(13), .plan_id = @enumFromInt(14), .plan_epoch = @enumFromInt(15), .phase_id = @enumFromInt(phase) };
}

fn originalPlan() planner.TransitionPlan {
    // Initialize unused bounded storage too, so whole-plan preservation is
    // checked without reading undefined fields or relying on struct padding.
    var plan = std.mem.zeroes(planner.TransitionPlan);
    plan.version = planner.algorithm_version;
    plan.bank_build_id = 20;
    plan.request_position = .{ .accepted_control_frame = 30, .control_tick = 1, .input_order = 2 };
    plan.planning_position = .{ .accepted_control_frame = 40, .control_tick = 3, .input_order = 4 };
    plan.planning_frontier = 50;
    plan.source_anchor_render = 5;
    plan.source_anchor_elapsed = 6;
    plan.source_device_epoch = 7;
    plan.source_tempo_id = 8;
    plan.plan_id = 14;
    plan.plan_epoch = 15;
    plan.request_id = 21;
    plan.request_epoch = 22;
    plan.selector_epoch = 23;
    plan.rule_id = 24;
    plan.from_state = 25;
    plan.to_state = 26;
    plan.source_group = 27;
    plan.source_segment = 28;
    plan.target_segment = 29;
    plan.source_exit_cue = 30;
    plan.target_entry_cue = 31;
    plan.fill_route = null;
    plan.path_id = 32;
    plan.execute_frame = onset;
    plan.target_start_frame = onset;
    plan.fade_frames = duration;
    plan.asset_generation = 12;
    plan.transport_epoch = 13;
    plan.sync = .authored_exit_cue;
    plan.phases.count = 3;
    plan.phases.items[0] = .{ .token = token(1), .kind = .source_tail, .segment = 28, .cue = 30, .execute_frame = onset, .end_frame = onset + duration, .source_cursor = exit_cursor, .tempo_span = 4 };
    plan.phases.items[1] = .{ .token = token(2), .kind = .target_entry, .segment = 29, .cue = 31, .execute_frame = onset, .end_frame = onset + target_frames, .source_cursor = 0, .tempo_span = 5 };
    plan.phases.items[2] = .{ .token = token(3), .kind = .source_stop, .segment = 28, .cue = 30, .execute_frame = onset + duration, .end_frame = onset + duration, .source_cursor = exit_cursor + duration, .tempo_span = 4 };
    plan.required_chunks.count = 1;
    plan.required_chunks.items[0] = .{ .sound = 55, .chunk_index = 3, .first_frame = 400, .end_frame = 800, .deadline_frame = onset, .phase_mask = 1 };
    plan.readiness_count = 1;
    plan.readiness[0] = .{ .sound = 55, .layer = 56, .segment = 28, .cue = 30, .occurrence = 0, .cursor = exit_cursor, .version = 57, .deadline_frame = onset, .required_pcm_frames = duration };
    plan.requires_pcm_recheck = true;
    return plan;
}

const Fixture = struct {
    transitions: [1]s.Transition = .{.{ .key = .{ .id = 24 }, .source_exit = 0, .target_entry = 1, .fade_ticks = 12, .overlap_frames = duration, .paths = .{ .count = 1 }, .sync = .authored_exit_cue }},
    paths: [1]s.TransitionPath = .{.{ .key = .{ .id = 32 }, .source_exit = 0, .target_entry = 1, .handoff = .continuous }},
    cues: [2]s.Cue = .{
        .{ .key = .{ .id = 30 }, .segment = 0, .kind = .exit, .frame = exit_cursor, .tail_frames = duration },
        .{ .key = .{ .id = 31 }, .segment = 1, .kind = .entry },
    },
    segments: [2]s.Segment = .{
        .{ .key = .{ .id = 28 }, .frames = target_frames },
        .{ .key = .{ .id = 29 }, .frames = target_frames },
    },
    fn input(self: *const Fixture) p.Input {
        return .{
            .binding = .{ .transition_id = 24, .curve = .linear },
            .tables = .{ .transitions = &self.transitions, .transition_paths = &self.paths, .cues = &self.cues, .segments = &self.segments },
            .bank_build_id = 20,
            .context = 11,
            .asset_generation = 12,
            .transport_epoch = 13,
            .source_group = .{ .index = 7, .generation = 99, .stable_id = 27 },
            .source_segment = 28,
            .target_segment = 29,
            .source_exit_cursor = exit_cursor,
            .source_loop_epoch = 3,
        };
    }
};

fn setDuration(plan: *planner.TransitionPlan, f: *Fixture, frames: u32) void {
    plan.fade_frames = frames;
    plan.phases.items[0].end_frame = onset + frames;
    plan.phases.items[2].execute_frame = onset + frames;
    plan.phases.items[2].end_frame = onset + frames;
    plan.phases.items[2].source_cursor = exit_cursor + frames;
    f.transitions[0].overlap_frames = frames;
    f.cues[0].tail_frames = frames;
}

test "linear projection preserves the complete original plan and its source proof endpoints" {
    const f: Fixture = .{};
    const original = originalPlan();
    const before = original;
    const projected = try p.project(&original, f.input());
    try t.expectEqualDeep(before, original);
    try t.expectEqual(p.Kind.bound_linear_direct, projected.kind);
    try t.expectEqual(@as(u16, 1), projected.phases.count);
    try t.expectEqualDeep(original.phases.items[1], projected.phases.items[0]);
    try t.expectEqualDeep(original.phases.items[0], projected.source.tail);
    try t.expectEqualDeep(original.phases.items[2], projected.source.stop);
    try t.expectEqualDeep(f.input().source_group, projected.source.group);
    try t.expectEqual(f.input().source_loop_epoch, projected.source.loop_epoch);
    try t.expectEqual(onset, projected.onset_frame);
    try t.expectEqual(onset + duration, projected.fade_end_frame);
    try t.expectEqual(duration, projected.fade_frames);
    try t.expectEqualDeep(token(2), projected.identity.target_token);
    inline for (.{ "version", "bank_build_id", "request_id", "request_epoch", "selector_epoch", "rule_id", "path_id", "from_state", "to_state", "target_segment", "target_entry_cue" }) |field| {
        try t.expectEqual(@field(original, field), @field(projected.identity, field));
    }
}

test "linear execution cursor has index zero with original phase ID two and only one real receipt" {
    const f: Fixture = .{};
    const original = originalPlan();
    const projected = try p.project(&original, f.input());
    var execution = try planner.PlanCursor.init(projected.phases);
    try t.expectEqual(@as(u64, 2), execution.phases.items[0].token.phase_id.value());
    try t.expectEqual(@as(u64, 0), execution.phases.items[0].stop_segment);
    // Generic planning still retains its ordinary three-phase receipt ledger.
    var generic = try planner.PlanCursor.init(original.phases);
    try t.expectEqual(@as(u16, 3), generic.phases.count);
    try execution.receipt(.{ .token = token(2), .outcome = .executed, .effective_frame = onset });
    try t.expect(execution.isTerminal());
    try t.expectEqual(@as(u16, 1), execution.executedCount());
    try t.expectError(error.InvalidState, execution.receipt(.{ .token = token(1), .outcome = .executed, .effective_frame = onset }));
    try t.expectError(error.InvalidState, execution.receipt(.{ .token = token(3), .outcome = .executed, .effective_frame = onset + duration }));
    try t.expectError(error.InvalidState, execution.receipt(.{ .token = token(2), .outcome = .executed, .effective_frame = onset }));
    try generic.receipt(.{ .token = token(2), .outcome = .executed, .effective_frame = onset });
    try t.expect(!generic.isTerminal());
}

test "linear projection requires explicit linear binding to this transition" {
    const f: Fixture = .{};
    const original = originalPlan();
    inline for (.{ @as(u8, 0), @as(u8, 3), @as(u8, 255) }) |curve| {
        var input = f.input();
        input.binding.curve = @enumFromInt(curve);
        try t.expectError(error.UnsupportedCapability, p.project(&original, input));
    }
    inline for (.{ @as(u64, 0), @as(u64, 999) }) |id| {
        var input = f.input();
        input.binding.transition_id = id;
        try t.expectError(error.InvalidState, p.project(&original, input));
    }
}

test "linear projection rejects all wrong phase counts kinds and order" {
    const f: Fixture = .{};
    inline for (.{ @as(u16, 0), @as(u16, 1), @as(u16, 2), @as(u16, 4), @as(u16, 65), std.math.maxInt(u16) }) |count| {
        var plan = originalPlan();
        plan.phases.count = count;
        try t.expectError(error.InvalidState, p.project(&plan, f.input()));
    }
    for (0..3) |index| inline for (std.meta.tags(planner.PhaseKind)) |kind| {
        var plan = originalPlan();
        if (plan.phases.items[index].kind != kind) {
            plan.phases.items[index].kind = kind;
            try t.expectError(error.InvalidState, p.project(&plan, f.input()));
        }
    };
    inline for (.{ .{ 0, 1 }, .{ 0, 2 }, .{ 1, 2 } }) |pair| {
        var plan = originalPlan();
        std.mem.swap(planner.Phase, &plan.phases.items[pair[0]], &plan.phases.items[pair[1]]);
        try t.expectError(error.InvalidState, p.project(&plan, f.input()));
    }
}

test "linear projection checks every full token field against owner and original identity" {
    const f: Fixture = .{};
    inline for (0..3) |index| inline for (comptime std.meta.fieldNames(music.PhaseToken)) |field| {
        inline for (.{ @as(u64, 0), @as(u64, 999) }) |bad| {
            var plan = originalPlan();
            @field(plan.phases.items[index].token, field) = @enumFromInt(bad);
            try t.expectError(error.InvalidState, p.project(&plan, f.input()));
        }
    };
    // Even changing all three tokens together cannot change the owner's epoch,
    // context or generation, or the plan's original identity.
    inline for (.{ "context", "transport_epoch", "asset_generation", "plan_id", "plan_epoch" }) |field| {
        var plan = originalPlan();
        for (plan.phases.items[0..3]) |*phase| @field(phase.token, field) = @enumFromInt(999);
        try t.expectError(error.InvalidState, p.project(&plan, f.input()));
    }
}

test "linear projection rejects wrong plan identities and independently known source facts" {
    const f: Fixture = .{};
    inline for (.{ "bank_build_id", "asset_generation", "transport_epoch", "plan_id", "plan_epoch", "source_segment", "target_segment", "rule_id", "path_id", "source_exit_cue", "target_entry_cue" }) |field| {
        var plan = originalPlan();
        @field(plan, field) += 1;
        try t.expectError(error.InvalidState, p.project(&plan, f.input()));
    }
    const original = originalPlan();
    inline for (.{ "bank_build_id", "context", "asset_generation", "transport_epoch", "source_segment", "target_segment", "source_exit_cursor" }) |field| {
        var input = f.input();
        @field(input, field) += 1;
        try t.expectError(error.InvalidState, p.project(&original, input));
    }
    var input = f.input();
    input.source_group.generation = 0;
    try t.expectError(error.InvalidState, p.project(&original, input));
    input = f.input();
    input.source_group.stable_id += 1;
    try t.expectError(error.InvalidState, p.project(&original, input));
    var plan = originalPlan();
    plan.source_group = null;
    try t.expectError(error.InvalidState, p.project(&plan, f.input()));
    plan = originalPlan();
    plan.version += 1;
    try t.expectError(error.InvalidState, p.project(&plan, f.input()));
}

test "linear projection rejects wrong phase segments cues cursors and stop identity" {
    const f: Fixture = .{};
    for (0..3) |index| inline for (.{ "segment", "cue", "source_cursor", "stop_segment" }) |field| {
        var plan = originalPlan();
        @field(plan.phases.items[index], field) += 1;
        try t.expectError(error.InvalidState, p.project(&plan, f.input()));
    };
    var plan = originalPlan();
    plan.phases.items[2].tempo_span += 1;
    try t.expectError(error.InvalidState, p.project(&plan, f.input()));
}

test "linear projection rejects independently shifted phase and plan timestamps" {
    const f: Fixture = .{};
    for (0..3) |index| inline for (.{ "execute_frame", "end_frame" }) |field| {
        var plan = originalPlan();
        @field(plan.phases.items[index], field) += 1;
        try t.expectError(error.InvalidState, p.project(&plan, f.input()));
    };
    inline for (.{ "execute_frame", "target_start_frame" }) |field| {
        var plan = originalPlan();
        @field(plan, field) += 1;
        try t.expectError(error.InvalidState, p.project(&plan, f.input()));
    }
    var short_target: Fixture = .{};
    var plan = originalPlan();
    short_target.segments[1].frames = duration - 1;
    plan.phases.items[1].end_frame = onset + duration - 1;
    try t.expectError(error.InvalidState, p.project(&plan, short_target.input()));
}

test "linear projection requires positive equal tail overlap fade bounded by u32 and finite rings" {
    inline for (.{ @as(u32, 1), p.max_fade_frames }) |frames| {
        var f: Fixture = .{};
        var plan = originalPlan();
        setDuration(&plan, &f, frames);
        try t.expectEqual(frames, (try p.project(&plan, f.input())).fade_frames);
    }
    inline for (.{ @as(u64, 0), @as(u64, p.max_fade_frames) + 1, @as(u64, std.math.maxInt(u32)), @as(u64, std.math.maxInt(u32)) + 1 }) |frames| {
        const f: Fixture = .{};
        var plan = originalPlan();
        plan.fade_frames = frames;
        try t.expectError(error.UnsupportedCapability, p.project(&plan, f.input()));
    }
    var f: Fixture = .{};
    const original = originalPlan();
    f.transitions[0].overlap_frames += 1;
    try t.expectError(error.InvalidState, p.project(&original, f.input()));
    f = .{};
    f.cues[0].tail_frames += 1;
    try t.expectError(error.InvalidState, p.project(&original, f.input()));
    f = .{};
    var plan = originalPlan();
    plan.fade_frames += 1;
    try t.expectError(error.InvalidState, p.project(&plan, f.input()));
}

test "linear projection checks overflow in fade end source cursor and target end" {
    var f: Fixture = .{};
    var plan = originalPlan();
    plan.execute_frame = std.math.maxInt(u64) - @as(u64, duration) + 1;
    try t.expectError(error.ArithmeticOverflow, p.project(&plan, f.input()));
    plan = originalPlan();
    f.cues[0].frame = std.math.maxInt(u64) - @as(u64, duration) + 1;
    var input = f.input();
    input.source_exit_cursor = f.cues[0].frame;
    try t.expectError(error.ArithmeticOverflow, p.project(&plan, input));
    f = .{};
    plan = originalPlan();
    plan.execute_frame = std.math.maxInt(u64) - target_frames + 1;
    try t.expectError(error.ArithmeticOverflow, p.project(&plan, f.input()));
}

test "linear projection rejects fill and unbound handoff variants without replacing generic Planner" {
    const f: Fixture = .{};
    inline for (.{ "fill_route", "fill_start_frame", "fill_end_frame" }) |field| {
        var plan = originalPlan();
        @field(plan, field) = 1;
        try t.expectError(error.UnsupportedCapability, p.project(&plan, f.input()));
    }
    var plan = originalPlan();
    plan.fill_pcm_mode = .rolling_high_watermark;
    try t.expectError(error.UnsupportedCapability, p.project(&plan, f.input()));
    const original = originalPlan();
    inline for (.{ s.Handoff.hard_cut, s.Handoff.tail_overlap, s.Handoff.tempo_handoff }) |handoff| {
        var unsupported: Fixture = .{};
        unsupported.paths[0].handoff = handoff;
        try t.expectError(error.UnsupportedCapability, p.project(&original, unsupported.input()));
    }
    var unsupported: Fixture = .{};
    unsupported.transitions[0].fill = 0;
    try t.expectError(error.UnsupportedCapability, p.project(&original, unsupported.input()));
    unsupported = .{};
    unsupported.paths[0].fill = 0;
    try t.expectError(error.UnsupportedCapability, p.project(&original, unsupported.input()));
    unsupported = .{};
    unsupported.transitions[0].fade_ticks = 0;
    try t.expectError(error.UnsupportedCapability, p.project(&original, unsupported.input()));
    unsupported = .{};
    unsupported.cues[1].frame = 1;
    try t.expectError(error.UnsupportedCapability, p.project(&original, unsupported.input()));
    inline for (.{ @as(u32, 0), @as(u32, 2) }) |count| {
        unsupported = .{};
        unsupported.transitions[0].paths.count = count;
        try t.expectError(error.UnsupportedCapability, p.project(&original, unsupported.input()));
    }
}

test "linear projection safely rejects malformed table references and route identities" {
    const original = originalPlan();
    var f: Fixture = .{};
    f.transitions[0].key.id += 1;
    try t.expectError(error.InvalidState, p.project(&original, f.input()));
    f = .{};
    f.transitions[0].paths.first = std.math.maxInt(u32);
    try t.expectError(error.InvalidState, p.project(&original, f.input()));
    inline for (.{ "transition", "source_exit", "target_entry" }) |field| {
        f = .{};
        @field(f.paths[0], field) = std.math.maxInt(u32);
        try t.expectError(error.InvalidState, p.project(&original, f.input()));
    }
    for (0..2) |index| {
        f = .{};
        f.cues[index].segment = std.math.maxInt(u32);
        try t.expectError(error.InvalidState, p.project(&original, f.input()));
        f = .{};
        f.cues[index].key.id += 1;
        try t.expectError(error.InvalidState, p.project(&original, f.input()));
        f = .{};
        f.segments[index].key.id += 1;
        try t.expectError(error.InvalidState, p.project(&original, f.input()));
    }
    f = .{};
    f.cues[0].kind = .entry;
    try t.expectError(error.InvalidState, p.project(&original, f.input()));
    f = .{};
    f.cues[1].kind = .exit;
    try t.expectError(error.InvalidState, p.project(&original, f.input()));
    f = .{};
    f.transitions[0].sync = .immediate;
    try t.expectError(error.InvalidState, p.project(&original, f.input()));
}

test "linear projection does not claim that unchanged Planner supply evidence proves live visibility" {
    const f: Fixture = .{};
    var plan = originalPlan();
    // Shape validation is intentionally independent of PCM observations. The
    // owner must still run ordinary verifyPcm and bind actual ring visibility.
    plan.required_chunks.count = 0;
    plan.readiness_count = 0;
    const projected = try p.project(&plan, f.input());
    try t.expectEqualDeep(plan.phases.items[0], projected.source.tail);
    try t.expectEqualDeep(plan.phases.items[2], projected.source.stop);
    try t.expectEqual(@as(u16, 1), projected.phases.count);
    plan.required_chunks.count = planner.max_chunks + 1;
    try t.expectError(error.InvalidState, p.project(&plan, f.input()));
    plan.required_chunks.count = 0;
    plan.readiness_count = planner.max_bindings + 1;
    try t.expectError(error.InvalidState, p.project(&plan, f.input()));
}

test "equal-power projection retains original identity and endpoints" {
    const f: Fixture = .{};
    const original = originalPlan();
    var input = f.input();
    const linear = try p.project(&original, input);
    input.binding.curve = .equal_power;
    const curved = try p.project(&original, input);
    try t.expectEqual(p.Kind.bound_equal_power_direct, curved.kind);
    try t.expectEqualDeep(linear.identity, curved.identity);
    try t.expectEqualDeep(linear.source, curved.source);
    try t.expectEqual(linear.phases.count, curved.phases.count);
    try t.expectEqualDeep(linear.phases.slice(), curved.phases.slice());
    try t.expectEqual(linear.fade_frames, curved.fade_frames);
}

// Real tempo compiler + Planner, not a hand-assembled six phase result. This
// uses resident asset metadata to isolate planning; no media/provider/Render
// evidence is implied. The 1000-BPM test map has one frame per tick, so the
// three boundary cases differ by exactly one legitimate authored frame.
fn exerciseFillProjection(bridge_frames: u64, accept: bool) !void {
    const a = t.allocator;
    const tempo_compiler = @import("sme-tempo");
    const clock = @import("sme-clock");
    var tempo = try tempo_compiler.compile(a, .{
        .header = .{ .key = .{ .id = 90 }, .ppq = 2880, .loop_present = 1, .loop_end_tick = 46080 },
        .regions = &.{.{ .start_tick = 0, .end_tick = 46080, .start_milli_bpm = 1000000, .end_milli_bpm = 1000000 }},
    }, .{});
    defer tempo.deinit();
    const map = try tempo.map();
    try t.expectEqual(bridge_frames, try map.frameAtTick(bridge_frames));
    var tables = tempo.tables;
    const track_frames: u64 = 46080;
    const source_exit: u64 = 11520;
    const first: u32 = 2000;
    const second: u32 = 1500; // intentionally not the same as the first fade
    tables.segments = &.{
        .{ .key = .{ .id = 100 }, .frames = track_frames, .loop_end = track_frames, .layers = .{ .first = 0, .count = 1 } },
        .{ .key = .{ .id = 101 }, .frames = track_frames, .loop_end = track_frames, .layers = .{ .first = 1, .count = 1 } },
        .{ .key = .{ .id = 102 }, .frames = track_frames, .loop_end = track_frames, .layers = .{ .first = 2, .count = 1 } },
    };
    tables.sounds = &.{
        .{ .key = .{ .id = 200 }, .frames = track_frames },
        .{ .key = .{ .id = 201 }, .frames = track_frames },
        .{ .key = .{ .id = 202 }, .frames = track_frames },
    };
    tables.layers = &.{
        .{ .key = .{ .id = 300 }, .segment = 0, .sound = 0 },
        .{ .key = .{ .id = 301 }, .segment = 1, .sound = 1 },
        .{ .key = .{ .id = 302 }, .segment = 2, .sound = 2 },
    };
    tables.cues = &.{
        .{ .key = .{ .id = 400 }, .segment = 0, .kind = .exit, .tick = source_exit, .frame = source_exit, .tail_frames = first },
        .{ .key = .{ .id = 401 }, .segment = 1, .kind = .entry },
        .{ .key = .{ .id = 402 }, .segment = 1, .kind = .exit, .tick = bridge_frames, .frame = bridge_frames, .tail_frames = second },
        .{ .key = .{ .id = 403 }, .segment = 2, .kind = .entry },
    };
    tables.states = &.{ .{ .key = .{ .id = 10 } }, .{ .key = .{ .id = 11 } } };
    tables.selectors = &.{.{ .key = .{ .id = 20 } }};
    tables.transitions = &.{.{ .key = .{ .id = 500 }, .from = 0, .to = 1, .source_exit = 0, .target_entry = 3, .fill = 0, .paths = .{ .count = 1 }, .sync = .authored_exit_cue, .fade_ticks = first, .overlap_frames = first }};
    tables.transition_paths = &.{.{ .key = .{ .id = 600 }, .source_exit = 0, .target_entry = 3, .fill = 0 }};
    tables.fills = &.{.{ .key = .{ .id = 700 }, .source_exit = 0, .target_entry = 3, .steps = .{ .count = 1 } }};
    tables.fill_steps = &.{.{ .segment = 1, .entry = 1, .exit = 2, .overlap_frames = second }};
    const position: planner.trace.Position = .{ .accepted_control_frame = 1, .control_tick = 1, .input_order = 0 };
    const q: planner.Query = .{
        .intent = .{ .request_id = 1, .from = 10, .to = 11, .selector = 20, .resolved_segment = 102, .priority = 1, .rule_id = 500, .request_epoch = 1, .selector_epoch = 1 },
        .source_segment = 100,
        .source_group = 7,
        .source_clock = clock.Clock.init(map, 0),
        .request_position = position,
        .position = position,
        .frontier = .{ .earliest_submit_frame = 2 },
        .context = 1,
        .asset_generation = 1,
        .transport_epoch = 1,
        .plan_id = 1,
        .plan_epoch = 1,
    };
    var solver: planner.Planner = undefined;
    try solver.init(a, tables, .{}, 1, 1);
    defer solver.deinit();
    const plan = try a.create(planner.TransitionPlan);
    defer a.destroy(plan);
    var log = planner.PlannerTrace.disabled();
    try solver.plan(q, plan, &log);
    try solver.verifyPcm(q, plan);
    try t.expectEqual(@as(u16, 6), plan.phases.count);
    try t.expectEqual(source_exit, plan.execute_frame);
    try t.expectEqual(source_exit + bridge_frames, plan.target_start_frame);
    const input: p.Input = .{ .binding = .{ .transition_id = 500, .curve = .linear }, .tables = tables, .bank_build_id = 1, .context = 1, .asset_generation = 1, .transport_epoch = 1, .source_group = .{ .index = 2, .generation = 7, .stable_id = 7 }, .source_segment = 100, .target_segment = 102, .source_exit_cursor = source_exit, .source_loop_epoch = 0 };
    if (!accept) {
        try t.expectError(error.UnsupportedCapability, p.projectFill(plan, input, 7168));
        // Planner can lawfully represent a triple-overlap graph; the bounded
        // projection deliberately rejects it, not the producer or oracle.
        try t.expectEqual(@as(u64, 1), source_exit + first - plan.target_start_frame);
        return;
    }
    const projected = try p.projectFill(plan, input, 7168);
    try solver.verifyPcm(q, plan); // the original issued plan is untouched
    try t.expectEqual(@as(u64, bridge_frames + second), projected.full_fill_pcm);
    try t.expectEqual(first, projected.hops[0].fade_frames);
    try t.expectEqual(second, projected.hops[1].fade_frames);
    try t.expectEqual(source_exit + first, projected.hops[0].stop.execute_frame);
    try t.expectEqual(source_exit + bridge_frames, projected.hops[1].entry.execute_frame);
    try t.expectEqual(source_exit + bridge_frames + second, projected.hops[1].stop.execute_frame);
    try t.expectEqualDeep(plan.phases.items[1], projected.phases.items[0]);
    try t.expectEqualDeep(plan.phases.items[4], projected.phases.items[1]);
    try t.expectEqualDeep(try plan.targetToken(), projected.identity.target_token);
    try t.expectError(error.UnsupportedCapability, p.projectFill(plan, input, bridge_frames + second - 1));
    var cursor = try planner.PlanCursor.init(projected.phases);
    try cursor.receipt(.{ .token = projected.phases.items[0].token, .outcome = .executed, .effective_frame = source_exit });
    try t.expect(!cursor.isTerminal());
    try cursor.requestCancel(source_exit + 1);
    try cursor.receipt(.{ .token = projected.phases.items[1].token, .outcome = .cancelled, .effective_frame = source_exit + 1 });
    try t.expect(cursor.isTerminal());
    try t.expectEqual(@as(u16, 1), cursor.executedCount());
    // Corrupt each original proof coordinate independently; no planner reissue
    // or outer verification is substituted for the projection checks.
    const invalid = try a.create(planner.TransitionPlan);
    defer a.destroy(invalid);
    for (0..6) |i| {
        inline for (.{ "execute_frame", "end_frame", "source_cursor", "segment", "cue", "stop_segment" }) |field| {
            invalid.* = plan.*;
            @field(invalid.phases.items[i], field) += 1;
            try t.expectError(error.InvalidState, p.projectFill(invalid, input, 7168));
        }
        inline for (comptime std.meta.fieldNames(music.PhaseToken)) |field| {
            invalid.* = plan.*;
            @field(invalid.phases.items[i].token, field) = @enumFromInt(999);
            try t.expectError(error.InvalidState, p.projectFill(invalid, input, 7168));
        }
    }
    invalid.* = plan.*;
    invalid.fill_pcm_mode = .rolling_high_watermark;
    try t.expectError(error.UnsupportedCapability, p.projectFill(invalid, input, 7168));
    invalid.* = plan.*;
    invalid.source_tail_pcm_mode = .live_one_loop;
    try t.expectError(error.UnsupportedCapability, p.projectFill(invalid, input, 7168));
    std.debug.print("real Planner two-hop bridge={d} first={d} second={d} gap={d} full_pcm={d} retained_tokens={d},{d}\n", .{ bridge_frames, first, second, bridge_frames - first, projected.full_fill_pcm, projected.phases.items[0].token.phase_id.value(), projected.phases.items[1].token.phase_id.value() });
}

test "continuous Fill projection: issued real Planner gap, touching, and one-frame triple overlap" {
    try exerciseFillProjection(2001, true);
    try exerciseFillProjection(2000, true);
    try exerciseFillProjection(1999, false);
}

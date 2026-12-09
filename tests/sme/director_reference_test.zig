const std = @import("std");
const bank = @import("sme-bank");
const s = bank.schema;
const selector = @import("sme-selector");
const logic = @import("sme-logic");
const fixture = @import("sme-director-reference-fixture");
const director = @import("sme-director");
const music = @import("music");
const trace = @import("sme-trace").schema;
const a = std.testing.allocator;

const Expected = struct {
    segment: ?u64,
    candidate: ?u32,
    epoch: u64,
    history_revision: u64,
    reset: bool,
    fallback: bool,
    @"error": ?[]const u8,
    history: []const u64,
    cursor: u32,
    revision: u64,
};
const Case = struct {
    name: []const u8,
    kind: s.SelectorKind,
    seed: u64,
    selector_id: u64,
    segments: []const u64,
    weights: []const u32,
    capacity: u16,
    window: u16,
    exhaustion: s.Exhaustion,
    fallback: u64,
    enabled: []const []const bool,
    commit: []const bool,
    expected: []const Expected,
};
const Bounded = struct { state: u64, bound: u64, result: u64, draws: u64 };
const Stream = struct { seed: u64, selector_id: u64, epoch: u64, outputs: []const u64 };
const Fixture = struct {
    fixture_version: u16,
    algorithm_version: u16,
    bounded_vectors: []const Bounded,
    stream_vectors: []const Stream,
    cases: []const Case,
};

test "selector independent exact Python vectors cover raw bounded and domain-separated RNG" {
    const parsed = try std.json.parseFromSlice(Fixture, a, fixture.json, .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    try std.testing.expectEqual(@as(u16, 1), parsed.value.fixture_version);
    try std.testing.expectEqual(selector.algorithm_version, parsed.value.algorithm_version);
    for (parsed.value.stream_vectors) |vector| {
        var rng = selector.randomFor(vector.seed, vector.selector_id, vector.epoch);
        for (vector.outputs) |expected| try std.testing.expectEqual(expected, rng.next());
    }
    for (parsed.value.bounded_vectors) |vector| {
        var rng: selector.Random = .{ .state = vector.state };
        try std.testing.expectEqual(vector.result, try rng.bounded(vector.bound));
        try std.testing.expectEqual(vector.state +% (vector.draws *% 0x9e3779b97f4a7c15), rng.state);
    }
    var rng: selector.Random = .{ .state = 0 };
    try std.testing.expectError(error.InvalidMusicGraph, rng.bounded(0));
    rng.state = 19462;
    try std.testing.expectError(error.ResourceLimitExceeded, rng.bounded(0x8000000000000001));
    try std.testing.expectEqual(@as(u64, 19462) +% (@as(u64, 16) *% 0x9e3779b97f4a7c15), rng.state);
}

test "selector production choices histories resets and failures match immutable independent oracle" {
    const parsed = try std.json.parseFromSlice(Fixture, a, fixture.json, .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    var attempts: usize = 0;
    for (parsed.value.cases) |case| {
        var segments: [5]s.Segment = @splat(.{});
        for (case.segments, 0..) |id, i| segments[i].key.id = id;
        var segment_count = case.segments.len;
        var fallback_index: u32 = @intCast(case.segments.len);
        var fallback_in_pool = false;
        for (case.segments, 0..) |id, i| if (id == case.fallback) {
            fallback_index = @intCast(i);
            fallback_in_pool = true;
            break;
        };
        if (!fallback_in_pool) {
            segments[segment_count].key.id = case.fallback;
            segment_count += 1;
        }
        var candidates: [4]s.Candidate = undefined;
        var contexts: [4]s.Context = undefined;
        var values: [4]logic.Value = undefined;
        var programs: [4]s.Logic = undefined;
        var instructions: [8]s.Instruction = undefined;
        for (case.segments, 0..) |_, i| {
            candidates[i] = .{ .segment = @intCast(i), .weight = case.weights[i], .authored_order = @intCast(i), .condition = @intCast(i) };
            contexts[i] = .{ .key = .{ .id = i + 1000 }, .kind = .boolean };
            programs[i] = .{ .key = .{ .id = i + 2000 }, .instructions = .{ .first = @intCast(i * 2), .count = 2 }, .stack_limit = 1 };
            instructions[i * 2] = .{ .op = .load_context, .reference = @intCast(i) };
            instructions[i * 2 + 1] = .{ .op = .return_bool };
        }
        const definition: s.Selector = .{ .key = .{ .id = case.selector_id }, .kind = case.kind, .candidates = .{ .count = @intCast(case.segments.len) }, .history_capacity = case.capacity, .no_repeat_window = case.window, .exhaustion = case.exhaustion, .fallback_segment = if (case.exhaustion == .fallback) fallback_index else s.none };
        const tables: s.Tables = .{
            .states = &.{.{ .key = .{ .id = 3000 } }},
            .segments = segments[0..segment_count],
            .selectors = &.{definition},
            .candidates = candidates[0..case.segments.len],
            .contexts = contexts[0..case.segments.len],
            .logic = programs[0..case.segments.len],
            .instructions = instructions[0 .. case.segments.len * 2],
        };
        try bank.selection_validation.validate(a, tables, .{});
        var state = selector.State.init(definition);
        var records: [32]selector.trace.ScheduleRecord = undefined;
        for (case.expected, 0..) |expected, step| {
            for (case.enabled[step], 0..) |enabled, i| values[i] = .{ .boolean = enabled };
            var log: selector.Trace = .{ .records = &records, .base = .{ .kind = .selector_choice, .context = 1, .transport_epoch = 1, .asset_generation = 1 } };
            const env: logic.Environment = .{ .committed_state = 0, .parameters = &.{}, .contexts = values[0..case.segments.len] };
            if (expected.@"error") |name| {
                try std.testing.expectEqualStrings("TransitionNotFound", name);
                try std.testing.expectError(error.TransitionNotFound, selector.choose(tables, .{}, 0, &state, case.seed, env, &log));
            } else {
                const choice = try selector.choose(tables, .{}, 0, &state, case.seed, env, &log);
                try std.testing.expectEqual(expected.segment.?, tables.segments[choice.segment].key.id);
                try std.testing.expectEqual(expected.candidate orelse s.none, choice.candidate);
                try std.testing.expectEqual(expected.epoch, choice.epoch);
                try std.testing.expectEqual(expected.history_revision, choice.history_revision);
                try std.testing.expectEqual(expected.reset, choice.reset_history);
                try std.testing.expectEqual(expected.fallback, choice.fallback);
                if (case.commit[step]) try selector.commit(tables, 0, &state, choice);
            }
            try std.testing.expectEqual(expected.epoch, state.epoch);
            try std.testing.expectEqual(expected.revision, state.revision);
            try std.testing.expectEqual(expected.cursor, state.sequence_cursor);
            try std.testing.expectEqualSlices(u64, expected.history, state.history[0..state.history_len]);
            attempts += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, 576), attempts);
}

const review_tables: s.Tables = .{
    .states = &.{ .{ .key = .{ .id = 10 } }, .{ .key = .{ .id = 11 } }, .{ .key = .{ .id = 12 } } },
    .segments = &.{ .{ .key = .{ .id = 100 } }, .{ .key = .{ .id = 101 } } },
    .selectors = &.{.{ .key = .{ .id = 20 }, .kind = .sequence, .candidates = .{ .count = 2 }, .history_capacity = 2, .exhaustion = .reset }},
    .candidates = &.{ .{ .segment = 0 }, .{ .segment = 1, .authored_order = 1 } },
    .transitions = &.{ .{ .key = .{ .id = 30 }, .from = 0, .to = 1 }, .{ .key = .{ .id = 31 }, .from = 0, .to = 2 }, .{ .key = .{ .id = 32 }, .from = 1, .to = 0 } },
};
fn reviewDirector() !*director.Director {
    const d = try a.create(director.Director);
    errdefer a.destroy(d);
    try d.init(a, .{ .tables = review_tables, .bank_build_id = 1, .seed = 123, .initial_state = 10, .initial_segment = 100, .context = 1 });
    return d;
}
fn reviewRequest(id: u64, target: u64) trace.Input {
    return .{ .position = .{ .accepted_control_frame = id, .control_tick = id, .input_order = 0 }, .payload = .{ .request = .{ .request_id = id, .producer = 1, .producer_order = id, .context = 1, .payload = .{ .set_state = .{ .state = target, .priority = 1 } } } } };
}
fn reviewToken(phase: u64) music.PhaseToken {
    return .{ .context = @enumFromInt(1), .transport_epoch = @enumFromInt(1), .asset_generation = @enumFromInt(1), .plan_id = @enumFromInt(phase), .plan_epoch = @enumFromInt(1), .phase_id = @enumFromInt(phase) };
}
fn reviewPending(d: *director.Director, count: u64) !void {
    const records = try a.alloc(trace.ScheduleRecord, 4096);
    defer a.free(records);
    var log: selector.Trace = .{ .records = records, .base = .{ .kind = .rule_candidate, .context = 1, .transport_epoch = 1, .asset_generation = 1 } };
    for (1..count + 1) |id| {
        const input = reviewRequest(id, if (id == 1) 11 else 12);
        try d.accept((&input)[0..1], 0, &log);
        const intent = (try d.resolve(id, 0, &log)).?;
        try d.bindTargetEntry(intent, reviewToken(id));
    }
}
fn expectInvalidAtomic(d: *director.Director, corrupt: *const director.DirectorSelectorSnapshotV1) !void {
    const before = try a.create(director.DirectorSelectorSnapshotV1);
    defer a.destroy(before);
    const after = try a.create(director.DirectorSelectorSnapshotV1);
    defer a.destroy(after);
    try d.capture(before);
    try std.testing.expectError(error.InvalidMusicGraph, d.restore(a, corrupt));
    try d.capture(after);
    try std.testing.expectEqual(before.length, after.length);
    try std.testing.expectEqualSlices(u8, before.payload[0..before.length], after.payload[0..after.length]);
}

test "review older reset receipt preserves intervening real entry history" {
    var state = selector.State.init(review_tables.selectors[0]);
    var records: [32]trace.ScheduleRecord = undefined;
    const env: logic.Environment = .{ .committed_state = 0, .parameters = &.{}, .contexts = &.{} };
    for (0..2) |_| {
        var log: selector.Trace = .{ .records = &records, .base = .{ .kind = .selector_choice, .context = 1, .transport_epoch = 1, .asset_generation = 1 } };
        const choice = try selector.choose(review_tables, .{}, 0, &state, 123, env, &log);
        try selector.commit(review_tables, 0, &state, choice);
    }
    try std.testing.expectEqualSlices(u64, &.{ 100, 101 }, state.history[0..state.history_len]);
    var log: selector.Trace = .{ .records = &records, .base = .{ .kind = .selector_choice, .context = 1, .transport_epoch = 1, .asset_generation = 1 } };
    const older = try selector.choose(review_tables, .{}, 0, &state, 123, env, &log);
    const newer = try selector.choose(review_tables, .{}, 0, &state, 123, env, &log);
    try std.testing.expect(older.reset_history and newer.reset_history);
    try std.testing.expectEqual(@as(u64, 2), older.history_revision);
    try std.testing.expectEqual(@as(u64, 2), newer.history_revision);
    try selector.commit(review_tables, 0, &state, newer);
    try std.testing.expectEqualSlices(u64, &.{100}, state.history[0..state.history_len]);
    try selector.commit(review_tables, 0, &state, older);
    try std.testing.expectEqualSlices(u64, &.{ 100, 100 }, state.history[0..state.history_len]);
    try std.testing.expectEqual(@as(u64, 4), state.revision);
}

test "review same-state desire survives an older bound phase that may still execute" {
    for ([_]music.PhaseOutcome{ .executed, .cancelled }) |outcome| {
        const d = try reviewDirector();
        defer a.destroy(d);
        try reviewPending(d, 1); // Old A -> B has a published target-entry identity.
        const records = try a.alloc(trace.ScheduleRecord, 4096);
        defer a.free(records);
        var log: selector.Trace = .{ .records = records, .base = .{ .kind = .rule_candidate, .context = 1, .transport_epoch = 1, .asset_generation = 1 } };
        const latest = reviewRequest(2, 10); // The user's latest requested target is A.
        try d.accept((&latest)[0..1], 0, &log);
        try std.testing.expect((try d.resolve(2, 0, &log)) == null);
        try d.advance(3, 0);
        try d.targetEntryReceipt(.{ .token = reviewToken(1), .outcome = outcome, .effective_frame = 3 }, 0);
        const correction = try d.resolve(3, 0, &log);
        if (outcome == .executed) {
            try std.testing.expectEqual(@as(u32, 1), d.committed_state); // B really entered.
            try std.testing.expect(correction != null);
            try std.testing.expectEqual(@as(u64, 10), correction.?.to);
            try std.testing.expectEqual(@as(u64, 2), correction.?.request_id);
        } else {
            try std.testing.expectEqual(@as(u32, 0), d.committed_state);
            try std.testing.expect(correction == null);
            var next = reviewRequest(3, 11);
            next.payload.request.payload.set_state.priority = 0;
            try d.accept((&next)[0..1], 0, &log);
            try std.testing.expect((try d.resolve(3, 0, &log)) != null);
        }
    }
}

test "review snapshot rejects every truncated length atomically" {
    const d = try reviewDirector();
    defer a.destroy(d);
    const restored = try reviewDirector();
    defer a.destroy(restored);
    const snapshot = try a.create(director.DirectorSelectorSnapshotV1);
    defer a.destroy(snapshot);
    try reviewPending(d, 2);
    try d.capture(snapshot);
    const length = snapshot.length;
    for (0..length) |truncated| {
        snapshot.length = @intCast(truncated);
        try std.testing.expectError(error.InvalidMusicGraph, restored.restore(a, snapshot));
        try std.testing.expectEqual(@as(u64, 0), restored.last_request_id);
        try std.testing.expectEqual(@as(usize, 0), restored.pendingCount());
        try std.testing.expectEqual(@as(u64, 0), restored.selectors[0].epoch);
    }
    snapshot.length = length;
    try restored.restore(a, snapshot);
    try std.testing.expectEqual(@as(usize, 2), restored.pendingCount());
}

test "review snapshot rejects history entries without a committed receipt" {
    const d = try reviewDirector();
    defer a.destroy(d);
    const restored = try reviewDirector();
    defer a.destroy(restored);
    const snapshot = try a.create(director.DirectorSelectorSnapshotV1);
    defer a.destroy(snapshot);
    // Equivalent to a length-consistent wire corruption; capture only encodes.
    d.selectors[0].history_len = 1;
    d.selectors[0].history[0] = 100;
    try d.capture(snapshot);
    try expectInvalidAtomic(restored, snapshot);
    try std.testing.expectEqual(@as(u16, 0), restored.selectors[0].history_len);
}

test "review snapshot rejects an existing rule unrelated to its pending intent" {
    const d = try reviewDirector();
    defer a.destroy(d);
    const restored = try reviewDirector();
    defer a.destroy(restored);
    const snapshot = try a.create(director.DirectorSelectorSnapshotV1);
    defer a.destroy(snapshot);
    try reviewPending(d, 1);
    // Both IDs exist, but rule 31 enters state 12 while this intent enters 11.
    d.pending[0].intent.rule_id = 31;
    try d.capture(snapshot);
    try expectInvalidAtomic(restored, snapshot);
    try std.testing.expectEqual(@as(usize, 0), restored.pendingCount());
}

test "review snapshot rejects two pending receipts for one selector attempt" {
    const d = try reviewDirector();
    defer a.destroy(d);
    const restored = try reviewDirector();
    defer a.destroy(restored);
    const snapshot = try a.create(director.DirectorSelectorSnapshotV1);
    defer a.destroy(snapshot);
    try reviewPending(d, 2);
    d.selectors[0].epoch = 1;
    d.pending[1].choice.epoch = 1;
    d.pending[1].intent.selector_epoch = 1;
    try d.capture(snapshot);
    try expectInvalidAtomic(restored, snapshot);
    try std.testing.expectEqual(@as(usize, 0), restored.pendingCount());
}

test "review snapshot malformed phase token maps to InvalidMusicGraph" {
    const d = try reviewDirector();
    defer a.destroy(d);
    const restored = try reviewDirector();
    defer a.destroy(restored);
    const snapshot = try a.create(director.DirectorSelectorSnapshotV1);
    defer a.destroy(snapshot);
    try reviewPending(d, 1);
    d.pending[0].token.?.phase_id = @enumFromInt(0);
    try d.capture(snapshot);
    try expectInvalidAtomic(restored, snapshot);
    try std.testing.expectEqual(@as(usize, 0), restored.pendingCount());
}

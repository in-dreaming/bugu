const std = @import("std");
const bank = @import("sme-bank");
const s = bank.schema;
const director = @import("sme-director");
const sel = @import("sme-selector");
const trace = @import("sme-trace").schema;
const music = @import("music");
const a = std.testing.allocator;
const states = [_]s.State{ .{ .key = .{ .id = 10 }, .selector = 0 }, .{ .key = .{ .id = 11 }, .selector = 0 }, .{ .key = .{ .id = 12 }, .selector = 0 } };
const segments = [_]s.Segment{ .{ .key = .{ .id = 100 } }, .{ .key = .{ .id = 101 } }, .{ .key = .{ .id = 102 } } };
const candidates = [_]s.Candidate{ .{ .segment = 0, .weight = 1, .authored_order = 0 }, .{ .segment = 1, .weight = 2, .authored_order = 1 }, .{ .segment = 2, .weight = 3, .authored_order = 2 } };
const selectors = [_]s.Selector{.{ .key = .{ .id = 20 }, .kind = .sequence, .candidates = .{ .count = 3 }, .history_capacity = 3, .exhaustion = .reset }};
const transitions = [_]s.Transition{ .{ .key = .{ .id = 30 }, .from = 0, .to = 1, .selector = 0 }, .{ .key = .{ .id = 31 }, .from = 1, .to = 0, .selector = 0 }, .{ .key = .{ .id = 32 }, .from = 0, .to = 2, .selector = 0 }, .{ .key = .{ .id = 33 }, .from = 2, .to = 1, .selector = 0 }, .{ .key = .{ .id = 34 }, .from = 1, .to = 2, .selector = 0 } };
const tables: s.Tables = .{ .states = &states, .segments = &segments, .selectors = &selectors, .candidates = &candidates, .transitions = &transitions, .parameters = &.{.{ .key = .{ .id = 40 }, .attack_frames = 100, .release_frames = 200 }}, .contexts = &.{.{ .key = .{ .id = 50 }, .kind = .id, .initial_id = 18446744073709551615 }} };
fn make(t: s.Tables) !*director.Director {
    const d = try a.create(director.Director);
    errdefer a.destroy(d);
    try d.init(a, .{ .tables = t, .bank_build_id = 1, .seed = 123, .initial_state = 10, .initial_segment = 100, .context = 1 });
    return d;
}
fn logFor(records: []trace.ScheduleRecord) sel.Trace {
    return .{ .records = records, .base = .{ .kind = .rule_candidate, .context = 1, .asset_generation = 1, .transport_epoch = 1 } };
}
fn request(id: u64, frame: u64, tick: u64, order: u64, payload: trace.RequestPayload) trace.Input {
    return .{ .position = .{ .accepted_control_frame = frame, .control_tick = tick, .input_order = order }, .payload = .{ .request = .{ .request_id = id, .producer = 1, .producer_order = id, .context = 1, .payload = payload } } };
}
fn token(phase: u64) music.PhaseToken {
    return .{ .context = @enumFromInt(1), .transport_epoch = @enumFromInt(1), .asset_generation = @enumFromInt(1), .plan_id = @enumFromInt(phase), .plan_epoch = @enumFromInt(1), .phase_id = @enumFromInt(phase) };
}
fn enter(d: *director.Director, intent: director.TransitionIntent, phase: u64, frame: u64, bar: u64) !void {
    try d.bindTargetEntry(intent, token(phase));
    try d.advance(frame, bar);
    try d.targetEntryReceipt(.{ .token = token(phase), .outcome = .executed, .effective_frame = frame }, bar);
}
test "Director canonical priority last wins intent does not commit until exact target entry" {
    const d = try make(tables);
    defer a.destroy(d);
    const records = try a.alloc(trace.ScheduleRecord, 1000);
    defer a.free(records);
    var log = logFor(records);
    try d.accept(&.{ request(1, 0, 1, 1, .{ .set_state = .{ .state = 11, .priority = 4 } }), request(2, 0, 1, 2, .{ .set_state = .{ .state = 12, .priority = 4 } }), request(3, 0, 1, 3, .{ .set_state = .{ .state = 11, .priority = 3 } }) }, 0, &log);
    const intent = (try d.resolve(0, 0, &log)).?;
    try std.testing.expectEqual(@as(u64, 12), intent.to);
    try std.testing.expectEqual(@as(u64, 2), intent.request_id);
    try std.testing.expectEqual(@as(u32, 0), d.committed_state);
    try std.testing.expectEqual(@as(u16, 0), d.selectors[0].history_len);
    try d.bindTargetEntry(intent, token(1));
    try std.testing.expectError(error.InvalidState, d.targetEntryReceipt(.{ .token = token(2), .outcome = .executed, .effective_frame = 10 }, 0));
    try d.advance(10, 0);
    try d.targetEntryReceipt(.{ .token = token(1), .outcome = .executed, .effective_frame = 10 }, 0);
    try std.testing.expectEqual(@as(u32, 2), d.committed_state);
    try std.testing.expectEqual(@as(u16, 1), d.selectors[0].history_len);
    try std.testing.expectError(error.InvalidState, d.targetEntryReceipt(.{ .token = token(1), .outcome = .executed, .effective_frame = 10 }, 0));
    for (records[0..log.count]) |record| try record.validate();
}
test "superseded bound phase remains real and cancellation does not commit history" {
    const d = try make(tables);
    defer a.destroy(d);
    const records = try a.alloc(trace.ScheduleRecord, 3000);
    defer a.free(records);
    var log = logFor(records);
    try d.accept(&.{request(1, 0, 1, 0, .{ .set_state = .{ .state = 11, .priority = 1 } })}, 0, &log);
    const old = (try d.resolve(0, 0, &log)).?;
    try d.bindTargetEntry(old, token(1));
    try d.accept(&.{request(2, 1, 2, 0, .{ .set_state = .{ .state = 12, .priority = 1 } })}, 0, &log);
    const next = (try d.resolve(1, 0, &log)).?;
    try d.bindTargetEntry(next, token(2));
    try std.testing.expect(!d.isCurrent(old));
    try std.testing.expectEqual(@as(usize, 2), d.pendingCount());
    try d.advance(10, 1);
    try d.targetEntryReceipt(.{ .token = token(1), .outcome = .executed, .effective_frame = 10 }, 1);
    try std.testing.expectEqual(@as(u32, 1), d.committed_state);
    try d.targetEntryReceipt(.{ .token = token(2), .outcome = .cancelled, .effective_frame = 11 }, 1);
    try std.testing.expectEqual(@as(u16, 1), d.selectors[0].history_len);
    try std.testing.expectEqual(@as(u64, 2), d.selectors[0].epoch);
}
test "canonical ordering NaN normalization and exact context type validation" {
    const d = try make(tables);
    defer a.destroy(d);
    var records: [10]trace.ScheduleRecord = undefined;
    var log = logFor(&records);
    try std.testing.expectError(error.InvalidOrder, d.accept(&.{ request(1, 4, 2, 0, .pause), request(2, 3, 3, 0, .@"resume") }, 0, &log));
    try std.testing.expectEqual(@as(u64, 0), d.last_request_id);
    try std.testing.expectError(error.InvalidMusicGraph, d.accept(&.{request(1, 0, 1, 0, .{ .context_integer = .{ .key = 50, .value = 3 } })}, 0, &log));
    try std.testing.expectError(error.InvalidScalar, trace.scalar(std.math.nan(f64)));
    try d.accept(&.{request(1, 0, 1, 0, .{ .context_id = .{ .key = 50, .value = 18446744073709551614 } })}, 0, &log);
    try std.testing.expectEqual(@as(u64, 18446744073709551614), d.contexts[0].id);
}
test "parameter clamp attack release use canonical accepted frame" {
    const d = try make(tables);
    defer a.destroy(d);
    var records: [10]trace.ScheduleRecord = undefined;
    var log = logFor(&records);
    try d.accept(&.{request(1, 10, 1, 0, .{ .set_parameter = .{ .parameter = 40, .value_q16 = 999999 } })}, 0, &log);
    try d.advance(60, 0);
    try std.testing.expectEqual(@as(i32, 32768), d.values[0]);
    try d.accept(&.{request(2, 60, 2, 0, .{ .set_parameter = .{ .parameter = 40, .value_q16 = -999999 } })}, 0, &log);
    try d.advance(160, 0);
    try std.testing.expectEqual(@as(i32, 16384), d.values[0]);
    try d.advance(260, 0);
    try std.testing.expectEqual(@as(i32, 0), d.values[0]);
}
test "minimum hold cooldown hysteresis each use distinct actual musical anchors" {
    var st = states;
    st[0].minimum_hold_bars = 2;
    st[0].cooldown_bars = 3;
    st[1].hysteresis_bars = 1;
    var t = tables;
    t.states = &st;
    const d = try make(t);
    defer a.destroy(d);
    const records = try a.alloc(trace.ScheduleRecord, 4000);
    defer a.free(records);
    var log = logFor(records);
    try d.accept(&.{request(1, 0, 1, 0, .{ .set_state = .{ .state = 11, .priority = 1 } })}, 0, &log);
    try std.testing.expectEqual(@as(?director.TransitionIntent, null), try d.resolve(1, 1, &log));
    try std.testing.expectEqual(trace.Reason.minimum_hold, records[log.count - 1].reason);
    const intent = (try d.resolve(2, 2, &log)).?;
    try enter(d, intent, 1, 3, 2);
    try d.accept(&.{request(2, 4, 2, 0, .{ .set_state = .{ .state = 10, .priority = 1 } })}, 3, &log);
    try std.testing.expectEqual(@as(?director.TransitionIntent, null), try d.resolve(4, 3, &log));
    try std.testing.expectEqual(trace.Reason.cooldown, records[log.count - 1].reason);
    try std.testing.expect((try d.resolve(6, 5, &log)) != null);
}
test "every selector kind and explicit sequence exhaustion" {
    const records = try a.alloc(trace.ScheduleRecord, 2000);
    defer a.free(records);
    inline for (std.meta.fields(s.SelectorKind)) |field| {
        var definition = selectors[0];
        definition.kind = @enumFromInt(field.value);
        if (definition.kind == .fixed) definition.candidates.count = 1;
        if (definition.kind == .no_repeat or definition.kind == .history) definition.no_repeat_window = 1;
        var t = tables;
        t.selectors = (&definition)[0..1];
        try bank.selection_validation.validate(a, t, .{});
        var state = sel.State.init(definition);
        var log = logFor(records);
        for (0..8) |_| {
            const choice = try sel.choose(t, .{}, 0, &state, 123, .{ .committed_state = 0, .parameters = &.{0}, .contexts = &.{.{ .id = 1 }} }, &log);
            try sel.commit(t, 0, &state, choice);
        }
        try std.testing.expectEqual(@as(u64, 8), state.epoch);
        try std.testing.expectEqual(@as(u64, 8), state.revision);
    }
    var def = selectors[0];
    def.exhaustion = .reject;
    var t = tables;
    t.selectors = (&def)[0..1];
    var state = sel.State.init(def);
    var log = logFor(records);
    for (0..3) |i| {
        const choice = try sel.choose(t, .{}, 0, &state, 123, .{ .committed_state = 0, .parameters = &.{0}, .contexts = &.{.{ .id = 1 }} }, &log);
        try std.testing.expectEqual(@as(u32, @intCast(i)), choice.segment);
        try sel.commit(t, 0, &state, choice);
    }
    try std.testing.expectError(error.TransitionNotFound, sel.choose(t, .{}, 0, &state, 123, .{ .committed_state = 0, .parameters = &.{0}, .contexts = &.{.{ .id = 1 }} }, &log));
}
test "snapshot owned length-delimited roundtrip pending binding history and corruption" {
    const d = try make(tables);
    defer a.destroy(d);
    const restored = try make(tables);
    defer a.destroy(restored);
    const snapshot = try a.create(director.DirectorSelectorSnapshotV1);
    defer a.destroy(snapshot);
    const records = try a.alloc(trace.ScheduleRecord, 2000);
    defer a.free(records);
    var log = logFor(records);
    try d.accept(&.{request(1, 0, 1, 0, .{ .set_state = .{ .state = 11, .priority = 1 } })}, 0, &log);
    const intent = (try d.resolve(0, 0, &log)).?;
    try d.bindTargetEntry(intent, token(1));
    try d.capture(snapshot);
    try restored.restore(a, snapshot);
    try std.testing.expectEqual(@as(usize, 1), restored.pendingCount());
    try restored.advance(1, 0);
    try restored.targetEntryReceipt(.{ .token = token(1), .outcome = .executed, .effective_frame = 1 }, 0);
    try std.testing.expectEqual(@as(u16, 1), restored.selectors[0].history_len);
    snapshot.version = 99;
    try std.testing.expectError(error.UnsupportedCapability, restored.restore(a, snapshot));
    snapshot.version = 1;
    const len = snapshot.length;
    snapshot.length -= 1;
    try std.testing.expectError(error.InvalidMusicGraph, restored.restore(a, snapshot));
    snapshot.length = len;
    snapshot.payload[12] ^= 1;
    try std.testing.expectError(error.UnsupportedCapability, restored.restore(a, snapshot));
}
test "actual Clock pickup and loop epochs preserve monotonic musical hold" {
    const tempo = @import("sme-tempo");
    const clock = @import("sme-clock");
    var compiled = try tempo.compile(a, .{ .header = .{ .pickup_ticks = 960, .loop_present = 1, .loop_start_tick = 960, .loop_end_tick = 4800 }, .regions = &.{.{ .start_tick = 0, .end_tick = 4800 }} }, .{});
    defer compiled.deinit();
    const transport = clock.Clock.init(try compiled.map(), 100);
    try std.testing.expectEqual(@as(u64, 0), try director.Director.barAtClock(transport, 100));
    try std.testing.expectEqual(@as(u64, 1), try director.Director.barAtClock(transport, 24100));
    try std.testing.expectEqual(@as(u64, 2), try director.Director.barAtClock(transport, 120100));
    try std.testing.expectEqual(@as(u64, 3), try director.Director.barAtClock(transport, 216100));
    var st = states;
    st[0].minimum_hold_bars = 2;
    var t = tables;
    t.states = &st;
    const d = try make(t);
    defer a.destroy(d);
    const records = try a.alloc(trace.ScheduleRecord, 3000);
    defer a.free(records);
    var log = logFor(records);
    try d.acceptAtClock(request(1, 100, 1, 0, .{ .set_state = .{ .state = 11, .priority = 1 } }), transport, &log);
    try std.testing.expect((try d.resolveAtClock(24100, transport, &log)) == null);
    const intent = (try d.resolveAtClock(120100, transport, &log)).?;
    try d.bindTargetEntry(intent, token(1));
    try d.targetEntryReceiptAtClock(.{ .token = token(1), .outcome = .executed, .effective_frame = 120100 }, transport);
    try std.testing.expectEqual(@as(u64, 2), d.entered_bar);
}
test "no-repeat full-pool equality uses every explicit exhaustion policy" {
    const records = try a.alloc(trace.ScheduleRecord, 4000);
    defer a.free(records);
    inline for (std.meta.fields(s.Exhaustion)) |field| {
        var def = selectors[0];
        def.kind = .no_repeat;
        def.no_repeat_window = 3;
        def.exhaustion = @enumFromInt(field.value);
        if (def.exhaustion == .fallback) def.fallback_segment = 2;
        var t = tables;
        t.selectors = (&def)[0..1];
        try bank.selection_validation.validate(a, t, .{});
        var state = sel.State.init(def);
        var log = logFor(records);
        const env = @import("sme-logic").Environment{ .committed_state = 0, .parameters = &.{0}, .contexts = &.{.{ .id = 1 }} };
        for (0..3) |_| {
            const choice = try sel.choose(t, .{}, 0, &state, 3, env, &log);
            try sel.commit(t, 0, &state, choice);
        }
        if (def.exhaustion == .reject) try std.testing.expectError(error.TransitionNotFound, sel.choose(t, .{}, 0, &state, 3, env, &log)) else {
            const choice = try sel.choose(t, .{}, 0, &state, 3, env, &log);
            try std.testing.expectEqual(def.exhaustion == .fallback, choice.fallback);
            try std.testing.expectEqual(def.exhaustion == .reset, choice.reset_history);
        }
    }
}
test "empty pools zero total weights malformed flat records and capacity are rejected explicitly" {
    var def = selectors[0];
    def.kind = .weighted_random;
    def.candidates.count = 0;
    def.exhaustion = .reject;
    var t = tables;
    t.selectors = (&def)[0..1];
    try bank.selection_validation.validate(a, t, .{});
    var state = sel.State.init(def);
    var records: [10]trace.ScheduleRecord = undefined;
    var log = logFor(&records);
    try std.testing.expectError(error.TransitionNotFound, sel.choose(t, .{}, 0, &state, 1, .{ .committed_state = 0, .parameters = &.{0}, .contexts = &.{.{ .id = 1 }} }, &log));
    def.exhaustion = .fallback;
    def.fallback_segment = 2;
    state = sel.State.init(def);
    const fallback = try sel.choose(t, .{}, 0, &state, 1, .{ .committed_state = 0, .parameters = &.{0}, .contexts = &.{.{ .id = 1 }} }, &log);
    try std.testing.expectEqual(@as(u32, 2), fallback.segment);
    def = selectors[0];
    def.kind = .weighted_random;
    var pool = candidates;
    for (&pool) |*p| p.weight = 0;
    t.candidates = &pool;
    try std.testing.expectError(error.InvalidMusicGraph, bank.selection_validation.validate(a, t, .{}));
    pool[0].weight = 1;
    try bank.selection_validation.validate(a, t, .{});
    def.history_capacity = 65;
    try std.testing.expectError(error.ResourceLimitExceeded, bank.selection_validation.validate(a, t, .{}));
    def.history_capacity = 3;
    t.instructions = &.{.{ .op = .load_context, .reference = 999 }};
    try std.testing.expectError(error.InvalidMusicGraph, bank.selection_validation.validate(a, t, .{}));
    t.instructions = &.{};
    def.candidates.count = 1;
    pool[2].segment = 999;
    try std.testing.expectError(error.InvalidMusicGraph, bank.selection_validation.validate(a, t, .{}));
    try std.testing.expectError(error.ResourceLimitExceeded, bank.selection_validation.validate(a, tables, .{ .max_table_records = 1 }));
}
test "snapshot every selector kind continues identical epochs choices and actual history" {
    const records = try a.alloc(trace.ScheduleRecord, 3000);
    defer a.free(records);
    const snapshot = try a.create(director.DirectorSelectorSnapshotV1);
    defer a.destroy(snapshot);
    inline for (std.meta.fields(s.SelectorKind)) |field| {
        var def = selectors[0];
        def.kind = @enumFromInt(field.value);
        if (def.kind == .fixed) def.candidates.count = 1;
        if (def.kind == .no_repeat or def.kind == .history) def.no_repeat_window = 1;
        var t = tables;
        t.selectors = (&def)[0..1];
        const d = try make(t);
        defer a.destroy(d);
        const other = try make(t);
        defer a.destroy(other);
        var log = logFor(records);
        try d.accept(&.{request(1, 0, 1, 0, .{ .set_state = .{ .state = 11, .priority = 1 } })}, 0, &log);
        try enter(d, (try d.resolve(0, 0, &log)).?, 1, 1, 0);
        try d.capture(snapshot);
        try other.restore(a, snapshot);
        try d.accept(&.{request(2, 2, 2, 0, .{ .set_state = .{ .state = 10, .priority = 1 } })}, 1, &log);
        const want = (try d.resolve(2, 1, &log)).?;
        try other.accept(&.{request(2, 2, 2, 0, .{ .set_state = .{ .state = 10, .priority = 1 } })}, 1, &log);
        const got = (try other.resolve(2, 1, &log)).?;
        try std.testing.expectEqualDeep(want, got);
        try std.testing.expectEqualDeep(d.selectors[0], other.selectors[0]);
    }
}
test "snapshot rejects selector kind capacity build mismatches and restores atomically" {
    const original = try make(tables);
    defer a.destroy(original);
    const snap = try a.create(director.DirectorSelectorSnapshotV1);
    defer a.destroy(snap);
    try original.capture(snap);
    var def = selectors[0];
    def.kind = .shuffle;
    var t = tables;
    t.selectors = (&def)[0..1];
    const changed = try make(t);
    defer a.destroy(changed);
    try std.testing.expectError(error.UnsupportedCapability, changed.restore(a, snap));
    try std.testing.expectEqual(s.SelectorKind.shuffle, changed.selectors[0].kind);
    def.kind = .sequence;
    def.history_capacity = 2;
    try changed.init(a, .{ .tables = t, .bank_build_id = 1, .seed = 123, .initial_state = 10, .initial_segment = 100, .context = 1 });
    try std.testing.expectError(error.UnsupportedCapability, changed.restore(a, snap));
    changed.bank_build_id = 2;
    try std.testing.expectError(error.UnsupportedCapability, changed.restore(a, snap));
    snap.length = @intCast(director.snapshot_capacity + 1);
    try std.testing.expectError(error.InvalidMusicGraph, original.restore(a, snap));
}
test "rule priority specificity authored order and condition rejection are traced" {
    var rules = [_]s.Transition{ .{ .key = .{ .id = 70 }, .from = 0, .to = 1, .priority = 1, .specificity = 100, .authored_order = 0 }, .{ .key = .{ .id = 71 }, .from = 0, .to = 1, .priority = 2, .specificity = 1, .authored_order = 0 }, .{ .key = .{ .id = 72 }, .from = 0, .to = 1, .priority = 2, .specificity = 2, .authored_order = 4 }, .{ .key = .{ .id = 73 }, .from = 0, .to = 1, .priority = 2, .specificity = 2, .authored_order = 3 } };
    var t = tables;
    t.transitions = &rules;
    const d = try make(t);
    defer a.destroy(d);
    const records = try a.alloc(trace.ScheduleRecord, 1000);
    defer a.free(records);
    var log = logFor(records);
    try d.accept(&.{request(1, 0, 1, 0, .{ .set_state = .{ .state = 11, .priority = 1 } })}, 0, &log);
    const intent = (try d.resolve(0, 0, &log)).?;
    try std.testing.expectEqual(@as(u64, 73), intent.rule_id);
    var rejected: usize = 0;
    for (records[0..log.count]) |r| if (r.reason == .lower_priority) {
        rejected += 1;
    };
    try std.testing.expectEqual(@as(usize, 3), rejected);
}
test "smoothing rounds final Q16 value ties-even including odd starts" {
    var p = s.Parameter{ .key = .{ .id = 40 }, .minimum = 0, .maximum = 1, .initial = 1.0 / 65536.0, .attack_frames = 2, .release_frames = 2 };
    var t = tables;
    t.parameters = (&p)[0..1];
    const d = try make(t);
    defer a.destroy(d);
    var records: [4]trace.ScheduleRecord = undefined;
    var log = logFor(&records);
    try d.accept(&.{request(1, 0, 1, 0, .{ .set_parameter = .{ .parameter = 40, .value_q16 = 2 } })}, 0, &log);
    try d.advance(1, 0);
    try std.testing.expectEqual(@as(i32, 2), d.values[0]);
}
test "release memory bounds remain fixed and runtime APIs carry no allocator" {
    try std.testing.expect(director.owned_state_bytes <= 128 * 1024);
    try std.testing.expect(director.owned_snapshot_bytes <= 161 * 1024);
    try std.testing.expect(@import("sme-logic").stack_bytes <= 2048);
}
test "diagnostic capacity is observational while control resource capacities stay strict" {
    const d = try make(tables);
    defer a.destroy(d);
    var empty: [0]trace.ScheduleRecord = .{};
    var log = logFor(&empty);
    try d.accept(&.{request(1, 0, 1, 0, .{ .set_state = .{ .state = 11, .priority = 1 } })}, 0, &log);
    try std.testing.expectEqual(@as(u64, 1), d.last_request_id);
    try std.testing.expectEqual(@as(u64, 2), d.request_epoch);
    try std.testing.expectError(error.IncompleteTrace, log.requireComplete());
    try std.testing.expectError(error.ResourceLimitExceeded, bank.selection_validation.validate(a, tables, .{ .max_planner_candidates = 2 }));
    var st = selectors[0];
    st.kind = .no_repeat;
    st.no_repeat_window = 4;
    st.history_capacity = 4;
    var t = tables;
    t.selectors = (&st)[0..1];
    try std.testing.expectError(error.InvalidMusicGraph, bank.selection_validation.validate(a, t, .{}));
}
test "actual Clock changing meter loop serial counts authored bars not quarter beats" {
    const tempo = @import("sme-tempo");
    const clock = @import("sme-clock");
    var compiled = try tempo.compile(a, .{ .header = .{ .ppq = 24, .loop_present = 1, .loop_start_tick = 72, .loop_end_tick = 156 }, .regions = &.{.{ .start_tick = 0, .end_tick = 156 }}, .meters = &.{ .{ .tick = 0, .numerator = 3, .denominator = 4 }, .{ .tick = 72, .numerator = 7, .denominator = 8, .beat_groups = &.{ 3, 2, 2 } } } }, .{});
    defer compiled.deinit();
    const transport = clock.Clock.init(try compiled.map(), 0);
    try std.testing.expectEqual(@as(u64, 0), try director.Director.barAtClock(transport, 71999));
    try std.testing.expectEqual(@as(u64, 1), try director.Director.barAtClock(transport, 72000));
    try std.testing.expectEqual(@as(u64, 2), try director.Director.barAtClock(transport, 156000));
    try std.testing.expectEqual(@as(u64, 3), try director.Director.barAtClock(transport, 240000));
}
test "ReplayInputV2 envelope with acceptance frames reproduces intents and canonical trace" {
    const recording = @import("sme-trace");
    const header: trace.Header = .{ .compiler_version = 1, .algorithm_version = 1, .bank_content_hash = @splat(1), .profile = 1, .seed = 123, .initial_state_hash = @splat(2), .sample_rate = 48000, .quantum_frames = 256, .bank_major = 1, .bank_minor = 0, .bank_build_id = 1, .generation = 1, .capacity_profile_hash = @splat(3) };
    const inputs = [_]trace.Input{ request(1, 10, 1, 0, .{ .set_parameter = .{ .parameter = 40, .value_q16 = 65536 } }), request(2, 20, 2, 0, .{ .set_state = .{ .state = 11, .priority = 1 } }) };
    var encoded: [4096]u8 = undefined;
    const bytes = try recording.encode(trace.Input, &encoded, header, &inputs);
    var decoded = try recording.decodeInputEnvelope(a, recording.inputEnvelope(header, bytes), 16);
    defer decoded.deinit();
    const live = try make(tables);
    defer a.destroy(live);
    const replayed = try make(tables);
    defer a.destroy(replayed);
    const lr = try a.alloc(trace.ScheduleRecord, 1000);
    defer a.free(lr);
    const rr = try a.alloc(trace.ScheduleRecord, 1000);
    defer a.free(rr);
    var ll = logFor(lr);
    var rl = logFor(rr);
    try live.accept(&inputs, 0, &ll);
    try replayed.accept(decoded.records, 0, &rl);
    const li = (try live.resolve(30, 0, &ll)).?;
    const ri = (try replayed.resolve(30, 0, &rl)).?;
    try std.testing.expectEqualDeep(li, ri);
    try std.testing.expectEqual(ll.count, rl.count);
    const lb = try a.alloc(u8, 64 * 1024);
    defer a.free(lb);
    const rb = try a.alloc(u8, 64 * 1024);
    defer a.free(rb);
    const live_trace = try recording.encode(trace.ScheduleRecord, lb, header, lr[0..ll.count]);
    const replay_trace = try recording.encode(trace.ScheduleRecord, rb, header, rr[0..rl.count]);
    try std.testing.expectEqualSlices(u8, live_trace, replay_trace);
    // Same canonical tick/order with a different accepted frame changes the
    // actual smoothing sample. Acceptance frame is a semantic replay input.
    const later = try make(tables);
    defer a.destroy(later);
    var shifted = inputs;
    shifted[0].position.accepted_control_frame = 0;
    var sl = logFor(rr);
    try later.accept(&shifted, 0, &sl);
    try later.advance(30, 0);
    try std.testing.expect(later.values[0] != live.values[0]);
}
test "maximum-density admitted snapshot restore retains 8192 high-index history IDs" {
    const segment_rows = try a.alloc(s.Segment, s.Limits.records);
    defer a.free(segment_rows);
    for (segment_rows, 0..) |*segment, i| segment.* = .{ .key = .{ .id = 100 + i } };
    const defs = try a.alloc(s.Selector, s.Limits.selection_selectors);
    defer a.free(defs);
    const pool = try a.alloc(s.Candidate, s.Limits.selector_history * s.Limits.selection_selectors);
    defer a.free(pool);
    for (defs, 0..) |*def, i| {
        def.* = .{ .key = .{ .id = 20 + i }, .kind = .sequence, .history_capacity = s.Limits.selector_history, .candidates = .{ .first = @intCast(i * s.Limits.selector_history), .count = s.Limits.selector_history } };
        for (0..s.Limits.selector_history) |j| pool[i * s.Limits.selector_history + j] = .{ .segment = @intCast(segment_rows.len - s.Limits.selector_history + j), .authored_order = @intCast(j) };
    }
    const t: s.Tables = .{ .states = &.{.{ .key = .{ .id = 10 } }}, .segments = segment_rows, .selectors = defs, .candidates = pool };
    const d = try make(t);
    defer a.destroy(d);
    const restored = try make(t);
    defer a.destroy(restored);
    const snap = try a.create(director.DirectorSelectorSnapshotV1);
    defer a.destroy(snap);
    var records: [130]trace.ScheduleRecord = undefined;
    var log = logFor(&records);
    for (defs, 0..) |_, i| for (0..s.Limits.selector_history) |_| {
        log.count = 0;
        const choice = try sel.choose(t, .{}, @intCast(i), &d.selectors[i], 123, .{ .committed_state = 0, .parameters = &.{}, .contexts = &.{} }, &log);
        try sel.commit(t, @intCast(i), &d.selectors[i], choice);
    };
    try d.capture(snap);
    const before = std.Io.Clock.awake.now(std.testing.io);
    try restored.restore(a, snap);
    const after = std.Io.Clock.awake.now(std.testing.io);
    std.debug.print("TASK008 maximum-density restore: {d} ns; {d} payload bytes; 65536 segments; 8192 history entries\n", .{ before.durationTo(after).nanoseconds, snap.length });
    for (defs, 0..) |_, i| try std.testing.expectEqualSlices(u64, d.selectors[i].history[0..64], restored.selectors[i].history[0..64]);
}
test "same committed state request clears after arbitration and never locks later priorities" {
    const d = try make(tables);
    defer a.destroy(d);
    const records = try a.alloc(trace.ScheduleRecord, 1000);
    defer a.free(records);
    var log = logFor(records);
    try d.accept(&.{ request(1, 0, 1, 0, .{ .set_state = .{ .state = 10, .priority = 9 } }), request(2, 0, 1, 1, .{ .set_state = .{ .state = 11, .priority = 1 } }) }, 0, &log);
    try std.testing.expect((try d.resolve(0, 0, &log)) == null);
    try d.accept(&.{request(3, 1, 2, 0, .{ .set_state = .{ .state = 11, .priority = 1 } })}, 0, &log);
    try std.testing.expect((try d.resolve(1, 0, &log)) != null);
}
test "hysteresis requires continuous target dwell through rapid canonical churn" {
    var st = states;
    st[1].hysteresis_bars = 2;
    var t = tables;
    t.states = &st;
    const d = try make(t);
    defer a.destroy(d);
    const records = try a.alloc(trace.ScheduleRecord, 1000);
    defer a.free(records);
    var log = logFor(records);
    try d.accept(&.{request(1, 0, 1, 0, .{ .set_state = .{ .state = 11, .priority = 1 } })}, 0, &log);
    try std.testing.expect((try d.resolve(1, 1, &log)) == null);
    try std.testing.expectEqual(trace.Reason.hysteresis, records[log.count - 1].reason);
    try d.accept(&.{request(2, 2, 2, 0, .{ .set_state = .{ .state = 12, .priority = 1 } })}, 1, &log);
    try d.accept(&.{request(3, 3, 3, 0, .{ .set_state = .{ .state = 11, .priority = 1 } })}, 2, &log);
    try std.testing.expect((try d.resolve(4, 3, &log)) == null);
    try std.testing.expectEqual(@as(u64, 0), d.selectors[0].epoch);
    try std.testing.expect((try d.resolve(5, 4, &log)) != null);
}
test "all64 retained bound intents exhaust explicitly and cancelled receipt recovers capacity" {
    const d = try make(tables);
    defer a.destroy(d);
    const records = try a.alloc(trace.ScheduleRecord, 1000);
    defer a.free(records);
    var log = logFor(records);
    for (1..65) |n| {
        log.count = 0;
        const id: @TypeOf(d.last_request_id) = @intCast(n);
        try d.accept(&.{request(id, id, id, 0, .{ .set_state = .{ .state = if (n % 2 == 0) 11 else 12, .priority = 1 } })}, 0, &log);
        const intent = (try d.resolve(id, 0, &log)).?;
        try d.bindTargetEntry(intent, token(id));
    }
    try std.testing.expectEqual(@as(usize, 64), d.pendingCount());
    try std.testing.expectEqual(@as(u16, 0), d.selectors[0].history_len);
    log.count = 0;
    try d.accept(&.{request(65, 65, 65, 0, .{ .set_state = .{ .state = 11, .priority = 1 } })}, 0, &log);
    try std.testing.expectError(error.ResourceLimitExceeded, d.resolve(65, 0, &log));
    try std.testing.expectEqual(@as(u64, 64), d.selectors[0].epoch);
    try d.targetEntryReceipt(.{ .token = token(1), .outcome = .cancelled, .effective_frame = 65 }, 0);
    try std.testing.expect((try d.resolve(65, 0, &log)) != null);
    try std.testing.expectEqual(@as(usize, 64), d.pendingCount());
    try std.testing.expectEqual(@as(u16, 0), d.selectors[0].history_len);
}
test "ample zero disabled and full trace sinks preserve decisions history and logical sequence" {
    const ample = try make(tables);
    defer a.destroy(ample);
    const zero = try make(tables);
    defer a.destroy(zero);
    const disabled = try make(tables);
    defer a.destroy(disabled);
    const full = try make(tables);
    defer a.destroy(full);
    const rows = try a.alloc(trace.ScheduleRecord, 1000);
    defer a.free(rows);
    var al = logFor(rows);
    var zl = logFor(&.{});
    var dl = sel.Trace.disabled(al.base);
    var one: [1]trace.ScheduleRecord = undefined;
    var fl = logFor(&one);
    const inputs = [_]trace.Input{ request(1, 0, 1, 0, .{ .set_parameter = .{ .parameter = 40, .value_q16 = 32768 } }), request(2, 1, 2, 0, .{ .set_state = .{ .state = 11, .priority = 1 } }) };
    var intents: [4]director.TransitionIntent = undefined;
    for ([_]*director.Director{ ample, zero, disabled, full }, [_]*sel.Trace{ &al, &zl, &dl, &fl }, 0..) |d, log, i| {
        try d.accept(&inputs, 0, log);
        intents[i] = (try d.resolve(1, 0, log)).?;
        try enter(d, intents[i], 1, 2, 0);
    }
    for (intents[1..]) |intent| try std.testing.expectEqualDeep(intents[0], intent);
    for ([_]*director.Director{ zero, disabled, full }) |d| {
        try std.testing.expectEqualDeep(ample.selectors[0], d.selectors[0]);
        try std.testing.expectEqual(ample.committed_state, d.committed_state);
    }
    try al.requireComplete();
    for ([_]*sel.Trace{ &zl, &dl, &fl }) |log| {
        try std.testing.expectEqual(al.next_sequence, log.next_sequence);
        try std.testing.expect(log.dropped > 0);
        try std.testing.expectError(error.IncompleteTrace, log.requireComplete());
    }
    try std.testing.expectEqual(@as(u64, 0), rows[0].sequence);
    try std.testing.expectEqual(al.next_sequence - 1, rows[al.count - 1].sequence);
    const header: trace.Header = .{ .compiler_version = 1, .algorithm_version = 1, .bank_content_hash = @splat(1), .profile = 1, .seed = 123, .initial_state_hash = @splat(2), .sample_rate = 48000, .quantum_frames = 256, .bank_major = 1, .bank_minor = 0, .bank_build_id = 1, .generation = 1, .capacity_profile_hash = @splat(3) };
    try al.recordingHeader(header).validate();
    try std.testing.expectError(error.IncompleteTrace, zl.recordingHeader(header).validate());
}
test "target plan high-water rejects consumed reuse new epochs and persists through restore" {
    const d = try make(tables);
    defer a.destroy(d);
    const restored = try make(tables);
    defer a.destroy(restored);
    const snap = try a.create(director.DirectorSelectorSnapshotV1);
    defer a.destroy(snap);
    var log = sel.Trace.disabled(.{ .kind = .selector_choice, .context = 1, .transport_epoch = 1, .asset_generation = 1 });
    try d.accept(&.{request(1, 1, 1, 0, .{ .set_state = .{ .state = 11, .priority = 1 } })}, 0, &log);
    const first = (try d.resolve(1, 0, &log)).?;
    try d.bindTargetEntry(first, token(1));
    const cancelled: music.PhaseReceipt = .{ .token = token(1), .outcome = .cancelled, .effective_frame = 1 };
    try d.targetEntryReceipt(cancelled, 0);
    try d.capture(snap);
    try restored.restore(a, snap);
    const second = (try restored.resolve(2, 0, &log)).?;
    try std.testing.expectError(error.InvalidState, restored.bindTargetEntry(second, token(1)));
    var recycled = token(1);
    recycled.plan_epoch = @enumFromInt(2);
    recycled.phase_id = @enumFromInt(99);
    try std.testing.expectError(error.InvalidState, restored.bindTargetEntry(second, recycled));
    try std.testing.expectEqual(@as(u64, 2), (try restored.nextPlanIdFloor()).value());
    try restored.bindTargetEntry(second, token(2));
    try std.testing.expectError(error.InvalidState, restored.targetEntryReceipt(cancelled, 0));
    try std.testing.expectEqual(@as(usize, 1), restored.pendingCount());
    try restored.targetEntryReceipt(.{ .token = token(2), .outcome = .cancelled, .effective_frame = 2 }, 0);
    try restored.restore(a, snap);
    try std.testing.expectEqual(@as(u64, 3), (try restored.nextPlanIdFloor()).value());
    restored.last_bound_plan_id = std.math.maxInt(u64);
    try std.testing.expectError(error.ResourceLimitExceeded, restored.nextPlanIdFloor());
}
test "snapshot rejects missing accepted position impossible reset and direction-wrong ramp" {
    const d = try make(tables);
    defer a.destroy(d);
    const restored = try make(tables);
    defer a.destroy(restored);
    const snap = try a.create(director.DirectorSelectorSnapshotV1);
    defer a.destroy(snap);
    var log = sel.Trace.disabled(.{ .kind = .selector_choice, .context = 1, .transport_epoch = 1, .asset_generation = 1 });
    try d.accept(&.{request(1, 1, 1, 0, .{ .set_state = .{ .state = 11, .priority = 1 } })}, 0, &log);
    _ = try d.resolve(1, 0, &log);
    const position = d.last_position;
    d.last_position = null;
    try d.capture(snap);
    try std.testing.expectError(error.InvalidMusicGraph, restored.restore(a, snap));
    d.last_position = position;
    d.pending[0].choice.reset_history = true;
    try d.capture(snap);
    try std.testing.expectError(error.InvalidMusicGraph, restored.restore(a, snap));
    d.pending[0].choice.reset_history = false;
    try d.accept(&.{request(2, 2, 2, 0, .{ .set_parameter = .{ .parameter = 40, .value_q16 = 65536 } })}, 0, &log);
    d.parameters[0].duration = tables.parameters[0].release_frames;
    try d.capture(snap);
    try std.testing.expectError(error.InvalidMusicGraph, restored.restore(a, snap));
}
test "same owner cannot resurrect consumed bound identities from an older snapshot" {
    const d = try make(tables);
    defer a.destroy(d);
    const fresh = try make(tables);
    defer a.destroy(fresh);
    const snap = try a.create(director.DirectorSelectorSnapshotV1);
    defer a.destroy(snap);
    var log = sel.Trace.disabled(.{ .kind = .selector_choice, .context = 1, .transport_epoch = 1, .asset_generation = 1 });
    try d.accept(&.{request(1, 1, 1, 0, .{ .set_state = .{ .state = 11, .priority = 1 } })}, 0, &log);
    const intent = (try d.resolve(1, 0, &log)).?;
    try d.bindTargetEntry(intent, token(1));
    try d.capture(snap);
    // A fresh owner may resume this saved binding; a still-active same owner may
    // restore it too, but a terminal identity may never be reactivated.
    try fresh.restore(a, snap);
    try d.restore(a, snap);
    const receipt: music.PhaseReceipt = .{ .token = token(1), .outcome = .executed, .effective_frame = 1 };
    try d.targetEntryReceipt(receipt, 0);
    try std.testing.expectError(error.InvalidState, d.restore(a, snap));
    try std.testing.expectError(error.InvalidState, d.targetEntryReceipt(receipt, 0));
    try std.testing.expectEqual(@as(u64, 1), d.selectors[0].revision);
}
test "snapshot current intent binds exact committed source desired priority and acceptance frame" {
    var rules: [transitions.len + 1]s.Transition = undefined;
    @memcpy(rules[0..transitions.len], &transitions);
    rules[transitions.len] = .{ .key = .{ .id = 99 }, .from = 1, .to = 1 };
    var t = tables;
    t.transitions = &rules;
    const snap = try a.create(director.DirectorSelectorSnapshotV1);
    defer a.destroy(snap);
    for (0..3) |variant| {
        const d = try make(t);
        defer a.destroy(d);
        const restored = try make(t);
        defer a.destroy(restored);
        var log = sel.Trace.disabled(.{ .kind = .selector_choice, .context = 1, .transport_epoch = 1, .asset_generation = 1 });
        try d.accept(&.{request(1, 1, 1, 0, .{ .set_state = .{ .state = 11, .priority = 1 } })}, 0, &log);
        _ = try d.resolve(1, 0, &log);
        switch (variant) {
            0 => {
                d.pending[0].intent.from = 11;
                d.pending[0].intent.rule_id = 99;
            },
            1 => d.pending[0].intent.priority = 255,
            2 => d.pending[0].accepted_frame = 0,
            else => unreachable,
        }
        try d.capture(snap);
        try std.testing.expectError(error.InvalidMusicGraph, restored.restore(a, snap));
    }
}
test "stop wins both same-tick request orders split batches and saved barriers" {
    const snap = try a.create(director.DirectorSelectorSnapshotV1);
    defer a.destroy(snap);
    for ([_]trace.RequestPayload{ .stop_boundary, .stop_emergency }) |stop| for ([_]bool{ false, true }) |stop_first| {
        const d = try make(tables);
        defer a.destroy(d);
        const restored = try make(tables);
        defer a.destroy(restored);
        var log = sel.Trace.disabled(.{ .kind = .selector_choice, .context = 1, .transport_epoch = 1, .asset_generation = 1 });
        const state: trace.RequestPayload = .{ .set_state = .{ .state = 11, .priority = 255 } };
        try d.accept(&.{request(1, 1, 1, 0, if (stop_first) stop else state)}, 0, &log);
        try d.accept(&.{request(2, 2, 1, 1, if (stop_first) state else stop)}, 0, &log);
        try std.testing.expect((try d.resolve(2, 0, &log)) == null);
        try std.testing.expectEqual(@as(u64, 0), d.selectors[0].epoch);
        try d.capture(snap);
        try restored.restore(a, snap);
        try restored.accept(&.{request(3, 3, 1, 2, state)}, 0, &log);
        try std.testing.expect((try restored.resolve(3, 0, &log)) == null);
        try restored.accept(&.{request(4, 4, 2, 0, state)}, 0, &log);
        try std.testing.expect((try restored.resolve(4, 0, &log)) != null);
    };
}
test "pause wins same-tick resume while a later tick can release deferred desire" {
    for ([_]bool{ false, true }) |pause_first| {
        const d = try make(tables);
        defer a.destroy(d);
        var log = sel.Trace.disabled(.{ .kind = .selector_choice, .context = 1, .transport_epoch = 1, .asset_generation = 1 });
        try d.accept(&.{ request(1, 1, 1, 0, if (pause_first) .pause else .@"resume"), request(2, 2, 1, 1, if (pause_first) .@"resume" else .pause), request(3, 3, 1, 2, .{ .set_state = .{ .state = 11, .priority = 255 } }) }, 0, &log);
        try std.testing.expect(d.paused);
        try std.testing.expect((try d.resolve(3, 0, &log)) == null);
        try d.accept(&.{request(4, 4, 2, 0, .@"resume")}, 0, &log);
        try std.testing.expect((try d.resolve(4, 0, &log)) != null);
    }
}
test "winner decision traces retain its original canonical acceptance position" {
    const d = try make(tables);
    defer a.destroy(d);
    const rows = try a.alloc(trace.ScheduleRecord, 1000);
    defer a.free(rows);
    var log = logFor(rows);
    try d.accept(&.{ request(1, 1, 1, 0, .{ .set_state = .{ .state = 11, .priority = 9 } }), request(2, 2, 2, 0, .{ .set_state = .{ .state = 12, .priority = 1 } }) }, 0, &log);
    _ = (try d.resolve(2, 0, &log)).?;
    var decisions: usize = 0;
    for (rows[0..log.count]) |row| if (row.request_id == 1 and (row.kind == .rule_candidate or row.kind == .selector_choice)) {
        try std.testing.expectEqual(@as(u64, 1), row.control_tick);
        try std.testing.expectEqual(@as(u64, 1), row.accepted_control_frame);
        try std.testing.expectEqual(@as(u64, 0), row.input_order);
        decisions += 1;
    };
    try std.testing.expect(decisions > 0);
}
test "shuffle external fallback entries preserve consumed pool through actual receipts and snapshots" {
    var def = selectors[0];
    def.kind = .shuffle;
    def.candidates.count = 2;
    def.history_capacity = 2;
    def.exhaustion = .fallback;
    def.fallback_segment = 2;
    var t = tables;
    t.selectors = (&def)[0..1];
    const d = try make(t);
    defer a.destroy(d);
    const restored = try make(t);
    defer a.destroy(restored);
    const snap = try a.create(director.DirectorSelectorSnapshotV1);
    defer a.destroy(snap);
    var log = sel.Trace.disabled(.{ .kind = .selector_choice, .context = 1, .transport_epoch = 1, .asset_generation = 1 });
    var first_id: u64 = 0;
    for (1..5) |n| {
        const id: u64 = @intCast(n);
        try d.accept(&.{request(id, id, id, 0, .{ .set_state = .{ .state = if (n % 2 == 1) 11 else 10, .priority = 1 } })}, 0, &log);
        const intent = (try d.resolve(id, 0, &log)).?;
        if (n == 1) first_id = intent.resolved_segment else if (n == 2) try std.testing.expect(intent.resolved_segment != first_id) else try std.testing.expectEqual(@as(u64, 102), intent.resolved_segment);
        try enter(d, intent, id, id, 0);
        try d.capture(snap);
        try restored.restore(a, snap);
        try std.testing.expectEqualDeep(d.selectors[0], restored.selectors[0]);
    }
    try std.testing.expectEqual(@as(u64, 4), d.selectors[0].revision);
    try std.testing.expectEqual(@as(u16, 2), d.selectors[0].history_len);
    for (d.selectors[0].history[0..2]) |id| try std.testing.expect(id != 102);
    d.selectors[0].history[0] = 102;
    try d.capture(snap);
    try std.testing.expectError(error.InvalidMusicGraph, restored.restore(a, snap));
}
test "shuffle in-pool fallback records real membership before conditions become true" {
    var def = selectors[0];
    def.kind = .shuffle;
    def.candidates.count = 2;
    def.history_capacity = 2;
    def.exhaustion = .fallback;
    def.fallback_segment = 0;
    var pool = candidates;
    pool[0].condition = 0;
    pool[1].condition = 0;
    var t = tables;
    t.selectors = (&def)[0..1];
    t.candidates = &pool;
    t.contexts = &.{.{ .key = .{ .id = 50 }, .kind = .boolean }};
    t.logic = &.{.{ .key = .{ .id = 60 }, .instructions = .{ .count = 2 } }};
    t.instructions = &.{ .{ .op = .load_context, .reference = 0 }, .{ .op = .return_bool } };
    const d = try make(t);
    defer a.destroy(d);
    var log = sel.Trace.disabled(.{ .kind = .selector_choice, .context = 1, .transport_epoch = 1, .asset_generation = 1 });
    try d.accept(&.{request(1, 1, 1, 0, .{ .set_state = .{ .state = 11, .priority = 1 } })}, 0, &log);
    const first = (try d.resolve(1, 0, &log)).?;
    try std.testing.expectEqual(@as(u64, 100), first.resolved_segment);
    try enter(d, first, 1, 1, 0);
    try d.accept(&.{ request(2, 2, 2, 0, .{ .context_boolean = .{ .key = 50, .value = true } }), request(3, 2, 2, 1, .{ .set_state = .{ .state = 10, .priority = 1 } }) }, 0, &log);
    const second = (try d.resolve(2, 0, &log)).?;
    try std.testing.expectEqual(@as(u64, 101), second.resolved_segment);
    try enter(d, second, 2, 2, 0);
}

test "snapshot superseded pending cannot impersonate a different desired request" {
    const snap = try a.create(director.DirectorSelectorSnapshotV1);
    defer a.destroy(snap);
    const d = try make(tables);
    defer a.destroy(d);
    const restored = try make(tables);
    defer a.destroy(restored);
    var log = sel.Trace.disabled(.{ .kind = .selector_choice, .context = 1, .transport_epoch = 1, .asset_generation = 1 });
    try d.accept(&.{request(1, 1, 1, 0, .{ .set_state = .{ .state = 11, .priority = 1 } })}, 0, &log);
    const old = (try d.resolve(1, 0, &log)).?;
    try d.bindTargetEntry(old, token(1));
    try d.accept(&.{request(2, 2, 2, 0, .{ .set_state = .{ .state = 12, .priority = 2 } })}, 0, &log);
    try d.capture(snap);
    try restored.restore(a, snap);
    try restored.targetEntryReceipt(.{ .token = token(1), .outcome = .executed, .effective_frame = 2 }, 0);
    try std.testing.expectEqual(@as(u64, 2), restored.desired.?.request_id);
    const fresh = try make(tables);
    defer a.destroy(fresh);
    d.pending[0].intent.request_id = 2;
    try d.capture(snap);
    try std.testing.expectError(error.InvalidMusicGraph, fresh.restore(a, snap));
}
test "snapshot distinct request IDs require distinct strictly ordered acceptance positions" {
    const d = try make(tables);
    defer a.destroy(d);
    const restored = try make(tables);
    defer a.destroy(restored);
    const snap = try a.create(director.DirectorSelectorSnapshotV1);
    defer a.destroy(snap);
    var log = sel.Trace.disabled(.{ .kind = .selector_choice, .context = 1, .transport_epoch = 1, .asset_generation = 1 });
    try d.accept(&.{ request(1, 1, 1, 0, .{ .set_state = .{ .state = 11, .priority = 9 } }), request(2, 2, 2, 0, .{ .set_state = .{ .state = 12, .priority = 1 } }) }, 0, &log);
    try d.capture(snap);
    try restored.restore(a, snap);
    d.desired.?.position = d.last_position.?;
    try d.capture(snap);
    try std.testing.expectError(error.InvalidMusicGraph, restored.restore(a, snap));
}

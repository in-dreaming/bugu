//! Narrow typed migration consumer, not whole-bank admission qualification.
const std = @import("std");
const director = @import("sme-director");
const projection = @import("sme-resident-migration");
const selector = @import("sme-selector");
const music = @import("music");
const s = @import("sme-bank").schema;
const trace = @import("sme-trace").schema;
const a = std.testing.allocator;
const t = std.testing;
const source_states = [_]s.State{ .{ .key = .{ .id = 10 }, .selector = 0 }, .{ .key = .{ .id = 11 }, .selector = 1 } };
const source_segments = [_]s.Segment{ .{ .key = .{ .id = 1000 } }, .{ .key = .{ .id = 1001 } }, .{ .key = .{ .id = 1002 } } };
const source_selectors = [_]s.Selector{
    .{ .key = .{ .id = 20 }, .kind = .sequence, .candidates = .{ .count = 3 }, .history_capacity = 3, .exhaustion = .reset },
    .{ .key = .{ .id = 21 }, .kind = .no_repeat, .candidates = .{ .count = 3 }, .history_capacity = 3, .no_repeat_window = 2, .exhaustion = .reset },
};
const source_candidates = [_]s.Candidate{ .{ .segment = 0, .authored_order = 0 }, .{ .segment = 1, .authored_order = 1 }, .{ .segment = 2, .authored_order = 2 } };
const source_transitions = [_]s.Transition{ .{ .key = .{ .id = 30 }, .from = 0, .to = 1, .selector = 1 }, .{ .key = .{ .id = 31 }, .from = 1, .to = 0, .selector = 0 } };
const source_tables: s.Tables = .{ .states = &source_states, .segments = &source_segments, .selectors = &source_selectors, .candidates = &source_candidates, .transitions = &source_transitions };
const Fixture = struct {
    states: [2]s.State = .{ .{ .key = .{ .id = 111 }, .selector = 0 }, .{ .key = .{ .id = 110 }, .selector = 1 } },
    segments: [3]s.Segment = .{ .{ .key = .{ .id = 2001 } }, .{ .key = .{ .id = 2002 } }, .{ .key = .{ .id = 2000 } } },
    selectors: [2]s.Selector = .{
        .{ .key = .{ .id = 121 }, .kind = .no_repeat, .candidates = .{ .count = 3 }, .history_capacity = 3, .no_repeat_window = 2, .exhaustion = .reset },
        .{ .key = .{ .id = 120 }, .kind = .sequence, .candidates = .{ .count = 3 }, .history_capacity = 3, .exhaustion = .reset },
    },
    candidates: [3]s.Candidate = .{ .{ .segment = 2, .authored_order = 0 }, .{ .segment = 0, .authored_order = 1 }, .{ .segment = 1, .authored_order = 2 } },
    transitions: [2]s.Transition = .{ .{ .key = .{ .id = 30 }, .from = 1, .to = 0, .selector = 0 }, .{ .key = .{ .id = 31 }, .from = 0, .to = 1, .selector = 1 } },
    fn tables(self: *const Fixture) s.Tables {
        return .{ .states = &self.states, .segments = &self.segments, .selectors = &self.selectors, .candidates = &self.candidates, .transitions = &self.transitions };
    }
};
const Contracts = struct {
    map: projection.migration.MigrationMapV1,
    rules: projection.policy.RuntimeMigrationPolicyV1,
    fn init(f: *const Fixture, history: projection.migration.HistoryPolicy, epoch: projection.policy.EpochPolicy, reverse: bool) !Contracts {
        const old_states = [_]music.MusicStateId{ @enumFromInt(10), @enumFromInt(11) };
        const fresh_states = [_]music.MusicStateId{ @enumFromInt(110), @enumFromInt(111) };
        const old_segments = [_]music.SegmentId{ @enumFromInt(1000), @enumFromInt(1001), @enumFromInt(1002) };
        const fresh_segments = [_]music.SegmentId{ @enumFromInt(2000), @enumFromInt(2001), @enumFromInt(2002) };
        const old_selectors = [_]music.SegmentSelectorId{ @enumFromInt(20), @enumFromInt(21) };
        const fresh_selectors = [_]music.SegmentSelectorId{ @enumFromInt(f.selectors[1].key.id), @enumFromInt(121) };
        const old: projection.migration.Inventory = .{ .states = &old_states, .segments = &old_segments, .selectors = &old_selectors };
        const fresh: projection.migration.Inventory = .{ .states = &fresh_states, .segments = &fresh_segments, .selectors = &fresh_selectors };
        const context: projection.migration.ValidationContext = .{ .from_build_id = if (reverse) 2 else 1, .to_build_id = if (reverse) 1 else 2, .source = if (reverse) fresh else old, .target = if (reverse) old else fresh, .required = if (reverse) fresh else old };
        var states: [2]projection.migration.StateMapping = undefined;
        var segments: [3]projection.migration.SegmentMapping = undefined;
        var selectors: [2]projection.migration.SelectorMapping = undefined;
        for (&states, context.source.states, context.target.states) |*pair, from, to| pair.* = .{ .from = from, .to = to };
        for (&segments, context.source.segments, context.target.segments) |*pair, from, to| pair.* = .{ .from = from, .to = to };
        for (&selectors, context.source.selectors, context.target.selectors) |*pair, from, to| pair.* = .{ .from = from, .to = to };
        var map = try projection.migration.MigrationMapV1.init(a, .{ .from_build_id = context.from_build_id, .to_build_id = context.to_build_id, .required_capabilities = if (history == .remap_exact) 15 else 23, .history_policy = history, .states = &states, .segments = &segments, .selectors = &selectors }, context);
        errdefer map.deinit();
        const kinds_old = [_]projection.policy.Selector{ .{ .id = old_selectors[0], .stochastic = false }, .{ .id = old_selectors[1], .stochastic = true } };
        const kinds_fresh = [_]projection.policy.Selector{ .{ .id = fresh_selectors[0], .stochastic = false }, .{ .id = fresh_selectors[1], .stochastic = true } };
        const rules = try projection.policy.RuntimeMigrationPolicyV1.init(a, .{ .from_build_id = context.from_build_id, .to_build_id = context.to_build_id, .map_hash = map.content_hash, .required_capabilities = if (epoch == .preserve_epoch) 1 else 2, .entries = &.{.{ .from = selectors[1].from, .to = selectors[1].to, .policy = epoch }} }, &map, context, .{ .source = if (reverse) &kinds_fresh else &kinds_old, .target = if (reverse) &kinds_old else &kinds_fresh }, null);
        return .{ .map = map, .rules = rules };
    }
    fn deinit(self: *Contracts) void {
        self.rules.deinit();
        self.map.deinit();
    }
};
fn make(tables: s.Tables, build: u64, generation: u64, initial_state: u64, initial_segment: u64) !*director.Director {
    return makeEpoch(tables, build, generation, initial_state, initial_segment, 1);
}
fn makeEpoch(tables: s.Tables, build: u64, generation: u64, initial_state: u64, initial_segment: u64, transport_epoch: u64) !*director.Director {
    const d = try a.create(director.Director);
    errdefer a.destroy(d);
    try d.init(a, .{ .tables = tables, .bank_build_id = build, .asset_generation = generation, .seed = 123, .initial_state = initial_state, .initial_segment = initial_segment, .context = 7, .transport_epoch = transport_epoch });
    return d;
}
fn phase(generation: u64, transport: u64, plan: u64, frame: u64) music.PhaseReceipt {
    return .{ .token = .{ .context = @enumFromInt(7), .asset_generation = @enumFromInt(generation), .transport_epoch = @enumFromInt(transport), .plan_id = @enumFromInt(plan), .plan_epoch = @enumFromInt(1), .phase_id = @enumFromInt(1) }, .outcome = .executed, .effective_frame = frame };
}
fn enter(d: *director.Director, id: u64, target: u64, frame: u64, bar: u64) !void {
    var log = selector.Trace.disabled(.{ .kind = .selector_choice, .context = 7, .asset_generation = d.asset_generation, .transport_epoch = d.transport_epoch });
    try d.accept(&.{.{ .position = .{ .accepted_control_frame = frame, .control_tick = id, .input_order = id }, .payload = .{ .request = .{ .request_id = id, .producer = 1, .producer_order = id, .context = 7, .payload = .{ .set_state = .{ .state = target, .priority = 0 } } } } }}, bar, &log);
    const intent = if (!d.resident_started) (try d.resolveStart(bar, &log)).? else (try d.resolve(frame, bar, &log)).?;
    const receipt = phase(d.asset_generation, d.transport_epoch, id, frame);
    try d.bindTargetEntry(intent, receipt.token);
    try d.targetEntryReceipt(receipt, bar);
}
fn playing() !*director.Director {
    return playingEpoch(1);
}
fn playingEpoch(epoch: u64) !*director.Director {
    const d = try makeEpoch(source_tables, 1, 1, 10, 1000, epoch);
    errdefer a.destroy(d);
    try enter(d, 1, 10, 0, 0);
    try enter(d, 2, 11, 10, 1);
    try enter(d, 3, 10, 20, 2);
    return d;
}
fn anchor(generation: u64, epoch: u64, id: u64, frame: u64, bar: u64) director.ResidentImportAnchor {
    return .{ .request_id = id, .position = .{ .accepted_control_frame = frame, .control_tick = id, .input_order = id }, .context = 7, .asset_generation = generation, .transport_epoch = epoch, .plan_id = id, .frame = frame, .bar = bar };
}
fn snapshot(d: *const director.Director) !*director.DirectorResidentSnapshotV1 {
    const out = try a.create(director.DirectorResidentSnapshotV1);
    errdefer a.destroy(out);
    try d.exportResident(out);
    return out;
}
fn unchanged(d: *const director.Director, before: *const director.DirectorResidentSnapshotV1) !void {
    const after = try snapshot(d);
    defer a.destroy(after);
    try t.expectEqual(before.length, after.length);
    try t.expectEqualSlices(u8, before.payload[0..before.length], after.payload[0..after.length]);
}
fn project(f: *const Fixture, contracts: *const Contracts) !*projection.Projection {
    const p = try a.create(projection.Projection);
    errdefer a.destroy(p);
    try p.init(a, source_tables, f.tables(), 1, 2, &contracts.map, &contracts.rules);
    return p;
}

test "mapped Director stages reordered indices and real history then exact receipt commits once" {
    var f: Fixture = .{};
    var contracts = try Contracts.init(&f, .remap_exact, .preserve_epoch, false);
    defer contracts.deinit();
    const p = try project(&f, &contracts);
    defer a.destroy(p);
    const old = try playing();
    defer a.destroy(old);
    const fresh = try make(f.tables(), 2, 2, 110, 2000);
    defer a.destroy(fresh);
    const before = try snapshot(old);
    defer a.destroy(before);
    const fresh_before = try snapshot(fresh);
    defer a.destroy(fresh_before);
    const staged = try a.create(director.ResidentReloadStaging);
    defer a.destroy(staged);
    try old.stageMappedResidentReload(fresh, anchor(2, 2, 10, 40, 4), p, staged);
    try unchanged(old, before);
    try unchanged(fresh, fresh_before);
    try t.expectEqual(@as(u32, 1), staged.logical.committed_state);
    try t.expectEqual(@as(u64, 2001), staged.logical.tables.segments[staged.logical.committed_segment].key.id);
    try t.expectEqualSlices(u64, &.{ 2000, 2001 }, staged.logical.selectors[1].history[0..2]);
    try t.expectEqual(old.selectors[0].epoch, staged.logical.selectors[1].epoch);
    try t.expectEqual(old.selectors[0].revision, staged.logical.selectors[1].revision);
    try t.expectEqual(old.selectors[0].sequence_cursor, staged.logical.selectors[1].sequence_cursor);
    try t.expectEqual(old.last_left_bar[0], staged.logical.last_left_bar[1]);
    try t.expectError(error.InvalidState, old.commitResidentReload(fresh, staged, phase(1, 1, 10, 40)));
    try unchanged(old, before);
    try unchanged(fresh, fresh_before);
    try old.commitResidentReload(fresh, staged, phase(2, 2, 10, 40));
    try t.expectError(error.InvalidState, old.commitResidentReload(fresh, staged, phase(2, 2, 10, 40)));
    try unchanged(old, before);
    // The next real sequence entry uses the mapped pool/order, no redraw during migration.
    try enter(fresh, 11, 111, 50, 5);
    try enter(fresh, 12, 110, 60, 6);
    try t.expectEqual(@as(u64, 2002), fresh.tables.segments[fresh.committed_segment].key.id);
}

test "mapped fresh rollback uses inverse map and fresh identity without relabeling source" {
    var f: Fixture = .{};
    var outward = try Contracts.init(&f, .remap_exact, .preserve_epoch, false);
    defer outward.deinit();
    var reverse = try Contracts.init(&f, .remap_exact, .preserve_epoch, true);
    defer reverse.deinit();
    const p = try project(&f, &outward);
    defer a.destroy(p);
    const old = try playing();
    defer a.destroy(old);
    const fresh = try make(f.tables(), 2, 2, 110, 2000);
    defer a.destroy(fresh);
    const restored = try make(source_tables, 1, 3, 10, 1000);
    defer a.destroy(restored);
    const staged = try a.create(director.ResidentReloadStaging);
    defer a.destroy(staged);
    try old.stageMappedResidentReload(fresh, anchor(2, 2, 10, 40, 4), p, staged);
    try old.commitResidentReload(fresh, staged, phase(2, 2, 10, 40));
    try p.init(a, f.tables(), source_tables, 2, 1, &reverse.map, &reverse.rules);
    try fresh.stageMappedResidentReload(restored, anchor(3, 3, 20, 80, 8), p, staged);
    try fresh.commitResidentReload(restored, staged, phase(3, 3, 20, 80));
    try t.expectEqual(@as(u64, 1), old.asset_generation);
    try t.expectEqual(@as(u64, 2), fresh.asset_generation);
    try t.expectEqual(@as(u64, 3), restored.asset_generation);
    try t.expectEqualDeep(old.selectors[0], restored.selectors[0]);
    try t.expectEqualDeep(old.selectors[1], restored.selectors[1]);
    try t.expectEqual(old.committed_state, restored.committed_state);
    try t.expectEqual(old.committed_segment, restored.committed_segment);
}

test "stochastic rename preserve count uses new stable ID in its next-choice oracle" {
    var f: Fixture = .{};
    var contracts = try Contracts.init(&f, .remap_exact, .preserve_epoch, false);
    defer contracts.deinit();
    const p = try project(&f, &contracts);
    defer a.destroy(p);
    const old = try playing();
    defer a.destroy(old);
    var converted = try p.convertSelector(1, old.selectors[1]);
    try t.expectEqual(old.selectors[1].epoch, converted.epoch);
    try t.expectEqual(old.selectors[1].revision, converted.revision);
    var rng = selector.randomFor(old.seed, 121, converted.epoch + 1);
    var eligible: [3]u32 = undefined;
    var count: usize = 0;
    for (f.candidates) |candidate| {
        const id = f.segments[candidate.segment].key.id;
        var excluded = false;
        for (converted.history[0..converted.history_len]) |h| if (h == id) {
            excluded = true;
        };
        if (!excluded) {
            eligible[count] = candidate.segment;
            count += 1;
        }
    }
    const expected = eligible[@intCast(try rng.bounded(count))];
    var log = selector.Trace.disabled(.{ .kind = .selector_choice, .context = 7, .asset_generation = 2, .transport_epoch = 2 });
    const choice = try selector.choose(f.tables(), .{}, 0, &converted, old.seed, .{ .committed_state = 1, .parameters = &.{}, .contexts = &.{} }, &log);
    try t.expectEqual(expected, choice.segment);
    try t.expectEqual(@as(u64, 121), converted.stable_id);
}

test "explicit epoch and history reset clears renamed selector only and keeps unchanged identity" {
    var f: Fixture = .{};
    f.selectors[1].key.id = 20;
    var contracts = try Contracts.init(&f, .reset_explicit, .reset_epoch, false);
    defer contracts.deinit();
    const p = try project(&f, &contracts);
    defer a.destroy(p);
    const old = try playing();
    defer a.destroy(old);
    const kept = try p.convertSelector(0, old.selectors[0]);
    const reset = try p.convertSelector(1, old.selectors[1]);
    try t.expectEqual(old.selectors[0].epoch, kept.epoch);
    try t.expectEqual(old.selectors[0].revision, kept.revision);
    try t.expectEqual(old.selectors[0].sequence_cursor, kept.sequence_cursor);
    try t.expectEqualSlices(u64, &.{ 2000, 2001 }, kept.history[0..kept.history_len]);
    try t.expectEqualDeep(selector.State.init(f.selectors[0]), reset);
    const fresh = try make(f.tables(), 2, 2, 110, 2000);
    defer a.destroy(fresh);
    const staged = try a.create(director.ResidentReloadStaging);
    defer a.destroy(staged);
    try old.stageMappedResidentReload(fresh, anchor(2, 2, 10, 40, 4), p, staged);
    try old.commitResidentReload(fresh, staged, phase(2, 2, 10, 40));
    try enter(fresh, 11, 111, 50, 5);
    try t.expectEqual(@as(u64, 1), fresh.selectors[0].epoch);
    try t.expectEqual(@as(u64, 1), fresh.selectors[0].revision);
}

test "conflicting explicit epoch history policies reject without old Director mutation" {
    var f: Fixture = .{};
    const old = try playing();
    defer a.destroy(old);
    const before = try snapshot(old);
    defer a.destroy(before);
    const p = try a.create(projection.Projection);
    defer a.destroy(p);
    inline for (.{ .{ projection.migration.HistoryPolicy.remap_exact, projection.policy.EpochPolicy.reset_epoch }, .{ projection.migration.HistoryPolicy.reset_explicit, projection.policy.EpochPolicy.preserve_epoch } }) |pair| {
        var contracts = try Contracts.init(&f, pair[0], pair[1], false);
        defer contracts.deinit();
        try t.expectError(error.IncompatibleHistoryPolicy, p.init(a, source_tables, f.tables(), 1, 2, &contracts.map, &contracts.rules));
        try t.expect(!p.prepared);
        try unchanged(old, before);
    }
}

test "mapped topology rejects changed weights edges and logical algorithms before staging" {
    var f: Fixture = .{};
    var contracts = try Contracts.init(&f, .remap_exact, .preserve_epoch, false);
    defer contracts.deinit();
    const p = try a.create(projection.Projection);
    defer a.destroy(p);
    const old = try playing();
    defer a.destroy(old);
    const before = try snapshot(old);
    defer a.destroy(before);
    f.candidates[1].weight = 2;
    try t.expectError(error.UnsupportedCapability, p.init(a, source_tables, f.tables(), 1, 2, &contracts.map, &contracts.rules));
    f.candidates[1].weight = 1;
    f.transitions[0].to = 1;
    try t.expectError(error.UnsupportedCapability, p.init(a, source_tables, f.tables(), 1, 2, &contracts.map, &contracts.rules));
    f.transitions[0].to = 0;
    f.selectors[0].no_repeat_window = 1;
    try t.expectError(error.UnsupportedCapability, p.init(a, source_tables, f.tables(), 1, 2, &contracts.map, &contracts.rules));
    try unchanged(old, before);
}

test "projection authenticates owned hash build and actual bound catalog before Director stage" {
    var f: Fixture = .{};
    var contracts = try Contracts.init(&f, .remap_exact, .preserve_epoch, false);
    defer contracts.deinit();
    const p = try a.create(projection.Projection);
    defer a.destroy(p);
    contracts.map.content_hash[0] ^= 1;
    try t.expectError(error.HashMismatch, p.init(a, source_tables, f.tables(), 1, 2, &contracts.map, &contracts.rules));
    contracts.map.content_hash[0] ^= 1;
    try t.expectError(error.BuildIdMismatch, p.init(a, source_tables, f.tables(), 9, 2, &contracts.map, &contracts.rules));
    try p.init(a, source_tables, f.tables(), 1, 2, &contracts.map, &contracts.rules);
    var other = f;
    try t.expectError(error.InvalidMigrationProjection, p.validateFor(source_tables, other.tables(), 1, 2));
    p.states[1] = p.states[0];
    try t.expectError(error.InvalidMigrationProjection, p.validateFor(source_tables, f.tables(), 1, 2));
}

fn allocationAttempt(allocator: std.mem.Allocator, f: *const Fixture, contracts: *const Contracts) !void {
    const p = try allocator.create(projection.Projection);
    defer allocator.destroy(p);
    try p.init(allocator, source_tables, f.tables(), 1, 2, &contracts.map, &contracts.rules);
    try t.expect(p.prepared);
}
test "projection allocation failures reach success without leaked scratch or bank mutation" {
    var f: Fixture = .{};
    var contracts = try Contracts.init(&f, .remap_exact, .preserve_epoch, false);
    defer contracts.deinit();
    const old = try playing();
    defer a.destroy(old);
    const before = try snapshot(old);
    defer a.destroy(before);
    try std.testing.checkAllAllocationFailures(a, allocationAttempt, .{ &f, &contracts });
    try unchanged(old, before);
}

test "mapped max transport epoch rejects without changing either Director or existing staged output" {
    var f: Fixture = .{};
    var contracts = try Contracts.init(&f, .remap_exact, .preserve_epoch, false);
    defer contracts.deinit();
    const p = try project(&f, &contracts);
    defer a.destroy(p);
    const normal = try playing();
    defer a.destroy(normal);
    // Max is a valid construction identity and is used by genuine entries.
    const exhausted = try playingEpoch(std.math.maxInt(u64));
    defer a.destroy(exhausted);
    const fresh = try make(f.tables(), 2, 2, 110, 2000);
    defer a.destroy(fresh);
    const source_before = try snapshot(exhausted);
    defer a.destroy(source_before);
    const target_before = try snapshot(fresh);
    defer a.destroy(target_before);
    const staged = try a.create(director.ResidentReloadStaging);
    defer a.destroy(staged);
    try normal.stageMappedResidentReload(fresh, anchor(2, 2, 10, 40, 4), p, staged);
    const output_before = try snapshot(&staged.logical);
    defer a.destroy(output_before);
    const expected = staged.expected;
    const saved_anchor = staged.anchor;
    const saved_build = staged.target_build_id;
    try t.expectError(error.ResourceLimitExceeded, exhausted.stageMappedResidentReload(fresh, anchor(2, std.math.maxInt(u64), 10, 40, 4), p, staged));
    try unchanged(exhausted, source_before);
    try unchanged(fresh, target_before);
    try unchanged(&staged.logical, output_before);
    try t.expect(staged.prepared);
    try t.expectEqualDeep(expected, staged.expected);
    try t.expectEqualDeep(saved_anchor, staged.anchor);
    try t.expectEqual(saved_build, staged.target_build_id);
}

fn changeDerived(p: *projection.Projection, which: usize) void {
    switch (which) {
        0 => p.reset[1] = !p.reset[1],
        1 => p.reset_epoch[1] = !p.reset_epoch[1],
        2 => p.map_hash[0] ^= 1,
        3 => p.policy_hash[0] ^= 1,
        4 => p.reset[0] = !p.reset[0], // Unchanged selector must never clear.
        else => unreachable,
    }
}
test "derived flags and map policy identity corruption reject before source target or output mutation" {
    var f: Fixture = .{};
    f.selectors[1].key.id = 20;
    var contracts = try Contracts.init(&f, .remap_exact, .preserve_epoch, false);
    defer contracts.deinit();
    const p = try project(&f, &contracts);
    defer a.destroy(p);
    const old = try playing();
    defer a.destroy(old);
    const fresh = try make(f.tables(), 2, 2, 110, 2000);
    defer a.destroy(fresh);
    const before = try snapshot(old);
    defer a.destroy(before);
    const target_before = try snapshot(fresh);
    defer a.destroy(target_before);
    const staged = try a.create(director.ResidentReloadStaging);
    defer a.destroy(staged);
    try old.stageMappedResidentReload(fresh, anchor(2, 2, 10, 40, 4), p, staged);
    const output_before = try snapshot(&staged.logical);
    defer a.destroy(output_before);
    const expected = staged.expected;
    const saved_anchor = staged.anchor;
    const saved_build = staged.target_build_id;
    for (0..5) |which| {
        changeDerived(p, which);
        try t.expectError(error.InvalidMigrationProjection, old.stageMappedResidentReload(fresh, anchor(2, 2, 10, 40, 4), p, staged));
        try t.expectError(error.InvalidMigrationProjection, p.convertSelector(0, old.selectors[0]));
        try unchanged(old, before);
        try unchanged(fresh, target_before);
        try unchanged(&staged.logical, output_before);
        try t.expect(staged.prepared);
        try t.expectEqualDeep(expected, staged.expected);
        try t.expectEqualDeep(saved_anchor, staged.anchor);
        try t.expectEqual(saved_build, staged.target_build_id);
        changeDerived(p, which);
        try p.validateFor(source_tables, f.tables(), 1, 2);
    }
}

test "corrupt stored binding pointers and lengths reject before any dereference or output change" {
    var f: Fixture = .{};
    var contracts = try Contracts.init(&f, .remap_exact, .preserve_epoch, false);
    defer contracts.deinit();
    const p = try project(&f, &contracts);
    defer a.destroy(p);
    const old = try playing();
    defer a.destroy(old);
    const fresh = try make(f.tables(), 2, 2, 110, 2000);
    defer a.destroy(fresh);
    const before = try snapshot(old);
    defer a.destroy(before);
    const target_before = try snapshot(fresh);
    defer a.destroy(target_before);
    const staged = try a.create(director.ResidentReloadStaging);
    defer a.destroy(staged);
    try old.stageMappedResidentReload(fresh, anchor(2, 2, 10, 40, 4), p, staged);
    const output_before = try snapshot(&staged.logical);
    defer a.destroy(output_before);
    const expected = staged.expected;
    const saved_anchor = staged.anchor;
    const saved_build = staged.target_build_id;
    for (0..2) |which| {
        if (which == 0) {
            // Aligned but unusable pointer; neither validation nor standalone
            // conversion may dereference it to decide whether it is authentic.
            const invalid: [*]const s.State = @ptrFromInt(@alignOf(s.State));
            p.source.states = invalid[0..source_tables.states.len];
        } else {
            // A length still below the projection capacity, beyond the actual
            // retained allocation. Slice construction itself does not read it.
            p.target.segments = p.target.segments.ptr[0 .. f.segments.len + 1];
        }
        try t.expectError(error.InvalidMigrationProjection, old.stageMappedResidentReload(fresh, anchor(2, 2, 10, 40, 4), p, staged));
        try t.expectError(error.InvalidMigrationProjection, p.convertSelector(0, old.selectors[0]));
        try unchanged(old, before);
        try unchanged(fresh, target_before);
        try unchanged(&staged.logical, output_before);
        try t.expect(staged.prepared);
        try t.expectEqualDeep(expected, staged.expected);
        try t.expectEqualDeep(saved_anchor, staged.anchor);
        try t.expectEqual(saved_build, staged.target_build_id);
        p.source = source_tables;
        p.target = f.tables();
        try p.validateFor(source_tables, f.tables(), 1, 2);
    }
}

//! Real authored selector history fixture. No runtime field mutation.
const std = @import("std");
const fixture = @import("sme-runtime-v1-fixture");
const t = std.testing;
const a = t.allocator;
const music = fixture.music;
const bank = @import("sme-bank");
const reload = music.ResidentReloadV1;
pub fn buildHistory(changed: bool) ![]u8 {
    const source = try std.mem.replaceOwned(u8, t.allocator, fixture.source.source, "id=\"early-active-selector\"\ncandidates", "id=\"early-active-selector\"\nhistory_capacity=2\ncandidates");
    defer t.allocator.free(source);
    const revised = if (changed) try std.mem.replaceOwned(u8, a, source, "generation=26", "generation=27") else try a.dupe(u8, source);
    defer a.free(revised);
    return fixture.source.buildSource(a, revised);
}
pub fn loadHistory(run: *fixture.Run) !void {
    const bytes = try buildHistory(false);
    defer a.free(bytes);
    const ticket = try run.owner.loadBank(bytes);
    try t.expect(try run.owner.workerOneV1());
    const loaded = try run.owner.pollLoad(ticket);
    try t.expect(loaded == .ready);
    run.bank = loaded.ready.bank;
    try run.owner.acknowledgeLoad(ticket);
}
pub fn transition(run: *fixture.Run, state: fixture.music.MusicStateId) !void {
    _ = try run.owner.submitV1(run.bank.?, .{ .set_state = .{ .state = state } });
    try finishTransition(run, state);
}
pub fn finishTransition(run: *fixture.Run, state: fixture.music.MusicStateId) !void {
    for (0..160) |_| {
        try run.pump();
        const pcm = try run.render(128);
        t.allocator.free(pcm);
        try run.pump();
        while (try run.owner.pollReceiptV1()) |_| {}
        if ((try run.owner.snapshotV1()).committed_state == state and run.owner.pending == null) return;
    }
    return error.NoActualSelectorTransition;
}

const Maps = struct {
    map: reload.migration.MigrationMapV1,
    rules: reload.epoch_policy.RuntimeMigrationPolicyV1,
    fn init(old_bytes: []const u8, new_bytes: []const u8) !Maps {
        var old = try bank.MusicBank.load(a, old_bytes);
        defer old.deinit();
        var fresh = try bank.MusicBank.load(a, new_bytes);
        defer fresh.deinit();
        var old_states: [32]music.MusicStateId = undefined;
        var new_states: [32]music.MusicStateId = undefined;
        var old_segments: [32]music.SegmentId = undefined;
        var new_segments: [32]music.SegmentId = undefined;
        var old_selectors: [32]music.SegmentSelectorId = undefined;
        var new_selectors: [32]music.SegmentSelectorId = undefined;
        var states: [32]reload.migration.StateMapping = undefined;
        var segments: [32]reload.migration.SegmentMapping = undefined;
        var selectors: [32]reload.migration.SelectorMapping = undefined;
        var kinds: [32]reload.epoch_policy.Selector = undefined;
        for (old.tables.states, 0..) |row, i| {
            old_states[i] = @enumFromInt(row.key.id);
            states[i] = .{ .from = old_states[i], .to = old_states[i] };
        }
        for (fresh.tables.states, 0..) |row, i| new_states[i] = @enumFromInt(row.key.id);
        for (old.tables.segments, 0..) |row, i| {
            old_segments[i] = @enumFromInt(row.key.id);
            segments[i] = .{ .from = old_segments[i], .to = old_segments[i] };
        }
        for (fresh.tables.segments, 0..) |row, i| new_segments[i] = @enumFromInt(row.key.id);
        for (old.tables.selectors, 0..) |row, i| {
            old_selectors[i] = @enumFromInt(row.key.id);
            selectors[i] = .{ .from = old_selectors[i], .to = old_selectors[i] };
            kinds[i] = .{ .id = old_selectors[i], .stochastic = switch (row.kind) {
                .weighted_random, .shuffle, .no_repeat => true,
                else => false,
            } };
        }
        for (fresh.tables.selectors, 0..) |row, i| new_selectors[i] = @enumFromInt(row.key.id);
        const source: reload.migration.Inventory = .{ .states = old_states[0..old.tables.states.len], .segments = old_segments[0..old.tables.segments.len], .selectors = old_selectors[0..old.tables.selectors.len] };
        const context: reload.migration.ValidationContext = .{ .from_build_id = buildId(old.content_hash), .to_build_id = buildId(fresh.content_hash), .source = source, .target = .{ .states = new_states[0..fresh.tables.states.len], .segments = new_segments[0..fresh.tables.segments.len], .selectors = new_selectors[0..fresh.tables.selectors.len] }, .required = source };
        var map = try reload.migration.MigrationMapV1.init(a, .{ .from_build_id = context.from_build_id, .to_build_id = context.to_build_id, .required_capabilities = 15, .history_policy = .remap_exact, .states = states[0..old.tables.states.len], .segments = segments[0..old.tables.segments.len], .selectors = selectors[0..old.tables.selectors.len] }, context);
        errdefer map.deinit();
        const rules = try reload.epoch_policy.RuntimeMigrationPolicyV1.init(a, .{ .from_build_id = context.from_build_id, .to_build_id = context.to_build_id, .map_hash = map.content_hash, .required_capabilities = 0 }, &map, context, .{ .source = kinds[0..old.tables.selectors.len], .target = kinds[0..old.tables.selectors.len] }, null);
        return .{ .map = map, .rules = rules };
    }
    fn deinit(self: *Maps) void {
        self.map.deinit();
        self.rules.deinit();
    }
};
fn buildId(hash: [32]u8) u64 {
    return std.mem.readInt(u64, hash[0..8], .little) | 1;
}

pub fn reloadHistory(run: *fixture.Run) !void {
    const old_bytes = try buildHistory(false);
    defer a.free(old_bytes);
    const new_bytes = try buildHistory(true);
    defer a.free(new_bytes);
    var maps = try Maps.init(old_bytes, new_bytes);
    defer maps.deinit();
    // Drain real old-group retirements before the actual supported reload gate.
    for (0..8) |_| {
        _ = try run.owner.workerOneV1();
        try run.pump();
        const pcm = try run.render(128);
        a.free(pcm);
    }
    try run.pump();
    const ticket = try run.owner.hotReloadV1(run.bank.?, new_bytes, &maps.map, &maps.rules, .{});
    try t.expect(try run.owner.workerOneV1());
    for (0..160) |_| {
        try run.pump();
        const pcm = try run.render(128);
        a.free(pcm);
        try run.pump();
        const result = try run.owner.pollReloadV1(ticket);
        if (result == .pending) continue;
        try t.expect(result == .activated);
        run.bank = result.activated.bank;
        try run.owner.acknowledgeReloadV1(ticket);
        try run.pump();
        while (try run.owner.pollReceiptV1()) |_| {}
        return;
    }
    return error.NoActualSelectorReload;
}

pub const third_state = music.MusicStateId.fromName("early-third") catch unreachable;
fn replaceSource(text: *[]u8, from: []const u8, to: []const u8) !void {
    try t.expect(std.mem.indexOf(u8, text.*, from) != null);
    const next = try std.mem.replaceOwned(u8, a, text.*, from, to);
    a.free(text.*);
    text.* = next;
}
/// Three genuinely authored entries A -> B -> C share one sequence selector.
/// Capacity2 is deliberately smaller than the3 choices; no selector reset occurs.
pub fn loadDistinctHistory(run: *fixture.Run) !void {
    var source = try a.dupe(u8, fixture.source.source);
    defer a.free(source);
    try replaceSource(&source, "[[selectors]]\nid=\"early-active-selector\"\ncandidates={first=1,count=1}\n", "");
    try replaceSource(&source, "selector=\"early-active-selector\"", "selector=\"early-calm-selector\"");
    try replaceSource(&source, "id=\"early-calm-selector\"\ncandidates={first=0,count=1}", "id=\"early-calm-selector\"\nkind=\"sequence\"\nhistory_capacity=2\ncandidates={first=0,count=3}");
    try replaceSource(&source, "[[selectors]]", "[[states]]\nid=\"early-third\"\ntheme=\"early-theme\"\nselector=\"early-calm-selector\"\n[[selectors]]");
    try replaceSource(&source, "id=\"early-active-candidate\"\nsegment=\"early-active-segment\"", "id=\"early-active-candidate\"\nsegment=\"early-active-segment\"\nauthored_order=1\n[[candidates]]\nid=\"early-third-candidate\"\nsegment=\"early-sfx-asset\"\nauthored_order=2");
    try replaceSource(&source, "from=\"early-active\"\nto=\"early-calm\"", "from=\"early-active\"\nto=\"early-third\"");
    try replaceSource(&source, "target_entry=\"early-calm-entry\"", "target_entry=\"early-sfx-entry\"");
    const bytes = try fixture.source.buildSource(a, source);
    defer a.free(bytes);
    const ticket = try run.owner.loadBank(bytes);
    try t.expect(try run.owner.workerOneV1());
    const loaded = try run.owner.pollLoad(ticket);
    try t.expect(loaded == .ready);
    run.bank = loaded.ready.bank;
    try run.owner.acknowledgeLoad(ticket);
}

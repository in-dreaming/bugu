//! Real authored banks, public ingress, actual Render cuts and fresh rollback.
const std = @import("std");
const f = @import("sme-runtime-resident-fills-fixture");
const bank = @import("sme-bank");
const compiler = @import("sme-compiler");
const media = @import("sme-media-pipeline");
const selector = @import("sme-selector");
const music = f.music;
const reload = music.ResidentReloadV1;
const a = std.testing.allocator;
const t = std.testing;
const Inventory = struct {
    states: [32]music.MusicStateId = undefined,
    segments: [32]music.SegmentId = undefined,
    selectors: [32]music.SegmentSelectorId = undefined,
    kinds: [32]reload.epoch_policy.Selector = undefined,
    value: reload.migration.Inventory = .{},
    fn init(self: *Inventory, tables: bank.schema.Tables) void {
        for (tables.states, 0..) |row, i| self.states[i] = @enumFromInt(row.key.id);
        for (tables.segments, 0..) |row, i| self.segments[i] = @enumFromInt(row.key.id);
        for (tables.selectors, 0..) |row, i| {
            self.selectors[i] = @enumFromInt(row.key.id);
            self.kinds[i] = .{ .id = self.selectors[i], .stochastic = switch (row.kind) {
                .weighted_random, .shuffle, .no_repeat => true,
                else => false,
            } };
        }
        self.value = .{ .states = self.states[0..tables.states.len], .segments = self.segments[0..tables.segments.len], .selectors = self.selectors[0..tables.selectors.len] };
    }
};
fn buildId(hash: [32]u8) u64 {
    return std.mem.readInt(u64, hash[0..8], .little) | 1;
}
fn mappedNameId(name: []const u8, target: anytype) !u64 {
    const same = try bank.schema.music.hashName(name);
    for (target) |row| if (row.key.id == same) return same;
    var storage: [256]u8 = undefined;
    const next = if (std.mem.endsWith(u8, name, "-next")) name[0 .. name.len - 5] else try std.fmt.bufPrint(&storage, "{s}-next", .{name});
    const mapped = try bank.schema.music.hashName(next);
    for (target) |row| if (row.key.id == mapped) return mapped;
    return error.MissingTarget;
}
const Maps = struct {
    map: reload.migration.MigrationMapV1,
    rules: reload.epoch_policy.RuntimeMigrationPolicyV1,
    fn init(old_bytes: []const u8, new_bytes: []const u8, history: reload.migration.HistoryPolicy, epoch: reload.epoch_policy.EpochPolicy) !Maps {
        var old = try bank.MusicBank.load(a, old_bytes);
        defer old.deinit();
        var fresh = try bank.MusicBank.load(a, new_bytes);
        defer fresh.deinit();
        var from: Inventory = .{};
        from.init(old.tables);
        var to: Inventory = .{};
        to.init(fresh.tables);
        const context: reload.migration.ValidationContext = .{ .from_build_id = buildId(old.content_hash), .to_build_id = buildId(fresh.content_hash), .source = from.value, .target = to.value, .required = from.value };
        var states: [32]reload.migration.StateMapping = undefined;
        var segments: [32]reload.migration.SegmentMapping = undefined;
        var selectors: [32]reload.migration.SelectorMapping = undefined;
        for (old.tables.states, 0..) |row, i| states[i] = .{ .from = @enumFromInt(row.key.id), .to = @enumFromInt(try mappedNameId(try bank.string(old.tables, row.key.name), fresh.tables.states)) };
        for (old.tables.segments, 0..) |row, i| segments[i] = .{ .from = @enumFromInt(row.key.id), .to = @enumFromInt(try mappedNameId(try bank.string(old.tables, row.key.name), fresh.tables.segments)) };
        for (old.tables.selectors, 0..) |row, i| selectors[i] = .{ .from = @enumFromInt(row.key.id), .to = @enumFromInt(try mappedNameId(try bank.string(old.tables, row.key.name), fresh.tables.selectors)) };
        var map = try reload.migration.MigrationMapV1.init(a, .{ .from_build_id = context.from_build_id, .to_build_id = context.to_build_id, .required_capabilities = if (history == .remap_exact) 15 else 23, .history_policy = history, .states = states[0..old.tables.states.len], .segments = segments[0..old.tables.segments.len], .selectors = selectors[0..old.tables.selectors.len] }, context);
        errdefer map.deinit();
        var entries: [32]reload.epoch_policy.Entry = undefined;
        var count: usize = 0;
        for (selectors[0..old.tables.selectors.len], 0..) |pair, i| if (pair.from != pair.to and from.kinds[i].stochastic) {
            entries[count] = .{ .from = pair.from, .to = pair.to, .policy = epoch };
            count += 1;
        };
        const rules = try reload.epoch_policy.RuntimeMigrationPolicyV1.init(a, .{ .from_build_id = context.from_build_id, .to_build_id = context.to_build_id, .map_hash = map.content_hash, .required_capabilities = if (count == 0) 0 else if (epoch == .preserve_epoch) 1 else 2, .entries = entries[0..count] }, &map, context, .{ .source = from.kinds[0..old.tables.selectors.len], .target = to.kinds[0..fresh.tables.selectors.len] }, null);
        return .{ .map = map, .rules = rules };
    }
    fn deinit(self: *Maps) void {
        self.rules.deinit();
        self.map.deinit();
    }
    fn segment(self: *const Maps, old: u64) !u64 {
        for (self.map.description.segments) |pair| if (pair.from.value() == old) return pair.to.value();
        return error.MissingRequiredMapping;
    }
};
const Sources = struct {
    divisor: i16,
    fn read(raw: *anyopaque, allocator: std.mem.Allocator, input: compiler.SoundSource, limit: usize) media.Error![]u8 {
        const self: *Sources = @ptrCast(@alignCast(raw));
        if (!std.mem.eql(u8, input.path, "mono.wav") or f.wav.len > limit) return error.SourceReadFailed;
        const bytes = try allocator.dupe(u8, f.wav);
        var offset: usize = 44;
        while (offset + 2 <= bytes.len) : (offset += 2) std.mem.writeInt(i16, bytes[offset..][0..2], @divTrunc(std.mem.readInt(i16, bytes[offset..][0..2], .little), self.divisor), .little);
        return bytes;
    }
};
const Kind = enum { sequence, weighted };
fn replace(text: *[]u8, from: []const u8, to: []const u8) !void {
    const next = try std.mem.replaceOwned(u8, a, text.*, from, to);
    a.free(text.*);
    text.* = next;
}
fn build(divisor: i16, renamed: bool, kind: Kind, changed_topology: bool) ![]u8 {
    var text = try f.sourceText(a, .{ .fills = 0 });
    defer a.free(text);
    const definition = try std.fmt.allocPrint(a, "id=\"source-selector\"\nkind=\"{s}\"\nhistory_capacity=4\nexhaustion=\"reset\"\ncandidates={{first=0,count=2}}", .{if (kind == .sequence) "sequence" else "weighted_random"});
    defer a.free(definition);
    try replace(&text, "id=\"source-selector\"\ncandidates={first=0,count=1}", definition);
    try replace(&text, "id=\"target-selector\"\ncandidates={first=1,count=1}", "id=\"target-selector\"\ncandidates={first=2,count=1}");
    try replace(&text, "id=\"target-candidate\"\nsegment=\"target\"", "id=\"target-candidate\"\nsegment=\"target\"\nauthored_order=1\n[[candidates]]\nid=\"target-copy\"\nsegment=\"target\"\nauthored_order=2");
    if (kind == .weighted) try replace(&text, "id=\"target-candidate\"\nsegment=\"target\"\nauthored_order=1", "id=\"target-candidate\"\nsegment=\"target\"\nweight=3\nauthored_order=1");
    if (renamed) {
        // Reorder real authored catalogs before parsing. Selection compilation
        // also repacks candidate ranges, so this exercises mapped slots/order.
        const source_state = "[[states]]\nid=\"source-state\"\ntheme=\"theme\"\nselector=\"source-selector\"\n";
        const target_state = "[[states]]\nid=\"target-state\"\ntheme=\"theme\"\nselector=\"target-selector\"\n";
        try replace(&text, source_state ++ target_state, target_state ++ source_state);
        const target_selector = "[[selectors]]\nid=\"target-selector\"\ncandidates={first=2,count=1}\n";
        const ordered = try std.fmt.allocPrint(a, "[[selectors]]\n{s}\n{s}", .{ definition, target_selector });
        defer a.free(ordered);
        const reordered = try std.fmt.allocPrint(a, "{s}[[selectors]]\n{s}\n", .{ target_selector, definition });
        defer a.free(reordered);
        try replace(&text, ordered, reordered);
    }
    if (renamed) for ([_][]const u8{ "source-state", "target-state", "source-selector", "source", "fill-a", "fill-b", "target", "sfx-asset" }) |name| {
        const before = try std.fmt.allocPrint(a, "\"{s}\"", .{name});
        defer a.free(before);
        const after = try std.fmt.allocPrint(a, "\"{s}-next\"", .{name});
        defer a.free(after);
        try replace(&text, before, after);
    };
    if (changed_topology) try replace(&text, "gain_db=-24", "gain_db=-23");
    var sources: Sources = .{ .divisor = divisor };
    var pipeline: media.Pipeline = .{ .resolver = .{ .context = &sources, .read = Sources.read } };
    var registry: compiler.Registry = .{};
    try registry.registerMediaProviderContext(pipeline.provider());
    try @import("sme-tempo").install(&registry);
    try @import("sme-selection-compiler").install(&registry);
    try @import("sme-transition-compiler").install(&registry);
    try @import("sme-bus-compiler").install(&registry);
    var result = try registry.buildSource(a, text);
    errdefer result.deinit();
    a.free(result.report.storage_decisions);
    return result.bytes;
}
fn create(bytes: []const u8, driver: f.Driver) !*f.Run {
    const run = try f.Run.create(.{ .kind = .offline, .control_driver = driver, .quantum_frames = 32 });
    errdefer run.finish() catch unreachable;
    const ticket = try run.owner.loadBank(bytes);
    try t.expect(try run.owner.workerOneV1());
    const loaded = try run.owner.pollLoad(ticket);
    try t.expect(loaded == .ready);
    run.bank = loaded.ready.bank;
    try run.owner.acknowledgeLoad(ticket);
    const pcm = try f.start(run);
    a.free(pcm);
    return run;
}
fn advanceTo(run: *f.Run, frame: u64) !void {
    if (run.renderer.renderFrame() < frame) try f.advance(run, @intCast(frame - run.renderer.renderFrame()));
}
fn restart(run: *f.Run, renamed: bool) !void {
    _ = try run.owner.submitV1(run.bank.?, .{ .stop = .emergency_ramp });
    try run.pump();
    try f.advance(run, 256);
    try run.pump();
    try t.expectEqual(.ready, (try run.owner.snapshotV1()).state);
    _ = try run.owner.start(run.bank.?, try music.MusicStateId.fromName(if (renamed) "source-state-next" else "source-state"));
    try run.pump();
    try f.advance(run, 256);
    try run.pump();
    try t.expectEqual(.playing, (try run.owner.snapshotV1()).state);
}
fn selectorIndex(run: *const f.Run, name: []const u8) !usize {
    const id = try bank.schema.music.hashName(name);
    for (run.owner.generation.?.loaded.tables.selectors, 0..) |row, i| if (row.key.id == id) return i;
    return error.MissingSelector;
}
fn prepare(run: *f.Run, bytes: []const u8, maps: *const Maps) !music.MusicRequestTicketV1 {
    const ticket = try run.owner.hotReloadV1(run.bank.?, bytes, &maps.map, &maps.rules, .{});
    try t.expect(try run.owner.workerOneV1());
    try run.pump();
    return ticket;
}
fn receipts(run: *f.Run, ticket: music.MusicRequestTicketV1, executed: bool) !void {
    var accepted: usize = 0;
    var terminal: usize = 0;
    while (try run.owner.pollReceiptV1()) |receipt| if (std.meta.eql(receipt.ticket, ticket)) {
        switch (receipt.event) {
            .accepted => accepted += 1,
            .terminal => |event| {
                terminal += 1;
                try t.expect((event == .executed) == executed);
            },
        }
    };
    try t.expectEqual(@as(usize, 1), accepted);
    try t.expectEqual(@as(usize, 1), terminal);
}
fn collect(run: *f.Run, ticket: music.MusicRequestTicketV1) !void {
    try run.pump();
    const result = try run.owner.pollReloadV1(ticket);
    try t.expect(result == .activated);
    run.bank = result.activated.bank;
    try receipts(run, ticket, true);
    try run.owner.acknowledgeReloadV1(ticket);
    try run.pump();
}
fn finish(run: *f.Run, ticket: music.MusicRequestTicketV1) !void {
    try f.advance(run, 4800);
    try collect(run, ticket);
}
fn expectMapped(before: selector.State, after: selector.State, maps: *const Maps) !void {
    try t.expectEqual(before.epoch, after.epoch);
    try t.expectEqual(before.revision, after.revision);
    try t.expectEqual(before.sequence_cursor, after.sequence_cursor);
    try t.expectEqual(before.history_len, after.history_len);
    for (before.history[0..before.history_len], after.history[0..after.history_len]) |old, fresh| try t.expectEqual(try maps.segment(old), fresh);
}

test "public renamed resident A to B to fresh A preserves real sequence history receipt order and unrelated SFX" {
    const bytes = try build(1, false, .sequence, false);
    defer a.free(bytes);
    const candidate = try build(2, true, .sequence, false);
    defer a.free(candidate);
    var maps = try Maps.init(bytes, candidate, .remap_exact, .preserve_epoch);
    defer maps.deinit();
    var reverse = try Maps.init(candidate, bytes, .remap_exact, .preserve_epoch);
    defer reverse.deinit();
    for ([_]f.Driver{ .resident_split, .integrated }) |driver| {
        const run = try create(bytes, driver);
        defer run.finish() catch unreachable;
        const baseline = try create(bytes, driver);
        defer baseline.finish() catch unreachable;
        try restart(run, false);
        try restart(baseline, false);
        const initial = run.bank.?;
        const original = run.owner.generation.?;
        const original_handle = original.registry_handle.?;
        const held = run.control.acquireSnapshot();
        var returned = false;
        defer if (!returned) held.release();
        const original_credit = run.control.snapshots[held.slot_index].generation_credits[original_handle.index].?;

        const before = try run.owner.snapshotV1();
        const source_selector_index = try selectorIndex(run, "source-selector");
        const old_selector = original.director.?.selectors[source_selector_index];
        try t.expectEqual(@as(u16, 2), old_selector.history_len);
        try t.expect(old_selector.history[0] != old_selector.history[1]);
        const samples = [_]f32{0.125} ** 64;
        var sfx_owner = try f.audio.runtime.SampleOwner.init(&samples);
        defer sfx_owner.retire();
        const sfx = try run.control.reserveInstance();
        try run.control.submitPlay(.{ .instance = sfx, .owner = &sfx_owner, .params = .{ .loop = true, .bus = .sfx, .gain = 1, .lowpass_hz = 24000, .pan = -1 } });
        try run.pump();
        const ticket = try prepare(run, candidate, &maps);
        try t.expectEqual(.pending, try run.owner.pollReloadV1(ticket));
        try t.expectEqual(initial, (try run.owner.snapshotV1()).bank.?);
        try t.expectEqual(before.transport_epoch, (try run.owner.snapshotV1()).transport_epoch);
        try t.expectEqualDeep(old_selector, original.director.?.selectors[try selectorIndex(run, "source-selector")]);
        const cut = run.owner.live_reload.?.staged.anchor.frame;
        try advanceTo(run, cut);
        try advanceTo(baseline, cut);
        const pcm_b = try run.render(32);
        defer a.free(pcm_b);
        const pcm_a = try baseline.render(32);
        defer a.free(pcm_a);
        try t.expectEqual(initial, (try run.owner.snapshotV1()).bank.?); // Real gate won; Control has not collected it.
        try collect(run, ticket);
        const b_generation = run.bank.?.asset_generation;
        try t.expect(b_generation > initial.asset_generation);
        try t.expectError(error.StaleAssetGeneration, run.owner.submitV1(initial, .pause));
        try t.expectEqual(try music.MusicStateId.fromName("source-state-next"), (try run.owner.snapshotV1()).committed_state);
        try t.expect(source_selector_index != try selectorIndex(run, "source-selector-next"));
        try t.expect(original.director.?.committed_state != run.owner.generation.?.director.?.committed_state);
        try expectMapped(old_selector, run.owner.generation.?.director.?.selectors[try selectorIndex(run, "source-selector-next")], &maps);
        for (0..32) |i| {
            try t.expectApproxEqAbs(pcm_a[i * 2 + 1] * 0.5, pcm_b[i * 2 + 1], 0.0001);
            try t.expectApproxEqAbs(@as(f32, 0.125), pcm_b[i * 2] - pcm_b[i * 2 + 1], 0.0001);
        }
        const rollback = try run.owner.rollbackGenerationV1(run.bank.?, initial.asset_generation, &reverse.map, &reverse.rules, .{});
        try t.expect(try run.owner.workerOneV1());
        try run.pump();
        const back_cut = run.owner.live_reload.?.staged.anchor.frame;
        try advanceTo(run, back_cut);
        try advanceTo(baseline, back_cut);
        const pcm_back = try run.render(32);
        defer a.free(pcm_back);
        const expected = try baseline.render(32);
        defer a.free(expected);
        try collect(run, rollback);
        try t.expect(run.bank.?.asset_generation > b_generation);
        try t.expect(run.owner.generation.? != original);
        try t.expectEqual(original, (try run.owner.generations.get(original_handle)).payload);
        try t.expectEqual(original_credit, run.control.snapshots[held.slot_index].generation_credits[original_handle.index].?);
        try t.expectEqual(initial.asset_generation, original.runtime_generation);
        try t.expectEqualDeep(old_selector, run.owner.generation.?.director.?.selectors[try selectorIndex(run, "source-selector")]);
        try t.expectError(error.StaleResidentTransaction, run.owner.pollReloadV1(ticket));
        for (0..32) |i| {
            try t.expectApproxEqAbs(expected[i * 2 + 1], pcm_back[i * 2 + 1], 0.00001);
            try t.expectApproxEqAbs(@as(f32, 0.125), pcm_back[i * 2] - pcm_back[i * 2 + 1], 0.0001);
        }
        try t.expect(run.control.desired[sfx.index].active);
        try restart(run, false);
        try restart(baseline, false);
        try t.expectEqual((try baseline.owner.snapshotV1()).committed_segment, (try run.owner.snapshotV1()).committed_segment);
        try run.control.submitStop(.{ .instance = sfx, .fade_frames = 0 });
        try run.pump();
        try f.advance(run, 256);
        try run.pump();
        held.release();
        returned = true;
        for (0..f.audio.runtime.snapshot_count + 1) |_| try run.pump();
        try t.expectEqual(@as(u64, 0), (try run.owner.generations.get(original_handle)).snapshot_slots);
        try t.expectEqual(@as(u64, 0), (try run.owner.generations.get(original_handle)).prepared_music_groups);
    }
}

test "public stochastic rename preserves count and mapped history with an actual new ID next choice" {
    const bytes = try build(1, false, .weighted, false);
    defer a.free(bytes);
    const candidate = try build(2, true, .weighted, false);
    defer a.free(candidate);
    var maps = try Maps.init(bytes, candidate, .remap_exact, .preserve_epoch);
    defer maps.deinit();
    const run = try create(bytes, .integrated);
    defer run.finish() catch unreachable;
    try restart(run, false);
    const before = run.owner.generation.?.director.?.selectors[try selectorIndex(run, "source-selector")];
    try t.expectEqual(@as(u64, 2), before.revision);
    const ticket = try prepare(run, candidate, &maps);
    try finish(run, ticket);
    const index = try selectorIndex(run, "source-selector-next");
    const d = run.owner.generation.?.director.?;
    const converted = d.selectors[index];
    try expectMapped(before, converted, &maps);
    const def = d.tables.selectors[index];
    const pool = try bank.selection_validation.items(bank.schema.Candidate, d.tables.candidates, def.candidates);
    var total: u64 = 0;
    for (pool) |item| total += item.weight;
    var rng = selector.randomFor(d.seed, def.key.id, converted.epoch + 1);
    var draw = try rng.bounded(total);
    var expected: u64 = 0;
    for (pool) |item| {
        if (draw < item.weight) {
            expected = d.tables.segments[item.segment].key.id;
            break;
        }
        draw -= item.weight;
    }
    try restart(run, true);
    try t.expectEqual(expected, (try run.owner.snapshotV1()).committed_segment.value());
    try t.expectEqual(converted.epoch + 1, run.owner.generation.?.director.?.selectors[index].epoch);
    try t.expectEqual(converted.revision + 1, run.owner.generation.?.director.?.selectors[index].revision);
}

test "public stochastic rename explicit epoch and history reset reaches fresh rollback through the same gate" {
    const bytes = try build(1, false, .weighted, false);
    defer a.free(bytes);
    const candidate = try build(2, true, .weighted, false);
    defer a.free(candidate);
    var maps = try Maps.init(bytes, candidate, .reset_explicit, .reset_epoch);
    defer maps.deinit();
    var reverse = try Maps.init(candidate, bytes, .remap_exact, .preserve_epoch);
    defer reverse.deinit();
    const run = try create(bytes, .integrated);
    defer run.finish() catch unreachable;
    try restart(run, false);
    const original = run.bank.?.asset_generation;
    const unchanged = run.owner.generation.?.director.?.selectors[try selectorIndex(run, "target-selector")];
    const ticket = try prepare(run, candidate, &maps);
    try finish(run, ticket);
    const index = try selectorIndex(run, "source-selector-next");
    const d = run.owner.generation.?.director.?;
    try t.expectEqualDeep(selector.State.init(d.tables.selectors[index]), d.selectors[index]);
    try t.expectEqualDeep(unchanged, d.selectors[try selectorIndex(run, "target-selector")]);
    try restart(run, true);
    const after = run.owner.generation.?.director.?.selectors[index];
    try t.expectEqual(@as(u64, 1), after.epoch);
    try t.expectEqual(@as(u64, 1), after.revision);
    const rollback = try run.owner.rollbackGenerationV1(run.bank.?, original, &reverse.map, &reverse.rules, .{});
    try t.expect(try run.owner.workerOneV1());
    try run.pump();
    try finish(run, rollback);
    try expectMapped(after, run.owner.generation.?.director.?.selectors[try selectorIndex(run, "source-selector")], &reverse);
    try t.expect(run.bank.?.asset_generation > original + 1);
}

test "public incompatible epoch history combinations reject before ingress and preserve real PCM and ownership" {
    const bytes = try build(1, false, .weighted, false);
    defer a.free(bytes);
    const candidate = try build(2, true, .weighted, false);
    defer a.free(candidate);
    const run = try create(bytes, .integrated);
    defer run.finish() catch unreachable;
    const baseline = try create(bytes, .integrated);
    defer baseline.finish() catch unreachable;
    const before = try run.owner.snapshotV1();
    const high = run.owner.generations.high_water;
    const sequence = run.owner.reload.next_sequence;
    const credits = run.owner.ingress.credits.load(.acquire);
    inline for (.{ .{ reload.migration.HistoryPolicy.remap_exact, reload.epoch_policy.EpochPolicy.reset_epoch }, .{ reload.migration.HistoryPolicy.reset_explicit, reload.epoch_policy.EpochPolicy.preserve_epoch } }) |pair| {
        var maps = try Maps.init(bytes, candidate, pair[0], pair[1]);
        defer maps.deinit();
        try t.expectError(error.IncompatibleHistoryPolicy, run.owner.hotReloadV1(run.bank.?, candidate, &maps.map, &maps.rules, .{}));
        const after = try run.owner.snapshotV1();
        try t.expectEqual(before.bank, after.bank);
        try t.expectEqual(before.transport_epoch, after.transport_epoch);
        try t.expectEqual(before.committed_segment, after.committed_segment);
        try t.expectEqual(high, run.owner.generations.high_water);
        try t.expectEqual(sequence, run.owner.reload.next_sequence);
        try t.expectEqual(credits, run.owner.ingress.credits.load(.acquire));
        try t.expect(run.owner.live_reload == null and run.owner.reload.candidate == null);
    }
    const actual = try run.render(128);
    defer a.free(actual);
    const expected = try baseline.render(128);
    defer a.free(expected);
    try t.expectEqualSlices(f32, expected, actual);
}

test "public renamed topology and policy identity rejection leaves old PCM Director and generation intact" {
    const bytes = try build(1, false, .weighted, false);
    defer a.free(bytes);
    for (0..3) |mode| {
        const candidate = try build(2, true, .weighted, mode == 0);
        defer a.free(candidate);
        var maps = try Maps.init(bytes, candidate, .remap_exact, .preserve_epoch);
        defer maps.deinit();
        if (mode == 1) maps.map.content_hash[0] ^= 1;
        if (mode == 2) maps.rules.content_hash[0] ^= 1;
        const run = try create(bytes, .integrated);
        defer run.finish() catch unreachable;
        const baseline = try create(bytes, .integrated);
        defer baseline.finish() catch unreachable;
        try restart(run, false);
        try restart(baseline, false);
        const before = try run.owner.snapshotV1();
        const high = run.owner.generations.high_water;
        const old = run.owner.generation.?;
        const before_selector = old.director.?.selectors[try selectorIndex(run, "source-selector")];
        const ticket = try prepare(run, candidate, &maps);
        const result = try run.owner.pollReloadV1(ticket);
        try t.expect(result == .failed);
        try t.expectEqual(before.bank, (try run.owner.snapshotV1()).bank);
        try t.expectEqual(before.transport_epoch, (try run.owner.snapshotV1()).transport_epoch);
        try t.expectEqual(old, run.owner.generation.?);
        try t.expectEqual(high, run.owner.generations.high_water);
        try t.expectEqualDeep(before_selector, old.director.?.selectors[try selectorIndex(run, "source-selector")]);
        try receipts(run, ticket, false);
        try run.owner.acknowledgeReloadV1(ticket);
        try t.expectEqual(@as(u32, 0), old.preparation_leases);
        try t.expectEqual(@as(usize, 1), run.owner.generations.count());
        const actual = try run.render(128);
        defer a.free(actual);
        const expected = try baseline.render(128);
        defer a.free(expected);
        try t.expectEqualSlices(f32, expected, actual);
    }
}

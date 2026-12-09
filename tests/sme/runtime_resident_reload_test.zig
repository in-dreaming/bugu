//! Public resident reload/rollback integration. All banks come from genuine
//! source/media compilation and all terminals from RuntimeOfflineBackend.
const std = @import("std");
const f = @import("sme-runtime-resident-fills-fixture");
const bank = @import("sme-bank");
const compiler = @import("sme-compiler");
const media = @import("sme-media-pipeline");
const music = f.music;
const reload = music.ResidentReloadV1;
const t = std.testing;
const a = t.allocator;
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
const Sources = struct {
    divisor: i16,
    fn read(raw: *anyopaque, allocator: std.mem.Allocator, input: compiler.SoundSource, limit: usize) media.Error![]u8 {
        const self: *Sources = @ptrCast(@alignCast(raw));
        if (!std.mem.eql(u8, input.path, "mono.wav") or f.wav.len > limit) return error.SourceReadFailed;
        const bytes = try allocator.dupe(u8, f.wav);
        // Same actual CC0 PCM16 WAV and exact duration/layout. Source media is
        // scaled before the unchanged public media/compiler pipeline validates it.
        var offset: usize = 44;
        while (offset + 2 <= bytes.len) : (offset += 2) std.mem.writeInt(i16, bytes[offset..][0..2], @divTrunc(std.mem.readInt(i16, bytes[offset..][0..2], .little), self.divisor), .little);
        return bytes;
    }
};
fn build(divisor: i16, changed_topology: bool) ![]u8 {
    return buildConfigured(divisor, changed_topology, false);
}
fn buildConfigured(divisor: i16, changed_topology: bool, history: bool) ![]u8 {
    const original = try f.sourceText(a, .{});
    defer a.free(original);
    var text = if (changed_topology) try std.mem.replaceOwned(u8, a, original, "gain_db=-24", "gain_db=-23") else try a.dupe(u8, original);
    defer a.free(text);
    if (history) {
        for ([_][2][]const u8{
            .{ "id=\"source-selector\"\ncandidates={first=0,count=1}", "id=\"source-selector\"\nkind=\"sequence\"\nhistory_capacity=4\nexhaustion=\"reset\"\ncandidates={first=0,count=2}" },
            .{ "id=\"target-selector\"\ncandidates={first=1,count=1}", "id=\"target-selector\"\ncandidates={first=2,count=1}" },
            .{ "id=\"target-candidate\"\nsegment=\"target\"", "id=\"target-candidate\"\nsegment=\"target\"\nauthored_order=1\n[[candidates]]\nid=\"target-copy\"\nsegment=\"target\"\nauthored_order=2" },
        }) |replacement| {
            const changed = try std.mem.replaceOwned(u8, a, text, replacement[0], replacement[1]);
            a.free(text);
            text = changed;
        }
    }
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
fn to(run: *f.Run, frame: u64) !void {
    if (run.renderer.renderFrame() < frame) try f.advance(run, @intCast(frame - run.renderer.renderFrame()));
}
fn prepared(run: *f.Run, bytes: []const u8, maps: *Maps, options: music.MusicReloadOptionsV1) !music.MusicRequestTicketV1 {
    const ticket = try run.owner.hotReloadV1(run.bank.?, bytes, &maps.map, &maps.rules, options);
    try t.expect(try run.owner.workerOneV1());
    try run.pump();
    return ticket;
}
fn finish(run: *f.Run, ticket: music.MusicRequestTicketV1) !music.MusicReloadPollV1 {
    try f.advance(run, 4800);
    try run.pump();
    const result = try run.owner.pollReloadV1(ticket);
    if (result == .pending) std.debug.print("reload still pending at {d}\n", .{run.renderer.renderFrame()});
    try t.expect(result != .pending);
    if (result == .activated) run.bank = result.activated.bank;
    try run.owner.acknowledgeReloadV1(ticket);
    try run.pump();
    return result;
}
fn assertReceipts(run: *f.Run, ticket: music.MusicRequestTicketV1, executed: bool) !void {
    var accepted: u32 = 0;
    var terminal: u32 = 0;
    while (try run.owner.pollReceiptV1()) |receipt| if (std.meta.eql(receipt.ticket, ticket)) {
        if (receipt.event == .accepted) {
            accepted += 1;
            const position = run.owner.live_reload.?.position;
            try t.expectEqual(position.control_tick, receipt.event.accepted.control_tick);
            try t.expectEqual(position.accepted_control_frame, receipt.event.accepted.render_frame);
        } else {
            terminal += 1;
            try t.expectEqual(executed, receipt.event.terminal == .executed);
            if (executed) try t.expectEqual(ticket.bank.asset_generation + 1, receipt.event.terminal.executed.token.asset_generation.value());
        }
    };
    try t.expectEqual(@as(u32, 1), accepted);
    try t.expectEqual(@as(u32, 1), terminal);
}
test "public resident reload audible A B fresh A commits only on exact receipt and keeps raw SFX" {
    const old_bytes = try build(1, false);
    defer a.free(old_bytes);
    const new_bytes = try build(2, false);
    defer a.free(new_bytes);
    var maps = try Maps.init(old_bytes, new_bytes);
    defer maps.deinit();
    var reverse = try Maps.init(new_bytes, old_bytes);
    defer reverse.deinit();
    for ([_]f.Driver{ .resident_split, .integrated }) |driver| {
        const run = try create(old_bytes, driver);
        defer run.finish() catch unreachable;
        const initial = run.bank.?;
        const sfx_samples = [_]f32{0.125} ** 64;
        var sfx_owner = try f.audio.runtime.SampleOwner.init(&sfx_samples);
        const sfx = try run.control.reserveInstance();
        try run.control.submitPlay(.{ .instance = sfx, .owner = &sfx_owner, .params = .{ .loop = true, .bus = .sfx, .gain = 1, .lowpass_hz = 24000, .pan = -1 } });
        try run.pump();
        try to(run, f.start_frame + f.bar_frames);
        const pcm_a = try run.render(32);
        defer a.free(pcm_a);
        try run.pump();
        const before = try run.owner.snapshotV1();
        const natural = try run.control.musicVoiceObservation(run.owner.active_group.?);
        try t.expectEqual(@as(u64, 1), natural.mutation_epoch);
        try t.expect(natural.loop_epoch >= 1);
        // Real Render progress after the previous Control tick must be observed
        // by the exclusive split reload path too, without an intervening pump.
        try f.advance(run, 64);
        const accepted_frame = run.renderer.renderFrame();
        const previous_tick = run.owner.tick;
        const ticket = try prepared(run, new_bytes, &maps, .{});
        try t.expectEqual(accepted_frame, run.owner.live_reload.?.position.accepted_control_frame);
        try t.expectEqual(previous_tick + 1, run.owner.live_reload.?.position.control_tick);
        const pending_tick = run.owner.tick;
        try run.pump();
        try t.expectEqual(pending_tick + 1, run.owner.tick);
        try t.expectEqual(accepted_frame, run.owner.control_frame);
        try t.expectEqual(initial, (try run.owner.snapshotV1()).bank.?);
        try t.expectEqual(before.transport_epoch, (try run.owner.snapshotV1()).transport_epoch);
        try t.expectError(error.ResidentTransactionBusy, run.owner.hotReloadV1(initial, new_bytes, &maps.map, &maps.rules, .{}));
        try to(run, f.start_frame + f.bar_frames * 2);
        const pcm_b = try run.render(32);
        defer a.free(pcm_b);
        // Render has really switched; Control still exposes the old commitment.
        try t.expectEqual(initial.asset_generation, run.owner.bankGeneration().value());
        try run.pump();
        const activated = try run.owner.pollReloadV1(ticket);
        try t.expect(activated == .activated);
        try t.expectEqual(f.start_frame + f.bar_frames * 2, activated.activated.phase.effective_frame);
        run.bank = activated.activated.bank;
        try t.expect(run.bank.?.asset_generation > initial.asset_generation);
        try t.expectEqual(before.transport_epoch + 1, (try run.owner.snapshotV1()).transport_epoch);
        try t.expectError(error.StaleAssetGeneration, run.owner.submitV1(initial, .pause));
        try assertReceipts(run, ticket, true);
        try run.owner.acknowledgeReloadV1(ticket);
        try run.pump();
        const rollback = try run.owner.rollbackGenerationV1(run.bank.?, initial.asset_generation, &reverse.map, &reverse.rules, .{});
        try t.expect(try run.owner.workerOneV1());
        try run.pump();
        try to(run, f.start_frame + f.bar_frames * 3);
        const pcm_back = try run.render(32);
        defer a.free(pcm_back);
        try run.pump();
        const restored = try run.owner.pollReloadV1(rollback);
        try t.expect(restored == .activated);
        try t.expect(restored.activated.bank.asset_generation > run.bank.?.asset_generation);
        run.bank = restored.activated.bank;
        try run.owner.acknowledgeReloadV1(rollback);
        try t.expectEqualSlices(u8, &(try run.owner.snapshotV1()).bank_content_hash, &run.owner.generation.?.loaded.content_hash);
        for (0..32) |i| {
            try t.expectApproxEqAbs(pcm_a[i * 2 + 1] * 0.5, pcm_b[i * 2 + 1], 0.0001);
            try t.expectApproxEqAbs(pcm_a[i * 2 + 1], pcm_back[i * 2 + 1], 0.00001);
            try t.expectApproxEqAbs(pcm_a[i * 2] - pcm_a[i * 2 + 1], pcm_b[i * 2] - pcm_b[i * 2 + 1], 0.0001);
        }
        try t.expect(run.control.desired[sfx.index].active);
        try run.control.submitStop(.{ .instance = sfx, .fade_frames = 0 });
        try run.pump();
        try f.advance(run, 256);
        try run.pump();
        sfx_owner.retire();
        // Snapshot owners drain at shutdown; the stack backing remains live.
    }
}
test "public resident reload identical content consumes no identity epoch or group" {
    const bytes = try build(1, false);
    defer a.free(bytes);
    var maps = try Maps.init(bytes, bytes);
    defer maps.deinit();
    const run = try create(bytes, .integrated);
    defer run.finish() catch unreachable;
    const before = try run.owner.snapshotV1();
    const group = run.owner.active_group.?;
    const high = run.owner.generations.high_water;
    const ticket = try prepared(run, bytes, &maps, .{});
    try t.expectEqual(.unchanged, try run.owner.pollReloadV1(ticket));
    try t.expectEqual(before.bank, (try run.owner.snapshotV1()).bank);
    try t.expectEqual(before.transport_epoch, (try run.owner.snapshotV1()).transport_epoch);
    try t.expectEqual(high, run.owner.generations.high_water);
    try t.expectEqual(group, run.owner.active_group.?);
    try assertReceipts(run, ticket, false);
    try run.owner.acknowledgeReloadV1(ticket);
    try t.expectError(error.StaleResidentTransaction, run.owner.pollReloadV1(ticket));
}
test "public resident reload rejects incompatible topology and corrupted map without old state mutation" {
    const bytes = try build(1, false);
    defer a.free(bytes);
    for ([_]bool{ false, true }) |topology| {
        const candidate = try build(2, topology);
        defer a.free(candidate);
        var maps = try Maps.init(bytes, candidate);
        defer maps.deinit();
        if (!topology) maps.map.content_hash[0] ^= 1;
        const run = try create(bytes, .integrated);
        defer run.finish() catch unreachable;
        const before = try run.owner.snapshotV1();
        const group = run.owner.active_group.?;
        const ticket = try prepared(run, candidate, &maps, .{});
        const result = try run.owner.pollReloadV1(ticket);
        try t.expect(result == .failed);
        try t.expectEqual(before.bank, (try run.owner.snapshotV1()).bank);
        try t.expectEqual(before.transport_epoch, (try run.owner.snapshotV1()).transport_epoch);
        try t.expectEqual(group, run.owner.active_group.?);
        try t.expectEqual(@as(usize, 1), run.owner.generations.count());
        try run.owner.acknowledgeReloadV1(ticket);
        const pcm = try run.render(128);
        defer a.free(pcm);
        try t.expect(f.peak(pcm) > 0);
    }
}
test "public resident reload real byte and lease capacity rejection frees candidate and preserves music" {
    const bytes = try build(1, false);
    defer a.free(bytes);
    const candidate = try build(2, false);
    defer a.free(candidate);
    var maps = try Maps.init(bytes, candidate);
    defer maps.deinit();
    for ([_]bool{ false, true }) |bytes_limit| {
        const run = try create(bytes, .integrated);
        defer run.finish() catch unreachable;
        var options: music.MusicReloadOptionsV1 = .{};
        if (bytes_limit) options.retention.max_retained_bytes = 1 else options.retention.max_retained_leases = 1;
        const before = try run.owner.snapshotV1();
        const ticket = try prepared(run, candidate, &maps, options);
        const result = try run.owner.pollReloadV1(ticket);
        try t.expect(result == .failed);
        try t.expectEqual(.resource_limit, result.failed);
        try t.expectEqual(before.bank, (try run.owner.snapshotV1()).bank);
        try t.expectEqual(before.transport_epoch, (try run.owner.snapshotV1()).transport_epoch);
        try t.expectEqual(@as(usize, 1), run.owner.generations.count());
        try run.owner.acknowledgeReloadV1(ticket);
    }
}
test "public resident reload history minimum and generation borrowing reject before input admission" {
    const bytes = try build(1, false);
    defer a.free(bytes);
    const candidate = try build(2, false);
    defer a.free(candidate);
    var maps = try Maps.init(bytes, candidate);
    defer maps.deinit();
    const run = try create(bytes, .integrated);
    defer run.finish() catch unreachable;
    var options: music.MusicReloadOptionsV1 = .{};
    options.retention.history_capacity = 1;
    options.retention.rollback_retention = 1;
    const next = run.owner.ingress.next_ticket.load(.acquire);
    try t.expectError(error.UnsupportedCapacity, run.owner.hotReloadV1(run.bank.?, candidate, &maps.map, &maps.rules, options));
    const lease = try run.owner.acquireSoundV1(run.bank.?, f.sound_sfx);
    try t.expectError(error.UnsupportedCapability, run.owner.hotReloadV1(run.bank.?, candidate, &maps.map, &maps.rules, .{}));
    try t.expectEqual(next, run.owner.ingress.next_ticket.load(.acquire));
    lease.release();
}
test "public resident reload deterministic oldest unleased history eviction preserves two rollback banks" {
    var banks: [4][]u8 = undefined;
    for (&banks, [_]i16{ 1, 2, 4, 8 }) |*bytes, divisor| bytes.* = try build(divisor, false);
    defer for (banks) |bytes| a.free(bytes);
    const run = try create(banks[0], .integrated);
    defer run.finish() catch unreachable;
    const first = run.bank.?.asset_generation;
    for (1..4) |index| {
        var maps = try Maps.init(banks[index - 1], banks[index]);
        defer maps.deinit();
        const ticket = try prepared(run, banks[index], &maps, .{});
        try t.expect((try finish(run, ticket)) == .activated);
    }
    var retained: [4]music.MusicRetainedGenerationV1 = undefined;
    const count = try run.owner.retainedGenerationsV1(&retained);
    try t.expectEqual(@as(usize, 3), count);
    try t.expectEqual(first + 1, retained[0].generation);
    try t.expectEqual(first + 3, retained[2].generation);
    try t.expect(retained[2].active);
    try t.expectEqual(@as(u64, 0), retained[0].leases);
    // The immediately previous generation still has real cached snapshot pins.
    // Its five units are one envelope and four voice pins, not an ownership leak.
    const previous = for (run.owner.generations.entries) |entry| {
        if (entry) |value| if (value.generation.value() == retained[1].generation) break value;
    } else return error.InvalidState;
    try t.expectEqual(@as(u64, 0), previous.prepared_music_groups);
    try t.expectEqual(@as(u64, 1), previous.snapshot_slots);
    try t.expectEqual(@as(u64, 1 + f.music_stems), retained[1].leases);
    for (0..f.audio.runtime.snapshot_count + 1) |_| try run.pump();
    _ = try run.owner.retainedGenerationsV1(&retained);
    try t.expectEqual(@as(u64, 0), retained[0].leases);
    try t.expectEqual(@as(u64, 0), retained[1].leases);
    var reverse = try Maps.init(banks[3], banks[0]);
    defer reverse.deinit();
    try t.expectError(error.InvalidHandle, run.owner.rollbackGenerationV1(run.bank.?, first, &reverse.map, &reverse.rules, .{}));
}
test "public resident reload retains real reader snapshot across activation and refuses leased eviction" {
    var banks: [4][]u8 = undefined;
    for (&banks, [_]i16{ 1, 2, 4, 8 }) |*bytes, divisor| bytes.* = try build(divisor, false);
    defer for (banks) |bytes| a.free(bytes);
    const run = try create(banks[0], .integrated);
    defer run.finish() catch unreachable;
    const original = run.owner.generation.?;
    const original_handle = original.registry_handle.?;
    const first = run.bank.?.asset_generation;
    const lease = run.control.acquireSnapshot();
    var returned = false;
    defer if (!returned) lease.release();
    const snapshot_id = lease.snapshot.generation;
    const voice_count = lease.snapshot.voice_count;
    try t.expectEqual(@as(usize, f.music_stems), voice_count);
    const sample = lease.snapshot.voices[0].owner;
    const sample_zero = sample.samples[0];
    const credit = run.control.snapshots[lease.slot_index].generation_credits[original_handle.index].?;
    try t.expectEqual(first, credit.runtime_generation);
    for (1..3) |index| {
        var maps = try Maps.init(banks[index - 1], banks[index]);
        defer maps.deinit();
        const ticket = try prepared(run, banks[index], &maps, .{});
        try t.expect((try finish(run, ticket)) == .activated);
        try t.expectEqual(snapshot_id, lease.snapshot.generation);
        try t.expectEqual(voice_count, lease.snapshot.voice_count);
        try t.expectEqual(sample_zero, sample.samples[0]);
        try t.expectEqual(credit, run.control.snapshots[lease.slot_index].generation_credits[original_handle.index].?);
        try t.expect((try run.owner.generations.get(original_handle)).snapshot_slots > 0);
        try t.expect(!sample.retired.load(.acquire));
    }
    // A is now the sole eligible oldest eviction candidate, but its genuine
    // reader-held snapshot credit/pins keep it leased. B/C remain protected.
    var maps = try Maps.init(banks[2], banks[3]);
    defer maps.deinit();
    const before = try run.owner.snapshotV1();
    const rejected = try prepared(run, banks[3], &maps, .{});
    try t.expect((try run.owner.pollReloadV1(rejected)) == .failed);
    try t.expectEqual(before.bank, (try run.owner.snapshotV1()).bank);
    try t.expectEqual(before.transport_epoch, (try run.owner.snapshotV1()).transport_epoch);
    try t.expectEqual(original, (try run.owner.generations.get(original_handle)).payload);
    try t.expectEqual(snapshot_id, lease.snapshot.generation);
    try run.owner.acknowledgeReloadV1(rejected);
    lease.release();
    returned = true;
    for (0..f.audio.runtime.snapshot_count + 1) |_| try run.pump();
    try t.expectEqual(@as(u64, 0), (try run.owner.generations.get(original_handle)).snapshot_slots);
    try t.expectEqual(@as(u64, 0), (try run.owner.generations.get(original_handle)).prepared_music_groups);
    for (original.owners) |*owner| try t.expectEqual(@as(u32, 1), owner.referenceCount());
    const accepted = try prepared(run, banks[3], &maps, .{});
    try t.expect((try finish(run, accepted)) == .activated);
    try t.expectError(error.InvalidHandle, run.owner.generations.get(original_handle));
}

test "public resident reload budgets future snapshot pins and drains a real candidate snapshot on cancellation" {
    const bytes = try build(1, false);
    defer a.free(bytes);
    const candidate = try build(2, false);
    defer a.free(candidate);
    var maps = try Maps.init(bytes, candidate);
    defer maps.deinit();
    const run = try create(bytes, .integrated);
    defer run.finish() catch unreachable;
    // Stabilize all source snapshots before comparing the future reservation.
    for (0..f.audio.runtime.snapshot_count) |_| try run.pump();
    const before = try run.owner.snapshotV1();
    const ticket = try prepared(run, candidate, &maps, .{});
    const fresh = run.owner.reload.candidate.?;
    const fresh_handle = fresh.registry_handle.?;
    const lower = run.owner.live_reload.?.lower.?;
    const reserved = run.owner.live_reload.?.retention_plan.totals.leases;
    var actual: u64 = 0;
    for (run.owner.generations.entries) |entry| if (entry) |value| {
        actual += value.control_plan_leases + value.prepared_music_groups + value.snapshot_slots;
        for (value.payload.owners) |*owner| actual += owner.referenceCount() - 1;
    };
    for (run.control.prepared_groups) |slot| if (slot.occupied) {
        actual += slot.references;
    };
    const candidate_snapshots = (try run.owner.generations.get(fresh_handle)).snapshot_slots;
    try t.expect(candidate_snapshots > 0 and candidate_snapshots < f.audio.runtime.snapshot_count);
    const future = (f.audio.runtime.snapshot_count - candidate_snapshots) * (1 + f.music_stems) + f.music_stems;
    try t.expectEqual(actual + future, reserved);
    const lease = run.control.acquireSnapshot();
    var returned = false;
    defer if (!returned) lease.release();
    try t.expect(run.control.snapshots[lease.slot_index].generation_credits[fresh_handle.index] != null);
    try run.owner.cancelReloadV1(ticket);
    try run.pump(); // Publish the genuine invalidation before Render can gate it.
    try f.advance(run, 64);
    try t.expectEqual(.cancelled, (try run.control.pollResidentTransaction(lower)).?.outcome);
    for (0..f.audio.runtime.snapshot_count + 1) |_| try run.pump();
    try t.expect(run.owner.live_reload.?.lower == null and run.owner.live_reload.?.block == null and run.owner.live_reload.?.replacement == null);
    try t.expect((try run.owner.pollReloadV1(ticket)) == .pending);
    try t.expectEqual(fresh, (try run.owner.generations.get(fresh_handle)).payload);
    try t.expectEqual(@as(u64, 1), (try run.owner.generations.get(fresh_handle)).snapshot_slots);
    try t.expectEqual(@as(u32, 1), run.owner.generation.?.preparation_leases);
    try t.expectError(error.DrainPending, run.owner.acknowledgeReloadV1(ticket));
    lease.release();
    returned = true;
    for (0..f.audio.runtime.snapshot_count + 1) |_| try run.pump();
    const cancelled = try run.owner.pollReloadV1(ticket);
    try t.expect(cancelled == .failed and cancelled.failed == .cancelled);
    try t.expectError(error.InvalidHandle, run.owner.generations.get(fresh_handle));
    try assertReceipts(run, ticket, false);
    try run.owner.acknowledgeReloadV1(ticket);
    try t.expectEqual(before.bank, (try run.owner.snapshotV1()).bank);
    try t.expectEqual(before.transport_epoch, (try run.owner.snapshotV1()).transport_epoch);
    var options: music.MusicReloadOptionsV1 = .{};
    options.retention.max_retained_leases = reserved - 1;
    const limited = try prepared(run, candidate, &maps, options);
    const rejected = try run.owner.pollReloadV1(limited);
    try t.expect(rejected == .failed and rejected.failed == .resource_limit);
    try t.expectEqual(before.bank, (try run.owner.snapshotV1()).bank);
    try run.owner.acknowledgeReloadV1(limited);
}

test "public resident reload rejects pending fill and active capture before changing identities" {
    const bytes = try build(1, false);
    defer a.free(bytes);
    const candidate = try build(2, false);
    defer a.free(candidate);
    var maps = try Maps.init(bytes, candidate);
    defer maps.deinit();
    const run = try create(bytes, .integrated);
    defer run.finish() catch unreachable;
    const capture = try run.owner.captureStateV1(run.bank.?);
    try t.expectError(error.ResidentTransactionBusy, run.owner.hotReloadV1(run.bank.?, candidate, &maps.map, &maps.rules, .{}));
    try run.pump();
    try f.advance(run, 256);
    try run.pump();
    try run.owner.acknowledgeCaptureV1(capture);
    _ = try run.owner.submitV1(run.bank.?, .{ .set_state = .{ .state = f.state_target } });
    try run.pump();
    const before = run.bank.?;
    try t.expectError(error.UnsupportedCapability, run.owner.hotReloadV1(before, candidate, &maps.map, &maps.rules, .{}));
    try t.expectEqual(before.asset_generation, run.owner.bankGeneration().value());
}
test "public resident reload shared ingress has one accepted and terminal under queued cancellation" {
    const bytes = try build(1, false);
    defer a.free(bytes);
    const candidate = try build(2, false);
    defer a.free(candidate);
    var maps = try Maps.init(bytes, candidate);
    defer maps.deinit();
    const run = try create(bytes, .integrated);
    defer run.finish() catch unreachable;
    const ticket = try run.owner.hotReloadV1(run.bank.?, candidate, &maps.map, &maps.rules, .{});
    try run.owner.cancelReloadV1(ticket);
    try run.pump();
    const result = try run.owner.pollReloadV1(ticket);
    try t.expect(result == .failed and result.failed == .cancelled);
    try assertReceipts(run, ticket, false);
    try run.owner.acknowledgeReloadV1(ticket);
}
test "public resident reload shutdown drains queued completed published and executed ownership phases" {
    const bytes = try build(1, false);
    defer a.free(bytes);
    const candidate = try build(2, false);
    defer a.free(candidate);
    var maps = try Maps.init(bytes, candidate);
    defer maps.deinit();
    for (0..4) |phase| {
        const run = try create(bytes, .integrated);
        var closed = false;
        defer if (!closed) run.finish() catch |err| std.debug.print("shutdown fixture cleanup: {t}\n", .{err});
        _ = try run.owner.hotReloadV1(run.bank.?, candidate, &maps.map, &maps.rules, .{});
        if (phase >= 1) try t.expect(try run.owner.workerOneV1());
        if (phase >= 2) try run.pump();
        if (phase >= 3) try f.advance(run, 4800);
        try run.owner.shutdown();
        for (0..10) |_| try run.pump();
        try f.advance(run, 512);
        // Cancellation releases desired voices after its actual Render gate.
        // All three cached snapshots then rotate before candidate disposal.
        for (0..f.audio.runtime.snapshot_count + 1) |_| try run.pump();
        try t.expect(!run.owner.reload.ownsResources());
        try t.expect(run.owner.reload.candidate == null and run.owner.reload.source == null);
        try run.finish();
        closed = true;
    }
}

fn rawSeekCommand(run: *f.Run, at: u64) f.audio.runtime.ScheduledCommand {
    const id = run.control.scheduled.latest_plan_id;
    const epoch = run.control.scheduled.latest_plan_epoch + 1;
    return .{ .identity = .{ .command_id = 1, .token = .{ .context = @enumFromInt(run.bank.?.context), .asset_generation = @enumFromInt(run.bank.?.asset_generation), .transport_epoch = @enumFromInt((run.owner.snapshotV1() catch unreachable).transport_epoch), .plan_id = @enumFromInt(id), .plan_epoch = @enumFromInt(epoch), .phase_id = @enumFromInt(1) }, .phase_order = 0, .execute_frame = at, .group_id = 1 }, .payload = .{ .group_seek = .{ .group = run.owner.active_group.?, .cursor = 321 } } };
}
fn executeReleasedSeek(run: *f.Run) !void {
    const at = run.renderer.renderFrame() + 128;
    const command = rawSeekCommand(run, at);
    const block = try run.control.prepareSchedule(at, at + 1, &.{command});
    try run.control.submitSchedule(block);
    try run.pump();
    try to(run, at + 32);
    try run.pump();
    const result = (try run.control.scheduleResult(block)).?;
    try t.expectEqual(.success, result.receipts[0].result);
    try run.control.releaseSchedule(block);
    const actual = try run.control.musicVoiceObservation(run.owner.active_group.?);
    try t.expectEqual(@as(u64, 2), actual.mutation_epoch);
    try t.expectEqual(@as(u64, 353), actual.cursor);
}
test "public resident reload rejects fully released raw seek preserving actual post seek PCM" {
    const bytes = try build(1, false);
    defer a.free(bytes);
    const candidate = try build(2, false);
    defer a.free(candidate);
    var maps = try Maps.init(bytes, candidate);
    defer maps.deinit();
    const run = try create(bytes, .integrated);
    defer run.finish() catch unreachable;
    const baseline = try create(bytes, .integrated);
    defer baseline.finish() catch unreachable;
    try executeReleasedSeek(run);
    try executeReleasedSeek(baseline);
    const before = try run.control.musicVoiceObservation(run.owner.active_group.?);
    const credits = run.owner.ingress.credits.load(.acquire);
    const next = run.owner.ingress.next_ticket.load(.acquire);
    const identity = run.bank.?;
    try t.expectError(error.UnsupportedCapability, run.owner.hotReloadV1(identity, candidate, &maps.map, &maps.rules, .{}));
    const after = try run.control.musicVoiceObservation(run.owner.active_group.?);
    try t.expectEqual(before.cursor, after.cursor);
    try t.expectEqual(before.loop_epoch, after.loop_epoch);
    try t.expectEqual(before.mutation_epoch, after.mutation_epoch);
    try t.expectEqual(before.transport_epoch, after.transport_epoch);
    try t.expectEqual(identity.asset_generation, run.owner.bankGeneration().value());
    try t.expectEqual(credits, run.owner.ingress.credits.load(.acquire));
    try t.expectEqual(next, run.owner.ingress.next_ticket.load(.acquire));
    const actual_pcm = try run.render(128);
    defer a.free(actual_pcm);
    const expected_pcm = try baseline.render(128);
    defer a.free(expected_pcm);
    try t.expectEqualSlices(f32, expected_pcm, actual_pcm);
}
test "public resident reload excludes real seek admission between candidate publication and gate" {
    const bytes = try build(1, false);
    defer a.free(bytes);
    const candidate = try build(2, false);
    defer a.free(candidate);
    var maps = try Maps.init(bytes, candidate);
    defer maps.deinit();
    const run = try create(bytes, .integrated);
    defer run.finish() catch unreachable;
    const ticket = try prepared(run, candidate, &maps, .{});
    const before = try run.control.musicVoiceObservation(run.owner.active_group.?);
    try t.expectEqual(@as(u64, 1), before.mutation_epoch);
    const group_refs = run.control.prepared_groups[run.owner.active_group.?.index].references;
    const latest_plan = run.control.scheduled.latest_plan_id;
    const at = run.renderer.renderFrame() + 128;
    const seek = rawSeekCommand(run, at);
    try t.expectError(error.ResidentTransactionBusy, run.control.prepareSchedule(at, at + 1, &.{seek}));
    try t.expectEqual(group_refs, run.control.prepared_groups[run.owner.active_group.?.index].references);
    try t.expectEqual(latest_plan, run.control.scheduled.latest_plan_id);
    try t.expectEqual(before.cursor, (try run.control.musicVoiceObservation(run.owner.active_group.?)).cursor);
    try t.expect((try finish(run, ticket)) == .activated);
    try t.expectEqual(@as(u64, 1), (try run.control.musicVoiceObservation(run.owner.active_group.?)).mutation_epoch);
}

test "public resident reload allocation failures sweep input Worker and physical preparation to success" {
    const bytes = try build(1, false);
    defer a.free(bytes);
    const candidate = try build(2, false);
    defer a.free(candidate);
    var maps = try Maps.init(bytes, candidate);
    defer maps.deinit();
    const run = try create(bytes, .integrated);
    var closed = false;
    defer if (!closed) run.finish() catch unreachable;
    const original = run.bank.?;
    const group = run.owner.active_group.?;
    var failures: usize = 0;
    var succeeded = false;
    for (0..512) |failure_index| {
        const before = try run.owner.snapshotV1();
        var failing = std.testing.FailingAllocator.init(a, .{ .fail_index = failure_index });
        run.owner.allocator = failing.allocator();
        const ticket = run.owner.hotReloadV1(original, candidate, &maps.map, &maps.rules, .{}) catch |err| {
            run.owner.allocator = a;
            try t.expectEqual(error.OutOfMemory, err);
            try t.expect(failing.has_induced_failure);
            try t.expectEqual(failing.allocated_bytes, failing.freed_bytes);
            try t.expectEqual(@as(u32, 0), run.owner.generation.?.preparation_leases);
            const after = try run.owner.snapshotV1();
            try t.expectEqual(before.transport_epoch, after.transport_epoch);
            try t.expectEqual(before.committed_state, after.committed_state);
            try t.expectEqual(before.committed_segment, after.committed_segment);
            try t.expectEqual(before.bank, after.bank);
            try t.expect(run.owner.live_reload == null);
            try t.expectEqual(.idle, run.owner.reload.state.load(.acquire));
            try t.expect(run.owner.reload.candidate == null and run.owner.reload.source == null);
            failures += 1;
            continue;
        };
        try t.expect(try run.owner.workerOneV1());
        try run.pump();
        if (failing.has_induced_failure) {
            // Disable further failure only after the real failed operation, so
            // cleanup/poll can progress without inventing a successful prepare.
            failing.fail_index = std.math.maxInt(usize);
            const result = try run.owner.pollReloadV1(ticket);
            try t.expect(result == .failed);
            try t.expectEqual(.out_of_memory, result.failed);
            try t.expectEqual(original.asset_generation, run.owner.bankGeneration().value());
            try t.expectEqual(group, run.owner.active_group.?);
            try t.expectEqual(@as(usize, 1), run.owner.generations.count());
            try t.expectEqual(@as(u32, 0), run.owner.generation.?.preparation_leases);
            const after = try run.owner.snapshotV1();
            try t.expectEqual(before.transport_epoch, after.transport_epoch);
            try t.expectEqual(before.committed_state, after.committed_state);
            try t.expectEqual(before.committed_segment, after.committed_segment);
            try assertReceipts(run, ticket, false);
            try run.owner.acknowledgeReloadV1(ticket);
            try t.expect(run.owner.live_reload == null);
            try t.expectEqual(.idle, run.owner.reload.state.load(.acquire));
            try t.expect(run.owner.reload.candidate == null and run.owner.reload.source == null);
            try t.expectEqual(@as(u32, 0), (try run.owner.drainStatusV1()).resident_reload_transactions);
            run.owner.allocator = a;
            try t.expectEqual(failing.allocated_bytes, failing.freed_bytes);
            failures += 1;
        } else {
            failing.fail_index = std.math.maxInt(usize);
            const result = try finish(run, ticket);
            try t.expect(result == .activated);
            run.owner.allocator = a;
            // Candidate retains its real allocator until history/runtime drain.
            try run.finish();
            closed = true;
            try t.expectEqual(failing.allocated_bytes, failing.freed_bytes);
            succeeded = true;
            break;
        }
    }
    try t.expect(succeeded and failures > 10);
}
test "public resident reload rejects genuinely full normal ingress without stealing receipt credits" {
    const bytes = try build(1, false);
    defer a.free(bytes);
    const candidate = try build(2, false);
    defer a.free(candidate);
    var maps = try Maps.init(bytes, candidate);
    defer maps.deinit();
    const run = try create(bytes, .integrated);
    defer run.finish() catch unreachable;
    while (try run.owner.pollReceiptV1()) |_| {}
    const capacity: music.MusicRuntimeCapacityV1 = .{};
    for (0..capacity.request_slots - capacity.reserved_request_slots) |_| _ = try run.owner.submitV1(run.bank.?, .{ .set_state = .{ .state = f.state_source } });
    const credits = run.owner.ingress.credits.load(.acquire);
    const next = run.owner.ingress.next_ticket.load(.acquire);
    try t.expectError(error.CommandQueueFull, run.owner.hotReloadV1(run.bank.?, candidate, &maps.map, &maps.rules, .{}));
    try t.expectEqual(credits, run.owner.ingress.credits.load(.acquire));
    try t.expectEqual(next, run.owner.ingress.next_ticket.load(.acquire));
    try t.expectEqual(@as(u32, 0), run.owner.generation.?.preparation_leases);
    try t.expectEqual(@as(u32, 0), (try run.owner.drainStatusV1()).resident_reload_transactions);
}
test "public resident reload rejects genuinely exhausted normal receipt credits with empty request cells" {
    const bytes = try build(1, false);
    defer a.free(bytes);
    const candidate = try build(2, false);
    defer a.free(candidate);
    var maps = try Maps.init(bytes, candidate);
    defer maps.deinit();
    const run = try create(bytes, .integrated);
    defer run.finish() catch unreachable;
    while (try run.owner.pollReceiptV1()) |_| {}
    const capacity: music.MusicRuntimeCapacityV1 = .{};
    const normal_receipts = capacity.receipt_slots - capacity.reserved_request_slots * 2;
    var sent: usize = 0;
    while (sent < normal_receipts / 2) {
        const count = @min(512, normal_receipts / 2 - sent);
        for (0..count) |_| _ = try run.owner.submitV1(run.bank.?, .{ .set_state = .{ .state = @enumFromInt(999999) } });
        try run.pump();
        sent += count;
    }
    try t.expectEqual(@as(u32, 0), run.owner.ingress.occupied.load(.acquire));
    const credits = run.owner.ingress.credits.load(.acquire);
    try t.expectEqual(capacity.reserved_request_slots * 2, credits);
    const next = run.owner.ingress.next_ticket.load(.acquire);
    try t.expectError(error.CommandQueueFull, run.owner.hotReloadV1(run.bank.?, candidate, &maps.map, &maps.rules, .{}));
    try t.expectEqual(credits, run.owner.ingress.credits.load(.acquire));
    try t.expectEqual(next, run.owner.ingress.next_ticket.load(.acquire));
    try t.expectEqual(@as(u32, 0), run.owner.generation.?.preparation_leases);
    var receipts: usize = 0;
    while (try run.owner.pollReceiptV1()) |_| receipts += 1;
    try t.expectEqual(sent * 2, receipts);
    try t.expectEqual(capacity.receipt_slots, run.owner.ingress.credits.load(.acquire));
}
test "public resident reload scheduler full rejects candidate with all real retained terminals preserved" {
    const bytes = try build(1, false);
    defer a.free(bytes);
    const candidate = try build(2, false);
    defer a.free(candidate);
    var maps = try Maps.init(bytes, candidate);
    defer maps.deinit();
    const run = try create(bytes, .integrated);
    defer run.finish() catch unreachable;
    const rt = f.audio.runtime;
    var blocks: [rt.scheduler.block_capacity]rt.scheduler.Handle = undefined;
    for (&blocks) |*block| {
        const at = run.renderer.renderFrame() + 128;
        var command = rawSeekCommand(run, at);
        command.payload = .{ .bus = .{ .bus = .sfx, .gain = 1, .ramp_frames = 0 } };
        block.* = try run.control.prepareSchedule(at, at + 1, &.{command});
        try run.control.submitSchedule(block.*);
        // Execute this plan epoch before admitting its successor; simultaneous
        // publication would legitimately stale the earlier shared-fence epochs.
        // Keep every real terminal block retained to exhaust actual capacity.
        try run.pump();
        try to(run, at + 32);
        try run.pump();
        try t.expectEqual(.success, (try run.control.scheduleResult(block.*)).?.receipts[0].result);
    }
    for (blocks) |block| try t.expectEqual(.success, (try run.control.scheduleResult(block)).?.receipts[0].result);
    const before = try run.owner.snapshotV1();
    const ticket = try prepared(run, candidate, &maps, .{});
    const result = try run.owner.pollReloadV1(ticket);
    try t.expect(result == .failed and result.failed == .command_queue_full);
    try t.expectEqual(before.bank, (try run.owner.snapshotV1()).bank);
    try t.expectEqual(before.transport_epoch, (try run.owner.snapshotV1()).transport_epoch);
    try t.expectEqual(@as(usize, 1), run.owner.generations.count());
    for (blocks) |block| {
        try t.expectEqual(.success, (try run.control.scheduleResult(block)).?.receipts[0].result);
        try run.control.releaseSchedule(block);
    }
    try run.owner.acknowledgeReloadV1(ticket);
}
test "public resident reload real Render progress makes unpublished install late without changing old PCM" {
    const bytes = try build(1, false);
    defer a.free(bytes);
    const candidate = try build(2, false);
    defer a.free(candidate);
    var maps = try Maps.init(bytes, candidate);
    defer maps.deinit();
    const run = try create(bytes, .integrated);
    defer run.finish() catch unreachable;
    const baseline = try create(bytes, .integrated);
    defer baseline.finish() catch unreachable;
    const before = try run.owner.snapshotV1();
    const group = run.owner.active_group.?;
    const Probe = struct {
        run: *f.Run,
        block: ?f.audio.runtime.scheduler.Handle = null,
        failure: ?anyerror = null,
        fn hook(raw: *anyopaque, stage: music.MusicRuntime.TickStage) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            if (stage != .after_prepare or self.block != null) return;
            const state = self.run.owner.live_reload orelse return;
            self.block = state.block orelse return;
            const slot = self.run.control.scheduled.get(self.block.?) catch |err| {
                self.failure = err;
                return;
            };
            to(self.run, slot.block.commands[0].identity.execute_frame + 32) catch |err| {
                self.failure = err;
            };
        }
    };
    var probe: Probe = .{ .run = run };
    run.owner.test_tick_hook = .{ .context = &probe, .call = Probe.hook };
    const ticket = try prepared(run, candidate, &maps, .{});
    run.owner.test_tick_hook = null;
    if (probe.failure) |err| return err;
    try t.expect(probe.block != null);
    try t.expectEqual(before.bank, (try run.owner.snapshotV1()).bank);
    try f.advance(run, 32);
    const lower = (try run.control.scheduleResult(probe.block.?)).?;
    try t.expectEqual(.late, lower.admission.?.disposition);
    for (0..f.audio.runtime.snapshot_count + 1) |_| try run.pump();
    const result = try run.owner.pollReloadV1(ticket);
    try t.expect(result == .failed);
    try t.expectEqual(before.bank, (try run.owner.snapshotV1()).bank);
    try t.expectEqual(before.transport_epoch, (try run.owner.snapshotV1()).transport_epoch);
    try t.expectEqual(group, run.owner.active_group.?);
    try to(baseline, run.renderer.renderFrame());
    const actual = try run.render(128);
    defer a.free(actual);
    const expected = try baseline.render(128);
    defer a.free(expected);
    try t.expectEqualSlices(f32, expected, actual);
    try run.owner.acknowledgeReloadV1(ticket);
}
const ReloadWorker = struct {
    owner: *music.MusicRuntime,
    barrier: music.MusicRuntime.LoadStage,
    requested: std.atomic.Value(u32) = .init(0),
    completed: std.atomic.Value(u32) = .init(0),
    stop: std.atomic.Value(bool) = .init(false),
    armed: std.atomic.Value(bool) = .init(false),
    entered: std.atomic.Value(bool) = .init(false),
    resume_thread: std.atomic.Value(bool) = .init(false),
    fn hook(raw: *anyopaque, stage: music.MusicRuntime.LoadStage) void {
        const self: *@This() = @ptrCast(@alignCast(raw));
        if (stage != self.barrier or !self.armed.load(.acquire)) return;
        self.entered.store(true, .release);
        while (!self.resume_thread.load(.acquire)) std.atomic.spinLoopHint();
    }
    fn main(self: *@This()) void {
        while (!self.stop.load(.acquire)) {
            const request = self.requested.load(.acquire);
            if (request == self.completed.load(.acquire)) {
                std.atomic.spinLoopHint();
                continue;
            }
            std.debug.assert(self.owner.workerOneV1() catch unreachable);
            self.completed.store(request, .release);
        }
    }
    fn wait(self: *@This(), count: u32) void {
        while (self.completed.load(.acquire) != count) std.atomic.spinLoopHint();
    }
};
test "public resident reload shutdown waits for real Worker claimed and prepared barriers" {
    const bytes = try build(1, false);
    defer a.free(bytes);
    const candidate = try build(2, false);
    defer a.free(candidate);
    var maps = try Maps.init(bytes, candidate);
    defer maps.deinit();
    for ([_]music.MusicRuntime.LoadStage{ .claimed, .prepared }) |barrier| {
        const run = try f.Run.create(.{ .kind = .offline, .control_driver = .integrated, .quantum_frames = 32 });
        var closed = false;
        defer if (!closed) {
            run.owner.test_load_hook = null;
            run.finish() catch |err| std.debug.print("Worker shutdown fixture cleanup: {t}\n", .{err});
        };
        var worker: ReloadWorker = .{ .owner = run.owner, .barrier = barrier };
        run.owner.test_load_hook = .{ .context = &worker, .call = ReloadWorker.hook };
        const thread = try std.Thread.spawn(.{}, ReloadWorker.main, .{&worker});
        var joined = false;
        defer if (!joined) {
            worker.resume_thread.store(true, .release);
            worker.stop.store(true, .release);
            thread.join();
        };
        const load = try run.owner.loadBank(bytes);
        worker.requested.store(1, .release);
        worker.wait(1);
        run.bank = (try run.owner.pollLoad(load)).ready.bank;
        try run.owner.acknowledgeLoad(load);
        const pcm = try f.start(run);
        a.free(pcm);
        const ticket = try run.owner.hotReloadV1(run.bank.?, candidate, &maps.map, &maps.rules, .{});
        worker.armed.store(true, .release);
        worker.requested.store(2, .release);
        while (!worker.entered.load(.acquire)) std.atomic.spinLoopHint();
        try run.owner.shutdown();
        try t.expectError(error.DrainPending, run.owner.destroyQuiescent());
        try t.expectEqual(@as(u32, 1), run.owner.generation.?.preparation_leases);
        try t.expect((try run.owner.memoryUsageV1()).worker_allocations_unobserved);
        worker.resume_thread.store(true, .release);
        worker.wait(2);
        worker.stop.store(true, .release);
        thread.join();
        joined = true;
        run.owner.test_load_hook = null;
        try run.pump();
        const result = try run.owner.pollReloadV1(ticket);
        try t.expect(result == .failed);
        try t.expectEqual(@as(u32, 0), run.owner.generation.?.preparation_leases);
        try run.finish();
        closed = true;
    }
}
fn restart(run: *f.Run) !void {
    _ = try run.owner.submitV1(run.bank.?, .{ .stop = .emergency_ramp });
    try run.pump();
    try f.advance(run, 256);
    try run.pump();
    try t.expectEqual(.ready, (try run.owner.snapshotV1()).state);
    _ = try run.owner.start(run.bank.?, f.state_source);
    try run.pump();
    try f.advance(run, 256);
    try run.pump();
    try t.expectEqual(.playing, (try run.owner.snapshotV1()).state);
}
test "public resident reload and fresh rollback preserve nontrivial sequence history and next real choice" {
    const bytes = try buildConfigured(1, false, true);
    defer a.free(bytes);
    const candidate = try buildConfigured(2, false, true);
    defer a.free(candidate);
    var maps = try Maps.init(bytes, candidate);
    defer maps.deinit();
    var reverse = try Maps.init(candidate, bytes);
    defer reverse.deinit();
    const run = try create(bytes, .integrated);
    defer run.finish() catch unreachable;
    const baseline = try create(bytes, .integrated);
    defer baseline.finish() catch unreachable;
    const initial = run.bank.?.asset_generation;
    try restart(run);
    try restart(baseline);
    const d = run.owner.generation.?.director.?;
    const selectors = d.selectors;
    const seed = d.seed;
    try t.expectEqual(@as(u16, 2), selectors[0].history_len);
    try t.expectEqual(@as(u32, 2), selectors[0].sequence_cursor);
    try t.expectEqual(@as(u64, 2), selectors[0].revision);
    try t.expectEqual(@as(u64, 2), selectors[0].epoch);
    try t.expect(selectors[0].history[0] != selectors[0].history[1]);
    const ticket = try prepared(run, candidate, &maps, .{});
    try t.expect((try finish(run, ticket)) == .activated);
    try t.expectEqualDeep(selectors, run.owner.generation.?.director.?.selectors);
    try t.expectEqual(seed, run.owner.generation.?.director.?.seed);
    const rollback = try run.owner.rollbackGenerationV1(run.bank.?, initial, &reverse.map, &reverse.rules, .{});
    try t.expect(try run.owner.workerOneV1());
    try run.pump();
    try t.expect((try finish(run, rollback)) == .activated);
    try t.expectEqualDeep(selectors, run.owner.generation.?.director.?.selectors);
    try t.expectEqual(seed, run.owner.generation.?.director.?.seed);
    try restart(run);
    try restart(baseline);
    try t.expectEqualDeep(baseline.owner.generation.?.director.?.selectors, run.owner.generation.?.director.?.selectors);
    try t.expectEqual((try baseline.owner.snapshotV1()).committed_segment, (try run.owner.snapshotV1()).committed_segment);
}

fn finishComposition(run: *f.Run) !void {
    try run.owner.shutdown();
    for (0..10) |_| try run.pump();
    try f.advance(run, 512);
    for (0..f.audio.runtime.snapshot_count + 1) |_| try run.pump();
    try run.finish();
}
fn stageCompositionReload(run: *f.Run, candidate: []const u8, maps: *Maps, phase: usize) !music.MusicRequestTicketV1 {
    const ticket = try run.owner.hotReloadV1(run.bank.?, candidate, &maps.map, &maps.rules, .{});
    if (phase >= 1) try t.expect(try run.owner.workerOneV1());
    if (phase >= 2) try run.pump();
    if (phase >= 3) try f.advance(run, 4800);
    if (phase >= 4) {
        try run.pump();
        const result = try run.owner.pollReloadV1(ticket);
        try t.expect(result == .activated);
        run.bank = result.activated.bank;
    }
    return ticket;
}

test "public resident reload excludes capture in every owned reload phase without PCM or credit mutation" {
    const bytes = try build(1, false);
    defer a.free(bytes);
    const candidate = try build(2, false);
    defer a.free(candidate);
    var maps = try Maps.init(bytes, candidate);
    defer maps.deinit();
    for (0..5) |phase| {
        const run = try create(bytes, .integrated);
        defer finishComposition(run) catch unreachable;
        const baseline = try create(bytes, .integrated);
        defer finishComposition(baseline) catch unreachable;
        const ticket = try stageCompositionReload(run, candidate, &maps, phase);
        _ = try stageCompositionReload(baseline, candidate, &maps, phase);
        const before = try run.owner.snapshotV1();
        const transaction = run.owner.live_reload.?;
        const sequence = run.owner.ingress.next_ticket.load(.acquire);
        const credits = run.owner.ingress.credits.load(.acquire);
        const next_snapshot = run.control.next_snapshot_generation;
        const groups = run.control.telemetry().live_instances;
        // Resource-owning staging is rejected by residentProfile first;
        // an already drained but unacknowledged result is transaction-busy.
        const expected_error = if (phase < 4) error.UnsupportedCapability else error.ResidentTransactionBusy;
        try t.expectError(expected_error, run.owner.captureStateV1(run.bank.?));
        try t.expectEqual(before.bank, (try run.owner.snapshotV1()).bank);
        try t.expectEqual(before.transport_epoch, (try run.owner.snapshotV1()).transport_epoch);
        try t.expectEqual(sequence, run.owner.ingress.next_ticket.load(.acquire));
        try t.expectEqual(credits, run.owner.ingress.credits.load(.acquire));
        try t.expectEqual(next_snapshot, run.control.next_snapshot_generation);
        try t.expectEqual(groups, run.control.telemetry().live_instances);
        try t.expectEqual(transaction, run.owner.live_reload.?);
        try t.expect(run.owner.resident_state == null);
        const actual = try run.render(128);
        defer a.free(actual);
        const expected = try baseline.render(128);
        defer a.free(expected);
        try t.expectEqualSlices(f32, expected, actual);
        if (phase == 4) {
            // A retained activated result still excludes capture until ack.
            try run.owner.acknowledgeReloadV1(ticket);
            const capture = try run.owner.captureStateV1(run.bank.?);
            try run.pump();
            try f.advance(run, 256);
            try run.pump();
            const state = try a.create(music.MusicResidentSnapshotV1);
            defer a.destroy(state);
            try t.expect((try run.owner.pollCaptureStateV1(capture, state)) == .ready);
            try run.owner.acknowledgeCaptureV1(capture);
        }
    }
}

test "public resident rollback makes fresh A while a real original A snapshot reader remains owned" {
    const bytes = try build(1, false);
    defer a.free(bytes);
    const candidate = try build(2, false);
    defer a.free(candidate);
    var maps = try Maps.init(bytes, candidate);
    defer maps.deinit();
    var reverse = try Maps.init(candidate, bytes);
    defer reverse.deinit();
    const run = try create(bytes, .integrated);
    defer finishComposition(run) catch unreachable;
    const baseline = try create(bytes, .integrated);
    defer finishComposition(baseline) catch unreachable;
    const original = run.owner.generation.?;
    const original_handle = original.registry_handle.?;
    const original_generation = run.bank.?.asset_generation;
    const lease = run.control.acquireSnapshot();
    var returned = false;
    defer if (!returned) lease.release();
    const credit = run.control.snapshots[lease.slot_index].generation_credits[original_handle.index].?;
    const snapshot_identity = lease.snapshot.generation;
    const owner = lease.snapshot.voices[0].owner;
    const sample = owner.samples[17];
    const reload_ticket = try prepared(run, candidate, &maps, .{});
    try t.expect((try finish(run, reload_ticket)) == .activated);
    const b_identity = run.bank.?;
    const rollback = try run.owner.rollbackGenerationV1(b_identity, original_generation, &reverse.map, &reverse.rules, .{});
    try t.expect(try run.owner.workerOneV1());
    try run.pump();
    try t.expectEqual(b_identity, (try run.owner.snapshotV1()).bank.?);
    try f.advance(run, 4800);
    try run.pump();
    const restored = try run.owner.pollReloadV1(rollback);
    try t.expect(restored == .activated);
    run.bank = restored.activated.bank;
    try t.expect(run.bank.?.asset_generation > b_identity.asset_generation);
    try t.expect(run.owner.generation.? != original);
    try t.expectEqual(original_generation, original.runtime_generation);
    try t.expectEqual(original, (try run.owner.generations.get(original_handle)).payload);
    try t.expectEqual(credit, run.control.snapshots[lease.slot_index].generation_credits[original_handle.index].?);
    try t.expectEqual(snapshot_identity, lease.snapshot.generation);
    try t.expectEqual(sample, owner.samples[17]);
    try t.expect(!owner.retired.load(.acquire));
    try t.expect((try run.owner.generations.get(original_handle)).snapshot_slots > 0);
    try assertReceipts(run, rollback, true);
    try run.owner.acknowledgeReloadV1(rollback);
    try t.expectError(error.StaleResidentTransaction, run.owner.pollReloadV1(reload_ticket));
    try t.expectError(error.StaleResidentTransaction, run.owner.acknowledgeReloadV1(reload_ticket));
    try to(baseline, run.renderer.renderFrame());
    const actual = try run.render(128);
    defer a.free(actual);
    const expected = try baseline.render(128);
    defer a.free(expected);
    try t.expectEqualSlices(f32, expected, actual);
    lease.release();
    returned = true;
    for (0..f.audio.runtime.snapshot_count + 1) |_| try run.pump();
    try t.expectEqual(@as(u64, 0), (try run.owner.generations.get(original_handle)).snapshot_slots);
    try t.expectEqual(@as(u64, 0), (try run.owner.generations.get(original_handle)).prepared_music_groups);
    for (original.owners) |*sample_owner| try t.expectEqual(@as(u32, 1), sample_owner.referenceCount());
}

test "public stop followed by old activated reload result cannot restore stopped music or spend new credits" {
    const bytes = try build(1, false);
    defer a.free(bytes);
    const candidate = try build(2, false);
    defer a.free(candidate);
    var maps = try Maps.init(bytes, candidate);
    defer maps.deinit();
    const run = try create(bytes, .integrated);
    defer finishComposition(run) catch unreachable;
    const reload_ticket = try prepared(run, candidate, &maps, .{});
    try f.advance(run, 4800);
    try run.pump();
    const installed = try run.owner.pollReloadV1(reload_ticket);
    try t.expect(installed == .activated);
    run.bank = installed.activated.bank;
    // Leave the original activation result genuinely retained and unacknowledged.
    const stop = try run.owner.submitV1(run.bank.?, .{ .stop = .emergency_ramp });
    try run.pump();
    try f.advance(run, 256);
    for (0..f.audio.runtime.snapshot_count + 1) |_| try run.pump();
    const stopped = try run.owner.snapshotV1();
    try t.expectEqual(.ready, stopped.state);
    try t.expect(run.owner.active_group == null);
    // Ordinary stop retains transport identity and has its own newer plan.
    try t.expectEqual(installed.activated.phase.token.transport_epoch.value(), stopped.transport_epoch);
    var reload_accepted: u32 = 0;
    var reload_terminal: u32 = 0;
    var stop_accepted: u32 = 0;
    var stop_terminal: u32 = 0;
    while (try run.owner.pollReceiptV1()) |receipt| {
        if (std.meta.eql(receipt.ticket, reload_ticket)) {
            if (receipt.event == .accepted) reload_accepted += 1 else {
                reload_terminal += 1;
                try t.expectEqual(installed.activated.phase, receipt.event.terminal.executed);
            }
        }
        if (std.meta.eql(receipt.ticket, stop)) {
            if (receipt.event == .accepted) stop_accepted += 1 else {
                stop_terminal += 1;
                try t.expect(receipt.event.terminal == .executed);
                try t.expect(receipt.event.terminal.executed.token.plan_id.value() > installed.activated.phase.token.plan_id.value());
            }
        }
    }
    try t.expectEqual(@as(u32, 1), reload_accepted);
    try t.expectEqual(@as(u32, 1), reload_terminal);
    try t.expectEqual(@as(u32, 1), stop_accepted);
    try t.expectEqual(@as(u32, 1), stop_terminal);
    const credits = run.owner.ingress.credits.load(.acquire);
    const old_result = try run.owner.pollReloadV1(reload_ticket);
    try t.expectEqual(installed.activated.phase, old_result.activated.phase);
    try run.owner.cancelReloadV1(reload_ticket); // Completed operation stays historical.
    try run.owner.acknowledgeReloadV1(reload_ticket);
    try t.expectError(error.StaleResidentTransaction, run.owner.pollReloadV1(reload_ticket));
    try t.expectError(error.StaleResidentTransaction, run.owner.cancelReloadV1(reload_ticket));
    try t.expectError(error.StaleResidentTransaction, run.owner.acknowledgeReloadV1(reload_ticket));
    try t.expectEqual(credits, run.owner.ingress.credits.load(.acquire));
    try t.expectEqual(stopped.bank, (try run.owner.snapshotV1()).bank);
    try t.expectEqual(stopped.transport_epoch, (try run.owner.snapshotV1()).transport_epoch);
    try t.expectEqual(.ready, (try run.owner.snapshotV1()).state);
    try t.expect(run.owner.active_group == null);
    const silent = try run.render(128);
    defer a.free(silent);
    for (silent) |sample| try t.expectEqual(@as(f32, 0), sample);
    try t.expect((try run.owner.pollReceiptV1()) == null);
}

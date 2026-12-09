//! Projection-only checks. Small typed tables isolate the compatibility seal;
//! the real-media case separately uses fully compiled and validated MusicBanks.
//! These tests do not manufacture runtime readiness or qualify a live reload.
const std = @import("std");
const music = @import("music");
const projection = @import("sme-resident-migration");
const selector = @import("sme-selector");
const bank = @import("sme-bank");
const s = bank.schema;
const a = std.testing.allocator;
const t = std.testing;

const Fixture = struct {
    states: [2]s.State = .{ .{ .key = .{ .id = 10 }, .selector = 0 }, .{ .key = .{ .id = 11 }, .selector = 1 } },
    segments: [2]s.Segment = .{
        .{ .key = .{ .id = 100 }, .storage = .streaming, .frames = 384000, .loop_end = 384000, .layers = .{ .count = 4 } },
        .{ .key = .{ .id = 101 }, .storage = .streaming, .frames = 384000, .loop_end = 384000, .layers = .{ .first = 4, .count = 4 } },
    },
    selectors: [2]s.Selector = .{
        .{ .key = .{ .id = 20 }, .candidates = .{ .count = 1 } },
        .{ .key = .{ .id = 21 }, .candidates = .{ .first = 1, .count = 1 } },
    },
    // The final candidate is intentionally outside both selector pools.
    candidates: [3]s.Candidate = .{ .{ .segment = 0 }, .{ .segment = 1 }, .{ .segment = 1, .weight = 3 } },
    sounds: [8]s.Sound = undefined,
    layers: [8]s.Layer = undefined,
    codecs: [2]s.Codec = .{ .{ .kind = .ogg_opus, .pre_skip = 312 }, .{ .kind = .ogg_opus, .pre_skip = 312 } },
    chunks: [16]s.Chunk = @splat(.{}),
    seeks: [16]s.SeekEntryV1 = @splat(.{}),
    tempos: [1]s.Tempo = .{.{ .key = .{ .id = 30 }, .total_frames = 384000 }},
    bars: [2]s.Grid = .{ .{}, .{ .frame = 96000, .tick = 3840, .ordinal = 1 } },
    platforms: [1]s.Platform = .{.{ .key = .{ .id = 40 }, .profile_hash = @splat(1) }},
    import_policies: [1]s.AudioImportPolicyV1 = .{.{}},
    remaps: [1]s.Remap = .{.{}},
    encoded_count: usize = 8,
    codec_count: usize = 1,

    fn init() Fixture {
        var value: Fixture = .{};
        for (&value.sounds, &value.layers, 0..) |*sound, *layer, i| {
            sound.* = .{ .key = .{ .id = 1000 + i }, .storage = .streaming, .frames = 384000, .blob_offset = i * 100, .blob_length = 100, .chunks = .{ .first = @intCast(i), .count = 1 }, .seeks = .{ .first = @intCast(i), .count = 1 } };
            layer.* = .{ .key = .{ .id = 2000 + i }, .segment = @intCast(i / 4), .sound = @intCast(i), .gain_db = -12 };
            value.chunks[i] = .{ .sound = @intCast(i), .byte_length = 100, .frame_count = 384000 };
            value.seeks[i] = .{ .sound = @intCast(i) };
        }
        return value;
    }
    fn tables(self: *const Fixture) s.Tables {
        return .{ .states = &self.states, .segments = &self.segments, .selectors = &self.selectors, .candidates = &self.candidates, .sounds = &self.sounds, .layers = &self.layers, .codecs = self.codecs[0..self.codec_count], .chunks = self.chunks[0..self.encoded_count], .seeks = self.seeks[0..self.encoded_count], .tempos = &self.tempos, .bars = &self.bars, .platforms = &self.platforms, .import_policies = &self.import_policies, .remaps = &self.remaps };
    }
    fn resident(self: *Fixture) void {
        for (&self.sounds) |*sound| sound.storage = .resident;
        for (&self.segments) |*segment| segment.storage = .resident;
        self.codecs[0].kind = .pcm_f32le;
        self.codecs[0].pre_skip = 0;
    }
};

const Contracts = struct {
    map: projection.migration.MigrationMapV1,
    rules: projection.policy.RuntimeMigrationPolicyV1,
    fn init() !Contracts {
        const states = [_]music.MusicStateId{ @enumFromInt(10), @enumFromInt(11) };
        const segments = [_]music.SegmentId{ @enumFromInt(100), @enumFromInt(101) };
        const selectors = [_]music.SegmentSelectorId{ @enumFromInt(20), @enumFromInt(21) };
        const inventory: projection.migration.Inventory = .{ .states = &states, .segments = &segments, .selectors = &selectors };
        const context: projection.migration.ValidationContext = .{ .from_build_id = 1, .to_build_id = 2, .source = inventory, .target = inventory, .required = inventory };
        var map = try projection.migration.MigrationMapV1.init(a, .{ .from_build_id = 1, .to_build_id = 2, .required_capabilities = 15, .history_policy = .remap_exact, .states = &.{ .{ .from = states[0], .to = states[0] }, .{ .from = states[1], .to = states[1] } }, .segments = &.{ .{ .from = segments[0], .to = segments[0] }, .{ .from = segments[1], .to = segments[1] } }, .selectors = &.{ .{ .from = selectors[0], .to = selectors[0] }, .{ .from = selectors[1], .to = selectors[1] } } }, context);
        errdefer map.deinit();
        const kinds = [_]projection.policy.Selector{ .{ .id = selectors[0], .stochastic = false }, .{ .id = selectors[1], .stochastic = false } };
        const rules = try projection.policy.RuntimeMigrationPolicyV1.init(a, .{ .from_build_id = 1, .to_build_id = 2, .map_hash = map.content_hash, .required_capabilities = 0 }, &map, context, .{ .source = &kinds, .target = &kinds }, null);
        return .{ .map = map, .rules = rules };
    }
    fn deinit(self: *Contracts) void {
        self.rules.deinit();
        self.map.deinit();
    }
};

test "explicit stream projection separates encoded resources from musical topology" {
    const old = Fixture.init();
    var fresh = old;
    fresh.codec_count = 2;
    fresh.encoded_count = 16;
    fresh.codecs[1].pre_skip = 120;
    fresh.codecs[1].end_trim = 400;
    fresh.codecs[1].encoder_hash = @splat(2);
    for (&fresh.sounds, 0..) |*sound, i| {
        sound.codec = 1;
        sound.import_report = 9;
        sound.quality_report = 10;
        sound.encoded_quality_report = 11;
        sound.blob_offset = i * 240;
        sound.blob_length = 240;
        sound.audio_hash = @splat(3);
        sound.normalized_hash = @splat(4);
        sound.chunks = .{ .first = @intCast(2 * i), .count = 2 };
        sound.seeks = .{ .first = @intCast(2 * i), .count = 2 };
        for (0..2) |part| {
            fresh.chunks[2 * i + part] = .{ .sound = @intCast(i), .byte_offset = part * 120, .byte_length = 120, .first_frame = part * 192000, .frame_count = 192000, .hash = @splat(5) };
            fresh.seeks[2 * i + part] = .{ .sound = @intCast(i), .logical_frame = part * 192000, .page_byte_offset = part * 120, .granule_position = part * 192000, .stream_serial = 77 };
        }
    }
    var contracts = try Contracts.init();
    defer contracts.deinit();
    const p = try a.create(projection.Projection);
    defer a.destroy(p);
    try t.expectError(error.UnsupportedCapability, p.init(a, old.tables(), fresh.tables(), 1, 2, &contracts.map, &contracts.rules));
    try t.expect(!p.prepared);
    try p.initStreaming(a, old.tables(), fresh.tables(), 1, 2, &contracts.map, &contracts.rules);
    try p.validateFor(old.tables(), fresh.tables(), 1, 2);
    try p.validateProfile(old.platforms[0], fresh.platforms[0]);
    try t.expectEqualDeep(selector.State.init(old.selectors[1]), try p.convertSelector(1, selector.State.init(old.selectors[1])));
}

fn legacyInteger(hash: *std.crypto.hash.sha2.Sha256, value: u64) void {
    var bytes: [8]u8 = undefined;
    std.mem.writeInt(u64, &bytes, value, .little);
    hash.update(&bytes);
}
// Independent copy of the pre-stream digest contract. Pointer values are local,
// so a fixed constant cannot express the byte-for-byte legacy seal invariant.
fn legacyDigest(p: *const projection.Projection) [32]u8 {
    var hash = std.crypto.hash.sha2.Sha256.init(.{});
    hash.update("BUGU-resident-migration-projection-v1");
    legacyInteger(&hash, p.from_build_id);
    legacyInteger(&hash, p.to_build_id);
    hash.update(&p.map_hash);
    hash.update(&p.policy_hash);
    inline for (std.meta.fields(s.Tables)) |field| {
        const old = @field(p.source, field.name);
        const fresh = @field(p.target, field.name);
        legacyInteger(&hash, @intFromPtr(old.ptr));
        legacyInteger(&hash, old.len);
        legacyInteger(&hash, @intFromPtr(fresh.ptr));
        legacyInteger(&hash, fresh.len);
    }
    inline for (.{ "states", "segments", "selectors" }) |field| for (@field(p, field)) |index| legacyInteger(&hash, index);
    for (0..projection.migration.max_entries_per_category) |i| {
        legacyInteger(&hash, @intFromBool(p.reset[i]));
        legacyInteger(&hash, @intFromBool(p.reset_epoch[i]));
    }
    return hash.finalResult();
}

test "projection mode is sealed without changing resident digest or accepting streams implicitly" {
    var old = Fixture.init();
    var fresh = old;
    var contracts = try Contracts.init();
    defer contracts.deinit();
    const p = try a.create(projection.Projection);
    defer a.destroy(p);
    try p.initStreaming(a, old.tables(), fresh.tables(), 1, 2, &contracts.map, &contracts.rules);
    p.mode = .resident;
    try t.expectError(error.InvalidMigrationProjection, p.validateFor(old.tables(), fresh.tables(), 1, 2));
    try t.expectError(error.InvalidMigrationProjection, p.convertSelector(0, selector.State.init(old.selectors[0])));
    old.resident();
    fresh.resident();
    try p.init(a, old.tables(), fresh.tables(), 1, 2, &contracts.map, &contracts.rules);
    try t.expectEqualSlices(u8, &legacyDigest(p), &p.consistency_digest);
    try p.validateFor(old.tables(), fresh.tables(), 1, 2);
    p.mode = .streaming;
    try t.expectError(error.InvalidMigrationProjection, p.validateFor(old.tables(), fresh.tables(), 1, 2));
    p.mode = .resident;
    // Even replacing the pointee storage tags without changing table bindings
    // cannot turn a previously prepared resident projection into stream mode.
    for (&old.sounds, &fresh.sounds) |*before, *after| {
        before.storage = .streaming;
        after.storage = .streaming;
    }
    try t.expectError(error.UnsupportedCapability, p.validateFor(old.tables(), fresh.tables(), 1, 2));
}

const Mutation = enum { gain, layer_order, source_origin, tempo, bar, loop, frames, inactive_segment, inactive_state, inactive_selector, pool_weight, unused_candidate, sound_id, channels, layout, mask, sample_rate, sound_frames, mixed_sound, mixed_segment, platform, codec_kind, codec_version, channel_mapping, import_policy, remap };
fn mutate(f: *Fixture, which: Mutation) void {
    switch (which) {
        .gain => f.layers[0].gain_db += 1,
        .layer_order => std.mem.swap(s.Layer, &f.layers[0], &f.layers[1]),
        .source_origin => f.layers[0].source_start = 1,
        .tempo => f.tempos[0].total_frames += 1,
        .bar => f.bars[1].frame += 1,
        .loop => f.segments[0].loop_start = 1,
        .frames => f.segments[0].frames += 1,
        .inactive_segment => f.segments[1].energy = 99,
        .inactive_state => f.states[1].cooldown_bars = 2,
        .inactive_selector => f.selectors[1].history_capacity = 2,
        .pool_weight => f.candidates[1].weight += 1,
        .unused_candidate => f.candidates[2].weight += 1,
        .sound_id => f.sounds[7].key.id += 99,
        .channels => f.sounds[0].channels = 2,
        .layout => f.sounds[0].layout = .stereo,
        .mask => f.sounds[0].channel_mask = 3,
        .sample_rate => f.sounds[0].sample_rate_hz = 44100,
        .sound_frames => f.sounds[0].frames += 1,
        .mixed_sound => f.sounds[7].storage = .resident,
        .mixed_segment => f.segments[1].storage = .resident,
        .platform => f.platforms[0].planner_minimum_window_frames += 1,
        .codec_kind => f.codecs[0].kind = .pcm_f32le,
        .codec_version => f.codecs[0].version += 1,
        .channel_mapping => f.codecs[0].channel_mapping[0] = 1,
        .import_policy => f.import_policies[0].src_version += 1,
        .remap => f.remaps[0].target_frame = 1,
    }
}

test "stream projection rejects changed PCM musical and unused semantic entities" {
    const old = Fixture.init();
    var contracts = try Contracts.init();
    defer contracts.deinit();
    const p = try a.create(projection.Projection);
    defer a.destroy(p);
    inline for (std.meta.tags(Mutation)) |which| {
        var fresh = old;
        mutate(&fresh, which);
        try t.expectError(error.UnsupportedCapability, p.initStreaming(a, old.tables(), fresh.tables(), 1, 2, &contracts.map, &contracts.rules));
        try t.expect(!p.prepared);
    }
    var mixed = old;
    mixed.sounds[7].storage = .resident;
    try t.expectError(error.UnsupportedCapability, p.initStreaming(a, mixed.tables(), mixed.tables(), 1, 2, &contracts.map, &contracts.rules));
    mixed = old;
    mixed.segments[1].storage = .resident;
    try t.expectError(error.UnsupportedCapability, p.initStreaming(a, mixed.tables(), mixed.tables(), 1, 2, &contracts.map, &contracts.rules));
}

fn replaceRecord(bytes: []u8, comptime table: s.Table, index: usize, value: s.Record(table)) void {
    const dir = s.header_bytes + @intFromEnum(table) * s.directory_entry_bytes;
    const offset: usize = @intCast(std.mem.readInt(u64, bytes[dir + 8 ..][0..8], .little));
    bank.encode(s.Record(table), value, bytes[offset + index * bank.wireSize(s.Record(table)) ..]);
    var hash = std.crypto.hash.sha2.Sha256.init(.{});
    hash.update(bytes[0..s.hash_offset]);
    hash.update(&s.zero_hash);
    hash.update(bytes[s.hash_offset + 32 ..]);
    @memcpy(bytes[s.hash_offset..][0..32], &hash.finalResult());
}

test "real encoded A B projection accepts media differences while MusicBank rejects corrupt resource metadata" {
    const f = @import("sme-stream-reload-fixture");
    const old_bytes = try f.build(.a);
    defer a.free(old_bytes);
    const fresh_bytes = try f.build(.b);
    defer a.free(fresh_bytes);
    var old = try bank.MusicBank.load(a, old_bytes);
    defer old.deinit();
    var fresh = try bank.MusicBank.load(a, fresh_bytes);
    defer fresh.deinit();
    var contracts = try f.Maps.init(old_bytes, fresh_bytes);
    defer contracts.deinit();
    const from = contracts.map.description.from_build_id;
    const to = contracts.map.description.to_build_id;
    const p = try a.create(projection.Projection);
    defer a.destroy(p);
    var changed_audio = false;
    var changed_normalized_audio = false;
    var changed_encoded_payload = false;
    var changed_encoded_coordinates = false;
    for (old.tables.sounds, fresh.tables.sounds) |before, after| {
        try t.expectEqual(s.Storage.streaming, before.storage);
        try t.expectEqual(s.Storage.streaming, after.storage);
        changed_audio = changed_audio or !std.mem.eql(u8, &before.audio_hash, &after.audio_hash);
        changed_normalized_audio = changed_normalized_audio or !std.mem.eql(u8, &before.normalized_hash, &after.normalized_hash);
        const before_payload = old.tables.blob[@intCast(before.blob_offset)..][0..@intCast(before.blob_length)];
        const after_payload = fresh.tables.blob[@intCast(after.blob_offset)..][0..@intCast(after.blob_length)];
        changed_encoded_payload = changed_encoded_payload or !std.mem.eql(u8, before_payload, after_payload);
        changed_encoded_coordinates = changed_encoded_coordinates or before.blob_offset != after.blob_offset or before.blob_length != after.blob_length or !std.meta.eql(before.chunks, after.chunks) or !std.meta.eql(before.seeks, after.seeks);
    }
    // The pinned encoder uses CBR, so genuine source/encoded audio changes need
    // not move blob offsets, lengths or chunk/seek ranges. Resource geometry
    // variation is isolated in the small typed-table test above; this fixture
    // must prove actual media changes without inventing a geometry difference.
    std.debug.print("projection media changes: encoded hash={any}, normalized hash={any}, payload={any}, encoded coordinates={any}\n", .{ changed_audio, changed_normalized_audio, changed_encoded_payload, changed_encoded_coordinates });
    try t.expect(changed_audio and changed_normalized_audio and changed_encoded_payload);
    try t.expectError(error.UnsupportedCapability, p.init(a, old.tables, fresh.tables, from, to, &contracts.map, &contracts.rules));
    try p.initStreaming(a, old.tables, fresh.tables, from, to, &contracts.map, &contracts.rules);
    try p.validateFor(old.tables, fresh.tables, from, to);

    // Deliberately adversarial compiled copies are rehashed so the loader must
    // enforce each resource invariant, rather than only detecting a bank hash.
    // None of these malformed banks is handed to the projection constructor.
    const corrupt = try a.dupe(u8, fresh_bytes);
    defer a.free(corrupt);
    var chunk = fresh.tables.chunks[0];
    chunk.byte_offset += 1;
    replaceRecord(corrupt, .chunks, 0, chunk);
    try t.expectError(error.InvalidReference, bank.MusicBank.load(a, corrupt));
    @memcpy(corrupt, fresh_bytes);
    chunk = fresh.tables.chunks[0];
    chunk.hash[0] ^= 1;
    replaceRecord(corrupt, .chunks, 0, chunk);
    try t.expectError(error.AudioReportMismatch, bank.MusicBank.load(a, corrupt));
    @memcpy(corrupt, fresh_bytes);
    var seek = fresh.tables.seeks[0];
    seek.logical_frame = 1;
    replaceRecord(corrupt, .seeks, 0, seek);
    try t.expectError(error.InvalidSeekIndex, bank.MusicBank.load(a, corrupt));
    @memcpy(corrupt, fresh_bytes);
    seek = fresh.tables.seeks[0];
    seek.page_byte_offset = fresh.tables.sounds[seek.sound].blob_length;
    replaceRecord(corrupt, .seeks, 0, seek);
    try t.expectError(error.InvalidSeekIndex, bank.MusicBank.load(a, corrupt));
    // The original immutable bytes and independently retained tables survive.
    try p.validateFor(old.tables, fresh.tables, from, to);
}

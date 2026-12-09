//! Real compiler/media bank admission plus typed-schema rejection witnesses.
//! Modified table views below are deliberately NOT runtime or PCM evidence.
const std = @import("std");
const admission = @import("sme-author-live-admission");
const fixture = @import("sme-author-live-bank-fixture");
const bank = @import("sme-bank");
const s = bank.schema;
const music = @import("bugu_audio").music;
const a = std.testing.allocator;
const t = std.testing;

test "live admission selects four distinct real Opus streams without admitting state changes" {
    const bytes = try fixture.build();
    defer a.free(bytes);
    var loaded = try bank.MusicBank.load(a, bytes);
    defer loaded.deinit();
    // This actual project has four states, sixteen distinct media assets,
    // hard-cut DIRECT routes and unreferenced zero-step fill labels.
    try t.expectEqual(@as(usize, 4), loaded.tables.states.len);
    try t.expectEqual(@as(usize, 16), loaded.tables.sounds.len);
    for (loaded.tables.states) |state| {
        const selected: music.MusicStateId = @enumFromInt(state.key.id);
        const result = try admission.validate(a, bytes, selected, admission.default_config);
        try t.expectEqual(selected, result.state);
        try t.expectEqual(@as(u64, 384000), result.loop_end);
        try t.expectEqual(@as(u64, 0), result.loop_start);
        try t.expectEqual(loaded.metadata.generation, result.generation);
        try t.expectEqualSlices(u8, &loaded.content_hash, &result.bank_hash);
        for (result.sounds, 0..) |sound, i| {
            try t.expect(sound != 0);
            for (result.sounds[0..i]) |prior| try t.expect(prior != sound);
        }
    }
    try t.expectError(error.LiveStateNotFound, admission.validateLoaded(&loaded, .invalid));
}

test "live admission rejects every runtime opt-in outside the stable author profile" {
    try admission.validateConfig(admission.default_config);
    var config = admission.default_config;
    config.kind = .offline;
    try t.expectError(error.UnsupportedLiveConfig, admission.validateConfig(config));
    config = admission.default_config;
    config.control_driver = .resident_split;
    try t.expectError(error.UnsupportedLiveConfig, admission.validateConfig(config));
    config = admission.default_config;
    config.quantum_frames = 128;
    try t.expectError(error.UnsupportedLiveConfig, admission.validateConfig(config));
    config = admission.default_config;
    config.preview_seek = .stream_same_segment_v1;
    try t.expectError(error.UnsupportedLiveConfig, admission.validateConfig(config));
    config = admission.default_config;
    config.boundary_stop = .next_bar;
    try t.expectError(error.UnsupportedLiveConfig, admission.validateConfig(config));
    config = admission.default_config;
    config.snapshot_profile = .stream_direct_v1;
    try t.expectError(error.UnsupportedLiveConfig, admission.validateConfig(config));
    config = admission.default_config;
    config.streamed_fill_mode = .rolling_high_watermark;
    try t.expectError(error.UnsupportedLiveConfig, admission.validateConfig(config));
    config = admission.default_config;
    config.streaming_reservation = .release_profile;
    try t.expectError(error.UnsupportedLiveConfig, admission.validateConfig(config));
    config = admission.default_config;
    config.sfx_generation_custody = .bounded_v1;
    try t.expectError(error.UnsupportedLiveConfig, admission.validateConfig(config));
    config = admission.default_config;
    config.policy_support = .duck_v1;
    try t.expectError(error.UnsupportedLiveConfig, admission.validateConfig(config));
    config = admission.default_config;
    config.layer_gain.parameter_sampling = .observed_control_v1;
    try t.expectError(error.UnsupportedLiveConfig, admission.validateConfig(config));
    config = admission.default_config;
    config.capacity.max_bank_bytes += 1;
    try t.expectError(error.UnsupportedCapacity, admission.validateConfig(config));
}

/// Copies only the table being varied; other tables retain actual loader output.
fn expectRecordRejected(comptime table: s.Table, comptime field: []const u8, value: @FieldType(s.Record(table), field), original: *const bank.MusicBank) !void {
    const name = @tagName(table);
    const records = try a.dupe(s.Record(table), @field(original.tables, name));
    defer a.free(records);
    try t.expect(records.len != 0);
    @field(records[0], field) = value;
    var changed = original.*;
    @field(changed.tables, name) = records;
    const state: music.MusicStateId = @enumFromInt(original.tables.states[original.tables.states.len - 1].key.id);
    try t.expectError(error.UnsupportedLiveBank, admission.validateLoaded(&changed, state));
}

test "live admission rejects actual table semantics including unselected state resources" {
    const bytes = try fixture.build();
    defer a.free(bytes);
    var loaded = try bank.MusicBank.load(a, bytes);
    defer loaded.deinit();
    const selected: music.MusicStateId = @enumFromInt(loaded.tables.states[3].key.id);
    _ = try admission.validateLoaded(&loaded, selected);
    try expectRecordRejected(.sounds, "storage", .resident, &loaded);
    try expectRecordRejected(.sounds, "channels", 8, &loaded);
    try expectRecordRejected(.sounds, "sample_rate_hz", 44100, &loaded);
    try expectRecordRejected(.layers, "gain_db", -6, &loaded);
    try expectRecordRejected(.layers, "gain_curve", 0, &loaded);
    try expectRecordRejected(.layers, "source_start", 1, &loaded);
    try expectRecordRejected(.layers, "required", 0, &loaded);
    try expectRecordRejected(.segments, "layers", .{ .first = 0, .count = 3 }, &loaded);
    try expectRecordRejected(.segments, "loop_start", 1, &loaded);
    try expectRecordRejected(.segments, "emergency", 1, &loaded);
    try expectRecordRejected(.segments, "fallback_segment", 0, &loaded);
    try expectRecordRejected(.selectors, "kind", .weighted_random, &loaded);
    try expectRecordRejected(.candidates, "condition", 0, &loaded);
    try expectRecordRejected(.states, "cooldown_bars", 1, &loaded);
    try expectRecordRejected(.buses, "gain_db", -3, &loaded);
    try expectRecordRejected(.transitions, "fill", 0, &loaded);
    try expectRecordRejected(.transitions, "fade_ticks", 960, &loaded);
    try expectRecordRejected(.transition_paths, "fill", 0, &loaded);
    try expectRecordRejected(.transition_paths, "handoff", .tail_overlap, &loaded);
    try expectRecordRejected(.fills, "steps", .{ .first = 0, .count = 1 }, &loaded);
    try expectRecordRejected(.tempo_spans, "curve", .linear_seconds, &loaded);
    try expectRecordRejected(.cues, "tail_frames", 1, &loaded);
    // Duplicate stem bindings are forbidden even when there are four layers.
    const layers = try a.dupe(s.Layer, loaded.tables.layers);
    defer a.free(layers);
    layers[1].sound = layers[0].sound;
    var changed = loaded;
    changed.tables.layers = layers;
    try t.expectError(error.UnsupportedLiveBank, admission.validateLoaded(&changed, selected));
    // Every forbidden table is checked, including optional/unreferenced data.
    inline for (.{ s.Table.parameters, .contexts, .stingers, .logic, .curves, .sidechains, .acoustic_profiles, .fill_steps, .instructions, .curve_points, .bus_sends, .graph_configs, .graph_nodes, .graph_edges, .graph_matrices, .graph_effects, .graph_presets, .graph_targets, .policy_configs, .stinger_policies, .acoustic_policy_profiles, .acoustic_policy_inputs, .automation_duck_presets }) |table| {
        var record = [_]s.Record(table){.{}};
        changed = loaded;
        @field(changed.tables, @tagName(table)) = &record;
        try t.expectError(error.UnsupportedLiveBank, admission.validateLoaded(&changed, selected));
    }
}

test "live admission uses normal bank integrity validation before any runtime admission" {
    try t.expectError(error.TruncatedBank, admission.validate(a, &.{}, .invalid, admission.default_config));
}

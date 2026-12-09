//! Immutable content admission for a new, explicitly selected V3 scene edge.
//! No offline session, normalized topology, fabricated source, or live policy.
const std = @import("std");
const bank = @import("sme-bank");
const s = bank.schema;
pub fn validateConfig(config: anytype) !void {
    if (config.kind != .authoring or config.control_driver != .integrated or config.quantum_frames != 256 or
        config.streaming_reservation != .release_profile or config.policy_support != .disabled or
        config.snapshot_profile != .resident_v1 or config.sfx_generation_custody != .untracked or
        config.streamed_fill_mode != .full_span or config.preview_seek != null or config.boundary_stop != null or
        config.layer_gain.bindings.len != 0 or config.crossfade.bindings.len < 1 or config.crossfade.bindings.len > 8)
        return error.UnsupportedCapability;
    for (config.crossfade.bindings) |binding| if (binding.curve != .linear) return error.UnsupportedCapability;
}
pub fn validateBank(value: anytype, config: anytype) !void {
    try validateConfig(config);
    if (value.loaded.bus_graph != null or value.policies != null or value.layer_owner != null or value.resident_optional_layers)
        return error.UnsupportedCapability;
    const t = value.loaded.tables;
    const n = t.states.len;
    const edges = t.transitions.len;
    if (n < 2 or n > 8 or edges < 1 or edges > 8 or value.sources.len != 16 or t.sounds.len != 16 or
        t.segments.len != n or t.selectors.len != n or t.candidates.len != n or t.cues.len != n * 2 or
        t.transition_paths.len != edges or config.crossfade.bindings.len != edges or
        t.layers.len < n or t.layers.len > 16 or t.themes.len != 1 or t.buses.len != 1 or
        t.platforms.len != 1 or t.tempos.len != 1 or t.tempo_spans.len != 1 or t.fills.len != 1) return error.UnsupportedCapability;
    inline for (std.meta.fields(s.Tables)) |field| {
        const table: s.Table = @field(s.Table, field.name);
        switch (table) {
            .strings, .string_data, .sounds, .states, .themes, .segments, .selectors, .candidates, .layers, .transitions, .transition_paths, .tempos, .tempo_spans, .beats, .bars, .anchors, .beat_groups, .tempo_meters, .tempo_queries, .tempo_tick_frames, .cues, .fills, .buses, .platforms, .codecs, .chunks, .seeks, .import_policies, .import_reports, .quality_reports, .remaps, .blob => {},
            else => if (@field(t, field.name).len != 0) return error.UnsupportedCapability,
        }
    }
    const initial = value.loaded.metadata.initial_state;
    const capabilities = s.bit(.core) | s.bit(.tempo) | s.bit(.selection) | s.bit(.transitions) | s.bit(.bus) | s.bit(.streaming);
    if (initial >= n or value.loaded.metadata.profile != 0 or value.loaded.metadata.required_capabilities != capabilities or
        value.loaded.metadata.optional_capabilities != 0) return error.UnsupportedCapability;
    if (!std.meta.eql(t.buses[0], s.Bus{ .key = t.buses[0].key, .layout = .mono, .channel_mask = 4 })) return error.UnsupportedCapability;
    const tempo = t.tempos[0];
    if (tempo.ppq != 960 or tempo.spans.first != 0 or tempo.spans.count != 1 or tempo.pickup_ticks != 0 or
        tempo.total_ticks != 15360 or tempo.total_frames != 384000 or tempo.loop_present != 1 or
        tempo.loop_start_tick != 0 or tempo.loop_end_tick != 15360 or
        !std.meta.eql(t.tempo_spans[0], s.TempoSpan{ .end_tick = 15360, .end_frame = 384000, .groups = .{ .first = 0, .count = 4 } })) return error.UnsupportedCapability;
    if (t.tempo_meters.len != 1 or t.beat_groups.len != 4 or !std.mem.eql(u8, t.beat_groups, &.{ 1, 1, 1, 1 }) or
        !std.meta.eql(t.tempo_meters[0], s.TempoMeter{ .groups = .{ .first = 0, .count = 4 } })) return error.UnsupportedCapability;
    // Do not merely trust the BPM label: the clock's actual query must be
    // the same 25 frames/tick throughout this fixed 120 BPM / 960 PPQ loop.
    if (tempo.queries.first != 0 or tempo.queries.count != 1 or t.tempo_queries.len != 1 or
        t.tempo_tick_frames.len != 0 or t.anchors.len != 0 or tempo.anchors.count != 0 or
        !std.meta.eql(t.tempo_queries[0], s.TempoQuery{ .end_tick = 15360, .step_numerator = 25 })) return error.UnsupportedCapability;
    for (t.sounds) |sound| if (sound.storage != .streaming or sound.frames != 384000 or sound.sample_rate_hz != 48000 or
        sound.layout != .mono or sound.channels != 1 or sound.channel_mask != 4 or
        t.codecs[sound.codec].kind != .ogg_opus or sound.chunks.count == 0 or sound.seeks.count == 0) return error.UnsupportedCapability;
    var state_segments: [8]u32 = undefined;
    var state_entries: [8]u32 = undefined;
    var state_exits: [8]u32 = undefined;
    var owned_selectors: [8]bool = @splat(false);
    var candidates: [8]bool = @splat(false);
    var segments: [8]bool = @splat(false);
    var layers: [16]bool = @splat(false);
    var sounds: [16]bool = @splat(false);
    var cues: [16]bool = @splat(false);
    for (t.states, 0..) |state, index| {
        if (state.key.id == 0 or state.selector >= n or owned_selectors[state.selector] or
            !std.meta.eql(state, s.State{ .key = state.key, .selector = state.selector })) return error.UnsupportedCapability;
        for (t.states[0..index]) |prior| if (prior.key.id == state.key.id) return error.UnsupportedCapability;
        owned_selectors[state.selector] = true;
        const selector = t.selectors[state.selector];
        const ci = selector.candidates.first;
        if (selector.candidates.count != 1 or ci >= n or candidates[ci] or
            !std.meta.eql(selector, s.Selector{ .key = selector.key, .candidates = selector.candidates })) return error.UnsupportedCapability;
        candidates[ci] = true;
        const candidate = t.candidates[ci];
        const si = candidate.segment;
        if (si >= n or segments[si] or !std.meta.eql(candidate, s.Candidate{ .segment = si, .authored_order = candidate.authored_order })) return error.UnsupportedCapability;
        segments[si] = true;
        state_segments[index] = si;
        const segment = t.segments[si];
        if (segment.layers.count < 1 or segment.layers.count > 4 or segment.layers.first > t.layers.len or
            segment.layers.count > t.layers.len - segment.layers.first or segment.cues.count != 2 or
            segment.cues.first > t.cues.len or segment.cues.count > t.cues.len - segment.cues.first or
            !std.meta.eql(segment, s.Segment{ .key = segment.key, .layers = segment.layers, .cues = segment.cues, .frames = 384000, .loop_end = 384000, .storage = .streaming, .decoded_bytes = @as(u64, segment.layers.count) * 384000 * @sizeOf(f32) })) return error.UnsupportedCapability;
        for (segment.layers.first..segment.layers.first + segment.layers.count) |li| {
            const layer = t.layers[li];
            if (layers[li] or layer.sound >= 16 or sounds[layer.sound] or !std.math.isFinite(layer.gain_db) or
                layer.gain_db < -60 or layer.gain_db > 0 or @floor(layer.gain_db) != layer.gain_db or
                !std.meta.eql(layer, s.Layer{ .key = layer.key, .segment = si, .sound = layer.sound, .gain_db = layer.gain_db })) return error.UnsupportedCapability;
            layers[li] = true;
            sounds[layer.sound] = true;
        }
        var entry: ?u32 = null;
        var exit: ?u32 = null;
        for (segment.cues.first..segment.cues.first + segment.cues.count) |qi| {
            if (cues[qi]) return error.UnsupportedCapability;
            cues[qi] = true;
            const cue = t.cues[qi];
            switch (cue.kind) {
                .entry => {
                    if (entry != null or !std.meta.eql(cue, s.Cue{ .key = cue.key, .segment = si, .kind = .entry })) return error.UnsupportedCapability;
                    entry = @intCast(qi);
                },
                .exit => {
                    if (exit != null or !std.meta.eql(cue, s.Cue{ .key = cue.key, .segment = si, .kind = .exit, .tick = 3840, .frame = 96000, .tail_frames = 6000 })) return error.UnsupportedCapability;
                    exit = @intCast(qi);
                },
                else => return error.UnsupportedCapability,
            }
        }
        state_entries[index] = entry orelse return error.UnsupportedCapability;
        state_exits[index] = exit orelse return error.UnsupportedCapability;
    }
    for (layers[0..t.layers.len]) |owned| if (!owned) return error.UnsupportedCapability;
    if (t.themes[0].initial_segment != state_segments[initial]) return error.UnsupportedCapability;
    const sentinel = t.fills[0];
    if (sentinel.key.id != (s.music.hashName("unused-zero-step") catch unreachable) or sentinel.steps.first != 0 or
        sentinel.steps.count != 0 or sentinel.target_entry != state_entries[initial]) return error.UnsupportedCapability;
    var real_exit = false;
    for (state_exits[0..n]) |exit| if (exit == sentinel.source_exit) {
        real_exit = true;
    };
    if (!real_exit) return error.UnsupportedCapability;
    try config.crossfade.validateTables(t);
    var paths: [8]bool = @splat(false);
    var reachable: [8]bool = @splat(false);
    reachable[initial] = true;
    for (t.transitions, 0..) |rule, index| {
        if (rule.key.id == 0 or rule.from >= n or rule.to >= n or rule.from == rule.to or
            rule.paths.count != 1 or rule.paths.first >= edges or paths[rule.paths.first] or
            config.crossfade.curveFor(rule.key.id) != .linear) return error.UnsupportedCapability;
        for (t.transitions[0..index]) |prior| if (prior.key.id == rule.key.id or
            (prior.from == rule.from and prior.to == rule.to)) return error.UnsupportedCapability;
        if (!std.meta.eql(rule, s.Transition{ .key = rule.key, .from = rule.from, .to = rule.to, .selector = t.states[rule.to].selector, .source_exit = state_exits[rule.from], .target_entry = state_entries[rule.to], .sync = .authored_exit_cue, .fade_ticks = 240, .authored_order = rule.authored_order, .compatibility = 24, .overlap_frames = 6000, .paths = rule.paths })) return error.UnsupportedCapability;
        paths[rule.paths.first] = true;
        const path = t.transition_paths[rule.paths.first];
        if (!std.meta.eql(path, s.TransitionPath{ .key = path.key, .transition = @intCast(index), .source_exit = state_exits[rule.from], .target_entry = state_entries[rule.to] })) return error.UnsupportedCapability;
        const layout = try bank.transition_validation.boundedDirectTailLayout(t, path, t.platforms[value.loaded.metadata.profile]);
        if (layout.crosses_loop or layout.fade_frames != 6000) return error.UnsupportedCapability;
    }
    // Bounded transitive closure is independent of transition table order.
    for (0..n) |_| for (t.transitions) |rule| {
        if (reachable[rule.from]) reachable[rule.to] = true;
    };
    for (reachable[0..n]) |seen| if (!seen) return error.UnsupportedCapability;
}

pub const Selected = struct { source_state: u64, target_state: u64 };
pub fn selectedEdge(value: anytype, transition_id: u64) !Selected {
    return selectedEdgeProfile(value, transition_id, false);
}
pub fn selectedEdgeProfile(value: anytype, transition_id: u64, variable_tracks: bool) !Selected {
    const tables = value.loaded.tables;
    const initial = value.loaded.metadata.initial_state;
    for (tables.transitions) |rule| if (rule.key.id == transition_id) {
        if (rule.from != initial) return error.UnsupportedCapability;
        for ([_]u32{ rule.from, rule.to }) |state| {
            const selector = tables.selectors[tables.states[state].selector];
            const segment = tables.segments[tables.candidates[selector.candidates.first].segment];
            // Old entry stays four-track; only the explicit new profile permits
            // a smaller original endpoint. Never manufacture tracks.
            if (segment.layers.count < 1 or segment.layers.count > 4 or (!variable_tracks and segment.layers.count != 4)) return error.UnsupportedCapability;
        }
        return .{ .source_state = tables.states[rule.from].key.id, .target_state = tables.states[rule.to].key.id };
    };
    return error.UnsupportedCapability;
}

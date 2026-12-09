//! Explicit source-stage V3 profile. This never selects a policy from source,
//! imports media, runs compiler passes, or claims bank/runtime qualification.
//! Call only after the ordinary project parser. The returned value owns every
//! byte; indices refer to that exact immutable SourceAST, never stable identity.
const std = @import("std");
const audio = @import("bugu_audio");
const compiler = @import("sme-compiler");
pub const graph_core = @import("sme-scene-graph-v3");
const s = compiler.schema;
pub const constant_tempo = @import("sme-scene-constant-tempo-v1");
pub const Error = graph_core.Error || error{InvalidGraphSourceV3};
pub const Diagnostic = struct {
    table: ?s.Table = null,
    index: ?usize = null,
    field: []const u8 = "",
    code: []const u8 = "",
    graph: graph_core.Diagnostic = .{},
};
pub const AuthorId = struct {
    bytes: [32]u8 = @splat(0),
    len: u8 = 0,
    pub fn slice(self: *const AuthorId) []const u8 {
        return self.bytes[0..self.len];
    }
};
pub const StateMapping = struct {
    state_id: u64 = 0,
    segment_id: u64 = 0,
    author_id: AuthorId = .{},
    state_index: u32 = 0,
    selector_index: u32 = 0,
    candidate_index: u32 = 0,
    segment_index: u32 = 0,
    entry_cue_index: u32 = 0,
    exit_cue_index: u32 = 0,
    tempo_index: u32 = 0,
    layer_range: s.Range = .{},
    entry_frame: u64 = 0,
    exit_frame: u64 = 96000,
    loop_start: u64 = 0,
    loop_end: u64 = 384000,
};
pub fn cueTimings(projection: *const Projection, output: *[8]graph_core.cue_timing.State) []const graph_core.cue_timing.State {
    for (projection.states[0..projection.state_count], 0..) |state, i| output[i] = .{ .state_id = state.state_id, .exit_tick = if (projection.fixed_meter_6_8) 2880 else if (projection.constant_bpm != null) 3840 else state.exit_frame / 25 };
    return output[0..projection.state_count];
}
pub const EdgeMapping = struct {
    id: u64 = 0,
    from: u64 = 0,
    to: u64 = 0,
    transition_index: u32 = 0,
    path_index: u32 = 0,
    source_exit_index: u32 = 0,
    target_entry_index: u32 = 0,
};
pub const Projection = struct {
    constant_bpm: ?u32 = null,
    fixed_meter_6_8: bool = false,
    graph: graph_core.Graph,
    state_count: usize,
    states: [graph_core.max_states]StateMapping = @splat(.{}),
    edge_count: usize,
    edges: [graph_core.max_edges]EdgeMapping = @splat(.{}),
    platform_id: u64,
    platform_hash: [32]u8,
};
fn bad(d: ?*Diagnostic, table: ?s.Table, index: ?usize, field: []const u8, code: []const u8) Error {
    if (d) |out| out.* = .{ .table = table, .index = index, .field = field, .code = code };
    return error.InvalidGraphSourceV3;
}
fn rangeOk(range: s.Range, count: usize) bool {
    return range.first <= count and range.count <= count - range.first;
}
fn name(ast: *const compiler.SourceAST, key: s.Named, table: s.Table, index: usize, d: ?*Diagnostic) Error![]const u8 {
    const t = ast.tables;
    if (key.id == 0 or key.name >= t.strings.len) return bad(d, table, index, "key", "invalid_identity");
    const range = t.strings[key.name].bytes;
    if (!rangeOk(range, t.string_data.len)) return bad(d, table, index, "key.name", "invalid_string_range");
    const value = t.string_data[range.first..][0..range.count];
    if ((s.music.hashName(value) catch return bad(d, table, index, "key", "invalid_identity")) != key.id) return bad(d, table, index, "key", "identity_mismatch");
    var found = false;
    for (ast.authors) |author| if (author.table == table and author.index == index) {
        if (found or !std.mem.eql(u8, author.id, value)) return bad(d, table, index, "id", "author_identity_mismatch");
        found = true;
    };
    if (!found) return bad(d, table, index, "id", "missing_author_identity");
    return value;
}
fn stateName(ast: *const compiler.SourceAST, key: s.Named, index: usize, d: ?*Diagnostic) Error!AuthorId {
    const value = try name(ast, key, .states, index, d);
    if (value.len == 0 or value.len > 32 or !std.ascii.isAlphabetic(value[0])) return bad(d, .states, index, "id", "bounded_ascii_identifier_required");
    for (value) |c| if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '_') return bad(d, .states, index, "id", "bounded_ascii_identifier_required");
    var result: AuthorId = .{ .len = @intCast(value.len) };
    @memcpy(result.bytes[0..value.len], value);
    return result;
}
fn pathValid(path: []const u8) bool {
    if (path.len == 0 or path.len > 1024 or path[0] == '/' or !std.unicode.utf8ValidateSlice(path)) return false;
    for (path) |c| if (c < 32 or c == 127 or c == '\\' or c == ':') return false;
    var parts = std.mem.splitScalar(u8, path, '/');
    while (parts.next()) |part| if (part.len == 0 or std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..")) return false;
    return true;
}
/// The only accepted nonempty tables are source declarations used below. In
/// particular fabricated producer tables and unknown reference-bearing tables
/// cannot hide semantics that this projection would silently drop.
fn tableShape(ast: *const compiler.SourceAST, fixed_meter: bool, d: ?*Diagnostic) Error!void {
    const t = ast.tables;
    const n = t.states.len;
    const e = t.transitions.len;
    if (n < 2 or n > 8) return bad(d, .states, null, "count", "two_to_eight_states_required");
    if (e < 1 or e > 8) return bad(d, .transitions, null, "count", "one_to_eight_edges_required");
    if (t.segments.len != n or t.selectors.len != n or t.candidates.len != n or t.cues.len != 2 * n or t.transition_paths.len != e or
        t.sounds.len != 16 or t.layers.len < n or t.layers.len > 16 or t.themes.len != 1 or t.buses.len != 1 or
        t.platforms.len != 1 or t.tempos.len != 1 or t.tempo_spans.len != 1 or t.fills.len != 1)
        return bad(d, null, null, "tables", "bounded_source_shape_required");
    inline for (std.meta.fields(s.Tables)) |field| {
        const table: s.Table = @field(s.Table, field.name);
        switch (table) {
            .strings, .string_data, .sounds, .states, .themes, .segments, .selectors, .layers, .transitions, .tempos, .tempo_spans, .cues, .fills, .buses, .platforms, .candidates, .transition_paths => {},
            .beat_groups => if (!fixed_meter and @field(t, field.name).len != 0) return bad(d, table, null, "count", "unsupported_table"),
            else => if (@field(t, field.name).len != 0) return bad(d, table, null, "count", "unsupported_table"),
        }
        const T = s.Record(table);
        if (comptime @typeInfo(T) == .@"struct") {
            if (comptime @hasField(T, "key")) {
                for (@field(t, field.name), 0..) |record, i| {
                    _ = try name(ast, record.key, table, i, d);
                    for (@field(t, field.name)[0..i]) |prior| if (prior.key.id == record.key.id) return bad(d, table, i, "key.id", "duplicate_identity");
                }
            }
        }
    }
    const capabilities = s.bit(.core) | s.bit(.tempo) | s.bit(.selection) | s.bit(.transitions) | s.bit(.bus) | s.bit(.streaming);
    if (ast.metadata.generation == 0 or ast.metadata.required_capabilities != capabilities or ast.metadata.optional_capabilities != 0 or ast.music_policy != null)
        return bad(d, null, null, "metadata", "unsupported_capabilities_or_policy");
    if (ast.metadata.initial_state >= n or ast.metadata.profile != 0) return bad(d, null, null, "metadata", "invalid_reference");
}
fn fixedProfile(ast: *const compiler.SourceAST, bpm: u32, fixed_meter: bool, d: ?*Diagnostic) Error!void {
    const timing = if (fixed_meter) constant_tempo.fixedMeterTiming() else constant_tempo.facts(bpm) catch return bad(d, .tempos, 0, "bpm", "unsupported_constant_tempo");
    const t = ast.tables;
    const platform = t.platforms[0];
    if (!std.mem.eql(u8, &platform.profile_hash, &audio.runtime.virtual_voice.platformHash(platform))) return bad(d, .platforms, 0, "profile_hash", "invalid_platform_hash");
    const expected_platform: s.Platform = .{ .key = platform.key, .profile_hash = platform.profile_hash, .resident_limit_bytes = 16777216, .max_bank_bytes = 16777216, .max_blob_bytes = 8388608, .max_chunk_bytes = 262144, .max_table_records = 4096 };
    if (!std.meta.eql(expected_platform, platform)) return bad(d, .platforms, 0, "profile", "unsupported_platform_budget");
    const bus = t.buses[0];
    if (!std.meta.eql(bus, s.Bus{ .key = bus.key, .layout = .mono, .channel_mask = 4 })) return bad(d, .buses, 0, "profile", "single_unity_mono_bus_required");
    const tempo = t.tempos[0];
    if (!std.meta.eql(tempo, s.Tempo{ .key = tempo.key, .spans = .{ .first = 0, .count = 1 }, .loop_present = 1, .loop_start_tick = 0, .loop_end_tick = timing.loop_ticks })) return bad(d, .tempos, 0, "profile", "fixed_120_bpm_source_tempo_required");
    if (!std.meta.eql(t.tempo_spans[0], s.TempoSpan{ .end_tick = timing.loop_ticks, .start_milli_bpm = bpm * 1000, .end_milli_bpm = bpm * 1000, .numerator = @intCast(timing.meter_numerator), .denominator = @intCast(timing.meter_denominator), .groups = .{ .first = 0, .count = if (fixed_meter) 2 else 0 } })) return bad(d, .tempo_spans, 0, "profile", "fixed_120_bpm_source_span_required");
    if (fixed_meter and !std.mem.eql(u8, t.beat_groups, &.{3,3})) return bad(d, .beat_groups, null, "groups", "fixed_meter_grouping_required");
    if (ast.sound_sources.len != 16) return bad(d, .sounds, null, "source", "sixteen_sources_required");
    var source_seen: [16]bool = @splat(false);
    for (ast.sound_sources, 0..) |source, i| {
        if (source.sound >= 16 or source_seen[source.sound]) return bad(d, .sounds, i, "source", "duplicate_or_invalid_source_reference");
        source_seen[source.sound] = true;
        if (!pathValid(source.path)) return bad(d, .sounds, source.sound, "source", "unsafe_source_path");
        for (ast.sound_sources[0..i]) |prior| if (std.mem.eql(u8, prior.path, source.path)) return bad(d, .sounds, source.sound, "source", "duplicate_source_path");
        const sound = t.sounds[source.sound];
        // frames/storage are producer-owned. Source declarations may explicitly
        // repeat the fixed frame count/storage, but no producer reports or bytes.
        if ((sound.frames != 0 and sound.frames != timing.loop_frames) or !std.meta.eql(sound, s.Sound{ .key = sound.key, .frames = sound.frames, .storage = sound.storage }))
            return bad(d, .sounds, source.sound, "profile", "fixed_mono_48000_source_required");
        if (source.import) |declaration| {
            if (declaration.version != 1 or declaration.source_rate_hz != 48000 or declaration.source_layout != .mono or declaration.source_channel_mask != 4 or declaration.markers.len != 0)
                return bad(d, .sounds, source.sound, "source_import", "unsupported_source_import");
            if (declaration.loop) |loop| if (loop.start != 0 or loop.end != timing.loop_frames or loop.play_count != 0) return bad(d, .sounds, source.sound, "source_import.loop", "fixed_loop_required");
        }
    }
}
/// Explicit entry point, independent of legacy author specs. No spec/policy is
/// inferred here. This validates static source constraints, not media bytes,
/// import/quality measurements, compiled identity, or real runtime admission.
pub fn profileV3(ast: *const compiler.SourceAST, d: ?*Diagnostic) Error!Projection {
    return profileWithCueTiming(ast, false, d);
}
/// Caller must first validate the explicit opt-in policy. Fixed entry remains strict.
pub fn profileWithCueTiming(ast: *const compiler.SourceAST, timed: bool, d: ?*Diagnostic) Error!Projection {
    return profileTiming(ast, timed, null, false, d);
}
pub fn profileSupported(ast: *const compiler.SourceAST, policy: anytype, d: ?*Diagnostic) Error!Projection {
    return profileTiming(ast, policy.cue_exit_timing, policy.constant_bpm, policy.fixed_meter_6_8, d);
}
fn profileTiming(ast: *const compiler.SourceAST, timed: bool, constant_bpm: ?u32, fixed_meter: bool, d: ?*Diagnostic) Error!Projection {
    if ((timed and (constant_bpm != null or fixed_meter)) or (fixed_meter and constant_bpm != null)) return bad(d, .tempos, 0, "profile", "incompatible_timing_modes");
    const timing = if (fixed_meter) constant_tempo.fixedMeterTiming() else constant_tempo.facts(constant_bpm orelse 120) catch return bad(d, .tempos, 0, "bpm", "unsupported_constant_tempo");
    if (d) |out| out.* = .{};
    try tableShape(ast, fixed_meter, d);
    try fixedProfile(ast, timing.bpm, fixed_meter, d);
    const t = ast.tables;
    var nodes: [8]graph_core.State = @splat(.{});
    var edges: [8]graph_core.DirectEdge = @splat(.{});
    var mappings: [8]StateMapping = @splat(.{});
    var edge_mappings: [8]EdgeMapping = @splat(.{});
    var selectors: [8]bool = @splat(false);
    var candidates: [8]bool = @splat(false);
    var segments: [8]bool = @splat(false);
    var layers: [16]bool = @splat(false);
    var sounds: [16]bool = @splat(false);
    var cues: [16]bool = @splat(false);
    for (t.states, 0..) |state, i| {
        if (state.selector >= t.selectors.len or selectors[state.selector]) return bad(d, .states, i, "selector", "exclusive_selector_required");
        selectors[state.selector] = true;
        if (!std.meta.eql(state, s.State{ .key = state.key, .selector = state.selector })) return bad(d, .states, i, "profile", "unsupported_state_semantics");
        const selector = t.selectors[state.selector];
        if (selector.candidates.count != 1 or !rangeOk(selector.candidates, t.candidates.len) or
            !std.meta.eql(selector, s.Selector{ .key = selector.key, .candidates = selector.candidates })) return bad(d, .selectors, state.selector, "profile", "fixed_single_candidate_required");
        const ci = selector.candidates.first;
        if (candidates[ci]) return bad(d, .candidates, ci, "owner", "exclusive_candidate_required");
        candidates[ci] = true;
        const candidate = t.candidates[ci];
        if (candidate.segment >= t.segments.len or !std.meta.eql(candidate, s.Candidate{ .segment = candidate.segment, .authored_order = candidate.authored_order })) return bad(d, .candidates, ci, "profile", "unconditional_unweighted_segment_required");
        const si = candidate.segment;
        if (segments[si]) return bad(d, .segments, si, "owner", "exclusive_segment_required");
        segments[si] = true;
        const segment = t.segments[si];
        if (segment.layers.count < 1 or segment.layers.count > 4 or !rangeOk(segment.layers, t.layers.len)) return bad(d, .segments, si, "layers", "invalid_layer_range");
        if (segment.cues.count != 2 or !rangeOk(segment.cues, t.cues.len)) return bad(d, .segments, si, "cues", "entry_exit_cue_range_required");
        if (!std.meta.eql(segment, s.Segment{ .key = segment.key, .layers = segment.layers, .cues = segment.cues, .frames = segment.frames, .storage = .streaming, .loop_end = timing.loop_frames }) or
            (segment.frames != 0 and segment.frames != timing.loop_frames)) return bad(d, .segments, si, "profile", "fixed_streaming_segment_required");
        for (segment.layers.first..segment.layers.first + segment.layers.count) |li| {
            if (layers[li]) return bad(d, .layers, li, "owner", "overlapping_layer_ranges");
            layers[li] = true;
            const layer = t.layers[li];
            if (layer.segment != si or layer.sound >= 16) return bad(d, .layers, li, "references", "invalid_layer_relation");
            if (sounds[layer.sound]) return bad(d, .layers, li, "sound", "duplicate_active_sound");
            sounds[layer.sound] = true;
            if (!std.math.isFinite(layer.gain_db) or layer.gain_db < -60 or layer.gain_db > 0 or @floor(layer.gain_db) != layer.gain_db or
                !std.meta.eql(layer, s.Layer{ .key = layer.key, .segment = si, .sound = layer.sound, .gain_db = layer.gain_db })) return bad(d, .layers, li, "profile", "bounded_static_required_layer_required");
        }
        var entry: ?u32 = null;
        var exit: ?u32 = null;
        for (segment.cues.first..segment.cues.first + segment.cues.count) |qi| {
            if (cues[qi]) return bad(d, .cues, qi, "owner", "overlapping_cue_ranges");
            cues[qi] = true;
            const cue = t.cues[qi];
            if (cue.segment != si) return bad(d, .cues, qi, "segment", "cue_backreference_mismatch");
            switch (cue.kind) {
                .entry => {
                    if (entry != null or !std.meta.eql(cue, s.Cue{ .key = cue.key, .segment = si, .kind = .entry })) return bad(d, .cues, qi, "entry", "fixed_entry_zero_required");
                    entry = @intCast(qi);
                },
                .exit => {
                    // Source frame is intentionally zero. The real tempo pass
                    // derives 3840 * 48000 * 60 / (120 * 960) = 96000 frames.
                    if (timed) {
                        _ = graph_core.cue_timing.exitFrame(cue.tick) catch return bad(d, .cues, qi, "tick", "bounded_exit_tick_required");
                    }
                    if (exit != null or !std.meta.eql(cue, s.Cue{ .key = cue.key, .segment = si, .kind = .exit, .tick = if (timed) cue.tick else timing.bar_ticks, .tail_frames = 6000 })) return bad(d, .cues, qi, "exit", "fixed_authored_exit_required");
                    exit = @intCast(qi);
                },
                else => return bad(d, .cues, qi, "kind", "entry_or_exit_required"),
            }
        }
        if (entry == null or exit == null) return bad(d, .segments, si, "cues", "entry_and_exit_required");
        nodes[i] = .{ .id = state.key.id, .segment_id = segment.key.id, .track_count = segment.layers.count };
        mappings[i] = .{ .state_id = state.key.id, .segment_id = segment.key.id, .author_id = try stateName(ast, state.key, i, d), .state_index = @intCast(i), .selector_index = state.selector, .candidate_index = ci, .segment_index = si, .entry_cue_index = entry.?, .exit_cue_index = exit.?, .exit_frame = if (timed) t.cues[exit.?].tick * 25 else timing.bar_frames, .loop_end = timing.loop_frames, .tempo_index = segment.tempo, .layer_range = segment.layers };
    }
    for (layers[0..t.layers.len], 0..) |owned, i| if (!owned) return bad(d, .layers, i, "owner", "unowned_layer");
    if (t.themes[0].initial_segment != mappings[ast.metadata.initial_state].segment_index) return bad(d, .themes, 0, "initial_segment", "initial_state_segment_mismatch");
    var paths: [8]bool = @splat(false);
    for (t.transitions, 0..) |rule, i| {
        if (rule.from >= t.states.len or rule.to >= t.states.len) return bad(d, .transitions, i, "endpoints", "invalid_reference");
        if (rule.paths.count != 1 or !rangeOk(rule.paths, t.transition_paths.len)) return bad(d, .transitions, i, "paths", "single_path_required");
        const source = mappings[rule.from];
        const target = mappings[rule.to];
        const expected: s.Transition = .{ .key = rule.key, .from = rule.from, .to = rule.to, .selector = target.selector_index, .source_exit = source.exit_cue_index, .target_entry = target.entry_cue_index, .sync = .authored_exit_cue, .fade_ticks = timing.fade_ticks, .authored_order = rule.authored_order, .compatibility = 24, .overlap_frames = 6000, .paths = rule.paths };
        if (!std.meta.eql(rule, expected)) return bad(d, .transitions, i, "profile", "fixed_direct_transition_required");
        const pi = rule.paths.first;
        if (paths[pi]) return bad(d, .transition_paths, pi, "owner", "exclusive_path_required");
        paths[pi] = true;
        const path = t.transition_paths[pi];
        if (!std.meta.eql(path, s.TransitionPath{ .key = path.key, .transition = @intCast(i), .source_exit = source.exit_cue_index, .target_entry = target.entry_cue_index })) return bad(d, .transition_paths, pi, "profile", "continuous_direct_path_required");
        edges[i] = .{ .id = rule.key.id, .from = source.state_id, .to = target.state_id };
        edge_mappings[i] = .{ .id = rule.key.id, .from = source.state_id, .to = target.state_id, .transition_index = @intCast(i), .path_index = pi, .source_exit_index = source.exit_cue_index, .target_entry_index = target.entry_cue_index };
    }
    // The sole legacy fill sentinel is inert, but its references are still real:
    // any current state's exit -> explicit initial state's entry, never dangling.
    for (t.fills, 0..) |fill, i| {
        if (!std.mem.eql(u8, try name(ast, fill.key, .fills, i, d), "unused-zero-step") or fill.steps.first != 0 or fill.steps.count != 0 or fill.source_exit >= t.cues.len or fill.target_entry != mappings[ast.metadata.initial_state].entry_cue_index)
            return bad(d, .fills, i, "profile", "unused_zero_step_sentinel_only");
        if (t.cues[fill.source_exit].kind != .exit) return bad(d, .fills, i, "source_exit", "sentinel_exit_required");
    }
    var graph_diag: graph_core.Diagnostic = .{};
    const graph = graph_core.Graph.init(.{ .initial_state_id = t.states[ast.metadata.initial_state].key.id, .states = nodes[0..t.states.len], .edges = edges[0..t.transitions.len] }, &graph_diag) catch |err| {
        if (d) |out| out.* = .{ .code = "invalid_graph", .graph = graph_diag };
        return err;
    };
    return .{ .constant_bpm = constant_bpm, .fixed_meter_6_8 = fixed_meter, .graph = graph, .state_count = t.states.len, .states = mappings, .edge_count = t.transitions.len, .edges = edge_mappings, .platform_id = t.platforms[0].key.id, .platform_hash = t.platforms[0].profile_hash };
}

//! Explicit V3 compiled-bundle integrity. Legacy schemas never enter this module.
//! Bank graph and media identities are rederived from the actual compiled bytes;
//! preview provenance is only a script/source binding, never media or history.
const std = @import("std");
const audio = @import("bugu_audio");
pub const core = @import("sme-scene-graph-v3");
pub const wire = @import("sme-scene-graph-artifact-v3");
pub const schema = "bugu.sme.scene-bundle/v3";
pub const profile = "bounded_directed_scene_v3";
pub const constant_profile = wire.constant_tempo.bundle_profile;
pub const fixed_meter_profile = "bounded_directed_fixed_meter_v1";
pub const cue_profile = "bounded_directed_cue_exit_v1";
pub const bank_filename = "bank.smebank";
pub const policy_filename = "scene-policy.json";
pub const script_filename = "scene-script.json";
pub const provenance_filename = "preview-provenance.json";
pub const manifest_filename = "manifest.json";
pub const filenames = [_][]const u8{ bank_filename, policy_filename, script_filename, provenance_filename, manifest_filename };
pub const max_manifest_bytes: usize = 64 * 1024;
pub const max_bank_bytes: usize = 16 * 1024 * 1024;
pub const max_script_bytes = wire.max_script_bytes;
pub const Diagnostic = struct {
    field: [256]u8 = @splat(0),
    len: usize = 0,
    code: []const u8 = "",
    pub fn path(self: *const Diagnostic) []const u8 {
        return self.field[0..self.len];
    }
};
fn bad(d: ?*Diagnostic, field: []const u8, code: []const u8) error{InvalidGraphBundleV3} {
    if (d) |out| {
        out.len = @min(field.len, out.field.len);
        @memcpy(out.field[0..out.len], field[0..out.len]);
        out.code = code;
    }
    return error.InvalidGraphBundleV3;
}
fn validHex(bytes: []const u8, length: usize) bool {
    if (bytes.len != length) return false;
    for (bytes) |c| if (!(c >= '0' and c <= '9') and !(c >= 'a' and c <= 'f')) return false;
    return true;
}
pub const Id = struct {
    value: u64,
    pub fn jsonStringify(self: Id, j: anytype) !void {
        var b: [16]u8 = undefined;
        try j.write(std.fmt.bufPrint(&b, "{x:0>16}", .{self.value}) catch unreachable);
    }
    pub fn jsonParse(a: std.mem.Allocator, source: anytype, options: std.json.ParseOptions) !Id {
        if (try source.peekNextTokenType() != .string) return error.UnexpectedToken;
        const bytes = try std.json.innerParse([]const u8, a, source, options);
        if (!validHex(bytes, 16)) return error.InvalidCharacter;
        const value = try std.fmt.parseInt(u64, bytes, 16);
        if (value == 0) return error.InvalidNumber;
        return .{ .value = value };
    }
};
pub const Hash = struct {
    bytes: [32]u8,
    pub fn of(bytes: []const u8) Hash {
        return .{ .bytes = wire.exactBytesHash(bytes) };
    }
    pub fn jsonStringify(self: Hash, j: anytype) !void {
        const h = std.fmt.bytesToHex(self.bytes, .lower);
        try j.write(@as([]const u8, &h));
    }
    pub fn jsonParse(a: std.mem.Allocator, source: anytype, options: std.json.ParseOptions) !Hash {
        if (try source.peekNextTokenType() != .string) return error.UnexpectedToken;
        const bytes = try std.json.innerParse([]const u8, a, source, options);
        if (!validHex(bytes, 64)) return error.InvalidCharacter;
        var value: Hash = undefined;
        _ = std.fmt.hexToBytes(&value.bytes, bytes) catch return error.InvalidCharacter;
        return value;
    }
    pub fn eql(self: Hash, other: Hash) bool {
        return std.mem.eql(u8, &self.bytes, &other.bytes);
    }
};
pub fn digest(bytes: []const u8) [64]u8 {
    return std.fmt.bytesToHex(wire.exactBytesHash(bytes), .lower);
}
pub fn validatePath(value: []const u8) bool {
    if (value.len == 0 or value.len > 1024 or value[0] == '/' or !std.unicode.utf8ValidateSlice(value)) return false;
    for (value) |c| if (c < 32 or c == 127 or c == '\\' or c == ':' or c == '<' or c == '>' or c == '"' or c == '|' or c == '?' or c == '*') return false;
    var components = std.mem.splitScalar(u8, value, '/');
    while (components.next()) |part| {
        if (part.len == 0 or part.len > 255 or std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..") or part[part.len - 1] == '.' or part[part.len - 1] == ' ') return false;
        const stem = part[0..(std.mem.indexOfScalar(u8, part, '.') orelse part.len)];
        for ([_][]const u8{ "con", "prn", "aux", "nul", "com1", "com2", "com3", "com4", "com5", "com6", "com7", "com8", "com9", "lpt1", "lpt2", "lpt3", "lpt4", "lpt5", "lpt6", "lpt7", "lpt8", "lpt9" }) |reserved| if (std.ascii.eqlIgnoreCase(stem, reserved)) return false;
    }
    return true;
}
pub const Payload = struct { file: []const u8, bytes: u64, sha256: Hash };
pub const ManifestState = struct { id: Id, segment_id: Id, track_count: usize };
pub const ManifestEdge = struct { id: Id, from: Id, to: Id };
pub const SourceProvenance = struct { sound_id: Id, path: []const u8, bytes: u64, sha256: Hash };
pub const Manifest = struct {
    schema: []const u8,
    profile: []const u8,
    constant_tempo: ?wire.constant_tempo.Facts = null,
    fixed_meter: ?wire.constant_tempo.FixedMeterFacts = null,
    quantum_frames: u32,
    fade_frames: u32,
    bank: Payload,
    policy: Payload,
    script: Payload,
    preview_provenance: Payload,
    project_sha256: Hash,
    content_sha256: Hash,
    platform_profile_sha256: Hash,
    initial_state_id: Id,
    states: []const ManifestState,
    edges: []const ManifestEdge,
    sources: [16]SourceProvenance,
    pub fn jsonStringify(self: Manifest, j: anytype) !void {
        try j.beginObject();
        inline for (std.meta.fields(Manifest)) |field| {
            if (comptime (std.mem.eql(u8, field.name, "constant_tempo") or std.mem.eql(u8, field.name, "fixed_meter"))) {
                if (@field(self, field.name)) |facts| {
                    try j.objectField(field.name);
                    try j.write(facts);
                }
            } else {
                try j.objectField(field.name);
                try j.write(@field(self, field.name));
            }
        }
        try j.endObject();
    }
};
pub const Source = struct { sound_id: u64, segment_id: u64 = 0, layer_id: u64 = 0, frames: u64, channels: u16, source_sha256: [64]u8 };
pub const Resolved = struct {
    authored_timing: ?audio.music.authored_scene_timing.Facts = null,
    authored_exit_frames: [8]u64 = @splat(0),
    graph: core.Graph,
    cue_exit_timing: bool = false,
    constant_tempo: ?wire.constant_tempo.Facts = null,
    fixed_meter: ?wire.constant_tempo.FixedMeterFacts = null,
    cue_timings: [8]wire.cue_timing.State = undefined,
    route: core.Route = .{},
    script: wire.Script = .{},
    transition_ids: [8]u64 = @splat(0),
    sources: [16]Source = undefined,
    source_count: usize = 16,
    admission: audio.runtime.virtual_voice.Admission,
    content_sha256: [64]u8,
    platform_profile_sha256: [64]u8,
    pub fn state(self: *const Resolved, id: u64) !core.State {
        return self.graph.states()[self.graph.stateIndex(id) orelse return error.UnknownRouteStateId];
    }
};
fn rangeOk(r: anytype, count: usize) bool {
    return r.first <= count and r.count <= count - r.first;
}
fn checkName(tables: anytype, key: anytype) !void {
    if (key.id == 0 or key.name >= tables.strings.len) return error.InvalidIdentity;
    const r = tables.strings[key.name].bytes;
    if (!rangeOk(r, tables.string_data.len)) return error.InvalidIdentity;
    if (try audio.music.hashName(tables.string_data[r.first..][0..r.count]) != key.id) return error.InvalidIdentity;
}
/// No manifest graph fields participate in this projection.
pub fn resolveBank(loaded: *const audio.assets.LoadedBank, d: ?*Diagnostic) !Resolved {
    return resolveBankWithCueTiming(loaded, false, d);
}
pub fn resolveBankWithCueTiming(loaded: *const audio.assets.LoadedBank, timed: bool, d: ?*Diagnostic) !Resolved {
    return resolveBankMode(loaded, timed, null, false, d);
}
pub fn resolveBankConstantTempo(loaded: *const audio.assets.LoadedBank, bpm: u32, d: ?*Diagnostic) !Resolved {
    return resolveBankMode(loaded, false, bpm, false, d);
}
pub fn resolveBankSupported(loaded: *const audio.assets.LoadedBank, policy: *const wire.Policy, d: ?*Diagnostic) !Resolved {
    return resolveBankMode(loaded, policy.cue_exit_timing, policy.constant_bpm, policy.fixed_meter_6_8, d);
}
pub fn resolveBankFixedMeter(loaded: *const audio.assets.LoadedBank, d: ?*Diagnostic) !Resolved {
    return resolveBankMode(loaded, false, null, true, d);
}
pub fn resolveBankAuthoredTiming(loaded: *const audio.assets.LoadedBank, d: ?*Diagnostic) !Resolved {
    return resolveBankAuthoredTimingWithConfig(loaded, .{}, d);
}
pub fn resolveBankAuthoredTimingWithConfig(loaded: *const audio.assets.LoadedBank, config: audio.music.authored_scene_timing.ConfigV1, d: ?*Diagnostic) !Resolved {
    return resolveBankModeInternal(loaded, false, null, false, config, d);
}
fn resolveBankMode(loaded: *const audio.assets.LoadedBank, timed: bool, constant_bpm: ?u32, fixed_meter: bool, d: ?*Diagnostic) !Resolved {
    return resolveBankModeInternal(loaded, timed, constant_bpm, fixed_meter, null, d);
}
fn resolveBankModeInternal(loaded: *const audio.assets.LoadedBank, timed: bool, constant_bpm: ?u32, fixed_meter: bool, authored_config: ?audio.music.authored_scene_timing.ConfigV1, d: ?*Diagnostic) !Resolved {
    @setEvalBranchQuota(100000);
    if ((timed and constant_bpm != null) or (fixed_meter and (timed or constant_bpm != null))) return error.UnsupportedCapability;
    const facts = if (fixed_meter) wire.constant_tempo.fixedMeterTiming() else try wire.constant_tempo.facts(constant_bpm orelse 120);
    const group_count: u32 = if (fixed_meter) 2 else 4;
    const divisor = std.math.gcd(@as(u32, 3000), facts.bpm);
    const bank = switch (loaded.*) {
        .compiled_music => |*b| b,
        else => return bad(d, "bank", "compiled_music_required"),
    };
    const t = bank.tables;
    const authored = if (authored_config) |cfg| try audio.music.authored_scene_timing.validate(t, cfg) else null;
    const loop_frames = if (authored) |value| value.loop_frames else facts.loop_frames;
    const n = t.states.len;
    const e = t.transitions.len;
    if (n < 2 or n > 8 or e < 1 or e > 8 or t.segments.len != n or t.selectors.len != n or t.candidates.len != n or t.cues.len != n * 2 or t.transition_paths.len != e or t.layers.len < n or t.layers.len > 16 or t.sounds.len != 16 or t.import_reports.len != 16 or t.platforms.len != 1 or t.themes.len != 1 or t.buses.len != 1 or t.tempos.len != 1 or (authored == null and t.tempo_spans.len != 1) or t.fills.len != 1 or bank.metadata.profile != 0 or bank.metadata.initial_state >= n) return bad(d, "bank.tables", "bounded_graph_shape_required");
    // Closed static profile, independent of a producer's source check. Loading
    // a structurally valid bank does not authorize additional music semantics.
    inline for (std.meta.fields(@TypeOf(t))) |field| {
        const allowed = comptime blk: {
            for ([_][]const u8{ "strings", "string_data", "sounds", "states", "themes", "segments", "selectors", "candidates", "layers", "transitions", "transition_paths", "tempos", "tempo_spans", "beats", "bars", "anchors", "beat_groups", "tempo_meters", "tempo_queries", "tempo_tick_frames", "cues", "fills", "buses", "platforms", "codecs", "chunks", "seeks", "import_policies", "import_reports", "quality_reports", "remaps", "blob" }) |name| if (std.mem.eql(u8, field.name, name)) break :blk true;
            break :blk false;
        };
        if (!allowed and @field(t, field.name).len != 0) return error.UnsupportedCapability;
    }
    // Wire capability bits: core, tempo, selection, transitions, bus, streaming.
    if (bank.metadata.required_capabilities != 0x48f or bank.metadata.optional_capabilities != 0) return error.UnsupportedCapability;
    const bus = t.buses[0];
    if (!std.meta.eql(bus, @TypeOf(bus){ .key = bus.key, .layout = .mono, .channel_mask = 4 })) return error.UnsupportedCapability;
    const platform = t.platforms[0];
    if (!std.mem.eql(u8, &platform.profile_hash, &audio.runtime.virtual_voice.platformHash(platform)) or !std.meta.eql(platform, @TypeOf(platform){ .key = platform.key, .profile_hash = platform.profile_hash, .resident_limit_bytes = 16777216, .max_bank_bytes = 16777216, .max_blob_bytes = 8388608, .max_chunk_bytes = 262144, .max_table_records = 4096 })) return error.UnsupportedCapability;
    if (authored == null) {
        const tempo = t.tempos[0];
        if (tempo.ppq != 960 or tempo.spans.first != 0 or tempo.spans.count != 1 or tempo.pickup_ticks != 0 or tempo.total_ticks != facts.loop_ticks or tempo.total_frames != facts.loop_frames or tempo.loop_present != 1 or tempo.loop_start_tick != 0 or tempo.loop_end_tick != facts.loop_ticks or !std.meta.eql(t.tempo_spans[0], @TypeOf(t.tempo_spans[0]){ .end_tick = facts.loop_ticks, .end_frame = facts.loop_frames, .start_milli_bpm = facts.bpm * 1000, .end_milli_bpm = facts.bpm * 1000, .groups = .{ .first = 0, .count = group_count }, .numerator = @intCast(facts.meter_numerator), .denominator = @intCast(facts.meter_denominator) })) return error.UnsupportedCapability;
        if (t.tempo_meters.len != 1 or t.beat_groups.len != group_count or !std.mem.eql(u8, t.beat_groups, if (fixed_meter) &.{ 3, 3 } else &.{ 1, 1, 1, 1 }) or !std.meta.eql(t.tempo_meters[0], @TypeOf(t.tempo_meters[0]){ .groups = .{ .first = 0, .count = group_count }, .numerator = @intCast(facts.meter_numerator), .denominator = @intCast(facts.meter_denominator) })) return error.UnsupportedCapability;
        if (tempo.queries.first != 0 or tempo.queries.count != 1 or t.tempo_queries.len != 1 or t.tempo_tick_frames.len != 0 or t.anchors.len != 0 or tempo.anchors.count != 0 or !std.meta.eql(t.tempo_queries[0], @TypeOf(t.tempo_queries[0]){ .end_tick = facts.loop_ticks, .step_numerator = 3000 / divisor, .denominator = facts.bpm / divisor })) return error.UnsupportedCapability;
        if (fixed_meter) {
            if (tempo.meters.first != 0 or tempo.meters.count != 1 or tempo.beats.first != 0 or tempo.beats.count != 9 or t.beats.len != 9 or tempo.bars.first != 0 or tempo.bars.count != 5 or t.bars.len != 5) return error.UnsupportedCapability;
            for (t.beats, 0..) |beat, i| if (!std.meta.eql(beat, @TypeOf(beat){ .tick = i * 1440, .frame = i * 36000, .ordinal = i })) return error.UnsupportedCapability;
            for (t.bars, 0..) |bar, i| if (!std.meta.eql(bar, @TypeOf(bar){ .tick = i * 2880, .frame = i * 72000, .ordinal = i })) return error.UnsupportedCapability;
        }
    }
    var nodes: [8]core.State = @splat(.{});
    var edges: [8]core.DirectEdge = @splat(.{});
    var entry: [8]u32 = @splat(0);
    var exit: [8]u32 = @splat(0);
    var used_selectors: u16 = 0;
    var used_candidates: u16 = 0;
    var used_segments: u16 = 0;
    var used_layers: u16 = 0;
    var used_sounds: u16 = 0;
    var used_cues: u16 = 0;
    var used_imports: u16 = 0;
    var result: Resolved = undefined;
    result.authored_timing = authored;
    result.authored_exit_frames = @splat(0);
    result.cue_exit_timing = timed;
    result.constant_tempo = if (constant_bpm != null) facts else null;
    result.fixed_meter = if (fixed_meter) wire.constant_tempo.fixedMeterFacts() else null;
    result.transition_ids = @splat(0);
    result.source_count = 16;
    result.route = .{};
    result.script = .{};
    for (t.sounds, 0..) |sound, i| {
        try checkName(t, sound.key);
        for (t.sounds[0..i]) |prior| if (prior.key.id == sound.key.id) return error.DuplicateSource;
        if (sound.frames != loop_frames or sound.sample_rate_hz != 48000 or sound.channels != 1 or sound.layout != .mono or sound.channel_mask != 4 or sound.storage != .streaming or sound.import_report >= t.import_reports.len or sound.codec >= t.codecs.len or t.codecs[sound.codec].kind != .ogg_opus or sound.chunks.count == 0 or sound.seeks.count == 0) return bad(d, "bank.sounds", "fixed_streaming_source_required");
        const bit = @as(u16, 1) << @as(u4, @intCast(sound.import_report));
        if (used_imports & bit != 0) return error.DuplicateImportReport;
        used_imports |= bit;
        const report = t.import_reports[sound.import_report];
        if (report.source_sample_rate != 48000 or report.source_frames != loop_frames) return bad(d, "bank.import_reports", "fixed_original_source_required");
        result.sources[i] = .{ .sound_id = sound.key.id, .frames = sound.frames, .channels = sound.channels, .source_sha256 = std.fmt.bytesToHex(report.source_hash, .lower) };
    }
    for (t.states, 0..) |state, i| {
        try checkName(t, state.key);
        if (state.selector >= n or !std.meta.eql(state, @TypeOf(state){ .key = state.key, .selector = state.selector })) return error.InvalidSelector;
        const sb = @as(u16, 1) << @as(u4, @intCast(state.selector));
        if (used_selectors & sb != 0) return error.DuplicateSelector;
        used_selectors |= sb;
        const selector = t.selectors[state.selector];
        if (selector.kind != .fixed or selector.candidates.count != 1 or selector.candidates.first >= n or !std.meta.eql(selector, @TypeOf(selector){ .key = selector.key, .candidates = selector.candidates })) return error.InvalidSelector;
        const ci = selector.candidates.first;
        const cb = @as(u16, 1) << @as(u4, @intCast(ci));
        if (used_candidates & cb != 0) return error.DuplicateCandidate;
        used_candidates |= cb;
        const candidate = t.candidates[ci];
        if (candidate.segment >= n or candidate.condition != std.math.maxInt(u32) or !std.meta.eql(candidate, @TypeOf(candidate){ .segment = candidate.segment, .authored_order = candidate.authored_order })) return error.InvalidCandidate;
        const si = candidate.segment;
        const gb = @as(u16, 1) << @as(u4, @intCast(si));
        if (used_segments & gb != 0) return error.DuplicateSegment;
        used_segments |= gb;
        const segment = t.segments[si];
        try checkName(t, segment.key);
        if (segment.layers.count < 1 or segment.layers.count > 4 or !rangeOk(segment.layers, t.layers.len) or segment.frames != loop_frames or segment.loop_start != 0 or segment.loop_end != loop_frames or segment.storage != .streaming or segment.cues.count != 2 or !rangeOk(segment.cues, t.cues.len) or !std.meta.eql(segment, @TypeOf(segment){ .key = segment.key, .layers = segment.layers, .cues = segment.cues, .frames = loop_frames, .loop_end = loop_frames, .storage = .streaming, .decoded_bytes = @as(u64, segment.layers.count) * loop_frames * @sizeOf(f32) })) return error.InvalidSegment;
        nodes[i] = .{ .id = state.key.id, .segment_id = segment.key.id, .track_count = segment.layers.count };
        var found_entry = false;
        var found_exit = false;
        for (segment.cues.first..segment.cues.first + segment.cues.count) |qi| {
            const qb = @as(u16, 1) << @as(u4, @intCast(qi));
            if (used_cues & qb != 0) return error.DuplicateCue;
            used_cues |= qb;
            const cue = t.cues[qi];
            if (cue.segment != si) return error.InvalidCue;
            if (cue.kind == .entry and std.meta.eql(cue, @TypeOf(cue){ .key = cue.key, .segment = si, .kind = .entry }) and !found_entry) {
                entry[i] = @intCast(qi);
                found_entry = true;
            } else if (cue.kind == .exit and !found_exit) {
                const expected_tick = if (timed or authored != null) cue.tick else facts.bar_ticks;
                const expected_frame = if (authored_config) |cfg| try audio.music.authored_scene_timing.frameAtTick(t, cfg, expected_tick) else if (timed) try wire.cue_timing.exitFrame(expected_tick) else facts.bar_frames;
                if (authored) |value| if (expected_tick <= value.final_region_start_tick or expected_tick >= value.loop_ticks) return error.InvalidCue;
                result.authored_exit_frames[i] = if (authored != null) expected_frame else 0;
                if (!std.meta.eql(cue, @TypeOf(cue){ .key = cue.key, .segment = si, .kind = .exit, .tick = expected_tick, .frame = expected_frame, .tail_frames = 6000 })) return error.InvalidCue;
                result.cue_timings[i] = .{ .state_id = state.key.id, .exit_tick = expected_tick };
                exit[i] = @intCast(qi);
                found_exit = true;
            } else return error.InvalidCue;
        }
        if (!found_entry or !found_exit) return error.InvalidCue;
        for (segment.layers.first..segment.layers.first + segment.layers.count) |li| {
            const lb = @as(u16, 1) << @as(u4, @intCast(li));
            if (used_layers & lb != 0) return error.DuplicateLayer;
            used_layers |= lb;
            const layer = t.layers[li];
            try checkName(t, layer.key);
            if (layer.segment != si or layer.sound >= 16 or !std.math.isFinite(layer.gain_db) or layer.gain_db < -60 or layer.gain_db > 0 or @floor(layer.gain_db) != layer.gain_db or layer.gain_curve != std.math.maxInt(u32) or !std.meta.eql(layer, @TypeOf(layer){ .key = layer.key, .segment = si, .sound = layer.sound, .gain_db = layer.gain_db })) return error.InvalidLayer;
            const bit = @as(u16, 1) << @as(u4, @intCast(layer.sound));
            if (used_sounds & bit != 0) return error.DuplicateActiveSound;
            used_sounds |= bit;
            result.sources[layer.sound].segment_id = segment.key.id;
            result.sources[layer.sound].layer_id = layer.key.id;
        }
    }
    if (@popCount(used_layers) != t.layers.len or @popCount(used_cues) != t.cues.len) return error.UnownedGraphRecords;
    const initial = bank.metadata.initial_state;
    if (t.themes[0].initial_segment != t.candidates[t.selectors[t.states[initial].selector].candidates.first].segment) return error.InvalidInitialSegment;
    const fill = t.fills[0];
    if (fill.key.id != try audio.music.hashName("unused-zero-step") or fill.steps.first != 0 or fill.steps.count != 0 or fill.target_entry != entry[initial] or std.mem.indexOfScalar(u32, exit[0..n], fill.source_exit) == null) return error.InvalidFillSentinel;
    var paths: u16 = 0;
    for (t.transitions, 0..) |rule, i| {
        try checkName(t, rule.key);
        if (authored_config) |cfg| {
            if (rule.from >= n) return error.InvalidTransition;
            const source_segment = t.cues[exit[rule.from]].segment;
            try audio.music.authored_scene_timing.validateExit(t, cfg, source_segment, exit[rule.from], rule.fade_ticks, rule.overlap_frames);
        }
        if (rule.from >= n or rule.to >= n or rule.paths.count != 1 or rule.paths.first >= e or rule.overlap_frames != 6000 or rule.sync != .authored_exit_cue or rule.source_exit != exit[rule.from] or rule.target_entry != entry[rule.to] or rule.selector != t.states[rule.to].selector or !std.meta.eql(rule, @TypeOf(rule){ .key = rule.key, .from = rule.from, .to = rule.to, .selector = t.states[rule.to].selector, .source_exit = exit[rule.from], .target_entry = entry[rule.to], .sync = .authored_exit_cue, .fade_ticks = if (authored != null) rule.fade_ticks else facts.fade_ticks, .authored_order = rule.authored_order, .compatibility = 24, .overlap_frames = 6000, .paths = rule.paths })) return error.InvalidTransition;
        const p = rule.paths.first;
        const pb = @as(u16, 1) << @as(u4, @intCast(p));
        if (paths & pb != 0) return error.DuplicatePath;
        paths |= pb;
        const path = t.transition_paths[p];
        if (path.transition != i or path.source_exit != exit[rule.from] or path.target_entry != entry[rule.to] or !std.meta.eql(path, @TypeOf(path){ .key = path.key, .transition = @intCast(i), .source_exit = exit[rule.from], .target_entry = entry[rule.to] })) return error.InvalidTransitionPath;
        edges[i] = .{ .id = rule.key.id, .from = nodes[rule.from].id, .to = nodes[rule.to].id };
        result.transition_ids[i] = rule.key.id;
    }
    result.graph = try core.Graph.init(.{ .initial_state_id = nodes[bank.metadata.initial_state].id, .states = nodes[0..n], .edges = edges[0..e] }, null);
    const p = t.platforms[0];
    result.admission = try audio.runtime.virtual_voice.admitWithPlatform(p, .{ .platform_id = p.key.id, .platform_hash = p.profile_hash, .segment_resident_limit_bytes = p.resident_limit_bytes, .max_real_voices = 8, .max_virtual_voices = 0, .max_groups = 8, .max_stingers = 0, .resident_budget_bytes = 64 * 1024 * 1024, .stream_budget_bytes = 192 * 1024 * 1024 });
    result.content_sha256 = std.fmt.bytesToHex(bank.content_hash, .lower);
    result.platform_profile_sha256 = std.fmt.bytesToHex(p.profile_hash, .lower);
    return result;
}
// The untyped tree may contain attacker-controlled nesting before the typed
// schema rejects it. Bound our own walk independently of the JSON byte budget.
const max_manifest_depth: usize = 32;
fn numberTypes(value: std.json.Value, depth: usize) anyerror!void {
    if (depth >= max_manifest_depth) return error.ManifestDepthExceeded;
    switch (value) {
        .object => |o| {
            var it = o.iterator();
            while (it.next()) |item| {
                const k = item.key_ptr.*;
                if (std.mem.eql(u8, k, "bytes") or std.mem.eql(u8, k, "track_count") or std.mem.eql(u8, k, "quantum_frames") or std.mem.eql(u8, k, "fade_frames")) {
                    if (item.value_ptr.* != .integer or item.value_ptr.integer < 0) return error.UnsignedIntegerRequired;
                }
                try numberTypes(item.value_ptr.*, depth + 1);
            }
        },
        .array => |arr| for (arr.items) |item| try numberTypes(item, depth + 1),
        else => {},
    }
}
pub fn parseManifest(a: std.mem.Allocator, bytes: []const u8) !std.json.Parsed(Manifest) {
    return parseManifestMode(a, bytes, false);
}
pub fn parseManifestSupported(a: std.mem.Allocator, bytes: []const u8) !std.json.Parsed(Manifest) {
    return parseManifestMode(a, bytes, true);
}
fn parseManifestMode(a: std.mem.Allocator, bytes: []const u8, allow_cue: bool) !std.json.Parsed(Manifest) {
    if (bytes.len == 0 or bytes.len > max_manifest_bytes) return error.ByteBudgetExceeded;
    var tree = try std.json.parseFromSlice(std.json.Value, a, bytes, .{ .duplicate_field_behavior = .@"error" });
    defer tree.deinit();
    try numberTypes(tree.value, 0);
    if (tree.value != .object) return error.InvalidManifest;
    const tempo_object = tree.value.object.get("constant_tempo");
    if (tempo_object) |value| {
        if (value != .object or value.object.count() != std.meta.fields(wire.constant_tempo.Facts).len) return error.InvalidConstantTempoFacts;
        inline for (std.meta.fields(wire.constant_tempo.Facts)) |field| {
            const item = value.object.get(field.name) orelse return error.InvalidConstantTempoFacts;
            if (comptime field.type == []const u8) {
                if (item != .string) return error.InvalidConstantTempoFacts;
            } else if (item != .integer or item.integer < 0) return error.InvalidConstantTempoFacts;
        }
    }
    if (tree.value.object.get("fixed_meter")) |value| {
        if (value != .object or value.object.count() != std.meta.fields(wire.constant_tempo.FixedMeterFacts).len) return error.InvalidFixedMeterFacts;
        inline for (std.meta.fields(wire.constant_tempo.FixedMeterFacts)) |field| {
            const item = value.object.get(field.name) orelse return error.InvalidFixedMeterFacts;
            switch (@typeInfo(field.type)) {
                .pointer => if (item != .string) return error.InvalidFixedMeterFacts,
                .array => {
                    if (item != .array or item.array.items.len != 2) return error.InvalidFixedMeterFacts;
                    for (item.array.items) |v| if (v != .integer or v.integer != 3) return error.InvalidFixedMeterFacts;
                },
                .int => if (item != .integer or item.integer < 0) return error.InvalidFixedMeterFacts,
                else => @compileError("Unexpected fixed-meter wire field"),
            }
        }
    }
    var parsed = try std.json.parseFromSlice(Manifest, a, bytes, .{ .allocate = .alloc_always, .ignore_unknown_fields = false, .duplicate_field_behavior = .@"error" });
    errdefer parsed.deinit();
    const m = &parsed.value;
    if (!std.mem.eql(u8, m.schema, schema) or (!std.mem.eql(u8, m.profile, profile) and !(allow_cue and (std.mem.eql(u8, m.profile, cue_profile) or std.mem.eql(u8, m.profile, constant_profile) or std.mem.eql(u8, m.profile, fixed_meter_profile)))) or m.quantum_frames != 256 or m.fade_frames != 6000) return error.UnsupportedVersion;
    if (std.mem.eql(u8, m.profile, constant_profile)) {
        try wire.constant_tempo.validateFacts(m.constant_tempo orelse return error.MissingConstantTempoFacts);
    } else if (m.constant_tempo != null) return error.UnexpectedConstantTempoFacts;
    if (std.mem.eql(u8, m.profile, fixed_meter_profile)) {
        try wire.constant_tempo.validateFixedMeterFacts(m.fixed_meter orelse return error.MissingFixedMeterFacts);
    } else if (m.fixed_meter != null) return error.UnexpectedFixedMeterFacts;
    if (m.states.len < 2 or m.states.len > 8 or m.edges.len < 1 or m.edges.len > 8) return error.InvalidGraphShape;
    for (m.sources, 0..) |s, i| {
        if (!validatePath(s.path) or s.bytes == 0 or s.bytes > max_bank_bytes) return error.InvalidSourceProvenance;
        for (m.sources[0..i]) |p| if (s.sound_id.value == p.sound_id.value or std.mem.eql(u8, s.path, p.path)) return error.DuplicateSourceProvenance;
    }
    return parsed;
}
fn payload(p: Payload, filename: []const u8, bytes: []const u8, cap: usize) !void {
    if (!std.mem.eql(u8, p.file, filename) or bytes.len == 0 or bytes.len > cap or p.bytes != bytes.len or !p.sha256.eql(Hash.of(bytes))) return error.PayloadMismatch;
}
pub const Inputs = struct { bank: []const u8, policy: []const u8, script: []const u8, provenance: []const u8, manifest: []const u8 };
pub fn inspectVerified(a: std.mem.Allocator, input: Inputs, d: ?*Diagnostic) !Resolved {
    if (d) |out| out.* = .{};
    var parsed = try parseManifestSupported(a, input.manifest);
    defer parsed.deinit();
    const m = &parsed.value;
    try payload(m.bank, bank_filename, input.bank, max_bank_bytes);
    try payload(m.policy, policy_filename, input.policy, wire.max_policy_bytes);
    try payload(m.script, script_filename, input.script, wire.max_script_bytes);
    try payload(m.preview_provenance, provenance_filename, input.provenance, wire.max_provenance_bytes);
    const Bank = @FieldType(audio.assets.LoadedBank, "compiled_music");
    var loaded: audio.assets.LoadedBank = .{ .compiled_music = try Bank.load(a, input.bank) };
    defer loaded.deinit();
    const policy = try wire.Policy.parseSupported(a, input.policy);
    if (policy.cue_exit_timing != std.mem.eql(u8, m.profile, cue_profile)) return error.PolicyModeMismatch;
    if ((policy.constant_bpm != null) != std.mem.eql(u8, m.profile, constant_profile)) return error.PolicyModeMismatch;
    if (policy.fixed_meter_6_8 != std.mem.eql(u8, m.profile, fixed_meter_profile)) return error.PolicyModeMismatch;
    if (policy.constant_bpm) |bpm| if (bpm != m.constant_tempo.?.bpm) return error.PolicyModeMismatch;
    var result = try resolveBankSupported(&loaded, &policy, d);
    if (!std.mem.eql(u8, &result.content_sha256, &std.fmt.bytesToHex(m.content_sha256.bytes, .lower)) or !std.mem.eql(u8, &result.platform_profile_sha256, &std.fmt.bytesToHex(m.platform_profile_sha256.bytes, .lower))) return error.BankIdentityMismatch;
    if (m.initial_state_id.value != result.graph.initial_state_id or m.states.len != result.graph.state_count or m.edges.len != result.graph.edge_count) return error.BankGraphMismatch;
    for (m.states, 0..) |state, i| {
        const actual = try result.state(state.id.value);
        if (state.segment_id.value != actual.segment_id or state.track_count != actual.track_count) return error.BankGraphMismatch;
        for (m.states[0..i]) |prior| if (prior.id.value == state.id.value) return error.BankGraphMismatch;
    }
    for (m.edges, 0..) |edge, i| {
        const actual = result.graph.edgeForPair(edge.from.value, edge.to.value) orelse return error.BankGraphMismatch;
        if (actual.id != edge.id.value) return error.BankGraphMismatch;
        for (m.edges[0..i]) |prior| if (prior.id.value == edge.id.value) return error.BankGraphMismatch;
    }
    var used: u16 = 0;
    for (m.sources) |source| {
        var found = false;
        for (result.sources, 0..) |actual, i| if (source.sound_id.value == actual.sound_id and std.mem.eql(u8, &actual.source_sha256, &std.fmt.bytesToHex(source.sha256.bytes, .lower))) {
            const bit = @as(u16, 1) << @as(u4, @intCast(i));
            if (used & bit != 0) return error.SourceProvenanceMismatch;
            used |= bit;
            found = true;
            break;
        };
        if (!found) return error.SourceProvenanceMismatch;
    }
    const claim = try wire.Provenance.parseForPolicy(a, input.provenance, &policy);
    result.route = try result.graph.route(claim.route.states(), null);
    try wire.verifySupportedArtifact(a, &result.graph, &result.route, &policy, .{ .source_sha256 = m.project_sha256.bytes, .policy_sha256 = policy.hash() }, input.script, input.provenance, result.cue_timings[0..result.graph.state_count]);
    result.script = try wire.Script.parse(a, input.script);
    return result;
}
pub fn encodeManifest(a: std.mem.Allocator, resolved: *const Resolved, input: Inputs, source_hash: [32]u8, sources: [16]SourceProvenance) ![]u8 {
    var states: [8]ManifestState = undefined;
    var edges: [8]ManifestEdge = undefined;
    for (resolved.graph.states(), 0..) |s, i| states[i] = .{ .id = .{ .value = s.id }, .segment_id = .{ .value = s.segment_id }, .track_count = s.track_count };
    for (resolved.graph.edges(), 0..) |e, i| edges[i] = .{ .id = .{ .value = e.id }, .from = .{ .value = e.from }, .to = .{ .value = e.to } };
    var content: [32]u8 = undefined;
    var platform: [32]u8 = undefined;
    _ = try std.fmt.hexToBytes(&content, &resolved.content_sha256);
    _ = try std.fmt.hexToBytes(&platform, &resolved.platform_profile_sha256);
    const m: Manifest = .{ .schema = schema, .constant_tempo = resolved.constant_tempo, .fixed_meter = resolved.fixed_meter, .profile = if (resolved.fixed_meter != null) fixed_meter_profile else if (resolved.constant_tempo != null) constant_profile else if (resolved.cue_exit_timing) cue_profile else profile, .quantum_frames = 256, .fade_frames = 6000, .bank = .{ .file = bank_filename, .bytes = input.bank.len, .sha256 = Hash.of(input.bank) }, .policy = .{ .file = policy_filename, .bytes = input.policy.len, .sha256 = Hash.of(input.policy) }, .script = .{ .file = script_filename, .bytes = input.script.len, .sha256 = Hash.of(input.script) }, .preview_provenance = .{ .file = provenance_filename, .bytes = input.provenance.len, .sha256 = Hash.of(input.provenance) }, .project_sha256 = .{ .bytes = source_hash }, .content_sha256 = .{ .bytes = content }, .platform_profile_sha256 = .{ .bytes = platform }, .initial_state_id = .{ .value = resolved.graph.initial_state_id }, .states = states[0..resolved.graph.state_count], .edges = edges[0..resolved.graph.edge_count], .sources = sources };
    const bytes = try std.json.Stringify.valueAlloc(a, m, .{ .whitespace = .indent_2, .emit_null_optional_fields = false });
    errdefer a.free(bytes);
    _ = try inspectVerified(a, .{ .bank = input.bank, .policy = input.policy, .script = input.script, .provenance = input.provenance, .manifest = bytes }, null);
    return bytes;
}

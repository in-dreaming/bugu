//! Unified authored timing envelope. Source remains the sole musical model;
//! timing.json is an authenticated projection, never a caller admission token.
const std = @import("std");
const audio = @import("bugu_audio");
pub const scene = @import("sme-scene-graph-bundle-v3");
pub const validation = @import("sme-author-authored-scene-validation-v1");
pub const overlay = @import("sme-stinger-overlay-source-v1");
pub const sidechain = @import("sme-fixed-sidechain-source-v1");
const clock = @import("sme-clock");
const s = @import("sme-bank").schema;
pub const schema = "bugu.sme.authored-scene-bundle/v1";
pub const profile = "bounded_authored_scene_v1";
pub const timing_schema = "bugu.sme.authored-timing-projection/v1";
pub const max_manifest_bytes = 64 * 1024;
pub const max_timing_bytes = 32 * 1024;
pub const mandatory = [_][]const u8{ "manifest.json", "project.toml", "authored-policy.json", "bank.smebank", "timing.json", "scene-script.json", "source-provenance.json" };
pub const Manifest = struct {
    schema: []const u8 = "bugu.sme.authored-scene-bundle/v1",
    profile: []const u8 = "bounded_authored_scene_v1",
    project: scene.Payload,
    policy: scene.Payload,
    bank: scene.Payload,
    timing: scene.Payload,
    script: scene.Payload,
    provenance: scene.Payload,
    overlay: ?scene.Payload = null,
    audio: ?scene.Payload = null,
    sidechain: ?scene.Payload = null,
    runtime_qualified: bool = false,
};
pub const Inputs = struct { manifest: []const u8, project: []const u8, policy: []const u8, bank: []const u8, timing: []const u8, script: []const u8, provenance: []const u8, overlay: ?[]const u8 = null, audio: ?[]const u8 = null, sidechain: ?[]const u8 = null };
pub const Region = struct { start_tick: u64, end_tick: u64, milli_bpm: u32, start_frame: u64, end_frame: u64 };
pub const Cue = struct { id: scene.Id, segment_id: scene.Id, kind: []const u8, tick: u64, frame: u64, tail_frames: u32, min_lead_frames: u32 };
pub const Timing = struct {
    schema: []const u8 = timing_schema,
    source_sha256: scene.Hash,
    bank_sha256: scene.Hash,
    tempo_id: scene.Id,
    sample_rate_hz: u32 = 48000,
    ppq: u16 = 960,
    meter_numerator: u8 = 4,
    meter_denominator: u8 = 4,
    loop_ticks: u64,
    loop_frames: u64,
    regions: []const Region,
    cues: []const Cue,
};
pub const Provenance = struct { schema: []const u8 = "bugu.sme.authored-source-provenance/v1", project_sha256: scene.Hash, policy_sha256: scene.Hash, sources: [16]scene.SourceProvenance };
pub const Verified = struct { resolved: scene.Resolved, overlay_definition: ?overlay.Definition, sidechain_definition: ?sidechain.Definition };

pub fn payload(name: []const u8, bytes: []const u8) scene.Payload {
    return .{ .file = name, .bytes = bytes.len, .sha256 = scene.Hash.of(bytes) };
}
fn checkPayload(p: scene.Payload, name: []const u8, bytes: []const u8, cap: usize) !void {
    if (bytes.len == 0 or bytes.len > cap or !std.mem.eql(u8, p.file, name) or p.bytes != bytes.len or !p.sha256.eql(scene.Hash.of(bytes))) return error.AuthoredPayloadMismatch;
}
fn exactObject(value: std.json.Value, names: []const []const u8) !void {
    if (value != .object or value.object.count() != names.len) return error.InvalidAuthoredManifest;
    for (names) |name| if (!value.object.contains(name)) return error.InvalidAuthoredManifest;
}
fn natural(value: std.json.Value) !void {
    if (value != .number_string or value.number_string.len == 0) return error.InvalidAuthoredManifest;
    for (value.number_string) |c| if (c < '0' or c > '9') return error.InvalidAuthoredManifest;
    _ = std.fmt.parseInt(u64, value.number_string, 10) catch return error.InvalidAuthoredManifest;
}
fn strictPayload(value: std.json.Value) !void {
    try exactObject(value, &.{ "file", "bytes", "sha256" });
    try natural(value.object.get("bytes").?);
}
pub fn parseManifest(a: std.mem.Allocator, bytes: []const u8) !std.json.Parsed(Manifest) {
    if (bytes.len == 0 or bytes.len > max_manifest_bytes) return error.ResourceLimitExceeded;
    var raw = try std.json.parseFromSlice(std.json.Value, a, bytes, .{ .allocate = .alloc_always, .duplicate_field_behavior = .@"error", .parse_numbers = false });
    defer raw.deinit();
    try exactObject(raw.value, &.{ "schema", "profile", "project", "policy", "bank", "timing", "script", "provenance", "overlay", "audio", "sidechain", "runtime_qualified" });
    for ([_][]const u8{ "project", "policy", "bank", "timing", "script", "provenance" }) |key| try strictPayload(raw.value.object.get(key).?);
    for ([_][]const u8{ "overlay", "audio", "sidechain" }) |key| {
        const value = raw.value.object.get(key).?;
        if (value != .null) try strictPayload(value);
    }
    var parsed = try std.json.parseFromSlice(Manifest, a, bytes, .{ .allocate = .alloc_always, .duplicate_field_behavior = .@"error" });
    errdefer parsed.deinit();
    const m = parsed.value;
    if (!std.mem.eql(u8, m.schema, schema) or !std.mem.eql(u8, m.profile, profile) or m.runtime_qualified or (m.overlay != null) != (m.audio != null) or (m.sidechain != null and m.overlay == null)) return error.InvalidAuthoredManifest;
    return parsed;
}
pub fn verifyInventory(actual: []const []const u8, has_overlay: bool, has_sidechain: bool) !void {
    if (has_sidechain and !has_overlay) return error.InvalidAuthoredInventory;
    if (actual.len != mandatory.len + @as(usize, if (has_overlay) 2 else 0) + @as(usize, if (has_sidechain) 1 else 0)) return error.InvalidAuthoredInventory;
    const optional = [_][]const u8{ "overlay.json", "overlay.wav", "sidechain.json" };
    var seen: u16 = 0;
    for (actual) |path| {
        const index = for (mandatory, 0..) |name, i| {
            if (std.mem.eql(u8, path, name)) break i;
        } else blk: {
            for (optional, 0..) |name, i| if (std.mem.eql(u8, path, name)) {
                if ((i < 2 and !has_overlay) or (i == 2 and !has_sidechain)) return error.InvalidAuthoredInventory;
                break :blk mandatory.len + i;
            };
            return error.InvalidAuthoredInventory;
        };
        const bit = @as(u16, 1) << @as(u4, @intCast(index));
        if (seen & bit != 0) return error.InvalidAuthoredInventory;
        seen |= bit;
    }
}
/// Caller owns returned bytes. Projection is recomputed from a freshly loaded
/// bank at each boundary, never trusted because its hash happens to match.
pub fn timingBytes(a: std.mem.Allocator, tables: s.Tables, project_bytes: []const u8, bank_bytes: []const u8) ![]u8 {
    const facts = try audio.music.authored_scene_timing.validate(tables, .{});
    var regions: [8]Region = undefined;
    for (tables.tempo_spans, 0..) |span, i| regions[i] = .{ .start_tick = span.start_tick, .end_tick = span.end_tick, .milli_bpm = span.start_milli_bpm, .start_frame = span.start_frame, .end_frame = span.end_frame };
    if (tables.cues.len > 16) return error.ResourceLimitExceeded;
    var cues: [16]Cue = undefined;
    for (tables.cues, 0..) |cue, i| cues[i] = .{ .id = .{ .value = cue.key.id }, .segment_id = .{ .value = tables.segments[cue.segment].key.id }, .kind = @tagName(cue.kind), .tick = cue.tick, .frame = cue.frame, .tail_frames = cue.tail_frames, .min_lead_frames = cue.min_lead_frames };
    return std.json.Stringify.valueAlloc(a, Timing{ .source_sha256 = scene.Hash.of(project_bytes), .bank_sha256 = scene.Hash.of(bank_bytes), .tempo_id = .{ .value = facts.tempo_id }, .loop_ticks = facts.loop_ticks, .loop_frames = facts.loop_frames, .regions = regions[0..tables.tempo_spans.len], .cues = cues[0..tables.cues.len] }, .{});
}
/// Explicit bounded program, graph IDs selected by source ordering, not BPM.
/// There must be a real edge from initial to the second authored state and back.
pub fn program(graph: *const scene.core.Graph) !scene.wire.Script {
    const initial = graph.initial_state_id;
    var second: ?u64 = null;
    for (graph.states()) |state| if (state.id != initial and graph.edgeForPair(initial, state.id) != null and graph.edgeForPair(state.id, initial) != null) {
        second = state.id;
        break;
    };
    const target = second orelse return error.AuthoredScriptRouteUnavailable;
    var result: scene.wire.Script = .{ .count = 4 };
    result.storage[0] = .{ .action_id = 1, .at_frame = 0, .deadline_frame = 16384, .action = .start, .state_id = initial };
    result.storage[1] = .{ .action_id = 2, .at_frame = 163840, .deadline_frame = 399872, .action = .state, .state_id = target };
    result.storage[2] = .{ .action_id = 3, .at_frame = 400128, .deadline_frame = 700160, .action = .state, .state_id = initial };
    result.storage[3] = .{ .action_id = 4, .at_frame = 700416, .deadline_frame = 708608, .action = .stop };
    return result;
}
pub fn scriptBytes(a: std.mem.Allocator, graph: *const scene.core.Graph) ![]u8 {
    const p = try program(graph);
    const Row = struct { action_id: u32, action: scene.wire.Operation, state_id: ?scene.Id, at_frame: u64, deadline_frame: u64 };
    var rows: [4]Row = undefined;
    for (p.actions(), 0..) |action, i| rows[i] = .{ .action_id = action.action_id, .action = action.action, .state_id = if (action.state_id) |id| .{ .value = id } else null, .at_frame = action.at_frame, .deadline_frame = action.deadline_frame };
    return std.json.Stringify.valueAlloc(a, .{ .schema = scene.wire.script_schema, .actions = rows }, .{});
}
pub fn verify(a: std.mem.Allocator, input: Inputs) !Verified {
    var manifest = try parseManifest(a, input.manifest);
    defer manifest.deinit();
    const m = manifest.value;
    try checkPayload(m.project, "project.toml", input.project, 64 * 1024);
    try checkPayload(m.policy, "authored-policy.json", input.policy, 4096);
    try checkPayload(m.bank, "bank.smebank", input.bank, scene.max_bank_bytes);
    try checkPayload(m.timing, "timing.json", input.timing, max_timing_bytes);
    try checkPayload(m.script, "scene-script.json", input.script, scene.max_script_bytes);
    try checkPayload(m.provenance, "source-provenance.json", input.provenance, 16 * 1024);
    if ((m.overlay != null) != (input.overlay != null) or (m.audio != null) != (input.audio != null) or (m.sidechain != null) != (input.sidechain != null)) return error.AuthoredPayloadMismatch;
    if (m.overlay) |p| try checkPayload(p, "overlay.json", input.overlay.?, overlay.max_document_bytes);
    if (m.audio) |p| try checkPayload(p, "overlay.wav", input.audio.?, 44 + overlay.max_frames * 2);
    if (m.sidechain) |p| try checkPayload(p, "sidechain.json", input.sidechain.?, sidechain.max_document_bytes);
    var source_project = try validation.validate(a, .{ .project_source = input.project, .policy = input.policy, .overlay_definition = input.overlay, .overlay_wav = input.audio, .sidechain_definition = input.sidechain });
    defer source_project.deinit();
    const config = try validation.Policy.parse(a, input.policy);
    const source = try validation.source.projectTiming(a, source_project.sourceAST(), config, null);
    const Bank = @FieldType(audio.assets.LoadedBank, "compiled_music");
    var loaded: audio.assets.LoadedBank = .{ .compiled_music = try Bank.load(a, input.bank) };
    defer loaded.deinit();
    const tables = loaded.compiled_music.tables;
    _ = try audio.music.authored_scene_timing.validate(tables, config);
    var resolved = try scene.resolveBankAuthoredTimingWithConfig(&loaded, config, null);
    if (source.graph.initial_state_id != resolved.graph.initial_state_id or source.state_count != resolved.graph.state_count or source.edge_count != resolved.graph.edge_count) return error.AuthoredSourceBankMismatch;
    for (source.graph.states(), resolved.graph.states()) |left, right| if (!std.meta.eql(left, right)) return error.AuthoredSourceBankMismatch;
    for (source.graph.edges(), resolved.graph.edges()) |left, right| if (!std.meta.eql(left, right)) return error.AuthoredSourceBankMismatch;
    if (source.tempo_id != resolved.authored_timing.?.tempo_id or source.platform_id != tables.platforms[0].key.id or !std.mem.eql(u8, &source.platform_hash, &tables.platforms[0].profile_hash)) return error.AuthoredSourceBankMismatch;
    const ast = source_project.sourceAST();
    inline for (.{ "generation", "profile", "initial_state", "required_capabilities", "optional_capabilities" }) |field| if (@field(ast.metadata, field) != @field(loaded.compiled_music.metadata, field)) return error.AuthoredSourceBankMismatch;
    inline for (.{ "states", "themes", "selectors", "candidates", "layers", "fills", "buses", "platforms" }) |field| {
        const left = @field(ast.tables, field);
        const right = @field(tables, field);
        if (left.len != right.len) return error.AuthoredSourceBankMismatch;
        for (left, right) |x, y| if (!std.meta.eql(x, y)) return error.AuthoredSourceBankMismatch;
    }
    if (ast.tables.transitions.len != tables.transitions.len or ast.tables.transition_paths.len != tables.transition_paths.len) return error.AuthoredSourceBankMismatch;
    for (ast.tables.transitions, tables.transitions) |left, right| {
        var normalized = left;
        normalized.paths = right.paths; // Compiler canonicalizes path storage order only.
        if (!std.meta.eql(normalized, right) or left.paths.count != right.paths.count) return error.AuthoredSourceBankMismatch;
        const source_path = ast.tables.transition_paths[left.paths.first];
        const actual_path = tables.transition_paths[right.paths.first];
        if (!std.meta.eql(source_path, actual_path)) return error.AuthoredSourceBankMismatch;
    }
    for (ast.tables.segments, tables.segments) |left, right| {
        var normalized = left;
        normalized.frames = source.loop_frames; // Actual mapped source length, not copied bank claims.
        normalized.decoded_bytes = @as(u64, left.layers.count) * source.loop_frames * 4;
        if (!std.meta.eql(normalized, right)) return error.AuthoredSourceBankMismatch;
    }
    for (ast.tables.sounds, tables.sounds) |left, right| if (!std.meta.eql(left.key, right.key)) return error.AuthoredSourceBankMismatch;
    if (ast.tables.tempo_spans.len != tables.tempo_spans.len or source.loop_ticks != resolved.authored_timing.?.loop_ticks or source.loop_frames != resolved.authored_timing.?.loop_frames) return error.AuthoredSourceBankMismatch;
    for (ast.tables.tempo_spans, tables.tempo_spans) |left, right| if (left.start_tick != right.start_tick or left.end_tick != right.end_tick or left.start_milli_bpm != right.start_milli_bpm or left.end_milli_bpm != right.end_milli_bpm) return error.AuthoredSourceBankMismatch;
    for (ast.tables.cues, tables.cues) |left, right| if (left.key.id != right.key.id or left.tick != right.tick or left.kind != right.kind or left.segment != right.segment or left.tail_frames != right.tail_frames or left.min_lead_frames != right.min_lead_frames) return error.AuthoredSourceBankMismatch;
    for (ast.tables.layers, tables.layers) |left, right| if (!std.meta.eql(left, right)) return error.AuthoredSourceBankMismatch;
    const expected_timing = try timingBytes(a, tables, input.project, input.bank);
    defer a.free(expected_timing);
    if (!std.mem.eql(u8, expected_timing, input.timing)) return error.AuthoredTimingProjectionMismatch;
    const expected_script = try scriptBytes(a, &resolved.graph);
    defer a.free(expected_script);
    if (!std.mem.eql(u8, expected_script, input.script)) return error.AuthoredScriptMismatch;
    resolved.script = try program(&resolved.graph);
    resolved.route = try resolved.graph.route(&.{ resolved.script.storage[0].state_id.?, resolved.script.storage[1].state_id.?, resolved.script.storage[2].state_id.? }, null);
    var raw_provenance = try std.json.parseFromSlice(std.json.Value, a, input.provenance, .{ .allocate = .alloc_always, .duplicate_field_behavior = .@"error", .parse_numbers = false });
    defer raw_provenance.deinit();
    try exactObject(raw_provenance.value, &.{ "schema", "project_sha256", "policy_sha256", "sources" });
    const list = raw_provenance.value.object.get("sources").?;
    if (list != .array or list.array.items.len != 16) return error.AuthoredProvenanceMismatch;
    for (list.array.items) |item| {
        try exactObject(item, &.{ "sound_id", "path", "bytes", "sha256" });
        try natural(item.object.get("bytes").?);
    }
    var provenance = try std.json.parseFromSlice(Provenance, a, input.provenance, .{ .allocate = .alloc_always, .duplicate_field_behavior = .@"error" });
    defer provenance.deinit();
    const p = provenance.value;
    if (!std.mem.eql(u8, p.schema, "bugu.sme.authored-source-provenance/v1") or !p.project_sha256.eql(scene.Hash.of(input.project)) or !p.policy_sha256.eql(scene.Hash.of(input.policy))) return error.AuthoredProvenanceMismatch;
    for (p.sources, 0..) |item, i| {
        const src = ast.sound_sources[i];
        if (src.import) |declaration| if (!std.mem.eql(u8, &declaration.source_hash, &item.sha256.bytes)) return error.AuthoredProvenanceMismatch;
        if (item.sound_id.value != ast.tables.sounds[src.sound].key.id or !std.mem.eql(u8, item.path, src.path) or item.bytes != source.loop_frames * 2 + 44 or !scene.validatePath(item.path)) return error.AuthoredProvenanceMismatch;
        var found = false;
        for (resolved.sources) |actual| if (actual.sound_id == item.sound_id.value) {
            if (!std.mem.eql(u8, &actual.source_sha256, &std.fmt.bytesToHex(item.sha256.bytes, .lower))) return error.AuthoredProvenanceMismatch;
            found = true;
        };
        if (!found) return error.AuthoredProvenanceMismatch;
    }
    return .{ .resolved = resolved, .overlay_definition = if (input.overlay) |bytes| try overlay.parse(a, bytes) else null, .sidechain_definition = if (input.sidechain) |bytes| try sidechain.parse(a, bytes) else null };
}

/// Full actual Map witness, not boundary sampling and not an expected timeline.
/// Array position is the source tick, including the query-only loop endpoint.
pub fn witnessBytes(a: std.mem.Allocator, bank_bytes: []const u8, project_bytes: []const u8, timing_bytes: []const u8) ![]u8 {
    const Bank = @FieldType(audio.assets.LoadedBank, "compiled_music");
    var loaded: audio.assets.LoadedBank = .{ .compiled_music = try Bank.load(a, bank_bytes) };
    defer loaded.deinit();
    const tables = loaded.compiled_music.tables;
    const facts = try audio.music.authored_scene_timing.validate(tables, .{});
    const map = try clock.Map.init(tables, 0, &.{}, tables.platforms[0]);
    // min legal slope is 3 frames/tick; retain an independent hard output cap.
    if (facts.loop_ticks > 128000) return error.ResourceLimitExceeded;
    const frames = try a.alloc(u64, @intCast(facts.loop_ticks + 1));
    defer a.free(frames);
    for (frames, 0..) |*frame, tick| frame.* = try map.frameAtTick(@intCast(tick));
    const Grid = struct { tick: u64, frame: u64, ordinal: u64 };
    const beats = try a.alloc(Grid, tables.beats.len);
    defer a.free(beats);
    const bars = try a.alloc(Grid, tables.bars.len);
    defer a.free(bars);
    for (tables.beats, beats) |g, *out| out.* = .{ .tick = g.tick, .frame = g.frame, .ordinal = g.ordinal };
    for (tables.bars, bars) |g, *out| out.* = .{ .tick = g.tick, .frame = g.frame, .ordinal = g.ordinal };
    return std.json.Stringify.valueAlloc(a, .{ .schema = "bugu.sme.authored-timing-witness/v1", .source_sha256 = scene.Hash.of(project_bytes), .bank_sha256 = scene.Hash.of(bank_bytes), .timing_sha256 = scene.Hash.of(timing_bytes), .tempo_id = scene.Id{ .value = facts.tempo_id }, .loop_ticks = facts.loop_ticks, .loop_frames = facts.loop_frames, .tick_frames = frames, .beats = beats, .bars = bars }, .{});
}

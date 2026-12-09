//! Pure bounded scene-bundle contracts. Static inspection is not runtime admission.
//! No filesystem, Worker, compiler, private bank import, or raw runtime access.
const std = @import("std");
const audio = @import("bugu_audio");
const host = @import("sme-scene-script-host");
const rt = audio.runtime;
pub const author_schema = "bugu.sme.scene-author/v1";
pub const author_schema_v2 = "bugu.sme.scene-author/v2";
pub const bundle_schema_v2 = "bugu.sme.scene-bundle/v2";
pub const bundle_schema = "bugu.sme.scene-bundle/v1";
pub const bank_filename = "bank.smebank";
pub const script_filename = "scene-script.json";
pub const manifest_filename = "manifest.json";
pub const max_manifest_bytes: usize = 64 * 1024;
pub const max_bank_bytes: usize = 16 * 1024 * 1024;
pub const max_script_bytes: usize = 16 * 1024;
pub const Diagnostic = struct {
    field: [256]u8 = @splat(0), len: usize = 0, code: []const u8 = "",
    pub fn path(self: *const Diagnostic) []const u8 { return self.field[0..self.len]; }
};
fn bad(diag: ?*Diagnostic, field: []const u8, code: []const u8) error{InvalidSceneBundle} {
    if (diag) |d| { d.len = @min(field.len, d.field.len); @memcpy(d.field[0..d.len], field[0..d.len]); d.code = code; }
    return error.InvalidSceneBundle;
}
pub const SceneSpec = struct { label: []const u8, state: []const u8 };
pub const Spec = struct { schema: []const u8 = author_schema, scenes: [4]SceneSpec, transitions: [4][]const u8, script: []const u8 };
pub const SourceProvenance = struct { sound_id: u64, path: []const u8, bytes: u64, sha256: [64]u8 };
pub const Provenance = struct { project_sha256: [64]u8, sources: [16]SourceProvenance };
pub const Source = struct { sound_id: u64, segment_id: u64, layer_id: u64, frames: u64, channels: u16, source_sha256: [64]u8 };
pub const Resolved = struct {
    catalog: host.Catalog, state_ids: [4]audio.music.MusicStateId, transition_ids: [4]u64,
    segment_ids: [4]u64, exit_frames: [4]u64, sources: [16]Source,
    variable_tracks: bool, source_count: usize,
    admission: rt.virtual_voice.Admission,
    content_sha256: [64]u8, platform_profile_sha256: [64]u8,
};
pub fn digest(data: []const u8) [64]u8 { var result: [32]u8 = undefined; std.crypto.hash.sha2.Sha256.hash(data, &result, .{}); return std.fmt.bytesToHex(result, .lower); }
fn validHash(value: []const u8) bool { if (value.len != 64) return false; for (value) |c| if (!(c >= '0' and c <= '9') and !(c >= 'a' and c <= 'f')) return false; return true; }
fn nameValid(value: []const u8) bool {
    if (value.len == 0 or value.len > 255 or !std.unicode.utf8ValidateSlice(value)) return false;
    for (value) |c| if (c < 32 or c == 127) return false;
    return true;
}
/// Lexical contract only. IO owners must also use handle-bound nofollow opens.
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
fn indexed(buffer: *[128]u8, comptime prefix: []const u8, index: usize, comptime suffix: []const u8) []const u8 { return std.fmt.bufPrint(buffer, prefix ++ "[{d}]" ++ suffix, .{index}) catch unreachable; }
fn validateSpec(spec: *const Spec, diag: ?*Diagnostic) !void {
    if (!std.mem.eql(u8, spec.schema, author_schema) and !std.mem.eql(u8, spec.schema, author_schema_v2)) return bad(diag, "schema", "unsupported_version");
    if (!validatePath(spec.script)) return bad(diag, "script", "unsafe_relative_path");
    var labels: [4]host.Scene = undefined;
    var field: [128]u8 = undefined;
    for (spec.scenes, 0..) |scene, i| {
        if (!nameValid(scene.state)) return bad(diag, indexed(&field, "scenes", i, ".state"), "invalid_name");
        if (scene.label.len == 0 or scene.label.len > 32) return bad(diag, indexed(&field, "scenes", i, ".label"), "invalid_label");
        for (scene.label) |c| if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '_') return bad(diag, indexed(&field, "scenes", i, ".label"), "invalid_label");
        labels[i] = .{ .name = scene.label, .state = @enumFromInt(i + 1) };
        for (spec.scenes[0..i]) |prior| {
            if (std.mem.eql(u8, prior.label, scene.label)) return bad(diag, indexed(&field, "scenes", i, ".label"), "duplicate_label");
            if (std.mem.eql(u8, prior.state, scene.state)) return bad(diag, indexed(&field, "scenes", i, ".state"), "duplicate_state");
        }
        if (!nameValid(spec.transitions[i])) return bad(diag, indexed(&field, "transitions", i, ""), "invalid_name");
        for (spec.transitions[0..i]) |prior| if (std.mem.eql(u8, prior, spec.transitions[i])) return bad(diag, indexed(&field, "transitions", i, ""), "duplicate_transition");
    }
    _ = try host.Catalog.init(labels);
}
fn fields(value: std.json.Value, allowed: []const []const u8, path: []const u8, diag: ?*Diagnostic) !void {
    if (value != .object) return bad(diag, path, "object_required");
    var it = value.object.iterator();
    while (it.next()) |entry| {
        var known = false;
        for (allowed) |key| if (std.mem.eql(u8, key, entry.key_ptr.*)) { known = true; break; };
        if (!known) { var buffer: [256]u8 = undefined; const full = std.fmt.bufPrint(&buffer, "{s}.{s}", .{ path, entry.key_ptr.* }) catch path; return bad(diag, full, "unknown_field"); }
    }
    for (allowed) |key| if (!value.object.contains(key)) { var buffer: [256]u8 = undefined; const full = std.fmt.bufPrint(&buffer, "{s}.{s}", .{path,key}) catch path; return bad(diag, full, "missing_field"); };
}
fn stringFields(value: std.json.Value, keys: []const []const u8, prefix: []const u8, diag: ?*Diagnostic) !void {
    for (keys) |key| if (value.object.get(key).? != .string) {
        var buffer: [256]u8 = undefined;
        const path = std.fmt.bufPrint(&buffer, "{s}.{s}", .{prefix,key}) catch prefix;
        return bad(diag, path, "string_required");
    };
}
fn shape(value: std.json.Value, manifest: bool, diag: ?*Diagnostic) !void {
    const roots: []const []const u8 = if (manifest) &[_][]const u8{ "schema", "profile", "quantum_frames", "fade_frames", "bank", "script", "scenes", "transitions", "project_sha256", "sources" } else &[_][]const u8{ "schema", "scenes", "transitions", "script" };
    try fields(value, roots, "$", diag);
    if (value.object.get("schema").? != .string) return bad(diag, "schema", "string_required");
    if (!manifest and value.object.get("script").? != .string) return bad(diag, "script", "string_required");
    const scenes = value.object.get("scenes").?;
    if (scenes != .array or scenes.array.items.len != 4) return bad(diag, "scenes", "four_scenes_required");
    var buffer: [128]u8 = undefined;
    for (scenes.array.items, 0..) |scene, i| {
        try fields(scene, if (manifest) &.{ "label", "state", "id" } else &.{ "label", "state" }, indexed(&buffer,"scenes",i,""), diag);
        if (scene.object.get("label").? != .string) return bad(diag, indexed(&buffer,"scenes",i,".label"), "string_required");
        if (scene.object.get("state").? != .string) return bad(diag, indexed(&buffer,"scenes",i,".state"), "string_required");
    }
    const edges = value.object.get("transitions").?;
    if (edges != .array or edges.array.items.len != 4) return bad(diag, "transitions", "four_transitions_required");
    if (!manifest) for (edges.array.items, 0..) |edge, i| { if (edge != .string) return bad(diag, indexed(&buffer,"transitions",i,""), "string_required"); };
    if (manifest) {
        try stringFields(value, &.{ "profile", "project_sha256" }, "$", diag);
        for (edges.array.items, 0..) |edge, i| {
            const path = indexed(&buffer,"transitions",i,"");
            try fields(edge, &.{ "name", "id" }, path, diag);
            try stringFields(edge, &.{ "name" }, path, diag);
        }
        for ([_][]const u8{ "bank", "script" }) |key| {
            try fields(value.object.get(key).?, &.{ "file", "bytes", "sha256" }, key, diag);
            try stringFields(value.object.get(key).?, &.{ "file", "sha256" }, key, diag);
        }
        const sources = value.object.get("sources").?;
        if (sources != .array or sources.array.items.len != 16) return bad(diag, "sources", "sixteen_sources_required");
        for (sources.array.items, 0..) |source, i| {
            const path = indexed(&buffer,"sources",i,"");
            try fields(source, &.{ "sound_id", "path", "bytes", "sha256" }, path, diag);
            try stringFields(source, &.{ "path", "sha256" }, path, diag);
        }
    }
}
pub fn parseSpec(allocator: std.mem.Allocator, data: []const u8, diag: ?*Diagnostic) !std.json.Parsed(Spec) {
    if (data.len > max_manifest_bytes) return bad(diag, "$", "spec_too_large");
    var tree = std.json.parseFromSlice(std.json.Value, allocator, data, .{ .duplicate_field_behavior = .@"error", .allocate = .alloc_always }) catch |err| return bad(diag, "$", @errorName(err));
    defer tree.deinit();
    try shape(tree.value, false, diag);
    var parsed = std.json.parseFromSlice(Spec, allocator, data, .{ .allocate = .alloc_always, .ignore_unknown_fields = false, .duplicate_field_behavior = .@"error" }) catch |err| return bad(diag, "$", @errorName(err));
    errdefer parsed.deinit();
    try validateSpec(&parsed.value, diag);
    return parsed;
}
fn bankString(tables: anytype, index: u32, diag: ?*Diagnostic) ![]const u8 {
    if (index >= tables.strings.len) return bad(diag, "bank.strings", "invalid_index");
    const range = tables.strings[index].bytes;
    if (range.first > tables.string_data.len or range.count > tables.string_data.len - range.first) return bad(diag, "bank.strings", "invalid_range");
    return tables.string_data[range.first..][0..range.count];
}
fn findName(tables: anytype, records: anytype, wanted: []const u8, field: []const u8, diag: ?*Diagnostic) !usize {
    var found: ?usize = null;
    for (records, 0..) |record, i| if (std.mem.eql(u8, try bankString(tables, record.key.name, diag), wanted)) {
        if (found != null) return bad(diag, field, "ambiguous_bank_name");
        found = i;
    };
    return found orelse return bad(diag, field, "unknown_bank_name");
}
/// Resolves real names/table relations; does not claim runtime load readiness.
pub fn resolve(allocator: std.mem.Allocator, spec: *const Spec, loaded: *const audio.assets.LoadedBank, script_data: []const u8, diag: ?*Diagnostic) !Resolved {
    try validateSpec(spec, diag);
    if (script_data.len > max_script_bytes) return bad(diag, "script", "script_too_large");
    const bank = switch (loaded.*) { .compiled_music => |*value| value, else => return bad(diag, "bank", "compiled_music_required") };
    const t = bank.tables;
    const variable_tracks = std.mem.eql(u8, spec.schema, author_schema_v2);
    if (t.states.len != 4 or t.transitions.len != 4 or t.segments.len != 4 or t.sounds.len != 16 or (if (variable_tracks) t.layers.len < 4 or t.layers.len > 16 else t.layers.len != 16) or t.selectors.len != 4 or t.candidates.len != 4 or t.transition_paths.len != 4) return bad(diag, "bank", "bounded_scene_shape_required");
    if (bank.metadata.initial_state >= 4 or bank.metadata.profile >= t.platforms.len) return bad(diag, "bank.metadata", "invalid_index");
    var result: Resolved = undefined;
    result.variable_tracks = variable_tracks;
    result.source_count = 0;
    var state_indices: [4]usize = undefined;
    var segment_indices: [4]u32 = undefined;
    var scenes: [4]host.Scene = undefined;
    var field: [128]u8 = undefined;
    var sounds_seen: u16 = 0;
    for (spec.scenes, 0..) |scene, i| {
        const state_index = try findName(t, t.states, scene.state, indexed(&field, "scenes", i, ".state"), diag);
        state_indices[i] = state_index;
        if (i == 0 and state_index != bank.metadata.initial_state) return bad(diag, "scenes[0].state", "initial_state_mismatch");
        const state = t.states[state_index];
        if (state.selector >= t.selectors.len) return bad(diag, "bank.states.selector", "invalid_index");
        const selector = t.selectors[state.selector];
        if (selector.kind != .fixed or selector.candidates.count != 1 or selector.candidates.first >= t.candidates.len) return bad(diag, "bank.selectors", "fixed_single_candidate_required");
        const candidate = t.candidates[selector.candidates.first];
        if (candidate.segment >= t.segments.len or candidate.condition != std.math.maxInt(u32)) return bad(diag, "bank.candidates", "unconditional_segment_required");
        for (segment_indices[0..i]) |prior| if (prior == candidate.segment) return bad(diag, "bank.candidates", "duplicate_segment");
        segment_indices[i] = candidate.segment;
        const segment = t.segments[candidate.segment];
        if ((if (variable_tracks) segment.layers.count < 1 or segment.layers.count > 4 else segment.layers.count != 4) or segment.layers.first > t.layers.len or segment.layers.count > t.layers.len - segment.layers.first) return bad(diag, "bank.segments.layers", if (variable_tracks) "one_to_four_layers_required" else "four_layers_required");
        result.state_ids[i] = @enumFromInt(state.key.id);
        result.segment_ids[i] = segment.key.id;
        scenes[i] = .{ .name = scene.label, .state = result.state_ids[i] };
        for (t.layers[segment.layers.first..][0..segment.layers.count]) |layer| {
            if (!std.math.isFinite(layer.gain_db) or layer.gain_db < -60 or layer.gain_db > 0 or @floor(layer.gain_db) != layer.gain_db or layer.gain_curve != std.math.maxInt(u32)) return bad(diag, "bank.layers.gain_db", "bounded_static_attenuation_required");
            if (layer.segment != candidate.segment or layer.sound >= 16) return bad(diag, "bank.layers", "invalid_relation");
            const bit = @as(u16, 1) << @as(u4, @intCast(layer.sound));
            if (sounds_seen & bit != 0) return bad(diag, "bank.layers.sound", "duplicate_source");
            sounds_seen |= bit;
            const sound = t.sounds[layer.sound];
            if (sound.import_report >= t.import_reports.len) return bad(diag, "bank.sounds.import_report", "invalid_index");
            result.sources[result.source_count] = .{ .sound_id = sound.key.id, .segment_id = segment.key.id, .layer_id = layer.key.id, .frames = sound.frames, .channels = sound.channels, .source_sha256 = std.fmt.bytesToHex(t.import_reports[sound.import_report].source_hash, .lower) };
            result.source_count += 1;
        }
    }
    if (result.source_count != t.layers.len) return bad(diag, "bank.segments.layers", "unowned_layers");
    for (spec.transitions, 0..) |name, i| {
        const index = try findName(t, t.transitions, name, indexed(&field, "transitions", i, ""), diag);
        if (index != i) return bad(diag, indexed(&field, "transitions", i, ""), "authored_order_mismatch");
        const rule = t.transitions[index];
        if (rule.from != state_indices[i] or rule.to != state_indices[(i + 1) % 4]) return bad(diag, indexed(&field, "transitions", i, ""), "cycle_edge_mismatch");
        if (rule.paths.first != i or rule.paths.count != 1 or rule.overlap_frames != 6000) return bad(diag, "bank.transitions", "bounded_linear_path_required");
        const path = t.transition_paths[i];
        if (path.transition != i or path.source_exit >= t.cues.len or path.target_entry >= t.cues.len) return bad(diag, "bank.transition_paths", "invalid_relation");
        const exit = t.cues[path.source_exit];
        const entry = t.cues[path.target_entry];
        if (exit.segment != segment_indices[i] or entry.segment != segment_indices[(i + 1) % 4] or entry.frame != 0 or exit.tail_frames < 6000) return bad(diag, "bank.transition_paths", "source_target_cue_mismatch");
        result.transition_ids[i] = rule.key.id;
        result.exit_frames[i] = exit.frame;
    }
    result.catalog = try host.Catalog.init(scenes);
    const program = host.Program.parse(allocator, script_data, result.catalog) catch |err| return bad(diag, "script", @errorName(err));
    if (program.count != 10) return bad(diag, "script.actions", "two_cycles_required");
    const platform = t.platforms[bank.metadata.profile];
    result.admission = rt.virtual_voice.admitWithPlatform(platform, .{ .platform_id = platform.key.id, .platform_hash = platform.profile_hash, .segment_resident_limit_bytes = platform.resident_limit_bytes, .max_real_voices = 8, .max_virtual_voices = 0, .max_groups = 8, .max_stingers = 0, .resident_budget_bytes = 64 * 1024 * 1024, .stream_budget_bytes = 192 * 1024 * 1024 }) catch |err| return bad(diag, "bank.platform", @errorName(err));
    result.content_sha256 = std.fmt.bytesToHex(bank.content_hash, .lower);
    result.platform_profile_sha256 = std.fmt.bytesToHex(platform.profile_hash, .lower);
    return result;
}

const Payload = struct { file: []const u8, bytes: u64, sha256: []const u8 };
const ManifestScene = struct { label: []const u8, state: []const u8, id: u64 };
const ManifestEdge = struct { name: []const u8, id: u64 };
const ManifestSource = struct { sound_id: u64, path: []const u8, bytes: u64, sha256: []const u8 };
pub const Manifest = struct {
    schema: []const u8, profile: []const u8, quantum_frames: u32, fade_frames: u32,
    bank: Payload, script: Payload, scenes: [4]ManifestScene, transitions: [4]ManifestEdge,
    project_sha256: []const u8, sources: [16]ManifestSource,
};
// The standard JSON decoder accepts numeric strings; external contract does not.
fn validateNumbers(value: std.json.Value, diag: ?*Diagnostic) !void {
    switch (value) {
        .object => |object| {
            var it = object.iterator();
            while (it.next()) |entry| {
                const key = entry.key_ptr.*;
                if (std.mem.eql(u8, key, "bytes") or std.mem.eql(u8, key, "id") or std.mem.eql(u8, key, "sound_id") or std.mem.eql(u8, key, "quantum_frames") or std.mem.eql(u8, key, "fade_frames")) {
                    // u64 identifiers above maxInt(i64) are stored as number_string
                    // by std.json.Value; lexical digits are still actual JSON numbers.
                    switch (entry.value_ptr.*) {
                        .integer => |n| if (n < 0) return bad(diag, key, "unsigned_integer_required"),
                        .number_string => |n| { for (n) |c| if (c < '0' or c > '9') return bad(diag, key, "unsigned_integer_required"); },
                        else => return bad(diag, key, "unsigned_integer_required"),
                    }
                }
                try validateNumbers(entry.value_ptr.*, diag);
            }
        },
        .array => |array| for (array.items) |item| try validateNumbers(item, diag),
        else => {},
    }
}
pub fn parseManifest(allocator: std.mem.Allocator, data: []const u8, diag: ?*Diagnostic) !std.json.Parsed(Manifest) {
    if (data.len > max_manifest_bytes) return bad(diag, "$", "manifest_too_large");
    var value = std.json.parseFromSlice(std.json.Value, allocator, data, .{ .duplicate_field_behavior = .@"error", .allocate = .alloc_always }) catch |err| return bad(diag, "$", @errorName(err));
    defer value.deinit();
    try shape(value.value, true, diag);
    try validateNumbers(value.value, diag);
    var parsed = std.json.parseFromSlice(Manifest, allocator, data, .{ .ignore_unknown_fields = false, .duplicate_field_behavior = .@"error", .allocate = .alloc_always }) catch |err| return bad(diag, "$", @errorName(err));
    errdefer parsed.deinit();
    try validateManifest(&parsed.value, diag);
    return parsed;
}
fn validateManifest(manifest: *const Manifest, diag: ?*Diagnostic) !void {
    const variable_tracks = std.mem.eql(u8, manifest.schema, bundle_schema_v2);
    if (!std.mem.eql(u8, manifest.schema, bundle_schema) and !variable_tracks) return bad(diag, "schema", "unsupported_version");
    if (!std.mem.eql(u8, manifest.profile, if (variable_tracks) "owned_scene_cycle_v2" else "owned_scene_cycle_v1") or manifest.quantum_frames != 256 or manifest.fade_frames != 6000) return bad(diag, "profile", "unsupported_profile");
    if (!std.mem.eql(u8, manifest.bank.file, bank_filename) or !std.mem.eql(u8, manifest.script.file, script_filename)) return bad(diag, "files", "fixed_bundle_names_required");
    if (manifest.bank.bytes == 0 or manifest.bank.bytes > max_bank_bytes) return bad(diag, "bank.bytes", "bank_byte_budget");
    if (manifest.script.bytes == 0 or manifest.script.bytes > max_script_bytes) return bad(diag, "script.bytes", "script_byte_budget");
    if (!validHash(manifest.bank.sha256)) return bad(diag, "bank.sha256", "invalid_sha256");
    if (!validHash(manifest.script.sha256)) return bad(diag, "script.sha256", "invalid_sha256");
    if (!validHash(manifest.project_sha256)) return bad(diag, "project_sha256", "invalid_sha256");
    var spec: Spec = .{ .schema = if (std.mem.eql(u8, manifest.schema, bundle_schema_v2)) author_schema_v2 else author_schema, .scenes = undefined, .transitions = undefined, .script = script_filename };
    var field: [128]u8 = undefined;
    for (manifest.scenes, manifest.transitions, 0..) |scene, edge, i| {
        spec.scenes[i] = .{ .label = scene.label, .state = scene.state };
        spec.transitions[i] = edge.name;
        if (scene.id == 0 or edge.id == 0) return bad(diag, indexed(&field, "scenes", i, ".id"), "zero_id");
    }
    try validateSpec(&spec, diag);
    for (manifest.sources, 0..) |source, i| {
        if (!validatePath(source.path)) return bad(diag, indexed(&field, "sources", i, ".path"), "unsafe_relative_path");
        if (source.sound_id == 0 or source.bytes == 0 or !validHash(source.sha256)) return bad(diag, indexed(&field, "sources", i, ""), "invalid_source_provenance");
        for (manifest.sources[0..i]) |prior| {
            if (prior.sound_id == source.sound_id) return bad(diag, indexed(&field, "sources", i, ".sound_id"), "duplicate_sound_id");
            if (std.mem.eql(u8, prior.path, source.path) and (prior.bytes != source.bytes or !std.mem.eql(u8, prior.sha256, source.sha256))) return bad(diag, indexed(&field, "sources", i, ".path"), "inconsistent_shared_source");
        }
    }
}
pub fn verifyPayloads(manifest: *const Manifest, bank_data: []const u8, script_data: []const u8, diag: ?*Diagnostic) !void {
    try validateManifest(manifest, diag);
    if (bank_data.len > max_bank_bytes or bank_data.len != manifest.bank.bytes) return bad(diag, "bank.bytes", "size_mismatch");
    if (script_data.len > max_script_bytes or script_data.len != manifest.script.bytes) return bad(diag, "script.bytes", "size_mismatch");
    if (!std.mem.eql(u8, &digest(bank_data), manifest.bank.sha256)) return bad(diag, "bank.sha256", "hash_mismatch");
    if (!std.mem.eql(u8, &digest(script_data), manifest.script.sha256)) return bad(diag, "script.sha256", "hash_mismatch");
}
fn verifyProvenance(manifest: *const Manifest, loaded: *const audio.assets.LoadedBank, diag: ?*Diagnostic) !void {
    const bank = switch (loaded.*) { .compiled_music => |*value| value, else => return bad(diag, "bank", "compiled_music_required") };
    const tables = bank.tables;
    if (tables.sounds.len != 16) return bad(diag, "sources", "sixteen_catalog_sources_required");
    // Bind the complete retained media catalog, including inactive V2 sounds.
    var used: u16 = 0;
    for (manifest.sources, 0..) |source, i| {
        var found = false;
        for (tables.sounds, 0..) |actual, j| {
            const bit = @as(u16, 1) << @as(u4, @intCast(j));
            if (actual.import_report >= tables.import_reports.len) return bad(diag, "bank.sounds.import_report", "invalid_index");
            const hash = std.fmt.bytesToHex(tables.import_reports[actual.import_report].source_hash, .lower);
            if (used & bit == 0 and source.sound_id == actual.key.id and std.mem.eql(u8, source.sha256, &hash)) { used |= bit; found = true; break; }
        }
        if (!found) { var field: [128]u8 = undefined; return bad(diag, indexed(&field, "sources", i, ".sha256"), "bank_import_hash_mismatch"); }
    }
}
pub fn inspectVerified(allocator: std.mem.Allocator, manifest_data: []const u8, bank_data: []const u8, script_data: []const u8, diag: ?*Diagnostic) !Resolved {
    var parsed = try parseManifest(allocator, manifest_data, diag);
    defer parsed.deinit();
    const manifest = &parsed.value;
    try verifyPayloads(manifest, bank_data, script_data, diag);
    // Single source of truth: never accept an unrelated caller-supplied bank.
    const Bank = @FieldType(audio.assets.LoadedBank, "compiled_music");
    var loaded: audio.assets.LoadedBank = .{ .compiled_music = Bank.load(allocator, bank_data) catch |err| return bad(diag, "bank", @errorName(err)) };
    defer loaded.deinit();
    var spec: Spec = .{ .schema = if (std.mem.eql(u8, manifest.schema, bundle_schema_v2)) author_schema_v2 else author_schema, .scenes = undefined, .transitions = undefined, .script = script_filename };
    for (manifest.scenes, manifest.transitions, 0..) |scene, edge, i| { spec.scenes[i] = .{ .label = scene.label, .state = scene.state }; spec.transitions[i] = edge.name; }
    const resolved = try resolve(allocator, &spec, &loaded, script_data, diag);
    var field: [128]u8 = undefined;
    for (manifest.scenes, manifest.transitions, 0..) |scene, edge, i| {
        if (scene.id != resolved.state_ids[i].value()) return bad(diag, indexed(&field, "scenes", i, ".id"), "bank_id_mismatch");
        if (edge.id != resolved.transition_ids[i]) return bad(diag, indexed(&field, "transitions", i, ".id"), "bank_id_mismatch");
    }
    try verifyProvenance(manifest, &loaded, diag);
    return resolved;
}
pub fn encodeManifest(allocator: std.mem.Allocator, spec: *const Spec, resolved: *const Resolved, bank_data: []const u8, script_data: []const u8, provenance: *const Provenance, diag: ?*Diagnostic) ![]u8 {
    try validateSpec(spec, diag);
    const bank_hash = digest(bank_data);
    const script_hash = digest(script_data);
    var manifest: Manifest = .{
        .schema = if (resolved.variable_tracks) bundle_schema_v2 else bundle_schema, .profile = if (resolved.variable_tracks) "owned_scene_cycle_v2" else "owned_scene_cycle_v1", .quantum_frames = 256, .fade_frames = 6000,
        .bank = .{ .file = bank_filename, .bytes = bank_data.len, .sha256 = &bank_hash },
        .script = .{ .file = script_filename, .bytes = script_data.len, .sha256 = &script_hash },
        .scenes = undefined, .transitions = undefined, .project_sha256 = &provenance.project_sha256, .sources = undefined,
    };
    for (spec.scenes, spec.transitions, 0..) |scene, edge, i| {
        manifest.scenes[i] = .{ .label = scene.label, .state = scene.state, .id = resolved.state_ids[i].value() };
        manifest.transitions[i] = .{ .name = edge, .id = resolved.transition_ids[i] };
    }
    for (&provenance.sources, 0..) |*source, i| manifest.sources[i] = .{ .sound_id = source.sound_id, .path = source.path, .bytes = source.bytes, .sha256 = &source.sha256 };
    try verifyPayloads(&manifest, bank_data, script_data, diag);
    if (resolved.variable_tracks != std.mem.eql(u8, spec.schema, author_schema_v2)) return bad(diag, "schema", "resolved_version_mismatch");
    const Bank = @FieldType(audio.assets.LoadedBank, "compiled_music");
    var loaded: audio.assets.LoadedBank = .{ .compiled_music = try Bank.load(allocator, bank_data) };
    defer loaded.deinit();
    try verifyProvenance(&manifest, &loaded, diag);
    const encoded = try std.json.Stringify.valueAlloc(allocator, manifest, .{ .whitespace = .indent_2 });
    errdefer allocator.free(encoded);
    if (encoded.len > max_manifest_bytes) return bad(diag, "$", "manifest_too_large");
    return encoded;
}

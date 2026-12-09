//! Explicit fixed-profile recipe -> ordinary author project. No runtime or fixture rewrite.
const std = @import("std");
const audio_api = @import("bugu_audio");
const project = @import("sme-author-project");
pub const pipeline = @import("sme-author-pipeline");
const import_project = @import("sme-author-import-project");
const importer = @import("sme-import");
const publication = @import("sme-author-publication");
const shared = @import("sme-scene-bundle");
const host = @import("sme-scene-script-host");
const wire = @import("sme-scene-graph-artifact-v3");
const graph_source = @import("sme-author-graph-source-v3");
pub const max_recipe_bytes: usize = 64 * 1024;
pub const max_source_bytes: usize = 16 * 1024 * 1024;
pub const recipe_schema = "bugu.sme.scene-recipe/v1";
pub const constant_recipe_schema = "bugu.sme.scene-recipe/constant-tempo-v1";
pub const fixed_meter_recipe_schema = "bugu.sme.scene-recipe/fixed-meter-v1";
pub const variable_recipe_schema = "bugu.sme.scene-recipe/v2";
pub const Timing = struct { sample_rate_hz: u32, channels: u32, loop_start: u64, loop_end: u64, entry_frame: u64, exit_frame: u64, fade_frames: u32, render_quantum: u32 };
pub const Stem = struct { name: []const u8, path: []const u8, license: []const u8 };
pub const Scene = struct { name: []const u8, stems: [4]Stem };
pub const Recipe = struct {
    schema: []const u8,
    profile: ?[]const u8 = null,
    bpm: ?u32 = null,
    bpm_unit: ?[]const u8 = null,
    meter_numerator: ?u32 = null,
    meter_denominator: ?u32 = null,
    beat_groups: ?[2]u32 = null,
    generation: u64,
    project_name: []const u8,
    timing: Timing,
    preview_preset: []const u8,
    scenes: [4]Scene,
    pub fn jsonStringify(self: Recipe, jw: anytype) !void {
        try jw.beginObject();
        inline for (std.meta.fields(Recipe)) |field| {
            const value = @field(self, field.name);
            if (comptime @typeInfo(field.type) == .optional) {
                if (value) |present| {
                    try jw.objectField(field.name);
                    try jw.write(present);
                }
            } else {
                try jw.objectField(field.name);
                try jw.write(value);
            }
        }
        try jw.endObject();
    }
};
pub const MediaFacts = struct { sample_rate_hz: u32, channels: u8, source_frames: u64 };
pub const Failure = struct { detail: shared.Diagnostic = .{}, compiler: pipeline.Failure = .{}, media: ?MediaFacts = null };
pub const Fault = enum { none, reserve, file_write, file_sync, publish };
pub const PublicationStatus = publication.PublicationStatus;
pub const Summary = struct { fixed_meter: ?wire.constant_tempo.FixedMeterFacts = null, constant_tempo: ?wire.constant_tempo.Facts = null, schema: []const u8 = "bugu.sme.create-scene-result/v1", scope: []const u8 = "ordinary_project_not_runtime_qualified", source_count: usize = 16, source_bytes: usize, recipe_sha256: [64]u8, project_sha256: [64]u8, spec_sha256: [64]u8, script_sha256: [64]u8 };
fn mark(f: *Failure, path: []const u8, code: []const u8) void {
    f.detail = .{};
    f.media = null;
    f.detail.len = @min(path.len, f.detail.field.len);
    @memcpy(f.detail.field[0..f.detail.len], path[0..f.detail.len]);
    f.detail.code = code;
}
fn bad(f: *Failure, path: []const u8, code: []const u8) error{InvalidSceneRecipe} {
    mark(f, path, code);
    return error.InvalidSceneRecipe;
}
fn same(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}
fn validName(name: []const u8) bool {
    if (name.len == 0 or name.len > 32 or !std.ascii.isAlphabetic(name[0])) return false;
    for (name) |c| if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '_') return false;
    return true;
}
fn validPath(path: []const u8) bool {
    if (path.len == 0 or path.len > 1024 or path[0] == '/' or !std.unicode.utf8ValidateSlice(path)) return false;
    for (path) |c| if (c < 32 or c == 127 or c == '\\' or c == ':') return false;
    var parts = std.mem.splitScalar(u8, path, '/');
    while (parts.next()) |part| if (part.len == 0 or part.len > 255 or same(part, ".") or same(part, "..")) return false;
    return true;
}
pub fn validateRecipe(r: *const Recipe, f: *Failure) !void {
    if (!same(r.schema, recipe_schema) and !same(r.schema, variable_recipe_schema) and !same(r.schema, constant_recipe_schema) and !same(r.schema, fixed_meter_recipe_schema)) return bad(f, "schema", "unsupported_version");
    if (r.generation == 0) return bad(f, "generation", "positive_generation_required");
    if (!validName(r.project_name)) return bad(f, "project_name", "invalid_identifier");
    if (!same(r.preview_preset, "two-cycles-v1")) return bad(f, "preview_preset", "unsupported_preset");
    const selected = same(r.schema, constant_recipe_schema);
    const meter = same(r.schema, fixed_meter_recipe_schema);
    if (meter) {
        if (!same(r.profile orelse return bad(f, "profile", "explicit_profile_required"), wire.constant_tempo.fixed_meter_profile)) return bad(f, "profile", "unsupported_profile");
        if (r.bpm == null or r.bpm.? != 120) return bad(f, "bpm", "fixed_meter_bpm_required");
        if (!same(r.bpm_unit orelse return bad(f, "bpm_unit", "quarter_bpm_unit_required"), "quarter")) return bad(f, "bpm_unit", "quarter_bpm_unit_required");
        if (r.meter_numerator == null or r.meter_numerator.? != 6 or r.meter_denominator == null or r.meter_denominator.? != 8) return bad(f, "meter_numerator", "fixed_six_eight_required");
        if (r.beat_groups == null or !std.mem.eql(u32, &r.beat_groups.?, &.{ 3, 3 })) return bad(f, "beat_groups", "fixed_three_three_required");
    } else if (selected) {
        if (!same(r.profile orelse return bad(f, "profile", "explicit_profile_required"), wire.constant_tempo.profile)) return bad(f, "profile", "unsupported_profile");
        wire.constant_tempo.validateBpm(r.bpm orelse return bad(f, "bpm", "explicit_bpm_required")) catch return bad(f, "bpm", "unsupported_bpm");
    } else if (r.profile != null or r.bpm != null) return bad(f, "profile", "legacy_profile_fields_forbidden");
    if (!meter and (r.bpm_unit != null or r.meter_numerator != null or r.meter_denominator != null or r.beat_groups != null)) return bad(f, "meter_numerator", "legacy_meter_fields_forbidden");
    const timing = if (same(r.schema, fixed_meter_recipe_schema)) wire.constant_tempo.fixedMeterTiming() else try wire.constant_tempo.facts(r.bpm orelse 120);
    const expected: Timing = .{ .sample_rate_hz = 48000, .channels = 1, .loop_start = 0, .loop_end = timing.loop_frames, .entry_frame = 0, .exit_frame = timing.bar_frames, .fade_frames = 6000, .render_quantum = 256 };
    inline for (std.meta.fields(Timing)) |field| if (@field(r.timing, field.name) != @field(expected, field.name)) return bad(f, "timing." ++ field.name, "unsupported_fixed_profile");
    for (r.scenes, 0..) |scene, i| {
        var b: [256]u8 = undefined;
        if (!validName(scene.name)) return bad(f, try std.fmt.bufPrint(&b, "scenes[{d}].name", .{i}), "invalid_identifier");
        for (r.scenes[0..i]) |prior| if (same(prior.name, scene.name)) return bad(f, try std.fmt.bufPrint(&b, "scenes[{d}].name", .{i}), "duplicate_scene");
        for (scene.stems, 0..) |stem, j| {
            if (!validName(stem.name)) return bad(f, try std.fmt.bufPrint(&b, "scenes[{d}].stems[{d}].name", .{ i, j }), "invalid_identifier");
            for (scene.stems[0..j]) |prior| if (same(prior.name, stem.name)) return bad(f, try std.fmt.bufPrint(&b, "scenes[{d}].stems[{d}].name", .{ i, j }), "duplicate_stem");
            if (!validPath(stem.path)) return bad(f, try std.fmt.bufPrint(&b, "scenes[{d}].stems[{d}].path", .{ i, j }), "unsafe_relative_path");
            for (r.scenes, 0..) |other, oi| for (other.stems, 0..) |prior, oj| {
                if (oi * 4 + oj >= i * 4 + j) break;
                if (same(prior.path, stem.path)) return bad(f, try std.fmt.bufPrint(&b, "scenes[{d}].stems[{d}].path", .{ i, j }), "duplicate_media_path");
            };
            if (stem.license.len == 0 or stem.license.len > 1024 or !std.unicode.utf8ValidateSlice(stem.license)) return bad(f, try std.fmt.bufPrint(&b, "scenes[{d}].stems[{d}].license", .{ i, j }), "invalid_license_declaration");
            for (stem.license) |c| if (c < 32 or c == 127) return bad(f, try std.fmt.bufPrint(&b, "scenes[{d}].stems[{d}].license", .{ i, j }), "invalid_license_declaration");
        }
    }
}
// Check JSON token kinds before typed parsing (quoted integers are not accepted).
fn shape(comptime T: type, v: std.json.Value, path: []const u8, f: *Failure) error{InvalidSceneRecipe}!void {
    switch (@typeInfo(T)) {
        .optional => |o| {
            if (v == .null) return bad(f, path, "null_not_allowed");
            try shape(o.child, v, path, f);
        },
        .int => switch (v) {
            .integer => |n| {
                if (n < 0) return bad(f, path, "unsigned_integer_required");
                if (std.math.cast(T, n) == null) return bad(f, path, "integer_out_of_range");
            },
            .number_string => |n| {
                if (n.len == 0) return bad(f, path, "unsigned_integer_required");
                for (n) |c| if (c < '0' or c > '9') return bad(f, path, "unsigned_integer_required");
                _ = std.fmt.parseInt(T, n, 10) catch return bad(f, path, "integer_out_of_range");
            },
            else => return bad(f, path, "unsigned_integer_required"),
        },
        .pointer => {
            if (v != .string) return bad(f, path, "string_required");
        },
        .array => |a| {
            if (v != .array or v.array.items.len != a.len) return bad(f, path, "exactly_four_required");
            for (v.array.items, 0..) |item, i| {
                var b: [256]u8 = undefined;
                try shape(a.child, item, std.fmt.bufPrint(&b, "{s}[{d}]", .{ path, i }) catch path, f);
            }
        },
        .@"struct" => |s| {
            if (v != .object) return bad(f, path, "object_required");
            var it = v.object.iterator();
            while (it.next()) |item| {
                var known = false;
                inline for (s.fields) |field| if (same(field.name, item.key_ptr.*)) {
                    known = true;
                };
                if (!known) {
                    var b: [256]u8 = undefined;
                    return bad(f, std.fmt.bufPrint(&b, "{s}{s}{s}", .{ path, if (path.len == 0) "" else ".", item.key_ptr.* }) catch path, "unknown_field");
                }
            }
            inline for (s.fields) |field| {
                var b: [256]u8 = undefined;
                const p = std.fmt.bufPrint(&b, "{s}{s}{s}", .{ path, if (path.len == 0) "" else ".", field.name }) catch path;
                if (v.object.get(field.name)) |child| {
                    try shape(field.type, child, p, f);
                } else if (field.default_value_ptr == null) return bad(f, p, "missing_field");
            }
        },
        else => @compileError("unsupported recipe schema"),
    }
}
pub fn parseRecipe(a: std.mem.Allocator, data: []const u8, f: *Failure) !std.json.Parsed(Recipe) {
    f.* = .{};
    if (data.len == 0) return bad(f, "recipe", "empty_recipe");
    if (data.len > max_recipe_bytes) {
        mark(f, "recipe", "recipe_byte_limit");
        return error.ResourceLimitExceeded;
    }
    const tree = std.json.parseFromSlice(std.json.Value, a, data, .{ .allocate = .alloc_always, .duplicate_field_behavior = .@"error" }) catch |err| {
        mark(f, "recipe", @errorName(err));
        return err;
    };
    defer tree.deinit();
    try shape(Recipe, tree.value, "", f);
    if (tree.value.object.get("schema")) |schema_value| {
        if (schema_value == .string and !same(schema_value.string, constant_recipe_schema) and !same(schema_value.string, fixed_meter_recipe_schema) and (tree.value.object.contains("profile") or tree.value.object.contains("bpm"))) return bad(f, "profile", "legacy_profile_fields_forbidden");
    }
    if (tree.value.object.get("schema")) |sv| {
        if (sv == .string and !same(sv.string, fixed_meter_recipe_schema)) {
            for ([_][]const u8{ "bpm_unit", "meter_numerator", "meter_denominator", "beat_groups" }) |field| if (tree.value.object.contains(field)) return bad(f, field, "legacy_meter_fields_forbidden");
        }
    }
    const parsed = std.json.parseFromSlice(Recipe, a, data, .{ .allocate = .alloc_always, .duplicate_field_behavior = .@"error", .ignore_unknown_fields = false }) catch |err| {
        mark(f, "recipe", @errorName(err));
        return err;
    };
    errdefer parsed.deinit();
    try validateRecipe(&parsed.value, f);
    return parsed;
}
fn append(a: std.mem.Allocator, list: *std.ArrayList(u8), comptime fmt: []const u8, args: anytype) !void {
    const s = try std.fmt.allocPrint(a, fmt, args);
    defer a.free(s);
    try list.appendSlice(a, s);
}
fn entity(a: std.mem.Allocator, kind: []const u8, index: usize, name: []const u8) ![]u8 {
    return std.fmt.allocPrint(a, "{s}-{d}-{s}", .{ kind, index, name });
}
/// All interpolated TOML strings are validated ASCII identifiers. Paths and
/// license text never enter TOML: destinations are ordinal audio/ names.
pub fn generateProject(a: std.mem.Allocator, r: *const Recipe) ![]u8 {
    var f: Failure = .{};
    try validateRecipe(r, &f);
    // Two ordinary-parser passes, no fixture and no textual hash replacement.
    // The profile hash includes the actual interned platform name index.
    const provisional = try renderProject(a, r, "0000000000000000000000000000000000000000000000000000000000000000");
    defer a.free(provisional);
    var parsed = try project.parse(a, provisional);
    defer parsed.deinit();
    const platforms = parsed.sourceAST().tables.platforms;
    if (platforms.len != 1) return error.InvalidSceneRecipe;
    const digest = audio_api.runtime.virtual_voice.platformHash(platforms[0]);
    const hex = std.fmt.bytesToHex(digest, .lower);
    const result = try renderProject(a, r, &hex);
    errdefer a.free(result);
    var final = try project.parse(a, result);
    defer final.deinit();
    const tables = final.sourceAST().tables;
    if (tables.platforms.len != 1 or tables.states.len != 4 or tables.segments.len != 4 or tables.sounds.len != 16 or tables.layers.len != 16 or tables.transitions.len != 4 or tables.transition_paths.len != 4) return error.InvalidSceneRecipe;
    const actual = tables.platforms[0];
    if (!std.mem.eql(u8, &actual.profile_hash, &audio_api.runtime.virtual_voice.platformHash(actual))) return error.InvalidSceneRecipe;
    return result;
}
fn renderProject(a: std.mem.Allocator, r: *const Recipe, profile_hash: []const u8) ![]u8 {
    const timing = if (same(r.schema, fixed_meter_recipe_schema)) wire.constant_tempo.fixedMeterTiming() else try wire.constant_tempo.facts(r.bpm orelse 120);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    try append(a, &out, "schema=\"bugu.music.source/v1\"\ngeneration={d}\ninitial_state=\"{s}\"\nprofile=\"lantern-owned-stage-v1\"\nrequired_capabilities=[\"core\",\"tempo\",\"selection\",\"transitions\",\"bus\",\"streaming\"]\n\n", .{ r.generation, r.scenes[0].name });
    // Immutable platform identity and the corresponding unchanged limits.
    try append(a, &out, "[[platforms]]\nid=\"lantern-owned-stage-v1\"\nprofile_hash=\"{s}\"\nresident_limit_bytes=16777216\nmax_bank_bytes=16777216\nmax_blob_bytes=8388608\nmax_chunk_bytes=262144\nmax_table_records=4096\nmax_grid_entries=1048576\nmax_tempo_spans=65536\nmax_logic_instructions=4096\nmax_logic_stack=64\nmax_planner_phases=64\nmax_planner_candidates=4096\nmax_fill_steps=16\nmax_required_chunks=256\nplanner_minimum_window_frames=512\n\n", .{profile_hash});
    try append(a, &out, "[[themes]]\nid=\"{s}\"\ninitial_segment=\"segment-0-{s}\"\n\n", .{ r.project_name, r.scenes[0].name });
    try append(a, &out, "[[buses]]\nid=\"music\"\nlayout=\"mono\"\nchannel_mask=4\n\n[[tempos]]\nid=\"fixed-{d}\"\nppq=960\nspans={{first=0,count=1}}\nloop_present=true\nloop_start_tick=0\nloop_end_tick={d}\n\n[[tempo_spans]]\nid=\"steady-{d}\"\nend_tick={d}\nstart_milli_bpm={d}\nend_milli_bpm={d}\nnumerator={d}\ndenominator={d}\n", .{ timing.bpm, timing.loop_ticks, timing.bpm, timing.loop_ticks, timing.bpm * 1000, timing.bpm * 1000, timing.meter_numerator, timing.meter_denominator });
    if (same(r.schema, fixed_meter_recipe_schema)) try out.appendSlice(a, "groups={first=0,count=2}\n\n[[beat_groups]]\nid=\"fixed-meter-group-a\"\nvalue=3\n\n[[beat_groups]]\nid=\"fixed-meter-group-b\"\nvalue=3\n");
    try out.appendSlice(a, "\n");
    for (r.scenes, 0..) |scene, i| for (scene.stems, 0..) |stem, j| try append(a, &out, "[[sounds]]\nid=\"sound-{d}-{s}\"\nsource=\"audio/stem-{d}-{s}.wav\"\nlayout=\"mono\"\nchannels=1\nchannel_mask=4\n\n", .{ i * 4 + j, stem.name, i * 4 + j, stem.name });
    for (r.scenes, 0..) |scene, i| try append(a, &out, "[[states]]\nid=\"{s}\"\nselector=\"selector-{d}-{s}\"\nrequired=true\n\n", .{ scene.name, i, scene.name });
    for (r.scenes, 0..) |scene, i| try append(a, &out, "[[selectors]]\nid=\"selector-{d}-{s}\"\nkind=\"fixed\"\ncandidates={{first={d},count=1}}\n\n", .{ i, scene.name, i });
    for (r.scenes, 0..) |scene, i| try append(a, &out, "[[candidates]]\nid=\"candidate-{d}-{s}\"\nsegment=\"segment-{d}-{s}\"\n\n", .{ i, scene.name, i, scene.name });
    for (r.scenes, 0..) |scene, i| try append(a, &out, "[[segments]]\nid=\"segment-{d}-{s}\"\ntheme=\"{s}\"\ntempo=\"fixed-{d}\"\nstorage=\"streaming\"\nlayers={{first={d},count=4}}\ncues={{first={d},count=2}}\nloop_start=0\nloop_end={d}\n\n", .{ i, scene.name, r.project_name, timing.bpm, i * 4, i * 2, timing.loop_frames });
    for (r.scenes, 0..) |scene, i| for (scene.stems, 0..) |stem, j| try append(a, &out, "[[layers]]\nid=\"layer-{d}-{s}\"\nsegment=\"segment-{d}-{s}\"\nsound=\"sound-{d}-{s}\"\nbus=\"music\"\ngain_db=0\nrequired=true\n\n", .{ i * 4 + j, stem.name, i, scene.name, i * 4 + j, stem.name });
    for (r.scenes, 0..) |scene, i| try append(a, &out, "[[cues]]\nid=\"entry-{d}-{s}\"\nsegment=\"segment-{d}-{s}\"\nkind=\"entry\"\ntick=0\n\n[[cues]]\nid=\"exit-{d}-{s}\"\nsegment=\"segment-{d}-{s}\"\nkind=\"exit\"\ntick={d}\ntail_frames=6000\n\n", .{ i, scene.name, i, scene.name, i, scene.name, i, scene.name, timing.bar_ticks });
    // The existing bank grammar requires the bounded zero-step sentinel fill.
    try append(a, &out, "[[fills]]\nid=\"unused-zero-step\"\nsource_exit=\"exit-3-{s}\"\ntarget_entry=\"entry-0-{s}\"\nsteps={{first=0,count=0}}\n\n", .{ r.scenes[3].name, r.scenes[0].name });
    for (r.scenes, 0..) |scene, i| {
        const n = (i + 1) % 4;
        const next = r.scenes[n];
        try append(a, &out, "[[transitions]]\nid=\"edge-{d}-{s}\"\nauthored_order={d}\nfrom=\"{s}\"\nto=\"{s}\"\nselector=\"selector-{d}-{s}\"\nsource_exit=\"exit-{d}-{s}\"\ntarget_entry=\"entry-{d}-{s}\"\nsync=\"authored_exit_cue\"\nfallback=\"reject\"\ncompatibility=24\nfade_ticks={d}\noverlap_frames=6000\npaths={{first={d},count=1}}\n\n", .{ i, scene.name, i, scene.name, next.name, n, next.name, i, scene.name, n, next.name, timing.fade_ticks, i });
    }
    for (r.scenes, 0..) |scene, i| {
        const n = (i + 1) % 4;
        try append(a, &out, "[[transition_paths]]\nid=\"path-{d}-{s}\"\ntransition=\"edge-{d}-{s}\"\nsource_exit=\"exit-{d}-{s}\"\ntarget_entry=\"entry-{d}-{s}\"\nhandoff=\"continuous\"\n\n", .{ i, scene.name, i, scene.name, i, scene.name, n, r.scenes[n].name });
    }
    return out.toOwnedSlice(a);
}
pub fn generateSpec(a: std.mem.Allocator, r: *const Recipe) ![]u8 {
    var f: Failure = .{};
    try validateRecipe(r, &f);
    if (same(r.schema, fixed_meter_recipe_schema)) return std.json.Stringify.valueAlloc(a, .{ .schema = wire.policy_schema, .profile = wire.constant_tempo.fixed_meter_profile, .generator = wire.constant_tempo.fixed_meter_generator, .default_route = wire.default_route, .bpm = @as(u32, 120), .bpm_unit = "quarter", .meter_numerator = @as(u32, 6), .meter_denominator = @as(u32, 8), .beat_groups = [2]u32{ 3, 3 } }, .{});
    if (same(r.schema, constant_recipe_schema)) return std.json.Stringify.valueAlloc(a, .{ .schema = wire.policy_schema, .profile = wire.constant_tempo.profile, .generator = wire.constant_tempo.generator, .default_route = wire.default_route, .bpm = r.bpm.? }, .{});
    var spec: shared.Spec = .{ .schema = if (same(r.schema, variable_recipe_schema)) "bugu.sme.scene-author/v2" else shared.author_schema, .scenes = undefined, .transitions = undefined, .script = "scene-script.json" };
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    for (r.scenes, 0..) |scene, i| {
        spec.scenes[i] = .{ .label = scene.name, .state = scene.name };
        spec.transitions[i] = try entity(arena.allocator(), "edge", i, scene.name);
    }
    const data = try std.json.Stringify.valueAlloc(a, spec, .{ .whitespace = .indent_2 });
    errdefer a.free(data);
    const parsed = try shared.parseSpec(a, data, &f.detail);
    parsed.deinit();
    return data;
}
pub fn generateScript(a: std.mem.Allocator, r: *const Recipe) ![]u8 {
    var f: Failure = .{};
    try validateRecipe(r, &f);
    if (same(r.schema, constant_recipe_schema) or same(r.schema, fixed_meter_recipe_schema)) {
        const text = try generateProject(a, r);
        defer a.free(text);
        var parsed = try project.parse(a, text);
        defer parsed.deinit();
        const policy_bytes = try generateSpec(a, r);
        defer a.free(policy_bytes);
        const policy = try wire.Policy.parseSupported(a, policy_bytes);
        const projection = try graph_source.profileSupported(parsed.sourceAST(), policy, null);
        var timings: [8]wire.cue_timing.State = undefined;
        const artifact = try wire.generateSupportedArtifact(a, &projection.graph, null, &policy, wire.exactBytesHash(text), graph_source.cueTimings(&projection, &timings));
        return a.dupe(u8, artifact.script.bytes());
    }
    const Action = struct { action_id: u32, at_frame: u64, deadline_frame: u64, operation: []const u8, scene: ?[]const u8, expected: []const u8 = "executed" };
    var actions: [10]Action = undefined;
    actions[0] = .{ .action_id = 1, .at_frame = 0, .deadline_frame = 16384, .operation = "start", .scene = r.scenes[0].name };
    for (1..9) |i| {
        const at = 49152 + (i - 1) * 96000;
        actions[i] = .{ .action_id = @intCast(i + 1), .at_frame = at, .deadline_frame = at + 120064, .operation = "state", .scene = r.scenes[i % 4].name };
    }
    actions[9] = .{ .action_id = 10, .at_frame = 819200, .deadline_frame = 870144, .operation = "stop", .scene = null };
    const data = try std.json.Stringify.valueAlloc(a, .{ .schema = host.schema, .actions = actions }, .{ .whitespace = .indent_2 });
    errdefer a.free(data);
    // Pure script grammar uses temporary typed IDs, never claimed as bank IDs.
    var scenes: [4]host.Scene = undefined;
    for (r.scenes, 0..) |scene, i| scenes[i] = .{ .name = scene.name, .state = @enumFromInt(i + 1) };
    _ = try host.Program.parse(a, data, try host.Catalog.init(scenes));
    return data;
}
const CapturedSource = struct { original_path: []const u8, destination: []const u8, bytes: []const u8 };
const Capture = struct {
    entries: []const CapturedSource,
    fn read(raw: *anyopaque, a: std.mem.Allocator, source: pipeline.compiler.SoundSource, cap: usize) pipeline.media.Error![]u8 {
        const self: *const Capture = @ptrCast(@alignCast(raw));
        for (self.entries) |entry| if (same(source.path, entry.original_path)) {
            if (entry.bytes.len > cap) return error.ResourceLimitExceeded;
            return a.dupe(u8, entry.bytes);
        };
        return error.SourceReadFailed;
    }
};
const ProvenanceSource = struct { scene: []const u8, stem: []const u8, sound: []const u8, original_path: []const u8, path: []const u8, bytes: usize, sha256: [64]u8, license: []const u8 };
/// Owned identities and facts from the same immutable capture used for import.
/// This report is not authorization to publish a later, changed input snapshot.
pub const SourceFact = struct {
    scene_index: usize,
    stem_index: usize,
    scene: []const u8,
    stem: []const u8,
    sound: []const u8,
    original_path: []const u8,
    path: []const u8,
    bytes: usize,
    sha256: []const u8,
    sample_rate_hz: u32,
    channels: u8,
    source_frames: u64,
};
pub const Preflight = struct {
    fixed_meter: ?wire.constant_tempo.FixedMeterFacts = null,
    constant_tempo: ?wire.constant_tempo.Facts = null,
    schema: []const u8 = "bugu.sme.stem-preflight/v1",
    scope: []const u8 = "fixed_scene_inputs_not_published",
    published: bool = false,
    runtime_executed: bool = false,
    recipe_sha256: []const u8,
    project_sha256: []const u8,
    spec_sha256: []const u8,
    script_sha256: []const u8,
    source_count: usize,
    source_bytes: usize,
    sources: []const SourceFact,
};
pub const Prepared = struct {
    arena: std.heap.ArenaAllocator,
    imported: import_project.Prepared,
    spec: []const u8,
    script: []const u8,
    provenance: []const u8,
    readme: []const u8,
    summary: Summary,
    sources: [16]SourceFact,
    pub fn preflight(self: *const Prepared) Preflight {
        return .{ .schema = if (self.summary.fixed_meter != null) "bugu.sme.stem-preflight/fixed-meter-v1" else if (self.summary.constant_tempo != null) "bugu.sme.stem-preflight/constant-tempo-v1" else "bugu.sme.stem-preflight/v1", .scope = if (self.summary.fixed_meter != null) "fixed_meter_inputs_not_published" else if (self.summary.constant_tempo != null) "constant_tempo_inputs_not_published" else "fixed_scene_inputs_not_published", .fixed_meter = self.summary.fixed_meter, .constant_tempo = self.summary.constant_tempo, .recipe_sha256 = &self.summary.recipe_sha256, .project_sha256 = &self.summary.project_sha256, .spec_sha256 = &self.summary.spec_sha256, .script_sha256 = &self.summary.script_sha256, .source_count = self.summary.source_count, .source_bytes = self.summary.source_bytes, .sources = &self.sources };
    }
    pub fn deinit(self: *Prepared) void {
        self.imported.deinit();
        self.arena.deinit();
        self.* = undefined;
    }
    pub fn publish(self: *const Prepared, io: std.Io, parent: std.Io.Dir, name: []const u8, fault: Fault, status: *PublicationStatus) !void {
        var writer: Writer = .{ .prepared = self, .fault = fault };
        try publication.publish(io, parent, name, .{ .context = &writer, .write = Writer.write }, switch (fault) {
            .reserve => .reserve,
            .publish => .publish,
            else => .none,
        }, status);
    }
};
const Writer = struct {
    prepared: *const Prepared,
    fault: Fault,
    fn file(self: *const Writer, io: std.Io, root: std.Io.Dir, path: []const u8, data: []const u8) !void {
        const output = try root.createFile(io, path, .{ .exclusive = true });
        defer output.close(io);
        if (self.fault == .file_write) return error.InjectedSceneCreateFailure;
        try output.writeStreamingAll(io, data);
        if (self.fault == .file_sync) return error.InjectedSceneCreateFailure;
        try output.sync(io);
    }
    fn write(raw: *anyopaque, io: std.Io, root: std.Io.Dir) !void {
        const self: *const Writer = @ptrCast(@alignCast(raw));
        try root.createDir(io, "audio", .default_dir);
        try root.createDir(io, "markers", .default_dir);
        for (self.prepared.imported.assets) |asset| try self.file(io, root, asset.path, asset.bytes);
        try self.prepared.imported.document.write(io, root, .create_new);
        try self.file(io, root, if (self.prepared.summary.fixed_meter != null) "fixed-meter-author.json" else if (self.prepared.summary.constant_tempo != null) "constant-tempo-author.json" else "scene-author-v1.json", self.prepared.spec);
        try self.file(io, root, "scene-script.json", self.prepared.script);
        try self.file(io, root, "source-provenance.json", self.prepared.provenance);
        try self.file(io, root, "README.md", self.prepared.readme);
        try self.file(io, root, ".gitignore", "/.sme-recovery/\n");
    }
};
/// Exactly one read of each declared source, then only owned immutable captures.
/// SourceResolver must provide safe ordinary-file reads relative to the recipe's
/// parent. The core never opens source paths or modifies the source project.
pub fn prepare(a: std.mem.Allocator, recipe_data: []const u8, incoming: pipeline.media.SourceResolver, f: *Failure) !Prepared {
    const recipe = try parseRecipe(a, recipe_data, f);
    defer recipe.deinit();
    const r = &recipe.value;
    const timing = if (same(r.schema, fixed_meter_recipe_schema)) wire.constant_tempo.fixedMeterTiming() else try wire.constant_tempo.facts(r.bpm orelse 120);
    const constant = same(r.schema, constant_recipe_schema);
    const fixed_meter = same(r.schema, fixed_meter_recipe_schema);
    var arena = std.heap.ArenaAllocator.init(a);
    errdefer arena.deinit();
    const owned = arena.allocator();
    const generated = try generateProject(owned, r);
    var input = project.parse(a, generated) catch |err| {
        mark(f, "project", "generated_project_rejected");
        return err;
    };
    defer input.deinit();
    var entries: [16]CapturedSource = undefined;
    var selections: [16]import_project.AssetInput = undefined;
    var sources: [16]ProvenanceSource = undefined;
    var facts: [16]SourceFact = undefined;
    var total: usize = 0;
    for (r.scenes, 0..) |scene, i| for (scene.stems, 0..) |stem, j| {
        const index = i * 4 + j;
        var field: [256]u8 = undefined;
        const path = try std.fmt.bufPrint(&field, "scenes[{d}].stems[{d}].path", .{ i, j });
        mark(f, path, "source_read");
        if (total >= max_source_bytes) return error.ResourceLimitExceeded;
        const data = incoming.read(incoming.context, owned, .{ .sound = @intCast(index), .path = stem.path }, max_source_bytes - total) catch |err| {
            mark(f, path, @errorName(err));
            return err;
        };
        if (data.len == 0 or data.len > max_source_bytes - total) {
            mark(f, path, "aggregate_source_byte_limit");
            return error.ResourceLimitExceeded;
        }
        total += data.len;
        if (fixed_meter) try wire.constant_tempo.validateFixedMeterWav(data, timing.loop_frames) else if (constant) try wire.constant_tempo.validateWav(data, timing.loop_frames);
        const options: importer.Options = .{ .loop = .{ .start = 0, .end = timing.loop_frames }, .limits = .{ .encoded_bytes = max_source_bytes, .decoded_samples = 384000, .normalized_samples = 384000 } };
        var audio = if (std.mem.startsWith(u8, data, "RIFF")) importer.importWav(a, data, options) catch |err| {
            mark(f, path, @errorName(err));
            return err;
        } else return bad(f, path, "riff_wave_required");
        defer audio.deinit();
        if (audio.report.source_rate_hz != 48000 or audio.report.channels != 1 or audio.report.layout != .mono or audio.report.channel_mask != 4 or audio.report.source_frames != timing.loop_frames or audio.report.target_frames != timing.loop_frames or !audio.report.bypass) {
            mark(f, path, "media_fixed_profile_mismatch");
            f.media = .{ .sample_rate_hz = audio.report.source_rate_hz, .channels = audio.report.channels, .source_frames = audio.report.source_frames };
            return error.InvalidSceneRecipe;
        }
        const destination = try std.fmt.allocPrint(owned, "audio/stem-{d}-{s}.wav", .{ index, stem.name });
        const sound = try entity(owned, "sound", index, stem.name);
        entries[index] = .{ .original_path = stem.path, .destination = destination, .bytes = data };
        selections[index] = .{ .id = sound, .destination = destination, .source = stem.path, .import = options, .inherit_declared_options = false };
        sources[index] = .{ .scene = scene.name, .stem = stem.name, .sound = sound, .original_path = stem.path, .path = destination, .bytes = data.len, .sha256 = shared.digest(data), .license = stem.license };
        facts[index] = .{ .scene_index = i, .stem_index = j, .scene = try owned.dupe(u8, scene.name), .stem = try owned.dupe(u8, stem.name), .sound = sound, .original_path = try owned.dupe(u8, stem.path), .path = destination, .bytes = data.len, .sha256 = try owned.dupe(u8, &sources[index].sha256), .sample_rate_hz = audio.report.source_rate_hz, .channels = audio.report.channels, .source_frames = audio.report.source_frames };
    };
    var capture: Capture = .{ .entries = &entries };
    const resolver: pipeline.media.SourceResolver = .{ .context = &capture, .read = Capture.read };
    mark(f, "project", "official_media_import");
    var imported = import_project.prepare(a, &input, resolver, resolver, &selections, .{ .limits = .{ .sounds = 16, .source_bytes = max_source_bytes, .normalized_samples = 16 * 384000 } }, &f.compiler) catch |err| {
        // Only a real compiler-provided identity authorizes a specific stem
        // diagnostic. Keep its full original Failure alongside this location.
        if (f.compiler.sound_id) |id| {
            for (input.sourceAST().tables.sounds, 0..) |sound, index| {
                if (sound.key.id == id) {
                    var field: [256]u8 = undefined;
                    mark(f, std.fmt.bufPrint(&field, "scenes[{d}].stems[{d}].path", .{ index / 4, index % 4 }) catch "project", @errorName(err));
                    break;
                }
            }
        }
        return err;
    };
    errdefer imported.deinit();
    const imported_platform = imported.document.sourceAST().tables.platforms[0];
    if (!std.mem.eql(u8, &imported_platform.profile_hash, &audio_api.runtime.virtual_voice.platformHash(imported_platform))) return bad(f, "project.platform.profile_hash", "imported_profile_identity_mismatch");
    const spec = try generateSpec(owned, r);
    const script = try generateScript(owned, r);
    const project_hash = shared.digest(imported.document.canonicalSource());
    const provenance = try std.json.Stringify.valueAlloc(owned, .{ .schema = "bugu.sme.scene-project-provenance/v1", .generated_audio = false, .compiled_bank = false, .runtime_executed = false, .recipe_sha256 = shared.digest(recipe_data), .author_project_sha256 = project_hash, .project_sha256 = project_hash, .spec_sha256 = shared.digest(spec), .script_sha256 = shared.digest(script), .license_scope = "user_declarations_not_independently_verified", .sources = sources }, .{ .whitespace = .indent_2 });
    const readme = if (fixed_meter) try std.fmt.allocPrint(owned, "# {s}\n\nExplicit fixed-meter source staging: 120 quarter-note BPM, 6/8 grouped 3+3, 288000 loop frames, 72000 bar frames, 6000 fade frames.\nInitialize through projectV3 with fixed-meter-author.json before editing/building. Media are unchanged user-declared originals. No runtime qualification.\n", .{r.project_name}) else if (constant) try std.fmt.allocPrint(owned, "# {s}\n\nExplicit constant-tempo source staging: {d} BPM, {d} loop frames, {d} bar frames, 6000 fade frames.\nInitialize through projectV3 with constant-tempo-author.json before editing/building. Media are unchanged user-declared originals. No runtime qualification.\n", .{ r.project_name, timing.bpm, timing.loop_frames, timing.bar_frames }) else try std.fmt.allocPrint(owned, "# {s}\n\nGenerated ordinary author project from {s}.\n{s}\nInitial profile: four states, four mono stems each, 48000 Hz, 384000 source frames, entry 0, exit 96000, fade 6000, quantum 256.\nMedia bytes are unchanged captured originals; licenses in source-provenance.json are user declarations, not verified grants.\nNo compiled bank or runtime qualification is claimed.\nBuild: sme-scene-author-cli build-scene PROJECT --scene scene-author-v1.json --into FRESH_BUNDLE\nThen use the public package scene consumer and readonly inspector.\nThe two-cycles-v1 script is an explicit bounded preview preset, not arbitrary graph control.\n", .{ r.project_name, r.schema, if (same(r.schema, variable_recipe_schema)) "Explicit V2: later track edits admit 1-4 tracks per scene, retain all 16 source media, and require the V2 scene author/consumer." else "V1 stays fixed at four tracks per scene." });
    f.* = .{};
    return .{ .arena = arena, .imported = imported, .sources = facts, .spec = spec, .script = script, .provenance = provenance, .readme = readme, .summary = .{ .schema = if (fixed_meter) "bugu.sme.create-scene-result/fixed-meter-v1" else if (constant) "bugu.sme.create-scene-result/constant-tempo-v1" else "bugu.sme.create-scene-result/v1", .fixed_meter = if (fixed_meter) wire.constant_tempo.fixedMeterFacts() else null, .constant_tempo = if (constant) timing else null, .source_bytes = total, .recipe_sha256 = shared.digest(recipe_data), .project_sha256 = project_hash, .spec_sha256 = shared.digest(spec), .script_sha256 = shared.digest(script) } };
}

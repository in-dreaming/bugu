//! Shared synthetic, deliberately non-audio author fixture. No decoding, rendering,
//! playback or source-media creation beyond the existing invalid-byte test inputs.
const std = @import("std");
const create = @import("sme-author-create-scene");
const project = @import("sme-author-project");
const reader = @import("sme-author-scene-bundle");

pub const FixtureData = struct {
    arena: std.heap.ArenaAllocator,
    root: std.Io.Dir,
    source: []const u8,
    provenance: []const u8,
    spec: []const u8,
    script: []const u8,

    pub fn deinit(self: *FixtureData) void {
        self.arena.deinit();
    }
    pub fn plan(self: *FixtureData, actions: []const u8) ![]const u8 {
        return makePlan(self.arena.allocator(), self.source, actions);
    }
};
pub fn makePlan(allocator: std.mem.Allocator, source: []const u8, actions: []const u8) ![]const u8 {
    return std.fmt.allocPrint(allocator, "{{\"schema\":\"bugu.sme.scene-edit/v1\",\"expected_project_sha256\":\"{s}\",\"actions\":[{s}]}}", .{ reader.hash(source), actions });
}

pub fn init(a: std.mem.Allocator, io: std.Io, root: std.Io.Dir, variable: bool) !FixtureData {
    var arena = std.heap.ArenaAllocator.init(a);
    errdefer arena.deinit();
    const own = arena.allocator();
    const scenes = [_][]const u8{ "dawn", "pursuit", "siege", "aftermath" };
    const stems = [_][]const u8{ "harmony", "bass", "motif", "percussion" };
    var recipe: create.Recipe = .{
        .schema = if (variable) "bugu.sme.scene-recipe/v2" else "bugu.sme.scene-recipe/v1",
        .generation = 81,
        .project_name = "web-draft-fixture",
        .timing = .{ .sample_rate_hz = 48000, .channels = 1, .loop_start = 0, .loop_end = 384000, .entry_frame = 0, .exit_frame = 96000, .fade_frames = 6000, .render_quantum = 256 },
        .preview_preset = "two-cycles-v1",
        .scenes = undefined,
    };
    inline for (scenes, 0..) |name, i| {
        recipe.scenes[i] = .{ .name = name, .stems = undefined };
        inline for (stems, 0..) |stem, j| recipe.scenes[i].stems[j] = .{ .name = stem, .path = std.fmt.comptimePrint("input/{d}-{d}.wav", .{ i, j }), .license = "Synthetic test data only" };
    }
    const generated = try create.generateProject(own, &recipe);
    var parsed = try project.parse(a, generated);
    defer parsed.deinit();
    const Source = struct { sound: []const u8, path: []const u8, original_path: []const u8, sha256: []const u8, bytes: usize };
    var sources: [16]Source = undefined;
    var imports: [16]project.SoundImportEdit = undefined;
    try root.createDir(io, "audio", .default_dir);
    try root.createDir(io, "markers", .default_dir);
    for (parsed.sourceAST().sound_sources, 0..) |sound, i| {
        const data = try std.fmt.allocPrint(own, "not decodable audio: {d}", .{i});
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(data, &digest, .{});
        var id: ?[]const u8 = null;
        for (parsed.sourceAST().authors) |author| if (author.table == .sounds and author.index == i) {
            id = try own.dupe(u8, author.id);
        };
        const path = try own.dupe(u8, sound.path);
        sources[i] = .{ .sound = id.?, .path = path, .original_path = path, .sha256 = try own.dupe(u8, &reader.hash(data)), .bytes = data.len };
        imports[i] = .{ .id = id.?, .source = path, .import = .{ .version = 1, .source_hash = digest, .source_rate_hz = 48000, .source_layout = .mono, .source_channel_mask = 4 } };
        try root.writeFile(io, .{ .sub_path = path, .data = data });
    }
    var imported = try project.editSoundImports(a, &parsed, &imports);
    defer imported.deinit();
    const source = try own.dupe(u8, imported.originalSource());
    const spec = try create.generateSpec(own, &recipe);
    const script = try create.generateScript(own, &recipe);
    const provenance = try std.json.Stringify.valueAlloc(own, .{
        .schema = "bugu.sme.scene-project-provenance/v1",
        .author_project_sha256 = @as([]const u8, &reader.hash(source)),
        .project_sha256 = @as([]const u8, &reader.hash(source)),
        .spec_sha256 = @as([]const u8, &reader.hash(spec)),
        .script_sha256 = @as([]const u8, &reader.hash(script)),
        .generated_audio = false,
        .compiled_bank = false,
        .runtime_executed = false,
        .sources = sources,
    }, .{});
    try root.writeFile(io, .{ .sub_path = "project.toml", .data = source });
    try root.writeFile(io, .{ .sub_path = "source-provenance.json", .data = provenance });
    try root.writeFile(io, .{ .sub_path = "scene-author-v1.json", .data = spec });
    try root.writeFile(io, .{ .sub_path = "scene-script.json", .data = script });
    return .{ .arena = arena, .root = root, .source = source, .provenance = provenance, .spec = spec, .script = script };
}

pub const save1 = "{\"operation\":\"save\",\"document_id\":1,\"expected_revision\":1,\"swap\":null}";

pub const save2 = "{\"operation\":\"save\",\"document_id\":1,\"expected_revision\":2,\"swap\":null}";

pub const swap = "{\"operation\":\"swap\",\"document_id\":1,\"expected_revision\":1,\"swap\":{\"layer_a\":\"layer-0-harmony\",\"layer_b\":\"layer-10-motif\",\"expected_sound_a\":\"sound-0-harmony\",\"expected_sound_b\":\"sound-10-motif\"}}";

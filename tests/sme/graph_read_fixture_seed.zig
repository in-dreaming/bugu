//! Test-only source metadata seed for Graph V3 read-only process fixture.
//! Derived from existing graph_project_v3_test sourceBytesWithDonor(false).
//! No audio generation: Python preparation uses existing checked analytic media.
const std = @import("std");
const core = @import("sme-author-graph-project-v3");
const create = @import("sme-author-create-scene");
const voice = @import("bugu_audio").runtime.virtual_voice;
const names = [_][]const u8{ "dawn", "pursuit", "siege", "aftermath" };
fn append(a: std.mem.Allocator, out: *std.ArrayList(u8), comptime fmt: []const u8, args: anytype) !void {
    const bytes = try std.fmt.allocPrint(a, fmt, args);
    defer a.free(bytes);
    try out.appendSlice(a, bytes);
}
fn sourceBytesWithDonor(a: std.mem.Allocator, extra_layer: bool) ![]u8 {
    const stems = [_][]const u8{ "harmony", "bass", "motif", "percussion" };
    var recipe: create.Recipe = .{ .schema = "bugu.sme.scene-recipe/v2", .generation = 81, .project_name = "editable-v3", .timing = .{ .sample_rate_hz = 48000, .channels = 1, .loop_start = 0, .loop_end = 384000, .entry_frame = 0, .exit_frame = 96000, .fade_frames = 6000, .render_quantum = 256 }, .preview_preset = "two-cycles-v1", .scenes = undefined };
    inline for (names, 0..) |name, i| {
        recipe.scenes[i] = .{ .name = name, .stems = undefined };
        inline for (stems, 0..) |stem, j| recipe.scenes[i].stems[j] = .{ .name = stem, .path = std.fmt.comptimePrint("input/{d}-{d}.wav", .{ i, j }), .license = "native test fixture; no grant inferred" };
    }
    const base = try create.generateProject(a, &recipe);
    defer a.free(base);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(a);
    try out.appendSlice(a, base[0..std.mem.indexOf(u8, base, "[[states]]").?]);
    for (names[0..3], 0..) |name, i| try append(a, &out, "[[states]]\nid=\"{s}\"\nselector=\"selector-{d}\"\n\n", .{ name, i });
    for (0..3) |i| try append(a, &out, "[[selectors]]\nid=\"selector-{d}\"\ncandidates={{first={d},count=1}}\n\n", .{ i, i });
    for (names[0..3], 0..) |name, i| try append(a, &out, "[[candidates]]\nid=\"candidate-{d}\"\nsegment=\"segment-{d}-{s}\"\n\n", .{ i, i, name });
    for (names[0..3], 0..) |name, i| try append(a, &out, "[[segments]]\nid=\"segment-{d}-{s}\"\nstorage=\"streaming\"\nlayers={{first={d},count={d}}}\ncues={{first={d},count=2}}\nloop_end=384000\n\n", .{ i, name, i + @intFromBool(extra_layer and i != 0), @as(usize, if (extra_layer and i == 0) 2 else 1), 2 * i });
    for (names[0..3], 0..) |name, i| {
        try append(a, &out, "[[layers]]\nid=\"layer-{d}\"\nsegment=\"segment-{d}-{s}\"\nsound=\"sound-{d}-{s}\"\n\n", .{ i, i, name, i, stems[i] });
        if (extra_layer and i == 0) try append(a, &out, "[[layers]]\nid=\"layer-extra\"\nsegment=\"segment-0-dawn\"\nsound=\"sound-3-percussion\"\n\n", .{});
    }
    for (names[0..3], 0..) |name, i| try append(a, &out, "[[cues]]\nid=\"entry-{d}\"\nsegment=\"segment-{d}-{s}\"\nkind=\"entry\"\n\n[[cues]]\nid=\"exit-{d}\"\nsegment=\"segment-{d}-{s}\"\nkind=\"exit\"\ntick=3840\ntail_frames=6000\n\n", .{ i, i, name, i, i, name });
    try append(a, &out, "[[fills]]\nid=\"unused-zero-step\"\nsource_exit=\"exit-2\"\ntarget_entry=\"entry-0\"\nsteps={{first=0,count=0}}\n\n", .{});
    for (0..3) |i| try append(a, &out, "[[transitions]]\nid=\"edge-{d}\"\nfrom=\"{s}\"\nto=\"{s}\"\nselector=\"selector-{d}\"\nsource_exit=\"exit-{d}\"\ntarget_entry=\"entry-{d}\"\nsync=\"authored_exit_cue\"\ncompatibility=24\nfade_ticks=240\noverlap_frames=6000\npaths={{first={d},count=1}}\n\n", .{ i, names[i], names[(i + 1) % 3], (i + 1) % 3, i, (i + 1) % 3, i });
    for (0..3) |i| try append(a, &out, "[[transition_paths]]\nid=\"path-{d}\"\ntransition=\"edge-{d}\"\nsource_exit=\"exit-{d}\"\ntarget_entry=\"entry-{d}\"\n\n", .{ i, i, i, (i + 1) % 3 });
    var parsed = try core.project.parse(a, out.items);
    defer parsed.deinit();
    const profile = parsed.sourceAST().tables.platforms[0];
    const old = std.fmt.bytesToHex(profile.profile_hash, .lower);
    const new = std.fmt.bytesToHex(voice.platformHash(profile), .lower);
    return std.mem.replaceOwned(u8, a, out.items, &old, &new);
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const a = init.gpa;
    const cwd = std.Io.Dir.cwd();
    try cwd.createDir(io, "raw graph", .default_dir);
    const root = try cwd.openDir(io, "raw graph", .{ .follow_symlinks = false });
    defer root.close(io);
    try root.createDir(io, "audio", .default_dir);
    try root.createDir(io, "markers", .default_dir);
    try root.createDir(io, "profiles", .default_dir);
    try root.createDir(io, ".sme-edit-history", .default_dir);
    try root.createDirPath(io, "markers/retained-empty");
    try root.createDirPath(io, ".sme-edit-history/1");
    const source = try sourceBytesWithDonor(a, false);
    defer a.free(source);
    try root.writeFile(io, .{ .sub_path = "project.toml", .data = source });
    try root.writeFile(io, .{ .sub_path = "explicit-policy.json", .data = core.wire.canonical_policy });
    try root.writeFile(io, .{ .sub_path = "scene-author-v1.json", .data = "legacy metadata, retained only" });
    try root.writeFile(io, .{ .sub_path = "source-provenance.json", .data = "CC0 analytic fixture, not V3 authority" });
    try root.writeFile(io, .{ .sub_path = "scene-script.json", .data = "opaque old script, retained only" });
    try root.writeFile(io, .{ .sub_path = ".sme-edit-history/1/before.toml", .data = "opaque legacy history bytes" });
    try root.writeFile(io, .{ .sub_path = "markers/notes.txt", .data = "retained marker file" });
    var parsed = try core.project.parse(a, source);
    defer parsed.deinit();
    var stdout = std.Io.File.stdout().writerStreaming(io, &.{});
    for (parsed.sourceAST().sound_sources) |snd| try stdout.interface.print("{s}\n", .{snd.path});
    try stdout.interface.flush();
}

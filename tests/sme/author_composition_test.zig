//! New integrated consumers. No aggregate bank or legacy robustness review.
const std = @import("std");
const builtin = @import("builtin");
const cli = @import("sme-authoring-cli");
const project = @import("sme-author-project");
const publication = @import("sme-author-publication");
const fixture = @import("sme-author-composition-fixture");
const media = @import("sme-media-pipeline-fixtures");
const a = std.testing.allocator;
const io = std.testing.io;
const import_args: []const []const u8 = &.{ "import", "template", "--pre-arrangement", "--into", "imported", "--asset", "stem", "incoming.wav", "audio/original.wav" };
const preview_args: []const []const u8 = &.{ "preview", "imported", "--into", "previewed", "--frames", "2048" };
fn invoke(root: std.Io.Dir, argv: []const []const u8, options: cli.Options) cli.diagnostics.Result {
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    var err: std.Io.Writer.Allocating = .init(a);
    defer err.deinit();
    return cli.run(a, io, root, argv, &out.writer, &err.writer, options);
}
fn expect(result: cli.diagnostics.Result, exit: u8, code: []const u8) !void {
    try std.testing.expectEqual(exit, result.exit_code);
    try std.testing.expectEqualStrings(code, result.primary.?.code);
    try std.testing.expect(result.preview_failure.retained_session == null);
}
fn write(root: std.Io.Dir, path: []const u8, bytes: []const u8) !void {
    const file = try root.createFile(io, path, .{ .exclusive = true });
    defer file.close(io);
    try file.writeStreamingAll(io, bytes);
}
fn read(root: std.Io.Dir, path: []const u8) ![]u8 {
    return root.readFileAlloc(io, path, a, .limited(16 * 1024 * 1024));
}
fn absent(root: std.Io.Dir, path: []const u8) !void {
    try std.testing.expectError(error.FileNotFound, root.statFile(io, path, .{ .follow_symlinks = false }));
}
fn setup(root: std.Io.Dir) !void {
    try expect(invoke(root, &.{ "new", "template", "--initial-state", "idle", "--profile", "analysis" }, .{}), 0, "author.SourceProjectCreated");
    try write(root, "incoming.wav", media.src44100);
}
fn arrange(root: std.Io.Dir) !void {
    const dir = try root.openDir(io, "imported", .{ .follow_symlinks = false });
    defer dir.close(io);
    var original = try project.read(a, io, dir);
    defer original.deinit();
    var edited = try fixture.edit(a, &original);
    defer edited.deinit();
    try std.testing.expectEqualDeep(original.sourceAST().sound_sources[0].import.?, edited.sourceAST().sound_sources[0].import.?);
    try std.testing.expectEqual(original.sourceAST().metadata.generation, edited.sourceAST().metadata.generation);
    try std.testing.expectEqual(@as(usize, 0), original.sourceAST().tables.segments.len);
    try std.testing.expectEqual(@as(usize, 1), edited.sourceAST().tables.segments.len);
    try edited.write(io, dir, .replace_existing);
}
fn importedAndArranged(root: std.Io.Dir) !void {
    try setup(root);
    try expect(invoke(root, import_args, .{}), 0, "author.SourceAssetsImported");
    try arrange(root);
}

test "new import explicit source edit validate build inspect and real compatibility preview compose" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try setup(tmp.dir);
    const before = try read(tmp.dir, "template/project.toml");
    defer a.free(before);
    const imported = invoke(tmp.dir, import_args, .{});
    try expect(imported, 0, "author.SourceAssetsImported");
    try std.testing.expect(imported.primary.?.args.prearrangement_summary.publication.payload_published);
    try expect(invoke(tmp.dir, &.{ "validate", "imported", "--source-only" }, .{}), 0, "author.SourceOnlyValidated");
    try expect(invoke(tmp.dir, &.{ "import", "imported", "--analyze-only" }, .{}), 3, "pipeline.InvalidStorageDecision");
    const unarranged = invoke(tmp.dir, &.{ "build", "imported", "--output", "unarranged.smebank" }, .{});
    try std.testing.expect(unarranged.exit_code != 0);
    try absent(tmp.dir, "unarranged.smebank");
    try arrange(tmp.dir);
    try expect(invoke(tmp.dir, &.{ "validate", "imported" }, .{}), 0, "author.ProjectValidated");
    try expect(invoke(tmp.dir, &.{ "build", "imported", "--output", "one.smebank" }, .{}), 0, "author.BankBuilt");
    try expect(invoke(tmp.dir, &.{ "build", "imported", "--output", "two.smebank" }, .{}), 0, "author.BankBuilt");
    const one = try read(tmp.dir, "one.smebank");
    defer a.free(one);
    const two = try read(tmp.dir, "two.smebank");
    defer a.free(two);
    try std.testing.expectEqualSlices(u8, one, two);
    var loaded = try cli.pipeline.inspect(a, one);
    defer loaded.deinit();
    try std.testing.expectEqual(@as(u64, 2400), loaded.tables.tempos[0].total_frames);
    try expect(invoke(tmp.dir, &.{ "inspect", "one.smebank" }, .{}), 0, "author.BankInspected");
    const previewed = invoke(tmp.dir, preview_args, .{});
    try expect(previewed, 0, "author.PreviewRendered");
    try std.testing.expect(previewed.preview_publication.payload_published);
    const preview_bank = try read(tmp.dir, "previewed/bank.smebank");
    defer a.free(preview_bank);
    try std.testing.expectEqualSlices(u8, one, preview_bank);
    const manifest = try read(tmp.dir, "previewed/manifest.json");
    defer a.free(manifest);
    var decoded = try std.json.parseFromSlice(std.json.Value, a, manifest, .{});
    defer decoded.deinit();
    try std.testing.expectEqualStrings("compatibility_resident_stereo", decoded.value.object.get("runtime_mode").?.string);
    try std.testing.expect(decoded.value.object.get("complete_recording").?.bool and decoded.value.object.get("fresh_owner_replay_verified").?.bool);
    try std.testing.expectEqual(@as(i64, 2048), decoded.value.object.get("frame_count").?.integer);
    const original = try read(tmp.dir, "imported/audio/original.wav");
    defer a.free(original);
    try std.testing.expectEqualSlices(u8, media.src44100, original);
    const after = try read(tmp.dir, "template/project.toml");
    defer a.free(after);
    try std.testing.expectEqualSlices(u8, before, after);
    // Arranged import now goes through the same publisher with its stronger
    // actual storage/media gate; original metadata and built bytes stay stable.
    try expect(invoke(tmp.dir, &.{ "import", "imported", "--into", "arranged-copy", "--asset", "stem", "incoming.wav", "audio/original.wav" }, .{}), 0, "author.ProjectImported");
    try expect(invoke(tmp.dir, &.{ "build", "arranged-copy", "--output", "copy.smebank" }, .{}), 0, "author.BankBuilt");
    const copied = try read(tmp.dir, "copy.smebank");
    defer a.free(copied);
    try std.testing.expectEqualSlices(u8, one, copied);
}

test "combined option ownership keeps value tokens distinct from actual duplicate reports" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const values = [_][]const []const u8{
        &.{ "--diagnostics-json", "build.json", "build", "missing", "--output", "--diagnostics-json" },
        &.{ "--diagnostics-json", "import.json", "import", "missing", "--into", "--diagnostics-json", "--asset", "stem", "in.wav", "audio/in.wav" },
        &.{ "--diagnostics-json", "asset.json", "import", "missing", "--into", "fresh", "--asset", "stem", "--diagnostics-json", "audio/in.wav" },
        &.{ "--diagnostics-json", "preview.json", "preview", "missing", "--into", "--diagnostics-json", "--frames", "256" },
        &.{ "--diagnostics-json", "frame.json", "preview", "missing", "--into", "fresh", "--frames", "256", "--state-at", "--diagnostics-json", "idle" },
    };
    for (values) |argv| {
        const parsed = cli.arguments.parse(argv);
        try std.testing.expect(parsed.failure != null and parsed.failure.?.reason != .duplicate);
        try std.testing.expectEqualStrings(argv[1], parsed.report.?);
        try expect(invoke(tmp.dir, argv, .{}), 2, "cli.InvalidArguments");
        _ = try tmp.dir.statFile(io, argv[1], .{});
    }
    for ([_][]const []const u8{
        &.{ "--diagnostics-json", "duplicate.json", "import", "missing", "--into", "fresh", "--asset", "--diagnostics-json", "in.wav", "audio/in.wav", "--diagnostics-json", "other.json" },
        &.{ "--diagnostics-json", "duplicate.json", "preview", "missing", "--into", "fresh", "--frames", "256", "--state-at", "0", "--diagnostics-json", "--diagnostics-json", "other.json" },
    }) |argv| {
        try std.testing.expectEqual(.duplicate, cli.arguments.parse(argv).failure.?.reason);
        try expect(invoke(tmp.dir, argv, .{}), 2, "cli.InvalidArguments");
    }
    try absent(tmp.dir, "fresh");
    try absent(tmp.dir, "duplicate.json");
    try absent(tmp.dir, "other.json");
}

test "import and preview retain actual commits after their late diagnostic failures" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try setup(tmp.dir);
    const imported = invoke(tmp.dir, &.{ "--diagnostics-json", "import.json", "import", "template", "--pre-arrangement", "--into", "imported", "--asset", "stem", "incoming.wav", "audio/original.wav" }, .{ .report_fault = .publish });
    try expect(imported, 4, "author.SourceAssetsImported");
    try std.testing.expect(imported.primary.?.args.prearrangement_summary.publication.payload_published);
    try std.testing.expectEqualStrings("io.DiagnosticsOutputFailed", imported.secondary.?.code);
    try absent(tmp.dir, "import.json");
    try arrange(tmp.dir);
    const previewed = invoke(tmp.dir, &.{ "--diagnostics-json", "preview.json", "preview", "imported", "--into", "previewed", "--frames", "2048" }, .{ .report_fault = .publish });
    try expect(previewed, 4, "author.PreviewRendered");
    try std.testing.expect(previewed.preview_publication.payload_published);
    try std.testing.expectEqualStrings("io.DiagnosticsOutputFailed", previewed.secondary.?.code);
    _ = try tmp.dir.statFile(io, "previewed/preview.wav", .{});
    try absent(tmp.dir, "preview.json");
}

test "imported original-byte mutation rejects both compiled output and runtime preview" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try importedAndArranged(tmp.dir);
    const file = try tmp.dir.createFile(io, "imported/audio/original.wav", .{});
    try file.writeStreamingAll(io, "changed original recording");
    file.close(io);
    for ([_][]const []const u8{ &.{ "build", "imported", "--output", "bad.smebank" }, preview_args }) |argv| {
        const result = invoke(tmp.dir, argv, .{});
        try expect(result, 3, "pipeline.SourceExpectationMismatch");
        try std.testing.expectEqual(.media, result.primary.?.args.pipeline_failure.stage);
        try std.testing.expectEqualStrings("source_import.source_hash", result.primary.?.context.context.field().?);
        try std.testing.expect(result.primary.?.args.pipeline_failure.sound_id != null);
    }
    try absent(tmp.dir, "bad.smebank");
    try absent(tmp.dir, "previewed");
}

test "composed finite-map rejection does not publish or retain a runtime owner" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try importedAndArranged(tmp.dir);
    const result = invoke(tmp.dir, &.{ "preview", "imported", "--into", "overrange", "--frames", "4096" }, .{});
    try expect(result, 3, "preview.InvalidTempo");
    try std.testing.expectEqual(.render, result.preview_failure.stage);
    try std.testing.expect(!result.preview_failure.cleanup_failed);
    try absent(tmp.dir, "overrange");
}

var outer_parent: std.Io.Dir = undefined;
var outer_name: [64]u8 = undefined;
var outer_len: usize = 0;
var reserve_calls: usize = 0;
var swap_calls: usize = 0;
var fail_publish: bool = false;
fn recordContainer(userdata: ?*anyopaque, dir: std.Io.Dir, path: []const u8, permissions: std.Io.Dir.Permissions) std.Io.Dir.CreateDirError!void {
    try io.vtable.dirCreateDir(userdata, dir, path, permissions);
    if (!std.mem.startsWith(u8, path, ".sme-import-")) return;
    if (path.len > outer_name.len) return error.Unexpected;
    outer_parent = dir;
    @memcpy(outer_name[0..path.len], path);
    outer_len = path.len;
    reserve_calls += 1;
}
fn replaceContainer(userdata: ?*anyopaque, old_dir: std.Io.Dir, old_path: []const u8, new_dir: std.Io.Dir, new_path: []const u8) std.Io.Dir.RenamePreserveError!void {
    if (!std.mem.eql(u8, old_path, "payload")) return io.vtable.dirRenamePreserve(userdata, old_dir, old_path, new_dir, new_path);
    swap_calls += 1;
    if (reserve_calls != 1 or outer_len == 0) return error.Unexpected;
    const name = outer_name[0..outer_len];
    outer_parent.renamePreserve(name, outer_parent, "moved-owned", io) catch return error.Unexpected;
    outer_parent.createDir(io, name, .default_dir) catch return error.Unexpected;
    const foreign = outer_parent.openDir(io, name, .{ .follow_symlinks = false }) catch return error.Unexpected;
    defer foreign.close(io);
    const sentinel = foreign.createFile(io, "foreign", .{ .exclusive = true }) catch return error.Unexpected;
    defer sentinel.close(io);
    sentinel.writeStreamingAll(io, "foreign composition sentinel") catch return error.Unexpected;
    if (fail_publish) return error.OperationUnsupported;
    return io.vtable.dirRenamePreserve(userdata, old_dir, old_path, new_dir, new_path);
}
fn publicationRace(fails: bool) !void {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    // Exact type alias prevents the two commands from acquiring divergent
    // publication meanings while sharing the same owning implementation.
    try std.testing.expect(cli.ingestion.PublicationStatus == publication.PublicationStatus);
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try setup(tmp.dir);
    reserve_calls = 0;
    swap_calls = 0;
    outer_len = 0;
    fail_publish = fails;
    var vtable = io.vtable.*;
    vtable.dirCreateDir = recordContainer;
    vtable.dirRenamePreserve = replaceContainer;
    const wrapped: std.Io = .{ .userdata = io.userdata, .vtable = &vtable };
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    var err: std.Io.Writer.Allocating = .init(a);
    defer err.deinit();
    const result = cli.run(a, wrapped, tmp.dir, import_args, &out.writer, &err.writer, .{});
    const status = if (fails) result.primary.?.args.import_publication else result.primary.?.args.prearrangement_summary.publication;
    try expect(result, if (fails) 4 else 0, if (fails) "io.OutputUnavailable" else "author.SourceAssetsImported");
    try std.testing.expectEqual(@as(usize, 1), reserve_calls);
    try std.testing.expectEqual(@as(usize, 1), swap_calls);
    try std.testing.expectEqual(!fails, status.payload_published);
    try std.testing.expect(status.container_retained and status.container_location == .unverified);
    try std.testing.expectEqual(@as(?u16, 0o700), status.container_mode_at_acquisition);
    try std.testing.expectEqual(if (fails) @as(@TypeOf(status.payload_cleanup), .removed) else .not_needed, status.payload_cleanup);
    if (fails) try absent(tmp.dir, "imported") else {
        const bytes = try read(tmp.dir, "imported/audio/original.wav");
        defer a.free(bytes);
        try std.testing.expectEqualSlices(u8, media.src44100, bytes);
        try expect(invoke(tmp.dir, &.{ "validate", "imported", "--source-only" }, .{}), 0, "author.SourceOnlyValidated");
        try absent(tmp.dir, "imported/foreign");
    }
    const foreign = try tmp.dir.openDir(io, outer_name[0..outer_len], .{ .follow_symlinks = false });
    defer foreign.close(io);
    const sentinel = try read(foreign, "foreign");
    defer a.free(sentinel);
    try std.testing.expectEqualStrings("foreign composition sentinel", sentinel);
    const moved = try tmp.dir.openDir(io, "moved-owned", .{ .iterate = true, .follow_symlinks = false });
    defer moved.close(io);
    var entries = moved.iterate();
    try std.testing.expect(try entries.next(io) == null);
}

test "composed preliminary import publishes captured payload after outer-container replacement" {
    try publicationRace(false);
}

test "composed preliminary import cleanup preserves a foreign replacement on rename failure" {
    try publicationRace(true);
}

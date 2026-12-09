//! Actual new arranged-slot import CLI consumers. No legacy robustness roots.
const std = @import("std");
const builtin = @import("builtin");
const cli = @import("sme-authoring-cli");
const project = @import("sme-author-project");
const fixture = @import("sme-author-pipeline-fixture");
const media = @import("sme-media-pipeline-fixtures");
const a = std.testing.allocator;
const io = std.testing.io;
fn invoke(root: std.Io.Dir, argv: []const []const u8, options: cli.Options) cli.diagnostics.Result {
    var stdout: std.Io.Writer.Allocating = .init(a);
    defer stdout.deinit();
    var stderr: std.Io.Writer.Allocating = .init(a);
    defer stderr.deinit();
    return cli.run(a, io, root, argv, &stdout.writer, &stderr.writer, options);
}
fn write(root: std.Io.Dir, path: []const u8, bytes: []const u8) !void {
    const file = try root.createFile(io, path, .{ .exclusive = true });
    defer file.close(io);
    try file.writeStreamingAll(io, bytes);
}
fn setup(root: std.Io.Dir) !void {
    try root.createDir(io, "template", .default_dir);
    try root.createDir(io, "template/audio", .default_dir);
    try root.createDir(io, "template/markers", .default_dir);
    const text = try fixture.source(a, 9600, 1, "mono", 4);
    defer a.free(text);
    try write(root, "template/project.toml", text);
    try write(root, "incoming.wav", media.src44100);
}
const args: []const []const u8 = &.{ "import", "template", "--into", "imported", "--asset", "stem", "incoming.wav", "audio/captured.wav" };
fn expect(result: cli.diagnostics.Result, code: u8, label: []const u8) !void {
    try std.testing.expectEqual(code, result.exit_code);
    try std.testing.expectEqualStrings(label, result.primary.?.code);
}
fn absent(root: std.Io.Dir, path: []const u8) !void {
    try std.testing.expectError(error.FileNotFound, root.statFile(io, path, .{ .follow_symlinks = false }));
}

test "import CLI argument values retain ownership and incomplete or mixed modes reject" {
    try std.testing.expect(cli.arguments.parse(args).failure == null);
    for ([_][]const []const u8{
        &.{ "import", "template", "--into", "new" },
        &.{ "import", "template", "--asset", "stem", "incoming.wav", "audio/new.wav" },
        &.{ "import", "template", "--into", "new", "--asset", "stem", "incoming.wav" },
        &.{ "import", "template", "--analyze-only", "--into", "new", "--asset", "stem", "incoming.wav", "audio/new.wav" },
        &.{ "import", "template", "--into", "new", "--into", "other", "--asset", "stem", "incoming.wav", "audio/new.wav" },
    }) |argv| try std.testing.expect(cli.arguments.parse(argv).failure != null);
    const id: []const []const u8 = &.{ "--diagnostics-json", "report.json", "import", "template", "--into", "new", "--asset", "--diagnostics-json", "incoming.wav", "audio/new.wav" };
    try std.testing.expect(cli.arguments.parse(id).failure == null);
    const bad_path: []const []const u8 = &.{ "--diagnostics-json", "report.json", "import", "template", "--into", "new", "--asset", "stem", "--diagnostics-json", "audio/new.wav" };
    try std.testing.expectEqual(cli.arguments.Reason.unsafe, cli.arguments.parse(bad_path).failure.?.reason);
    const duplicate: []const []const u8 = &.{ "--diagnostics-json", "report.json", "import", "template", "--into", "new", "--asset", "--diagnostics-json", "incoming.wav", "audio/new.wav", "--diagnostics-json", "other.json" };
    try std.testing.expectEqual(cli.arguments.Reason.duplicate, cli.arguments.parse(duplicate).failure.?.reason);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try expect(invoke(tmp.dir, duplicate, .{}), 2, "cli.InvalidArguments");
    try absent(tmp.dir, "report.json");
    try absent(tmp.dir, "new");
}

test "actual import CLI materializes missing arranged slots and preserves its source template" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try setup(tmp.dir);
    const before = try tmp.dir.readFileAlloc(io, "template/project.toml", a, .limited(64 * 1024));
    defer a.free(before);
    var stdout: std.Io.Writer.Allocating = .init(a);
    defer stdout.deinit();
    var stderr: std.Io.Writer.Allocating = .init(a);
    defer stderr.deinit();
    const result = cli.run(a, io, tmp.dir, args, &stdout.writer, &stderr.writer, .{});
    try expect(result, 0, "author.ProjectImported");
    try std.testing.expectEqual(@as(usize, 2), result.output_count);
    try std.testing.expect(result.primary.?.args.import_summary.publication.container_retained);
    try std.testing.expect(result.primary.?.args.import_summary.publication.payload_published);
    var json = try std.json.parseFromSlice(std.json.Value, a, stdout.written(), .{});
    defer json.deinit();
    try std.testing.expectEqualStrings("media", json.value.object.get("scope").?.string);
    try std.testing.expect(!json.value.object.get("bank_validated").?.bool);
    const after = try tmp.dir.readFileAlloc(io, "template/project.toml", a, .limited(64 * 1024));
    defer a.free(after);
    try std.testing.expectEqualSlices(u8, before, after);
    try absent(tmp.dir, "template/audio/private-recording.wav");
    const root = try tmp.dir.openDir(io, "imported", .{ .follow_symlinks = false });
    defer root.close(io);
    var input = try project.read(a, io, root);
    defer input.deinit();
    try std.testing.expectEqual(@as(u32, 44100), input.sourceAST().sound_sources[0].import.?.source_rate_hz);
    try expect(invoke(tmp.dir, &.{ "build", "imported", "--output", "output.smebank" }, .{}), 0, "author.BankBuilt");
    try expect(invoke(tmp.dir, args, .{}), 4, "io.OutputExists");
}

test "import report cannot alias incoming files or source and destination namespaces" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try setup(tmp.dir);
    try write(tmp.dir, "source.json", media.src44100);
    const collision = invoke(tmp.dir, &.{ "--diagnostics-json", "source.json", "import", "template", "--into", "fresh", "--asset", "stem", "source.json", "audio/copied.wav" }, .{});
    try expect(collision, 4, "io.OutputUnavailable");
    const bytes = try tmp.dir.readFileAlloc(io, "source.json", a, .limited(64 * 1024));
    defer a.free(bytes);
    try std.testing.expectEqualSlices(u8, media.src44100, bytes);
    for ([_][]const u8{ "fresh.json", "fresh.json/report.json", "template/audio/report.json" }) |report| {
        try expect(invoke(tmp.dir, &.{ "--diagnostics-json", report, "import", "template", "--into", "fresh.json", "--asset", "stem", "incoming.wav", "audio/copied.wav" }, .{}), 4, "io.OutputUnavailable");
        try absent(tmp.dir, "fresh.json");
    }
    try expect(invoke(tmp.dir, &.{ "import", "template", "--into", "template/audio/fresh", "--asset", "stem", "incoming.wav", "audio/copied.wav" }, .{}), 4, "io.OutputUnavailable");
    try absent(tmp.dir, "template/audio/fresh");
}

test "import CLI fails before publication on required stdout or owned staging failure" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try setup(tmp.dir);
    try expect(invoke(tmp.dir, args, .{ .human_output_failure = true }), 4, "io.OutputUnavailable");
    try absent(tmp.dir, "imported");
    for ([_]cli.ingestion.Fault{ .reserve, .asset_write, .asset_sync, .manifest, .publish }) |fault| {
        const result = invoke(tmp.dir, args, .{ .import_fault = fault });
        try expect(result, 4, "io.OutputUnavailable");
        const publication = result.primary.?.args.import_publication;
        try std.testing.expectEqual(fault != .reserve, publication.container_retained);
        try std.testing.expect(!publication.payload_published);
        if (fault != .reserve) try std.testing.expectEqual(.removed, publication.payload_cleanup);
        try absent(tmp.dir, "imported");
    }
}

test "late diagnostic failure keeps truthful newly committed import outputs" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try setup(tmp.dir);
    const result = invoke(tmp.dir, &.{ "--diagnostics-json", "report.json", "import", "template", "--into", "imported", "--asset", "stem", "incoming.wav", "audio/captured.wav" }, .{ .report_fault = .publish });
    try expect(result, 4, "author.ProjectImported");
    try std.testing.expectEqual(@as(usize, 2), result.output_count);
    try std.testing.expectEqualStrings("io.DiagnosticsOutputFailed", result.secondary.?.code);
    try std.testing.expect(result.primary.?.args.import_summary.publication.container_retained);
    try std.testing.expect(result.primary.?.args.import_summary.publication.payload_published);
    _ = try tmp.dir.statFile(io, "imported/project.toml", .{ .follow_symlinks = false });
    _ = try tmp.dir.statFile(io, "imported/audio/captured.wav", .{ .follow_symlinks = false });
    try absent(tmp.dir, "report.json");
}

test "import CLI refuses actual symlink input parent and existing directory output" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try setup(tmp.dir);
    try tmp.dir.symLink(io, "template", "linked", .{ .is_directory = true });
    try std.testing.expectEqual(@as(u8, 4), invoke(tmp.dir, &.{ "import", "template", "--into", "linked/fresh", "--asset", "stem", "incoming.wav", "audio/copied.wav" }, .{}).exit_code);
    try tmp.dir.symLink(io, "incoming.wav", "linked.wav", .{});
    try expect(invoke(tmp.dir, &.{ "import", "template", "--into", "fresh", "--asset", "stem", "linked.wav", "audio/copied.wav" }, .{}), 4, "pipeline.SourceReadFailed");
    try absent(tmp.dir, "fresh");
    try tmp.dir.createDir(io, "occupied", .default_dir);
    try write(tmp.dir, "occupied/keep", "keep");
    try expect(invoke(tmp.dir, &.{ "import", "template", "--into", "occupied", "--asset", "stem", "incoming.wav", "audio/copied.wav" }, .{}), 4, "io.OutputExists");
    _ = try tmp.dir.statFile(io, "occupied/keep", .{});
}

test "unarranged import still reports the official storage gate and publishes no project" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try expect(invoke(tmp.dir, &.{ "new", "template" }, .{}), 0, "author.SourceProjectCreated");
    try write(tmp.dir, "incoming.wav", media.src44100);
    try expect(invoke(tmp.dir, args, .{}), 3, "pipeline.InvalidStorageDecision");
    try absent(tmp.dir, "imported");
}

test "literal report option sound identity is consumed by actual import and diagnostic output" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try setup(tmp.dir);
    const text = try fixture.source(a, 9600, 1, "mono", 4);
    defer a.free(text);
    const renamed = try std.mem.replaceOwned(u8, a, text, "\"stem\"", "\"--diagnostics-json\"");
    defer a.free(renamed);
    const manifest = try tmp.dir.createFile(io, "template/project.toml", .{});
    defer manifest.close(io);
    try manifest.writeStreamingAll(io, renamed);
    try expect(invoke(tmp.dir, &.{ "--diagnostics-json", "report.json", "import", "template", "--into", "imported", "--asset", "--diagnostics-json", "incoming.wav", "audio/copied.wav" }, .{}), 0, "author.ProjectImported");
    const bytes = try tmp.dir.readFileAlloc(io, "report.json", a, .limited(64 * 1024));
    defer a.free(bytes);
    var report = try std.json.parseFromSlice(std.json.Value, a, bytes, .{});
    defer report.deinit();
    try std.testing.expect(report.value.object.get("success").?.bool);
    _ = try tmp.dir.statFile(io, "imported/audio/copied.wav", .{});
}

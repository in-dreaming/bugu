//! Explicit preliminary CLI consumers, separate from arranged/full build gates.
const std = @import("std");
const builtin = @import("builtin");
const cli = @import("sme-authoring-cli");
const project = @import("sme-author-project");
const media = @import("sme-media-pipeline-fixtures");
const a = std.testing.allocator;
const io = std.testing.io;
const args: []const []const u8 = &.{ "import", "template", "--pre-arrangement", "--into", "imported", "--asset", "stem", "incoming.wav", "audio/original.wav" };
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
fn expect(result: cli.diagnostics.Result, code: u8, label: []const u8) !void {
    try std.testing.expectEqual(code, result.exit_code);
    try std.testing.expectEqualStrings(label, result.primary.?.code);
}
fn setup(root: std.Io.Dir) !void {
    try expect(invoke(root, &.{ "new", "template" }, .{}), 0, "author.SourceProjectCreated");
    try write(root, "incoming.wav", media.src44100);
}
fn absent(root: std.Io.Dir, path: []const u8) !void {
    try std.testing.expectError(error.FileNotFound, root.statFile(io, path, .{ .follow_symlinks = false }));
}
fn scope(value: std.json.Value) !void {
    try std.testing.expectEqualStrings("pre_arrangement", value.object.get("scope").?.string);
    try std.testing.expect(value.object.get("normalized_source_quality_checked").?.bool);
    for ([_][]const u8{ "segment_alignment_checked", "segment_loop_quality_checked", "storage_decided", "encoded_media_checked", "domain_validated", "bank_validated", "runtime_previewed" }) |field| try std.testing.expect(!value.object.get(field).?.bool);
}

test "pre-arrangement CLI requires an explicit exclusive ingestion mode" {
    try std.testing.expect(cli.arguments.parse(args).pre_arrangement);
    try std.testing.expect(cli.arguments.parse(args).failure == null);
    for ([_][]const []const u8{
        &.{ "import", "template", "--pre-arrangement" },
        &.{ "import", "template", "--pre-arrangement", "--into", "new" },
        &.{ "import", "template", "--pre-arrangement", "--pre-arrangement", "--into", "new", "--asset", "stem", "incoming.wav", "audio/source.wav" },
        &.{ "import", "template", "--pre-arrangement", "--analyze-only", "--into", "new", "--asset", "stem", "incoming.wav", "audio/source.wav" },
        &.{ "build", "template", "--pre-arrangement" },
    }) |argv| try std.testing.expect(cli.arguments.parse(argv).failure != null);
}

test "actual new project ingests before arrangement with deterministic truthful preliminary reports" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try setup(tmp.dir);
    const original = try tmp.dir.readFileAlloc(io, "template/project.toml", a, .limited(64 * 1024));
    defer a.free(original);
    var stdout: std.Io.Writer.Allocating = .init(a);
    defer stdout.deinit();
    var stderr: std.Io.Writer.Allocating = .init(a);
    defer stderr.deinit();
    const result = cli.run(a, io, tmp.dir, args, &stdout.writer, &stderr.writer, .{});
    try expect(result, 0, "author.SourceAssetsImported");
    try std.testing.expectEqual(@as(usize, 2), result.output_count);
    const status = result.primary.?.args.prearrangement_summary.publication;
    try std.testing.expect(status.container_retained and status.payload_published);
    try std.testing.expectEqual(.unverified, status.container_location);
    var report = try std.json.parseFromSlice(std.json.Value, a, stdout.written(), .{});
    defer report.deinit();
    try scope(report.value);
    const source = report.value.object.get("sources").?.array.items[0].object.get("analysis").?;
    try scope(source);
    try std.testing.expectEqualStrings("absent", source.object.get("loop_basis").?.string);
    try std.testing.expectEqual(@as(i64, 44100), source.object.get("source_import").?.object.get("source_rate_hz").?.integer);
    try std.testing.expectEqual(@as(i64, 48000), source.object.get("source_import").?.object.get("target_rate_hz").?.integer);
    try std.testing.expect(std.mem.indexOf(u8, stdout.written(), "incoming.wav") == null);
    try std.testing.expect(std.mem.indexOf(u8, stdout.written(), "audio/original.wav") == null);
    const root = try tmp.dir.openDir(io, "imported", .{ .follow_symlinks = false });
    defer root.close(io);
    var input = try project.read(a, io, root);
    defer input.deinit();
    try std.testing.expectEqual(@as(usize, 0), input.sourceAST().tables.segments.len);
    try std.testing.expectEqualStrings(&cli.diagnostics.hash(input.canonicalSource()), report.value.object.get("canonical_source_sha256").?.string);
    const bytes = try root.readFileAlloc(io, "audio/original.wav", a, .limited(64 * 1024));
    defer a.free(bytes);
    try std.testing.expectEqualSlices(u8, media.src44100, bytes);
    const after = try tmp.dir.readFileAlloc(io, "template/project.toml", a, .limited(64 * 1024));
    defer a.free(after);
    try std.testing.expectEqualSlices(u8, original, after);
    var again: std.Io.Writer.Allocating = .init(a);
    defer again.deinit();
    try expect(cli.run(a, io, tmp.dir, &.{ "import", "template", "--pre-arrangement", "--into", "repeated", "--asset", "stem", "incoming.wav", "audio/original.wav" }, &again.writer, &stderr.writer, .{}), 0, "author.SourceAssetsImported");
    try std.testing.expectEqualSlices(u8, stdout.written(), again.written());
    try expect(invoke(tmp.dir, &.{ "validate", "imported", "--source-only" }, .{}), 0, "author.SourceOnlyValidated");
    try expect(invoke(tmp.dir, &.{ "import", "imported", "--analyze-only" }, .{}), 3, "pipeline.InvalidStorageDecision");
    try std.testing.expect(invoke(tmp.dir, &.{ "build", "imported", "--output", "unarranged.smebank" }, .{}).exit_code != 0);
    try absent(tmp.dir, "unarranged.smebank");
}

test "pre-arrangement reports publish only truthful final status and retain committed output on late report failure" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try setup(tmp.dir);
    const result = invoke(tmp.dir, &.{ "--diagnostics-json", "report.json", "import", "template", "--pre-arrangement", "--into", "imported", "--asset", "stem", "incoming.wav", "audio/original.wav" }, .{ .report_fault = .publish });
    try expect(result, 4, "author.SourceAssetsImported");
    try std.testing.expect(result.primary.?.args.prearrangement_summary.publication.payload_published);
    try std.testing.expectEqual(@as(usize, 2), result.output_count);
    try std.testing.expectEqualStrings("io.DiagnosticsOutputFailed", result.secondary.?.code);
    _ = try tmp.dir.statFile(io, "imported/project.toml", .{});
    _ = try tmp.dir.statFile(io, "imported/audio/original.wav", .{});
    try absent(tmp.dir, "report.json");
}

test "pre-arrangement does not publish after required output or staging failures" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try setup(tmp.dir);
    try expect(invoke(tmp.dir, args, .{ .human_output_failure = true }), 4, "io.OutputUnavailable");
    try absent(tmp.dir, "imported");
    for ([_]cli.ingestion.Fault{ .reserve, .asset_write, .asset_sync, .manifest, .publish }) |fault| {
        const result = invoke(tmp.dir, args, .{ .import_fault = fault });
        try expect(result, 4, "io.OutputUnavailable");
        try std.testing.expectEqual(@as(usize, 0), result.output_count);
        const publication = result.primary.?.args.import_publication;
        try std.testing.expect(!publication.payload_published);
        try std.testing.expectEqual(fault != .reserve, publication.container_retained);
        if (fault != .reserve) try std.testing.expectEqual(.removed, publication.payload_cleanup);
        try absent(tmp.dir, "imported");
    }
}

test "pre-arrangement protects source destination and diagnostic namespaces" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try setup(tmp.dir);
    try write(tmp.dir, "incoming.json", media.src44100);
    try expect(invoke(tmp.dir, &.{ "--diagnostics-json", "incoming.json", "import", "template", "--pre-arrangement", "--into", "imported", "--asset", "stem", "incoming.json", "audio/original.wav" }, .{}), 4, "io.OutputUnavailable");
    const unchanged = try tmp.dir.readFileAlloc(io, "incoming.json", a, .limited(64 * 1024));
    defer a.free(unchanged);
    try std.testing.expectEqualSlices(u8, media.src44100, unchanged);
    for ([_][]const u8{ "imported/report.json", "template/audio/report.json" }) |report| try expect(invoke(tmp.dir, &.{ "--diagnostics-json", report, "import", "template", "--pre-arrangement", "--into", "imported", "--asset", "stem", "incoming.wav", "audio/original.wav" }, .{}), 4, "io.OutputUnavailable");
    try expect(invoke(tmp.dir, &.{ "import", "template", "--pre-arrangement", "--into", "template/audio/fresh", "--asset", "stem", "incoming.wav", "audio/original.wav" }, .{}), 4, "io.OutputUnavailable");
    try absent(tmp.dir, "imported");
    try write(tmp.dir, "imported", "keep existing file");
    try expect(invoke(tmp.dir, args, .{}), 4, "io.OutputExists");
}

test "pre-arrangement refuses symlink inputs and authenticates unchanged originals" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try setup(tmp.dir);
    try tmp.dir.symLink(io, "incoming.wav", "linked.wav", .{});
    try expect(invoke(tmp.dir, &.{ "import", "template", "--pre-arrangement", "--into", "linked-output", "--asset", "stem", "linked.wav", "audio/original.wav" }, .{}), 4, "pipeline.SourceReadFailed");
    try absent(tmp.dir, "linked-output");
    try expect(invoke(tmp.dir, args, .{}), 0, "author.SourceAssetsImported");
    const file = try tmp.dir.createFile(io, "imported/audio/original.wav", .{});
    defer file.close(io);
    try file.writeStreamingAll(io, "altered captured source");
    const result = invoke(tmp.dir, &.{ "import", "imported", "--pre-arrangement", "--into", "modified", "--asset", "other-stem", "incoming.wav", "audio/other.wav" }, .{});
    try expect(result, 3, "pipeline.SourceExpectationMismatch");
    try std.testing.expectEqual(.source_hash, result.primary.?.args.pipeline_failure.source_expectation.?.field);
    try absent(tmp.dir, "modified");
}

test "pre-arrangement retains literal option-shaped sound IDs and rejects genuine report duplicates" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try setup(tmp.dir);
    const duplicate: []const []const u8 = &.{ "--diagnostics-json", "report.json", "import", "template", "--pre-arrangement", "--into", "imported", "--asset", "--diagnostics-json", "incoming.wav", "audio/original.wav", "--diagnostics-json", "other.json" };
    try expect(invoke(tmp.dir, duplicate, .{}), 2, "cli.InvalidArguments");
    try absent(tmp.dir, "report.json");
    try absent(tmp.dir, "imported");
    try expect(invoke(tmp.dir, &.{ "--diagnostics-json", "report.json", "import", "template", "--pre-arrangement", "--into", "imported", "--asset", "--diagnostics-json", "incoming.wav", "audio/original.wav" }, .{}), 0, "author.SourceAssetsImported");
    const bytes = try tmp.dir.readFileAlloc(io, "report.json", a, .limited(64 * 1024));
    defer a.free(bytes);
    var report = try std.json.parseFromSlice(std.json.Value, a, bytes, .{});
    defer report.deinit();
    try std.testing.expect(report.value.object.get("success").?.bool);
    try scope(report.value.object.get("diagnostics").?.array.items[0].object.get("args").?);
}

test "pre-arrangement preserves actual multiple source counts without adding segments" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try setup(tmp.dir);
    const result = invoke(tmp.dir, &.{ "import", "template", "--pre-arrangement", "--into", "imported", "--asset", "z-stem", "incoming.wav", "audio/z.wav", "--asset", "a-stem", "incoming.wav", "audio/a.wav" }, .{});
    try expect(result, 0, "author.SourceAssetsImported");
    try std.testing.expectEqual(@as(usize, 2), result.primary.?.args.prearrangement_summary.selected_assets);
    try std.testing.expectEqual(@as(usize, 2), result.primary.?.args.prearrangement_summary.published_assets);
    const root = try tmp.dir.openDir(io, "imported", .{ .follow_symlinks = false });
    defer root.close(io);
    var input = try project.read(a, io, root);
    defer input.deinit();
    try std.testing.expectEqual(@as(usize, 2), input.sourceAST().tables.sounds.len);
    try std.testing.expectEqual(@as(usize, 0), input.sourceAST().tables.segments.len);
}

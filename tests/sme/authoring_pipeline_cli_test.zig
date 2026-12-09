//! Focused new CLI orchestration/path publication consumers; no old review roots.
const std = @import("std");
const builtin = @import("builtin");
const cli = @import("sme-authoring-cli");
const fixture = @import("sme-author-pipeline-fixture");
const media = @import("sme-media-pipeline-fixtures");
const a = std.testing.allocator;
const io = std.testing.io;
fn invoke(root: std.Io.Dir, argv: []const []const u8, options: cli.Options) cli.diagnostics.Result {
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    var err: std.Io.Writer.Allocating = .init(a);
    defer err.deinit();
    return cli.run(a, io, root, argv, &out.writer, &err.writer, options);
}
fn write(dir: std.Io.Dir, path: []const u8, bytes: []const u8) !void {
    const file = try dir.createFile(io, path, .{ .exclusive = true });
    defer file.close(io);
    try file.writeStreamingAll(io, bytes);
}
fn setup(dir: std.Io.Dir) !void {
    const text = try fixture.source(a, 9600, 1, "mono", 4);
    defer a.free(text);
    try dir.createDir(io, "audio", .default_dir);
    try dir.createDir(io, "markers", .default_dir);
    try write(dir, "project.toml", text);
    try write(dir, "audio/private-recording.wav", media.src44100);
}
fn absent(dir: std.Io.Dir, path: []const u8) !void {
    try std.testing.expectError(error.FileNotFound, dir.statFile(io, path, .{ .follow_symlinks = false }));
}
fn expect(result: cli.diagnostics.Result, exit: u8, code: []const u8) !void {
    try std.testing.expectEqual(exit, result.exit_code);
    try std.testing.expectEqualStrings(code, result.primary.?.code);
}

test "pipeline CLI flags are explicit bounded and do not alter original option ownership" {
    for ([_][]const []const u8{ &.{ "import", ".", "--analyze-only" }, &.{ "build", ".", "--output", "out.smebank" }, &.{ "--diagnostics-json", "r.json", "build", ".", "--output", "out.smebank" } }) |argv| try std.testing.expect(cli.arguments.parse(argv).failure == null);
    for ([_][]const []const u8{ &.{ "import", ".", "--analyze-only", "--analyze-only" }, &.{ "build", ".", "--output" }, &.{ "build", ".", "--output", "../out.smebank" }, &.{ "build", ".", "--output", "out.bin" }, &.{ "build", ".", "--output", "one.smebank", "--output", "two.smebank" }, &.{ "validate", ".", "--output", "out.smebank" } }) |argv| try std.testing.expect(cli.arguments.parse(argv).failure != null);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const owned_value: []const []const u8 = &.{ "--diagnostics-json", "owned.json", "build", "missing", "--output", "--diagnostics-json" };
    const parsed = cli.arguments.parse(owned_value);
    try std.testing.expectEqual(cli.arguments.Reason.unsafe, parsed.failure.?.reason);
    try std.testing.expectEqualStrings("owned.json", parsed.report.?);
    try expect(invoke(tmp.dir, owned_value, .{}), 2, "cli.InvalidArguments");
    _ = try tmp.dir.statFile(io, "owned.json", .{});
    const duplicate: []const []const u8 = &.{ "--diagnostics-json", "duplicate.json", "build", "missing", "--output", "--diagnostics-json", "--diagnostics-json", "other.json" };
    try std.testing.expectEqual(cli.arguments.Reason.duplicate, cli.arguments.parse(duplicate).failure.?.reason);
    try expect(invoke(tmp.dir, duplicate, .{}), 2, "cli.InvalidArguments");
    try absent(tmp.dir, "duplicate.json");
    try absent(tmp.dir, "other.json");
    try absent(tmp.dir, "missing");
}

test "pipeline CLI real analysis validate build inspect with standalone detailed JSON" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try setup(tmp.dir);
    try expect(invoke(tmp.dir, &.{ "import", "." }, .{}), 5, "cli.CapabilityUnavailable");
    try expect(invoke(tmp.dir, &.{ "import", ".", "--analyze-only" }, .{}), 0, "author.MediaAnalyzed");
    try expect(invoke(tmp.dir, &.{ "validate", "." }, .{}), 0, "author.ProjectValidated");
    try absent(tmp.dir, "out.smebank");
    var stdout: std.Io.Writer.Allocating = .init(a);
    defer stdout.deinit();
    var stderr: std.Io.Writer.Allocating = .init(a);
    defer stderr.deinit();
    const built = cli.run(a, io, tmp.dir, &.{ "--diagnostics-json", "built.json", "build", ".", "--output", "out.smebank" }, &stdout.writer, &stderr.writer, .{});
    try expect(built, 0, "author.BankBuilt");
    try std.testing.expectEqual(@as(usize, 1), built.output_count);
    const bytes = try tmp.dir.readFileAlloc(io, "out.smebank", a, .limited(1024 * 1024));
    defer a.free(bytes);
    try std.testing.expectEqualStrings(&cli.diagnostics.hash(bytes), &built.outputs[0].hash);
    var json = try std.json.parseFromSlice(std.json.Value, a, stdout.written(), .{});
    defer json.deinit();
    try std.testing.expectEqualStrings("compiled", json.value.object.get("scope").?.string);
    try expect(invoke(tmp.dir, &.{ "inspect", "out.smebank" }, .{}), 0, "author.BankInspected");
    try expect(invoke(tmp.dir, &.{ "preview", "." }, .{}), 5, "cli.CapabilityUnavailable");
    const report = try tmp.dir.readFileAlloc(io, "built.json", a, .limited(64 * 1024));
    defer a.free(report);
    try std.testing.expect(std.mem.indexOf(u8, report, "private-recording") == null);
    try std.testing.expect(std.mem.indexOf(u8, report, "compiled_bank") != null);
    try expect(invoke(tmp.dir, &.{ "build", ".", "--output", "out.smebank" }, .{}), 4, "io.OutputExists");
}

test "pipeline CLI source namespaces and failed report preflight prevent bank publication" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try setup(tmp.dir);
    try tmp.dir.createDir(io, "profiles", .default_dir);
    try tmp.dir.createDir(io, ".sme-recovery", .default_dir);
    for ([_][]const u8{ "audio/fresh.smebank", "markers/fresh.smebank", "profiles/fresh.smebank", ".sme-recovery/fresh.smebank" }) |path| {
        try expect(invoke(tmp.dir, &.{ "build", ".", "--output", path }, .{}), 4, "io.OutputUnavailable");
        try absent(tmp.dir, path);
    }
    try write(tmp.dir, "already.json", "preserve");
    try expect(invoke(tmp.dir, &.{ "--diagnostics-json", "already.json", "build", ".", "--output", "fresh.smebank" }, .{}), 4, "io.OutputExists");
    try absent(tmp.dir, "fresh.smebank");
    try expect(invoke(tmp.dir, &.{ "--diagnostics-json", "audio/fresh.json", "build", ".", "--output", "fresh.smebank" }, .{}), 4, "io.OutputUnavailable");
    try absent(tmp.dir, "audio/fresh.json");
    try absent(tmp.dir, "fresh.smebank");
}

test "pipeline CLI bank write sync publish failures leave no destination or temporary" {
    for ([_]cli.output.Fault{ .reserve, .write, .sync, .publish }) |fault| {
        var tmp = std.testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        try setup(tmp.dir);
        const result = invoke(tmp.dir, &.{ "build", ".", "--output", "fresh.smebank" }, .{ .bank_fault = fault });
        try std.testing.expectEqual(@as(u8, 4), result.exit_code);
        try std.testing.expectEqual(@as(usize, 0), result.output_count);
        try absent(tmp.dir, "fresh.smebank");
        var iter = tmp.dir.iterate();
        while (try iter.next(io)) |entry| try std.testing.expect(std.mem.eql(u8, entry.name, "audio") or std.mem.eql(u8, entry.name, "markers") or std.mem.eql(u8, entry.name, "project.toml"));
    }
}

test "pipeline CLI late diagnostic failure retains honest committed bank" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try setup(tmp.dir);
    const result = invoke(tmp.dir, &.{ "--diagnostics-json", "late.json", "build", ".", "--output", "out.smebank" }, .{ .report_fault = .publish });
    try std.testing.expectEqual(@as(u8, 4), result.exit_code);
    try std.testing.expectEqual(@as(usize, 1), result.output_count);
    try std.testing.expectEqualStrings("author.BankBuilt", result.primary.?.code);
    _ = try tmp.dir.statFile(io, "out.smebank", .{});
    try absent(tmp.dir, "late.json");
}

test "pipeline CLI human output failure and missing producer cannot publish bank" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try setup(tmp.dir);
    try std.testing.expectEqual(@as(u8, 4), invoke(tmp.dir, &.{ "build", ".", "--output", "out.smebank" }, .{ .human_output_failure = true }).exit_code);
    try absent(tmp.dir, "out.smebank");
    try expect(invoke(tmp.dir, &.{ "new", "empty" }, .{}), 0, "author.SourceProjectCreated");
    try expect(invoke(tmp.dir, &.{ "build", "empty", "--output", "missing-pass.smebank" }, .{}), 5, "pipeline.MissingRequiredPass");
    try absent(tmp.dir, "missing-pass.smebank");
}

test "pipeline CLI rejects bank symlink parents leaves and inspect links" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try setup(tmp.dir);
    try tmp.dir.createDir(io, "actual", .default_dir);
    try tmp.dir.symLink(io, "actual", "linked", .{ .is_directory = true });
    try tmp.dir.symLink(io, "missing", "linked.smebank", .{});
    try expect(invoke(tmp.dir, &.{ "build", ".", "--output", "linked/out.smebank" }, .{}), 4, "io.OutputUnavailable");
    try expect(invoke(tmp.dir, &.{ "build", ".", "--output", "linked.smebank" }, .{}), 4, "io.OutputExists");
    try expect(invoke(tmp.dir, &.{ "inspect", "linked.smebank" }, .{}), 4, "io.InputUnavailable");
    try absent(tmp.dir, "actual/out.smebank");
    try absent(tmp.dir, "missing");
}

test "pipeline OOM rendering retains owned stage and identity without allocating" {
    const failure: cli.pipeline.Failure = .{ .stage = .media, .sound_id = 17 };
    const diagnostic = cli.diagnostics.pipelineFailure(error.OutOfMemory, failure);
    try std.testing.expectEqualStrings("internal.OutOfMemory", diagnostic.code);
    try std.testing.expectEqual(cli.pipeline.Stage.media, diagnostic.args.pipeline_failure.stage);
    try std.testing.expectEqual(@as(u64, 17), diagnostic.context.context.object_id.?);
    const result: cli.diagnostics.Result = .{ .command = .build, .exit_code = 6, .primary = diagnostic };
    var buffer: [64 * 1024]u8 = undefined;
    const bytes = try cli.diagnostics.renderJson(&result, &buffer);
    try std.testing.expect(std.mem.indexOf(u8, bytes, "\"stage\": \"media\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, bytes, "\"object_id\": \"17\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, bytes, "\"success\": false") != null);
    try std.testing.expect(std.mem.indexOf(u8, bytes, "\"outputs\": []") != null);
}

//! Focused real preview CLI consumers; no legacy review roots or synthetic trace.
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
fn write(root: std.Io.Dir, path: []const u8, bytes: []const u8) !void {
    const file = try root.createFile(io, path, .{ .exclusive = true });
    defer file.close(io);
    try file.writeStreamingAll(io, bytes);
}
fn setupSource(root: std.Io.Dir, source: []const u8) !void {
    try root.createDir(io, "audio", .default_dir);
    try root.createDir(io, "markers", .default_dir);
    try write(root, "project.toml", source);
    try write(root, "audio/private-recording.wav", media.src44100);
}
fn setup(root: std.Io.Dir) !void {
    const source = try fixture.source(a, 9600, 1, "mono", 4);
    defer a.free(source);
    try setupSource(root, source);
}
fn absent(root: std.Io.Dir, path: []const u8) !void {
    try std.testing.expectError(error.FileNotFound, root.statFile(io, path, .{ .follow_symlinks = false }));
}
fn expect(result: cli.diagnostics.Result, exit: u8, code: []const u8) !void {
    try std.testing.expectEqual(exit, result.exit_code);
    try std.testing.expectEqualStrings(code, result.primary.?.code);
    try std.testing.expect(result.preview_failure.retained_session == null);
}
const basic: []const []const u8 = &.{ "preview", ".", "--into", "fresh", "--frames", "2048" };
const filenames = [_][]const u8{ "bank.smebank", "preview.wav", "inputs.smerpl", "schedule.smesch", "manifest.json" };

test "ordinary build and preview reject sidechain metadata rather than omit its effect" {
    const source = try fixture.source(a, 9600, 1, "mono", 4);
    defer a.free(source);
    // Even malformed declaration bytes must not become an ordinary success.
    const declared = try std.mem.concat(a, u8, &.{ source, "\n[[author_metadata]]\nid=\"bugu.fixed-sidechain.v1\"\noptional=true\nvalue=\"{}\"\n" });
    defer a.free(declared);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try setupSource(tmp.dir, declared);
    const build = invoke(tmp.dir, &.{ "build", ".", "--output", "out.smebank" }, .{});
    try expect(build, 3, "pipeline.SidechainRequiresExplicitBundle");
    try std.testing.expectEqual(@as(usize, 0), build.output_count);
    try absent(tmp.dir, "out.smebank");
    const preview = invoke(tmp.dir, basic, .{});
    try expect(preview, 3, "pipeline.SidechainRequiresExplicitBundle");
    try std.testing.expectEqual(@as(usize, 0), preview.output_count);
    try absent(tmp.dir, "fresh");
}

test "preview CLI explicit frame grammar and option ownership preserve diagnostics semantics" {
    try std.testing.expect(cli.arguments.parse(basic).failure == null);
    for ([_][]const []const u8{
        &.{ "preview", ".", "--into", "fresh" },
        &.{ "preview", ".", "--frames", "2048" },
        &.{ "preview", ".", "--into", "fresh", "--frames", "1" },
        &.{ "preview", ".", "--into", "fresh", "--frames", "0" },
        &.{ "preview", ".", "--into", "fresh", "--frames", "+256" },
        &.{ "preview", ".", "--into", "fresh", "--frames", "524544" },
        &.{ "preview", ".", "--into", "fresh", "--frames", "2048", "--pause-at", "2048" },
        &.{ "preview", ".", "--into", "fresh", "--frames", "2048", "--pause-at", "1024", "--resume-at", "512" },
        &.{ "preview", ".", "--into", "fresh", "--frames", "2048", "--state-at", "256" },
        &.{ "preview", ".", "--into", "fresh", "--frames", "2048", "--frames", "1024" },
    }) |argv| try std.testing.expect(cli.arguments.parse(argv).failure != null);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const owned: []const []const u8 = &.{ "--diagnostics-json", "owned.json", "preview", "missing", "--into", "--diagnostics-json", "--frames", "256" };
    const parsed = cli.arguments.parse(owned);
    try std.testing.expectEqual(.unsafe, parsed.failure.?.reason);
    try std.testing.expectEqualStrings("owned.json", parsed.report.?);
    try expect(invoke(tmp.dir, owned, .{}), 2, "cli.InvalidArguments");
    _ = try tmp.dir.statFile(io, "owned.json", .{});
    const duplicate: []const []const u8 = &.{ "--diagnostics-json", "duplicate.json", "preview", "missing", "--into", "fresh", "--frames", "256", "--state-at", "0", "--diagnostics-json", "--diagnostics-json", "other.json" };
    try std.testing.expectEqual(.duplicate, cli.arguments.parse(duplicate).failure.?.reason);
    try expect(invoke(tmp.dir, duplicate, .{}), 2, "cli.InvalidArguments");
    try absent(tmp.dir, "duplicate.json");
    try absent(tmp.dir, "other.json");
    try absent(tmp.dir, "fresh");
}

test "preview CLI runs real build public runtime replay and deterministic five-file publication" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try setup(tmp.dir);
    var stdout: std.Io.Writer.Allocating = .init(a);
    defer stdout.deinit();
    var stderr: std.Io.Writer.Allocating = .init(a);
    defer stderr.deinit();
    const result = cli.run(a, io, tmp.dir, &.{ "--diagnostics-json", "run.json", "preview", ".", "--into", "fresh", "--frames", "2048" }, &stdout.writer, &stderr.writer, .{});
    try expect(result, 0, "author.PreviewRendered");
    try std.testing.expect(result.preview_publication.payload_published and result.preview_publication.container_retained);
    try std.testing.expectEqual(.unverified, result.preview_publication.container_location);
    try std.testing.expectEqual(@as(?u16, 0o700), result.preview_publication.container_mode_at_acquisition);
    const first = try tmp.dir.openDir(io, "fresh", .{});
    defer first.close(io);
    const manifest = try first.readFileAlloc(io, "manifest.json", a, .limited(64 * 1024));
    defer a.free(manifest);
    try std.testing.expectEqualSlices(u8, manifest, stdout.written());
    try std.testing.expectEqualStrings(&cli.diagnostics.hash(manifest), &result.outputs[0].hash);
    var report = try std.json.parseFromSlice(std.json.Value, a, manifest, .{});
    defer report.deinit();
    try std.testing.expect(report.value.object.get("complete_recording").?.bool);
    try std.testing.expect(report.value.object.get("fresh_owner_replay_verified").?.bool);
    try std.testing.expectEqualStrings("compatibility_resident_stereo", report.value.object.get("runtime_mode").?.string);
    try std.testing.expect(std.mem.indexOf(u8, manifest, "private-recording") == null and std.mem.indexOf(u8, manifest, "production note") == null);
    try expect(invoke(tmp.dir, &.{ "preview", ".", "--into", "second", "--frames", "2048" }, .{}), 0, "author.PreviewRendered");
    const second = try tmp.dir.openDir(io, "second", .{});
    defer second.close(io);
    for (filenames) |name| {
        const one = try first.readFileAlloc(io, name, a, .limited(16 * 1024 * 1024));
        defer a.free(one);
        const two = try second.readFileAlloc(io, name, a, .limited(16 * 1024 * 1024));
        defer a.free(two);
        try std.testing.expectEqualSlices(u8, one, two);
    }
    try expect(invoke(tmp.dir, basic, .{}), 4, "io.OutputExists");
}

test "preview CLI extra requests create genuine complete inputs and public phase receipts" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try setup(tmp.dir);
    const result = invoke(tmp.dir, &.{ "preview", ".", "--into", "fresh", "--frames", "2048", "--pause-at", "512", "--resume-at", "1024", "--stop-at", "1536" }, .{});
    try expect(result, 0, "author.PreviewRendered");
    const bytes = try tmp.dir.readFileAlloc(io, "fresh/inputs.smerpl", a, .limited(8 * 1024 * 1024));
    defer a.free(bytes);
    var decoded = try cli.preview.trace.decode(cli.preview.trace.Input, a, bytes, 4096);
    defer decoded.deinit();
    try std.testing.expect(decoded.header.complete);
    var request_count: usize = 0;
    for (decoded.records) |record| switch (record.payload) {
        .request => request_count += 1,
        else => {},
    };
    try std.testing.expectEqual(@as(usize, 4), request_count);
    const manifest = try tmp.dir.readFileAlloc(io, "fresh/manifest.json", a, .limited(64 * 1024));
    defer a.free(manifest);
    var report = try std.json.parseFromSlice(std.json.Value, a, manifest, .{});
    defer report.deinit();
    try std.testing.expectEqual(@as(i64, 4), report.value.object.get("accepted_requests").?.integer);
    try std.testing.expectEqual(@as(i64, 4), report.value.object.get("executed_or_cancelled_phases").?.integer);
}

test "preview CLI state lookup keeps option-shaped IDs owned and missing states are usage errors" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try fixture.source(a, 9600, 1, "mono", 4);
    defer a.free(base);
    const source = try std.mem.replaceOwned(u8, a, base, "\"idle\"", "\"--diagnostics-json\"");
    defer a.free(source);
    try setupSource(tmp.dir, source);
    const owned: []const []const u8 = &.{ "--diagnostics-json", "run.json", "preview", ".", "--into", "fresh", "--frames", "2048", "--state-at", "512", "--diagnostics-json" };
    try std.testing.expect(cli.arguments.parse(owned).failure == null);
    try expect(invoke(tmp.dir, owned, .{}), 0, "author.PreviewRendered");
    try expect(invoke(tmp.dir, &.{ "preview", ".", "--into", "missing-state", "--frames", "2048", "--state-at", "512", "unknown" }, .{}), 2, "cli.InvalidArguments");
    try absent(tmp.dir, "missing-state");
}

test "preview CLI source namespace report overlap and symlinks cannot publish or clobber" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try setup(tmp.dir);
    for ([_][]const u8{ "audio/fresh", "markers/fresh", "project.toml", "audio" }) |path| {
        try expect(invoke(tmp.dir, &.{ "preview", ".", "--into", path, "--frames", "2048" }, .{}), 4, "io.OutputUnavailable");
    }
    try expect(invoke(tmp.dir, &.{ "--diagnostics-json", "fresh/report.json", "preview", ".", "--into", "fresh", "--frames", "2048" }, .{}), 4, "io.OutputUnavailable");
    try absent(tmp.dir, "fresh");
    try expect(invoke(tmp.dir, &.{ "--diagnostics-json", "audio/report.json", "preview", ".", "--into", "fresh", "--frames", "2048" }, .{}), 4, "io.OutputUnavailable");
    try absent(tmp.dir, "audio/report.json");
    try write(tmp.dir, "exists", "preserve");
    try expect(invoke(tmp.dir, &.{ "preview", ".", "--into", "exists", "--frames", "2048" }, .{}), 4, "io.OutputExists");
    if (builtin.os.tag != .windows) {
        try tmp.dir.createDir(io, "target", .default_dir);
        try tmp.dir.symLink(io, "target", "linked", .{ .is_directory = true });
        try expect(invoke(tmp.dir, &.{ "preview", ".", "--into", "linked/fresh", "--frames", "2048" }, .{}), 4, "io.OutputUnavailable");
        try expect(invoke(tmp.dir, &.{ "preview", ".", "--into", "linked", "--frames", "2048" }, .{}), 4, "io.OutputExists");
        try absent(tmp.dir, "target/fresh");
    }
}

test "preview CLI uses unchanged full build gate and real public capability rejection" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try expect(invoke(tmp.dir, &.{ "new", "empty" }, .{}), 0, "author.SourceProjectCreated");
    try expect(invoke(tmp.dir, &.{ "preview", "empty", "--into", "no-pass", "--frames", "2048" }, .{}), 5, "pipeline.MissingRequiredPass");
    try absent(tmp.dir, "no-pass");
    const base = try fixture.source(a, 9600, 1, "mono", 4);
    defer a.free(base);
    const source = try std.mem.replaceOwned(u8, a, base, "id=\"master\"\nlayout=", "id=\"master\"\ngain_db=-3\nlayout=");
    defer a.free(source);
    try std.testing.expect(!std.mem.eql(u8, base, source));
    try setupSource(tmp.dir, source);
    const unsupported = invoke(tmp.dir, basic, .{});
    try expect(unsupported, 5, "preview.UnsupportedCapability");
    try std.testing.expectEqual(cli.preview.Stage.create, unsupported.primary.?.args.preview_status.stage.?);
    try absent(tmp.dir, "fresh");
}

test "preview CLI stdout and grouped publication failures publish no success artifact" {
    for ([_]cli.preview_bundle.Fault{ .reserve, .file_write, .file_sync, .publish }) |fault| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try setup(tmp.dir);
        const result = invoke(tmp.dir, basic, .{ .preview_fault = fault });
        try expect(result, 4, "io.OutputUnavailable");
        try std.testing.expectEqual(@as(usize, 0), result.output_count);
        try std.testing.expect(!result.preview_publication.payload_published);
        try std.testing.expectEqual(if (fault == .reserve) @as(@TypeOf(result.preview_publication.payload_cleanup), .not_needed) else .removed, result.preview_publication.payload_cleanup);
        try absent(tmp.dir, "fresh");
    }
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try setup(tmp.dir);
    const result = invoke(tmp.dir, basic, .{ .human_output_failure = true });
    try expect(result, 4, "io.OutputUnavailable");
    try std.testing.expect(!result.preview_publication.container_retained);
    try absent(tmp.dir, "fresh");
}

test "preview CLI late diagnostic failure retains truthful committed group status" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try setup(tmp.dir);
    var stdout: std.Io.Writer.Allocating = .init(a);
    defer stdout.deinit();
    var stderr: std.Io.Writer.Allocating = .init(a);
    defer stderr.deinit();
    const result = cli.run(a, io, tmp.dir, &.{ "--diagnostics-json", "late.json", "preview", ".", "--into", "fresh", "--frames", "2048" }, &stdout.writer, &stderr.writer, .{ .report_fault = .publish });
    try expect(result, 4, "author.PreviewRendered");
    try std.testing.expectEqual(@as(usize, 1), result.output_count);
    try std.testing.expect(result.preview_publication.payload_published);
    try std.testing.expect(std.mem.indexOf(u8, stderr.written(), "preview group remains committed") != null);
    for (filenames) |name| {
        const path = try std.fmt.allocPrint(a, "fresh/{s}", .{name});
        defer a.free(path);
        _ = try tmp.dir.statFile(io, path, .{});
    }
    try absent(tmp.dir, "late.json");
}

test "preview diagnostic exhaustion keeps public stage and numeric rejection without owner pointers" {
    const failure: cli.preview.Failure = .{ .stage = .replay, .cleanup_failed = true, .rejected_request = .{ .id = 17, .reason = error.InvalidState } };
    var result: cli.diagnostics.Result = .{ .command = .preview, .exit_code = 6, .primary = cli.diagnostics.previewFailure(error.OutOfMemory, failure) };
    var storage: [64 * 1024]u8 = undefined;
    const bytes = try cli.diagnostics.renderJson(&result, &storage);
    try std.testing.expect(std.mem.indexOf(u8, bytes, "internal.OutOfMemory") != null);
    try std.testing.expect(std.mem.indexOf(u8, bytes, "\"stage\": \"replay\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, bytes, "\"rejected_request_id\": 17") != null);
    try std.testing.expect(std.mem.indexOf(u8, bytes, "\"cleanup_pending\": true") != null);
    try std.testing.expect(std.mem.indexOf(u8, bytes, "retained_session") == null);
    try std.testing.expectError(error.InvalidState, result.retryPreviewCleanup());
}

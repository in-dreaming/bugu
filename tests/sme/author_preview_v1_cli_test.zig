//! New explicit-mode consumers; all media/build/render paths are real.
const std = @import("std");
const cli = @import("sme-authoring-cli");
const fixture = @import("sme-author-pipeline-fixture");
const media = @import("sme-media-pipeline-fixtures");
const a = std.testing.allocator;
const io = std.testing.io;
const basic: []const []const u8 = &.{ "preview", ".", "--runtime", "v1", "--render-only", "--into", "fresh", "--frames", "2048" };
fn invoke(root: std.Io.Dir, argv: []const []const u8, options: cli.Options) cli.diagnostics.Result {
    var stdout: std.Io.Writer.Allocating = .init(a);
    defer stdout.deinit();
    var stderr: std.Io.Writer.Allocating = .init(a);
    defer stderr.deinit();
    return cli.run(a, io, root, argv, &stdout.writer, &stderr.writer, options);
}
fn setup(root: std.Io.Dir, limit: u64) !void {
    const text = try fixture.source(a, limit, 1, "mono", 4);
    defer a.free(text);
    try root.createDir(io, "audio", .default_dir);
    try root.createDir(io, "markers", .default_dir);
    try root.writeFile(io, .{ .sub_path = "project.toml", .data = text });
    try root.writeFile(io, .{ .sub_path = "audio/private-recording.wav", .data = media.src44100 });
}
fn absent(root: std.Io.Dir, path: []const u8) !void {
    try std.testing.expectError(error.FileNotFound, root.statFile(io, path, .{ .follow_symlinks = false }));
}
fn expect(result: cli.diagnostics.Result, code: []const u8, exit: u8) !void {
    if (result.exit_code != exit) std.debug.print("actual CLI exit={d}, diagnostic={s}, V1 stage={s}, first_error={?s}\n", .{ result.exit_code, if (result.primary) |primary| primary.code else "none", @tagName(result.preview_v1_failure.stage), if (result.preview_v1_failure.first_error) |err| @errorName(err) else null });
    try std.testing.expectEqual(exit, result.exit_code);
    try std.testing.expectEqualStrings(code, result.primary.?.code);
    try std.testing.expect(result.preview_failure.retained_session == null and result.preview_v1_failure.retained_session == null);
}

test "explicit V1 mode parses bounded owned values and rejects conflicting flags" {
    const parsed = cli.arguments.parse(basic);
    try std.testing.expect(parsed.failure == null and parsed.preview_runtime == .v1 and parsed.render_only);
    for ([_][]const []const u8{
        &.{ "preview", ".", "--render-only", "--into", "x", "--frames", "256" },
        &.{ "preview", ".", "--runtime", "v1", "--runtime", "v1", "--into", "x", "--frames", "256" },
        &.{ "preview", ".", "--runtime", "v1", "--render-only", "--render-only", "--into", "x", "--frames", "256" },
        &.{ "preview", ".", "--runtime", "unknown", "--into", "x", "--frames", "256" },
    }) |argv| try std.testing.expect(cli.arguments.parse(argv).failure != null);
    const owned = cli.arguments.parse(&.{ "--diagnostics-json", "owned.json", "preview", ".", "--runtime", "--diagnostics-json", "--into", "x", "--frames", "256" });
    try std.testing.expectEqual(cli.arguments.Reason.unsupported_target, owned.failure.?.reason);
    try std.testing.expectEqualStrings("owned.json", owned.report.?);
    const duplicate = cli.arguments.parse(&.{ "--diagnostics-json", "one.json", "preview", ".", "--runtime", "v1", "--render-only", "--into", "x", "--frames", "256", "--diagnostics-json", "two.json" });
    try std.testing.expectEqual(cli.arguments.Reason.duplicate, duplicate.failure.?.reason);
    try std.testing.expect(duplicate.report == null);
}

test "V1 replay refuses explicitly before missing-project access or preview publication" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const result = invoke(tmp.dir, &.{ "--diagnostics-json", "refused.json", "preview", "missing", "--runtime", "v1", "--into", "fresh", "--frames", "2048" }, .{});
    try expect(result, "preview.V1ReplayUnavailable", 5);
    try std.testing.expectEqual(@as(usize, 0), result.output_count);
    try absent(tmp.dir, "fresh");
    const bytes = try tmp.dir.readFileAlloc(io, "refused.json", a, .limited(64 * 1024));
    defer a.free(bytes);
    try std.testing.expect(std.mem.indexOf(u8, bytes, "complete_recording") != null);
}

test "real resident V1 CLI publishes four files with honest observations and no replay envelope" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try setup(tmp.dir, 9600);
    var stdout: std.Io.Writer.Allocating = .init(a);
    defer stdout.deinit();
    var stderr: std.Io.Writer.Allocating = .init(a);
    defer stderr.deinit();
    const result = cli.run(a, io, tmp.dir, basic, &stdout.writer, &stderr.writer, .{});
    try expect(result, "author.PreviewV1Rendered", 0);
    try std.testing.expect(result.preview_publication.payload_published);
    const manifest = try tmp.dir.readFileAlloc(io, "fresh/manifest.json", a, .limited(64 * 1024));
    defer a.free(manifest);
    try std.testing.expectEqualSlices(u8, manifest, stdout.written());
    try std.testing.expectEqualStrings(&cli.diagnostics.hash(manifest), &result.outputs[0].hash);
    var json = try std.json.parseFromSlice(std.json.Value, a, manifest, .{});
    defer json.deinit();
    try std.testing.expectEqualStrings("v1_integrated_stereo_render_only", json.value.object.get("runtime_mode").?.string);
    try std.testing.expect(!json.value.object.get("complete_recording").?.bool);
    try std.testing.expect(!json.value.object.get("fresh_owner_replay_verified").?.bool);
    try std.testing.expectEqual(@as(usize, 4), json.value.object.get("files").?.array.items.len);
    for ([_][]const u8{ "fresh/bank.smebank", "fresh/preview.wav", "fresh/observations.json" }) |path| _ = try tmp.dir.statFile(io, path, .{});
    try absent(tmp.dir, "fresh/inputs.smerpl");
    try absent(tmp.dir, "fresh/schedule.smesch");
    const observations = try tmp.dir.readFileAlloc(io, "fresh/observations.json", a, .limited(256 * 1024));
    defer a.free(observations);
    try std.testing.expect(std.mem.indexOf(u8, observations, "effective_frame") != null);
    for ([_][]const u8{ "private-recording", "production note", "retained_session" }) |secret| {
        try std.testing.expect(std.mem.indexOf(u8, manifest, secret) == null);
        try std.testing.expect(std.mem.indexOf(u8, observations, secret) == null);
    }
    try expect(invoke(tmp.dir, basic, .{}), "io.OutputExists", 4);
}

test "real media forced streaming goes through V1 provider and ordinary inspect" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try setup(tmp.dir, 1);
    // Forced streaming still requires an authored capability declaration. Keep
    // that genuine shared-build rejection before fixing the consumer fixture.
    try expect(invoke(tmp.dir, basic, .{}), "pipeline.InvalidCapabilityDeclaration", 3);
    try absent(tmp.dir, "fresh");
    const undeclared = try tmp.dir.readFileAlloc(io, "project.toml", a, .limited(64 * 1024));
    defer a.free(undeclared);
    const declared = try std.mem.replaceOwned(u8, a, undeclared, "\"multichannel\"]", "\"multichannel\",\"streaming\"]");
    defer a.free(declared);
    try std.testing.expect(!std.mem.eql(u8, undeclared, declared));
    try tmp.dir.writeFile(io, .{ .sub_path = "project.toml", .data = declared });
    try expect(invoke(tmp.dir, basic, .{}), "author.PreviewV1Rendered", 0);
    const manifest = try tmp.dir.readFileAlloc(io, "fresh/manifest.json", a, .limited(64 * 1024));
    defer a.free(manifest);
    var json = try std.json.parseFromSlice(std.json.Value, a, manifest, .{});
    defer json.deinit();
    const provider = json.value.object.get("shutdown").?.object.get("provider").?;
    try std.testing.expect(provider.object.get("opened").?.integer > 0);
    try std.testing.expectEqual(provider.object.get("opened").?.integer, provider.object.get("closed").?.integer);
    try std.testing.expectEqual(@as(i64, 0), provider.object.get("live").?.integer);
    const inspect = invoke(tmp.dir, &.{ "inspect", "fresh/bank.smebank" }, .{});
    try std.testing.expectEqual(@as(u8, 0), inspect.exit_code);
}

test "V1 publication faults preserve truthful status and publish no success group" {
    for ([_]cli.preview_bundle.Fault{ .reserve, .file_write, .file_sync, .publish }) |fault| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try setup(tmp.dir, 9600);
        const result = invoke(tmp.dir, basic, .{ .preview_fault = fault });
        try expect(result, "io.OutputUnavailable", 4);
        try std.testing.expect(!result.preview_publication.payload_published);
        try std.testing.expect(result.primary.?.args == .preview_v1_status);
        try absent(tmp.dir, "fresh");
    }
}

test "late requested diagnostic failure retains the real committed V1 group" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try setup(tmp.dir, 9600);
    const result = invoke(tmp.dir, &.{ "--diagnostics-json", "late.json", "preview", ".", "--runtime", "v1", "--render-only", "--into", "fresh", "--frames", "2048" }, .{ .report_fault = .publish });
    try expect(result, "author.PreviewV1Rendered", 4);
    try std.testing.expectEqual(@as(usize, 1), result.output_count);
    try std.testing.expect(result.preview_publication.payload_published);
    try absent(tmp.dir, "late.json");
    _ = try tmp.dir.statFile(io, "fresh/preview.wav", .{});
}

test "unchanged shared build gate and finite-map errors cannot become V1 success" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try expect(invoke(tmp.dir, &.{ "new", "empty" }, .{}), "author.SourceProjectCreated", 0);
    try expect(invoke(tmp.dir, &.{ "preview", "empty", "--runtime", "v1", "--render-only", "--into", "unbuilt", "--frames", "2048" }, .{}), "pipeline.MissingRequiredPass", 5);
    try setup(tmp.dir, 9600);
    const overrun = invoke(tmp.dir, &.{ "preview", ".", "--runtime", "v1", "--render-only", "--into", "overrun", "--frames", "4096" }, .{});
    try std.testing.expect(overrun.exit_code != 0);
    try std.testing.expectEqual(@as(usize, 0), overrun.output_count);
    try std.testing.expect(overrun.preview_v1_failure.retained_session == null);
    try absent(tmp.dir, "overrun");
}

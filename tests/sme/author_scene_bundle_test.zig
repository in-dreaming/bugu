//! Product authoring boundary tests; no runtime owner, Worker or renderer.
const std = @import("std");
const builtin = @import("builtin");
const cli = @import("sme-authoring-cli");
const core = @import("sme-author-scene-bundle");
const project = @import("sme-author-project");
const a = std.testing.allocator;
const io = std.testing.io;
const good: []const []const u8 = &.{ "build-scene", "project", "--scene", "scene.json", "--into", "bundle" };
fn invoke(root: std.Io.Dir, argv: []const []const u8) cli.diagnostics.Result {
    var out: std.Io.Writer.Allocating = .init(a); defer out.deinit();
    var err: std.Io.Writer.Allocating = .init(a); defer err.deinit();
    return cli.run(a, io, root, argv, &out.writer, &err.writer, .{});
}
fn write(root: std.Io.Dir, name: []const u8, bytes: []const u8) !void {
    const file = try root.createFile(io, name, .{ .exclusive = true }); defer file.close(io);
    try file.writeStreamingAll(io, bytes);
}
test "ordinary scene producer rejects sidechain declaration before reading spec or media" {
    var seed = try project.new(a, .{});
    defer seed.deinit();
    const bytes = try std.mem.concat(a, u8, &.{ seed.originalSource(), "\n[[author_metadata]]\nid=\"bugu.fixed-sidechain.v1\"\noptional=true\nvalue=\"{}\"\n" });
    defer a.free(bytes);
    var parsed = try project.parse(a, bytes);
    defer parsed.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var failure: core.Failure = .{};
    try std.testing.expectError(error.SidechainRequiresExplicitBundle, core.prepare(a, io, tmp.dir, &parsed, "absent.json", &failure));
    try tmp.dir.createDir(io, "project", .default_dir);
    // A real CLI project must pass layout checks before reaching the producer.
    // Keep the spec/media absent so the sidechain guard remains the first
    // producer failure, rather than a preceding MissingProjectDirectory.
    try tmp.dir.createDir(io, "project/audio", .default_dir);
    try tmp.dir.createDir(io, "project/markers", .default_dir);
    try write(tmp.dir, "project/project.toml", bytes);
    const result = invoke(tmp.dir, good);
    try std.testing.expectEqual(@as(u8, 3), result.exit_code);
    try std.testing.expectEqualStrings("SidechainRequiresExplicitBundle", result.primary.?.message);
    try std.testing.expectEqual(@as(usize, 0), result.output_count);
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "bundle", .{ .follow_symlinks = false }));
}
test "scene CLI has explicit build and inspect commands" {
    const inv = cli.arguments.parse(good);
    try std.testing.expect(inv.failure == null);
    try std.testing.expectEqualStrings("scene.json", inv.scene_spec.?);
    try std.testing.expectEqualStrings("bundle", inv.scene_output.?);
    try std.testing.expect(cli.arguments.parse(&.{ "inspect-scene", "bundle" }).failure == null);
}
test "scene CLI requires both options and rejects duplicates" {
    for ([_][]const []const u8{
        &.{ "build-scene", "project" }, &.{ "build-scene", "project", "--scene", "scene.json" },
        &.{ "build-scene", "project", "--into", "bundle" },
        &.{ "build-scene", "project", "--scene", "a", "--scene", "b", "--into", "out" },
        &.{ "build-scene", "project", "--scene", "a", "--into", "out", "--into", "b" },
    }) |args| try std.testing.expect(cli.arguments.parse(args).failure != null);
}
test "scene CLI rejects unsafe paths and unrelated options" {
    for ([_][]const []const u8{
        &.{ "build-scene", "project", "--scene", "../scene", "--into", "out" },
        &.{ "build-scene", "project", "--scene", "scene", "--into", "/out" },
        &.{ "build-scene", "project", "--scene", "scene", "--into", "out", "--frames", "256" },
        &.{ "inspect-scene", "bundle", "--scene", "a" },
        &.{ "build", "project", "--scene", "a" },
    }) |args| try std.testing.expect(cli.arguments.parse(args).failure != null);
}
test "scene option values cannot smuggle diagnostics flag" {
    const inv = cli.arguments.parse(&.{ "--diagnostics-json", "report.json", "build-scene", "project", "--scene", "--diagnostics-json", "--into", "out" });
    try std.testing.expect(inv.failure != null);
    try std.testing.expectEqual(cli.arguments.Reason.unsafe, inv.failure.?.reason);
}
test "scene byte reader retains exact bytes and enforces cap" {
    var tmp = std.testing.tmpDir(.{}); defer tmp.cleanup();
    try write(tmp.dir, "spec.json", "1234");
    const bytes = try core.readFile(a, io, tmp.dir, "spec.json", 4); defer a.free(bytes);
    try std.testing.expectEqualStrings("1234", bytes);
    try std.testing.expectError(error.ResourceLimitExceeded, core.readFile(a, io, tmp.dir, "spec.json", 3));
}
test "scene reader rejects symlink leaf and parent" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{}); defer tmp.cleanup();
    try tmp.dir.createDir(io, "real", .default_dir);
    try write(tmp.dir, "real/spec.json", "{}");
    try tmp.dir.symLink(io, "real/spec.json", "alias.json", .{});
    try tmp.dir.symLink(io, "real", "alias", .{ .is_directory = true });
    try std.testing.expectError(error.SourceReadFailed, core.readFile(a, io, tmp.dir, "alias.json", 4));
    try std.testing.expectError(error.SourceReadFailed, core.readFile(a, io, tmp.dir, "alias/spec.json", 4));
}
test "scene inspect rejects incomplete directory with exact field" {
    var tmp = std.testing.tmpDir(.{}); defer tmp.cleanup();
    var failure: core.Failure = .{};
    try std.testing.expectError(error.InvalidSceneBundle, core.inspect(a, io, tmp.dir, &failure));
    try std.testing.expectEqualStrings("bundle", failure.detail.path());
    try std.testing.expectEqualStrings("scene.FileCount", failure.detail.code);
}
test "scene inspect rejects unexpected files before decoding" {
    var tmp = std.testing.tmpDir(.{}); defer tmp.cleanup();
    try write(tmp.dir, "unexpected", "data");
    var failure: core.Failure = .{};
    try std.testing.expectError(error.InvalidSceneBundle, core.inspect(a, io, tmp.dir, &failure));
    try std.testing.expectEqualStrings("unexpected", failure.detail.path());
}
test "scene inspect refuses diagnostics output inside bundle" {
    var tmp = std.testing.tmpDir(.{}); defer tmp.cleanup();
    try tmp.dir.createDir(io, "bundle", .default_dir);
    const result = invoke(tmp.dir, &.{ "--diagnostics-json", "bundle/report.json", "inspect-scene", "bundle" });
    try std.testing.expectEqual(@as(u8, 4), result.exit_code);
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "bundle/report.json", .{ .follow_symlinks = false }));
}
test "scene build rejects existing output before project compile" {
    var tmp = std.testing.tmpDir(.{}); defer tmp.cleanup();
    try tmp.dir.createDir(io, "project", .default_dir);
    try tmp.dir.createDir(io, "bundle", .default_dir);
    const result = invoke(tmp.dir, good);
    try std.testing.expectEqual(@as(u8, 4), result.exit_code);
    try std.testing.expectEqualStrings("scene.BundleRejected", result.primary.?.code);
    try std.testing.expectEqualStrings("publish", @tagName(result.primary.?.args.scene_status.failure.stage));
}

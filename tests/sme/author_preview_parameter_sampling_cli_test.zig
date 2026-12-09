//! Explicit observed-Control sampling CLI wiring; core owns the independent oracle.
const std = @import("std");
const cli = @import("sme-authoring-cli");
const preview = @import("sme-author-preview-v1");
const author = @import("sme-author-pipeline");
const project = @import("sme-author-project");
const fixture = @import("sme-author-preview-parameter-fixture");
const a = std.testing.allocator;
const io = std.testing.io;
fn invoke(dir: std.Io.Dir, argv: []const []const u8) cli.diagnostics.Result {
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    var err: std.Io.Writer.Allocating = .init(a);
    defer err.deinit();
    return cli.run(a, io, dir, argv, &out.writer, &err.writer, .{});
}
fn expectResult(result: cli.diagnostics.Result, code: u8) !void {
    if (result.exit_code != code) std.debug.print("parameter CLI exit={d} diagnostic={s} first={?s}\n", .{ result.exit_code, if (result.primary) |p| p.code else "none", if (result.preview_v1_failure.first_error) |e| @errorName(e) else null });
    try std.testing.expectEqual(code, result.exit_code);
    try std.testing.expect(result.preview_v1_failure.retained_session == null and result.preview_failure.retained_session == null);
}
fn absent(dir: std.Io.Dir) !void {
    try std.testing.expectError(error.FileNotFound, dir.statFile(io, "fresh", .{ .follow_symlinks = false }));
}
fn setup(dir: std.Io.Dir, smoothing: bool) !void {
    try fixture.setup(a, io, dir, fixture.cases[0]);
    if (smoothing) {
        const old = try dir.readFileAlloc(io, "project.toml", a, .limited(64 * 1024));
        defer a.free(old);
        const changed = try std.mem.replaceOwned(u8, a, old, "initial=1\n", "initial=1\nattack_frames=512\nrelease_frames=512\n");
        defer a.free(changed);
        try dir.writeFile(io, .{ .sub_path = "project.toml", .data = changed });
    }
}
fn compile(dir: std.Io.Dir) !author.Product {
    var input = try project.read(a, io, dir);
    defer input.deinit();
    var resolver: author.media.DirectoryResolver = .{ .io = io, .dir = dir };
    var failure: author.Failure = .{};
    return author.build(a, &input, resolver.resolver(), .{}, &failure);
}
const common: []const []const u8 = &.{ "preview", ".", "--runtime", "v1", "--render-only", "--into", "fresh", "--frames", "2304", "--layer-gain-binding", "preview-percussion", "preview-intensity", "--parameter-at", "768", "preview-intensity", "0.25", "--parameter-at", "1536", "preview-intensity", "0.75" };
fn sampled(dir: std.Io.Dir, mode: []const u8) cli.diagnostics.Result {
    var args: [common.len + 2][]const u8 = undefined;
    @memcpy(args[0..common.len], common);
    args[common.len] = "--parameter-sampling";
    args[common.len + 1] = mode;
    return invoke(dir, &args);
}
test "observed Control CLI forwards authored smoothing and publishes actual core PCM" {
    const case = fixture.cases[0];
    {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try setup(tmp.dir, true);
        var built = try compile(tmp.dir);
        defer built.deinit();
        const result = sampled(tmp.dir, "observed-control-v1");
        try expectResult(result, 0);
        try std.testing.expectEqualStrings("author.PreviewV1Rendered", result.primary.?.code);
        const parameter: preview.music.MusicParameterId = @enumFromInt(try preview.music.hashName(case.parameter));
        const binding = [_]preview.music.MusicLayerGainBindingV1{.{ .layer = @enumFromInt(try preview.music.hashName(case.layer)), .parameter = parameter }};
        const config: preview.music.MusicRuntimeConfigV1 = .{ .context = 1, .seed = 1, .kind = .offline, .control_driver = .integrated, .quantum_frames = 256, .layer_gain = .{ .bindings = &binding, .parameter_sampling = .observed_control_v1 } };
        var failure: preview.Failure = .{};
        var product = try preview.render(a, built.bytes.?, .{ .frame_count = 2304, .runtime_config = config }, &.{
            .{ .frame = 0, .request = .{ .request_id = 1, .payload = .{ .set_state = .{ .state = @enumFromInt(try preview.music.hashName("idle")) } } } },
            .{ .frame = 768, .request = .{ .request_id = 2, .payload = .{ .set_parameter = .{ .parameter = parameter, .value = 0.25 } } } },
            .{ .frame = 1536, .request = .{ .request_id = 3, .payload = .{ .set_parameter = .{ .parameter = parameter, .value = 0.75 } } } },
        }, &failure);
        defer product.deinit();
        try std.testing.expect(failure.retained_session == null);
        const expected = try product.capture.encodeWav(a);
        defer a.free(expected);
        const actual = try tmp.dir.readFileAlloc(io, "fresh/preview.wav", a, .limited(128 * 1024));
        defer a.free(actual);
        try std.testing.expectEqualSlices(u8, expected, actual);
        try std.testing.expectEqual(@as(u64, 0), product.shutdown.sample_leases);
        try std.testing.expectEqual(@as(u64, 0), product.shutdown.live_instances);
        const manifest = try tmp.dir.readFileAlloc(io, "fresh/manifest.json", a, .limited(64 * 1024));
        defer a.free(manifest);
        var parsed = try std.json.parseFromSlice(std.json.Value, a, manifest, .{});
        defer parsed.deinit();
        try std.testing.expectEqual(@as(i64, 3), parsed.value.object.get("submitted_requests").?.integer);
        try std.testing.expect(!parsed.value.object.get("complete_recording").?.bool and !parsed.value.object.get("fresh_owner_replay_verified").?.bool);
        // A second request cannot replace the already-published package.
        try expectResult(sampled(tmp.dir, "observed-control-v1"), 4);
        const retained = try tmp.dir.readFileAlloc(io, "fresh/preview.wav", a, .limited(128 * 1024));
        defer a.free(retained);
        try std.testing.expectEqualSlices(u8, actual, retained);
    }
}
test "default and explicit accepted-only retain actual authored smoothing rejection" {
    for ([_]bool{ false, true }) |explicit| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try setup(tmp.dir, true);
        const result = if (explicit) sampled(tmp.dir, "accepted-only") else invoke(tmp.dir, common);
        // Existing V1 unsupported-capability load admission maps to exit5.
        try expectResult(result, 5);
        try std.testing.expect(result.preview_v1_failure.first_error.? == error.LoadFailed);
        try std.testing.expectEqual(preview.music.MusicRuntimeFailureV1.unsupported_capability, result.preview_v1_failure.load_failure.?);
        try absent(tmp.dir);
    }
}
test "explicit accepted-only preserves zero-smoothing output byte for byte" {
    var left = std.testing.tmpDir(.{});
    defer left.cleanup();
    var right = std.testing.tmpDir(.{});
    defer right.cleanup();
    try setup(left.dir, false);
    try setup(right.dir, false);
    try expectResult(invoke(left.dir, common), 0);
    try expectResult(sampled(right.dir, "accepted-only"), 0);
    inline for (.{ "bank.smebank", "preview.wav", "observations.json", "manifest.json" }) |name| {
        const l = try left.dir.readFileAlloc(io, "fresh/" ++ name, a, .limited(256 * 1024));
        defer a.free(l);
        const r = try right.dir.readFileAlloc(io, "fresh/" ++ name, a, .limited(256 * 1024));
        defer a.free(r);
        try std.testing.expectEqualSlices(u8, l, r);
    }
}
test "sampling without bindings and malformed modes reject before source IO" {
    const bad = [_][]const []const u8{
        &.{ "preview", "missing", "--runtime", "v1", "--render-only", "--into", "fresh", "--parameter-sampling", "observed-control-v1" },
        &.{ "preview", "missing", "--runtime", "v1", "--render-only", "--into", "fresh", "--parameter-sampling", "accepted-only" },
        &.{ "preview", "missing", "--runtime", "v1", "--render-only", "--into", "fresh", "--parameter-sampling", "invented" },
        &.{ "preview", "missing", "--into", "fresh", "--parameter-sampling", "observed-control-v1" },
    };
    for (bad) |args| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const result = invoke(tmp.dir, args);
        try expectResult(result, 2);
        try std.testing.expect(result.preview_v1_failure.first_error == null);
        try absent(tmp.dir);
    }
}

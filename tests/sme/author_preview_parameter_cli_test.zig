//! Authoring CLI wiring checks; the core test owns the independent PCM oracle.
const std = @import("std");
const cli = @import("sme-authoring-cli");
const preview = @import("sme-author-preview-v1");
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
test "parameter CLI resolves both authored ID sets forwards owned config and publishes the real core PCM" {
    for (fixture.cases) |case| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var built = try fixture.build(a, io, tmp.dir, case);
        defer built.deinit();
        const args: []const []const u8 = &.{ "preview", ".", "--runtime", "v1", "--render-only", "--into", "fresh", "--frames", "2304", "--layer-gain-binding", case.layer, case.parameter, "--parameter-at", "768", case.parameter, "0.25", "--parameter-at", "1536", case.parameter, "0.75" };
        const result = invoke(tmp.dir, args);
        try expectResult(result, 0);
        try std.testing.expectEqualStrings("author.PreviewV1Rendered", result.primary.?.code);
        const parameter: preview.music.MusicParameterId = @enumFromInt(try preview.music.hashName(case.parameter));
        const binding = [_]preview.music.MusicLayerGainBindingV1{.{ .layer = @enumFromInt(try preview.music.hashName(case.layer)), .parameter = parameter }};
        const config: preview.music.MusicRuntimeConfigV1 = .{ .context = 1, .seed = 1, .kind = .offline, .control_driver = .integrated, .quantum_frames = 256, .layer_gain = .{ .bindings = &binding } };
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
        try expectResult(invoke(tmp.dir, args), 4);
        const retained = try tmp.dir.readFileAlloc(io, "fresh/preview.wav", a, .limited(128 * 1024));
        defer a.free(retained);
        try std.testing.expectEqualSlices(u8, actual, retained);
    }
}
test "parameter CLI rejects unknown authored IDs and declared but unbound requests without publication" {
    const case = fixture.cases[0];
    for (0..4) |which| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try fixture.setup(a, io, tmp.dir, case);
        const layer = if (which == 0) "unknown-layer" else case.layer;
        const bound = if (which == 1) "unknown-parameter" else case.parameter;
        const requested = if (which == 2) "unknown-parameter" else if (which == 3) "declared-unbound" else case.parameter;
        const result = invoke(tmp.dir, &.{ "preview", ".", "--runtime", "v1", "--render-only", "--into", "fresh", "--frames", "2304", "--layer-gain-binding", layer, bound, "--parameter-at", "768", requested, "0.5" });
        try expectResult(result, if (which == 3) 3 else 2);
        if (which == 3) try std.testing.expect(result.preview_v1_failure.first_error.? == error.UnboundPreviewParameter);
        try absent(tmp.dir);
    }
}
test "parameter CLI rejects incompatible mode nonfinite input and duplicate writer before project IO" {
    const bad = [_][]const []const u8{
        &.{ "preview", "missing", "--into", "fresh", "--frames", "2304", "--parameter-at", "768", "p", "0.5" },
        &.{ "preview", "missing", "--runtime", "v1", "--render-only", "--into", "fresh", "--frames", "2304", "--parameter-at", "768", "p", "nan" },
        &.{ "preview", "missing", "--runtime", "v1", "--render-only", "--into", "fresh", "--frames", "2304", "--layer-gain-binding", "l", "p", "--layer-gain-binding", "l", "q" },
    };
    for (bad) |args| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try expectResult(invoke(tmp.dir, args), 2);
        try absent(tmp.dir);
    }
}

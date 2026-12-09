//! Frame-ramp CLI integration. Independent PCM math lives in the core tests.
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
    if (result.exit_code != code) std.debug.print("binding frames CLI exit={d} diagnostic={s} first={?s}\n", .{ result.exit_code, if (result.primary) |p| p.code else "none", if (result.preview_v1_failure.first_error) |e| @errorName(e) else null });
    try std.testing.expectEqual(code, result.exit_code);
    try std.testing.expect(result.preview_v1_failure.retained_session == null and result.preview_failure.retained_session == null);
    try std.testing.expect(result.preview_v1_failure.cleanup_error == null);
}
fn absent(dir: std.Io.Dir) !void {
    try std.testing.expectError(error.FileNotFound, dir.statFile(io, "fresh", .{ .follow_symlinks = false }));
}
fn runFrames(dir: std.Io.Dir, case: fixture.Case, attack: []const u8, release: []const u8, observed: bool) cli.diagnostics.Result {
    const base = [_][]const u8{ "preview", ".", "--runtime", "v1", "--render-only", "--into", "fresh", "--frames", "2304", "--layer-gain-binding-frames", case.layer, case.parameter, attack, release, "--parameter-at", "768", case.parameter, "0.25", "--parameter-at", "1536", case.parameter, "0.75" };
    if (!observed) return invoke(dir, &base);
    var args: [base.len + 2][]const u8 = undefined;
    @memcpy(args[0..base.len], &base);
    args[base.len] = "--parameter-sampling";
    args[base.len + 1] = "observed-control-v1";
    return invoke(dir, &args);
}
fn build(dir: std.Io.Dir, case: fixture.Case, smoothing: bool) !author.Product {
    try fixture.setup(a, io, dir, case);
    if (smoothing) {
        const old = try dir.readFileAlloc(io, "project.toml", a, .limited(64 * 1024));
        defer a.free(old);
        const changed = try std.mem.replaceOwned(u8, a, old, "initial=1\n", "initial=1\nattack_frames=512\nrelease_frames=512\n");
        defer a.free(changed);
        try dir.writeFile(io, .{ .sub_path = "project.toml", .data = changed });
    }
    var input = try project.read(a, io, dir);
    defer input.deinit();
    var resolver: author.media.DirectoryResolver = .{ .io = io, .dir = dir };
    var failure: author.Failure = .{};
    return author.build(a, &input, resolver.resolver(), .{}, &failure);
}
fn compareCore(dir: std.Io.Dir, bytes: []const u8, case: fixture.Case, observed: bool) !void {
    const parameter: preview.music.MusicParameterId = @enumFromInt(try preview.music.hashName(case.parameter));
    const bindings = [_]preview.music.MusicLayerGainBindingV1{.{
        .layer = @enumFromInt(try preview.music.hashName(case.layer)),
        .parameter = parameter,
        .ramps = .{ .attack = .{ .frames = 32 }, .release = .{ .frames = 64 } },
    }};
    const config: preview.music.MusicRuntimeConfigV1 = .{
        .context = 1,
        .seed = 1,
        .kind = .offline,
        .control_driver = .integrated,
        .quantum_frames = 256,
        .layer_gain = .{ .bindings = &bindings, .parameter_sampling = if (observed) .observed_control_v1 else .accepted_only },
    };
    var failure: preview.Failure = .{};
    var product = try preview.render(a, bytes, .{ .frame_count = 2304, .runtime_config = config }, &.{
        .{ .frame = 0, .request = .{ .request_id = 1, .payload = .{ .set_state = .{ .state = @enumFromInt(try preview.music.hashName("idle")) } } } },
        .{ .frame = 768, .request = .{ .request_id = 2, .payload = .{ .set_parameter = .{ .parameter = parameter, .value = 0.25 } } } },
        .{ .frame = 1536, .request = .{ .request_id = 3, .payload = .{ .set_parameter = .{ .parameter = parameter, .value = 0.75 } } } },
    }, &failure);
    defer product.deinit();
    try std.testing.expect(failure.retained_session == null and failure.cleanup_error == null);
    const expected = try product.capture.encodeWav(a);
    defer a.free(expected);
    const actual = try dir.readFileAlloc(io, "fresh/preview.wav", a, .limited(128 * 1024));
    defer a.free(actual);
    try std.testing.expectEqualSlices(u8, expected, actual);
    try std.testing.expectEqual(@as(u64, 0), product.shutdown.sample_leases);
    try std.testing.expectEqual(@as(u64, 0), product.shutdown.live_instances);
    const manifest = try dir.readFileAlloc(io, "fresh/manifest.json", a, .limited(64 * 1024));
    defer a.free(manifest);
    var parsed = try std.json.parseFromSlice(std.json.Value, a, manifest, .{});
    defer parsed.deinit();
    try std.testing.expectEqual(@as(i64, 3), parsed.value.object.get("submitted_requests").?.integer);
    try std.testing.expect(!parsed.value.object.get("complete_recording").?.bool and !parsed.value.object.get("fresh_owner_replay_verified").?.bool);
}
test "binding frames CLI publishes asymmetric ramps matching the existing public core for both ID sets" {
    for (fixture.cases) |case| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var built = try build(tmp.dir, case, false);
        defer built.deinit();
        const result = runFrames(tmp.dir, case, "32", "64", false);
        try expectResult(result, 0);
        try std.testing.expectEqualStrings("author.PreviewV1Rendered", result.primary.?.code);
        try compareCore(tmp.dir, built.bytes.?, case, false);
        // No-overwrite also leaves the already-published real PCM intact.
        try expectResult(runFrames(tmp.dir, case, "64", "32", false), 4);
        try compareCore(tmp.dir, built.bytes.?, case, false);
    }
}
test "binding frames CLI combines independent M2 ramps with observed Control authored smoothing" {
    for (fixture.cases) |case| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var built = try build(tmp.dir, case, true);
        defer built.deinit();
        try expectResult(runFrames(tmp.dir, case, "32", "64", true), 0);
        try compareCore(tmp.dir, built.bytes.?, case, true);
    }
}
test "explicit zero binding frames preserve every old-form published file byte for byte" {
    for (fixture.cases) |case| {
        var left = std.testing.tmpDir(.{});
        defer left.cleanup();
        var right = std.testing.tmpDir(.{});
        defer right.cleanup();
        try fixture.setup(a, io, left.dir, case);
        try fixture.setup(a, io, right.dir, case);
        try expectResult(invoke(left.dir, &.{ "preview", ".", "--runtime", "v1", "--render-only", "--into", "fresh", "--frames", "2304", "--layer-gain-binding", case.layer, case.parameter, "--parameter-at", "768", case.parameter, "0.25", "--parameter-at", "1536", case.parameter, "0.75" }), 0);
        try expectResult(runFrames(right.dir, case, "0", "0", false), 0);
        inline for (.{ "bank.smebank", "preview.wav", "observations.json", "manifest.json" }) |name| {
            const l = try left.dir.readFileAlloc(io, "fresh/" ++ name, a, .limited(256 * 1024));
            defer a.free(l);
            const r = try right.dir.readFileAlloc(io, "fresh/" ++ name, a, .limited(256 * 1024));
            defer a.free(r);
            try std.testing.expectEqualSlices(u8, l, r);
        }
    }
}
test "binding frames CLI rejects unknown authored layer and parameter IDs without publishing" {
    for ([_]bool{ false, true }) |unknown_layer| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try fixture.setup(a, io, tmp.dir, fixture.cases[0]);
        const case = fixture.cases[0];
        // Keep requested parameter valid: isolate binding lookup rather than
        // returning early from request name resolution.
        const result = invoke(tmp.dir, &.{ "preview", ".", "--runtime", "v1", "--render-only", "--into", "fresh", "--frames", "2304", "--layer-gain-binding-frames", if (unknown_layer) "unknown-layer" else case.layer, if (unknown_layer) case.parameter else "unknown-parameter", "32", "64", "--parameter-at", "768", case.parameter, "0.25" });
        try expectResult(result, 2);
        try std.testing.expect(result.preview_v1_failure.first_error == null);
        try std.testing.expectEqual(@as(?usize, if (unknown_layer) 10 else 11), result.primary.?.args.usage.argument_index);
        try absent(tmp.dir);
    }
}
test "binding frames CLI invalid durations reject before project IO without publishing" {
    for ([_][]const u8{ "-1", "1.5", "nan", "18446744073709551616" }) |invalid| {
        for ([_]bool{ false, true }) |attack_invalid| {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            // No project is present: a usage error must precede source lookup.
            const result = runFrames(tmp.dir, fixture.cases[0], if (attack_invalid) invalid else "32", if (attack_invalid) "64" else invalid, false);
            try expectResult(result, 2);
            try std.testing.expect(result.preview_v1_failure.first_error == null);
            try absent(tmp.dir);
        }
    }
}
test "binding frames CLI max u64 passes parsing but rejects unsafe runtime endpoints without leaks or publication" {
    for ([_]bool{ false, true }) |attack_overflow| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const case = fixture.cases[0];
        try fixture.setup(a, io, tmp.dir, case);
        const result = runFrames(tmp.dir, case, if (attack_overflow) "18446744073709551615" else "32", if (attack_overflow) "64" else "18446744073709551615", false);
        // A proven, clean frame-range refusal now has a specific diagnostic;
        // its historical exit 6 and original rejection metadata are preserved.
        try expectResult(result, 6);
        try std.testing.expectEqualStrings("preview.V1UnsafeFrameRange", result.primary.?.code);
        try std.testing.expectEqual(error.UnsafeFrameRange, result.preview_v1_failure.first_error.?);
        try std.testing.expectEqual(preview.music.MusicRuntimeFailureV1.resource_limit, result.preview_v1_failure.rejected_reason.?);
        try std.testing.expectEqual(@as(u64, if (attack_overflow) 3 else 2), result.preview_v1_failure.rejected_request_id.?);
        try std.testing.expectEqual(preview.Stage.capture, result.preview_v1_failure.stage);
        try absent(tmp.dir);
    }
}

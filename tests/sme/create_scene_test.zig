//! Recipe generation, read-only preflight and diagnostic tests. No runtime rendering or Worker.
const std = @import("std");
const core = @import("sme-author-create-scene");
const project = @import("sme-author-project");
const cli = @import("sme-authoring-cli");
const a = std.testing.allocator;
const audio_api = @import("bugu_audio");
const names = [_][]const u8{ "Quay", "Rain", "Boarding", "Parley" };
const stems = [_][]const u8{ "Drums", "Bass", "Pads", "Lead" };
fn recipe() core.Recipe {
    var r: core.Recipe = .{
        .schema = "bugu.sme.scene-recipe/v1",
        .generation = 777,
        .project_name = "Northlight",
        .timing = .{ .sample_rate_hz = 48000, .channels = 1, .loop_start = 0, .loop_end = 384000, .entry_frame = 0, .exit_frame = 96000, .fade_frames = 6000, .render_quantum = 256 },
        .preview_preset = "two-cycles-v1",
        .scenes = undefined,
    };
    inline for (names, 0..) |name, i| {
        r.scenes[i] = .{ .name = name, .stems = undefined };
        inline for (stems, 0..) |stem, j| r.scenes[i].stems[j] = .{ .name = stem, .path = std.fmt.comptimePrint("inputs/{d}-{d}.wav", .{ i, j }), .license = "CC0-1.0; retained test declaration" };
    }
    return r;
}
fn bytes(r: core.Recipe) ![]u8 {
    return std.json.Stringify.valueAlloc(a, r, .{ .emit_null_optional_fields = false });
}
fn reject(data: []const u8, field: ?[]const u8) !void {
    var failure: core.Failure = .{};
    if (core.parseRecipe(a, data, &failure)) |value| {
        const accepted = value;
        accepted.deinit();
        return error.ExpectedRejection;
    } else |_| {}
    try std.testing.expect(failure.detail.code.len > 0);
    if (field) |wanted| try std.testing.expectEqualStrings(wanted, failure.detail.path());
}
fn rejectRecipe(r: core.Recipe, field: ?[]const u8) !void {
    const data = try bytes(r);
    defer a.free(data);
    try reject(data, field);
}

test "create scene valid recipe is owned and preserves authored names" {
    const data = try bytes(recipe());
    defer a.free(data);
    var failure: core.Failure = .{};
    const parsed = try core.parseRecipe(a, data, &failure);
    defer parsed.deinit();
    @memset(data, 0);
    try std.testing.expectEqualStrings("Northlight", parsed.value.project_name);
    try std.testing.expectEqual(@as(u64, 777), parsed.value.generation);
    try std.testing.expectEqualStrings("Quay", parsed.value.scenes[0].name);
    try std.testing.expectEqualStrings("inputs/3-3.wav", parsed.value.scenes[3].stems[3].path);
    try std.testing.expectEqualStrings("CC0-1.0; retained test declaration", parsed.value.scenes[2].stems[1].license);
}
test "create scene rejects unknown duplicate fields and unsupported schema" {
    const data = try bytes(recipe());
    defer a.free(data);
    const unknown = try std.fmt.allocPrint(a, "{{\"unknown\":1,{s}", .{data[1..]});
    defer a.free(unknown);
    try reject(unknown, null);
    const duplicate = try std.fmt.allocPrint(a, "{{\"generation\":777,{s}", .{data[1..]});
    defer a.free(duplicate);
    try reject(duplicate, null);
    var r = recipe();
    r.schema = "bugu.sme.scene-recipe/v3";
    try rejectRecipe(r, null);
}
test "create scene requires exact JSON types and complete shape" {
    const data = try bytes(recipe());
    defer a.free(data);
    for ([_]struct { from: []const u8, to: []const u8, field: ?[]const u8 = null }{
        .{ .from = "\"generation\":777", .to = "\"generation\":\"777\"" },
        .{ .from = "\"channels\":1", .to = "\"channels\":true" },
        .{ .from = "\"generation\":777", .to = "\"generation\":777.0" },
        .{ .from = "\"generation\":777", .to = "\"generation\":-1" },
        .{ .from = "\"generation\":777", .to = "\"generation\":18446744073709551616", .field = "generation" },
        .{ .from = "\"channels\":1", .to = "\"channels\":4294967296", .field = "timing.channels" },
        .{ .from = "\"license\":\"CC0-1.0; retained test declaration\"", .to = "\"license\":null" },
    }) |change| {
        const bad = try std.mem.replaceOwned(u8, a, data, change.from, change.to);
        defer a.free(bad);
        try std.testing.expect(!std.mem.eql(u8, data, bad));
        try reject(bad, change.field);
    }
    for ([_][]const u8{ "{}", "[]", "null", "{", "{\"scenes\":[]}" }) |bad| try reject(bad, null);
}
test "create scene fixed timing admits no hidden conversion or shortened fade" {
    inline for (std.meta.fields(core.Timing)) |field| {
        var r = recipe();
        @field(r.timing, field.name) += 1;
        try rejectRecipe(r, null);
    }
    var r = recipe();
    r.preview_preset = "one-cycle";
    try rejectRecipe(r, null);
}
test "create scene paths are distinct normalized bounded relative inputs" {
    for ([_][]const u8{ "", "/abs.wav", "../a.wav", "a/../b.wav", "a//b.wav", "a/./b.wav", "a\\b.wav", "a/", "a\nb.wav" }) |path| {
        var r = recipe();
        r.scenes[0].stems[0].path = path;
        try rejectRecipe(r, "scenes[0].stems[0].path");
    }
    var r = recipe();
    r.scenes[3].stems[3].path = r.scenes[0].stems[0].path;
    try rejectRecipe(r, null);
    const long: [1025]u8 = @splat('a');
    r = recipe();
    r.scenes[0].stems[0].path = &long;
    try rejectRecipe(r, null);
}
test "create scene names reject collisions within their actual scopes" {
    var r = recipe();
    r.scenes[1].name = r.scenes[0].name;
    try rejectRecipe(r, null);
    r = recipe();
    r.scenes[0].stems[1].name = r.scenes[0].stems[0].name;
    try rejectRecipe(r, null);
    for ([_][]const u8{ "", "0start", "bad name", "bad\"name", "../name", "bad\nname" }) |name| {
        r = recipe();
        r.scenes[0].name = name;
        try rejectRecipe(r, null);
        r = recipe();
        r.scenes[0].stems[0].name = name;
        try rejectRecipe(r, null);
    }
    // Same stem name across distinct scenes is intentional and must remain legal.
    const data = try bytes(recipe());
    defer a.free(data);
    var failure: core.Failure = .{};
    const parsed = try core.parseRecipe(a, data, &failure);
    defer parsed.deinit();
    try std.testing.expectEqualStrings(parsed.value.scenes[0].stems[0].name, parsed.value.scenes[3].stems[0].name);
}
test "create scene exact four by four arrays reject missing or surplus members" {
    const data = try bytes(recipe());
    defer a.free(data);
    var generic = try std.json.parseFromSlice(std.json.Value, a, data, .{ .allocate = .alloc_always });
    defer generic.deinit();
    const scenes_value = generic.value.object.getPtr("scenes").?;
    const last = scenes_value.array.pop().?;
    const missing = try std.json.Stringify.valueAlloc(a, generic.value, .{});
    defer a.free(missing);
    try reject(missing, "scenes");
    try scenes_value.array.append(last);
    try scenes_value.array.append(last);
    const surplus = try std.json.Stringify.valueAlloc(a, generic.value, .{});
    defer a.free(surplus);
    try reject(surplus, "scenes");
    _ = scenes_value.array.pop();
    const stem_array = scenes_value.array.items[0].object.getPtr("stems").?;
    _ = stem_array.array.pop();
    const short_stems = try std.json.Stringify.valueAlloc(a, generic.value, .{});
    defer a.free(short_stems);
    try reject(short_stems, "scenes[0].stems");
}

test "create scene license declarations are required bounded UTF8 metadata" {
    const long: [1025]u8 = @splat('L');
    for ([_][]const u8{ "", "MIT\nsecond", "MIT\x00", "\xff", &long }) |license| {
        var r = recipe();
        r.scenes[0].stems[0].license = license;
        try rejectRecipe(r, "scenes[0].stems[0].license");
    }
    var r = recipe();
    r.scenes[0].stems[0].license = "许可声明 CC0";
    const data = try bytes(r);
    defer a.free(data);
    var failure: core.Failure = .{};
    const parsed = try core.parseRecipe(a, data, &failure);
    defer parsed.deinit();
    try std.testing.expectEqualStrings(r.scenes[0].stems[0].license, parsed.value.scenes[0].stems[0].license);
}
test "create scene byte cap and generation/project identity are explicit" {
    const oversized = try a.alloc(u8, core.max_recipe_bytes + 1);
    defer a.free(oversized);
    @memset(oversized, ' ');
    var failure: core.Failure = .{};
    try std.testing.expectError(error.ResourceLimitExceeded, core.parseRecipe(a, oversized, &failure));
    var r = recipe();
    r.generation = 0;
    try rejectRecipe(r, null);
    for ([_][]const u8{ "", "has space", "0start", "bad\nname" }) |name| {
        r = recipe();
        r.project_name = name;
        try rejectRecipe(r, null);
    }
}
test "create scene direct generators repeat recipe admission instead of bypassing it" {
    var r = recipe();
    r.timing.fade_frames = 5999;
    try std.testing.expectError(error.InvalidSceneRecipe, core.generateProject(a, &r));
    try std.testing.expectError(error.InvalidSceneRecipe, core.generateSpec(a, &r));
    try std.testing.expectError(error.InvalidSceneRecipe, core.generateScript(a, &r));
}
test "create scene emits ordinary editable Project with recipe content not fixed demo" {
    const r = recipe();
    const text = try core.generateProject(a, &r);
    defer a.free(text);
    var p = try project.parse(a, text);
    defer p.deinit();
    const ast = p.sourceAST();
    try std.testing.expectEqual(@as(usize, 4), ast.tables.states.len);
    try std.testing.expectEqual(@as(usize, 4), ast.tables.segments.len);
    try std.testing.expectEqual(@as(usize, 4), ast.tables.transitions.len);
    try std.testing.expectEqual(@as(usize, 16), ast.tables.sounds.len);
    try std.testing.expectEqual(@as(usize, 16), ast.sound_sources.len);
    for (ast.sound_sources, 0..) |source, i| {
        try std.testing.expect(source.import == null);
        const expected = try std.fmt.allocPrint(a, "audio/stem-{d}-{s}.wav", .{ i, stems[i % 4] });
        defer a.free(expected);
        try std.testing.expectEqualStrings(expected, source.path);
        const sound = try std.fmt.allocPrint(a, "sound-{d}-{s}", .{ i, stems[i % 4] });
        defer a.free(sound);
        try std.testing.expectEqual(@as(?u32, @intCast(i)), ast.lookup(.sounds, sound));
    }
    for (names, 0..) |name, i| {
        try std.testing.expectEqual(@as(?u32, @intCast(i)), ast.lookup(.states, name));
        const segment = try std.fmt.allocPrint(a, "segment-{d}-{s}", .{ i, name });
        defer a.free(segment);
        const edge = try std.fmt.allocPrint(a, "edge-{d}-{s}", .{ i, name });
        defer a.free(edge);
        try std.testing.expectEqual(@as(?u32, @intCast(i)), ast.lookup(.segments, segment));
        try std.testing.expectEqual(@as(?u32, @intCast(i)), ast.lookup(.transitions, edge));
    }
    for (names) |name| try std.testing.expect(std.mem.indexOf(u8, text, name) != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "explore") == null and std.mem.indexOf(u8, text, "tension") == null);
    try std.testing.expectEqualStrings(text, p.originalSource());
    const platform = ast.tables.platforms[0];
    try std.testing.expectEqualSlices(u8, &platform.profile_hash, &audio_api.runtime.virtual_voice.platformHash(platform));
    // Legitimate cross-table name reuse changes string interning; metadata hash
    // must be computed from the actual platform, not copied from a demo profile.
    var reused = recipe();
    reused.project_name = reused.scenes[0].name;
    reused.scenes[1].name = "fixed-120";
    const reused_text = try core.generateProject(a, &reused);
    defer a.free(reused_text);
    var reused_project = try project.parse(a, reused_text);
    defer reused_project.deinit();
    const actual = reused_project.sourceAST().tables.platforms[0];
    try std.testing.expectEqualSlices(u8, &actual.profile_hash, &audio_api.runtime.virtual_voice.platformHash(actual));
}
test "create scene spec and preview script map all authored scenes for two full cycles" {
    try std.testing.expect(cli.arguments.parse(&.{ "create-scene", "inputs/recipe.json", "--into", "project" }).failure == null);
    for ([_][]const []const u8{ &.{ "create-scene", "inputs/recipe.json" }, &.{ "create-scene", "inputs/recipe.json", "--into", "a", "--into", "b" }, &.{ "create-scene", "inputs/recipe.json", "--into", "../escape" }, &.{ "create-scene", "inputs/recipe.json", "--unknown", "x" } }) |args| try std.testing.expect(cli.arguments.parse(args).failure != null);
    // Even malformed create-scene must not reserve diagnostics inside the
    // recipe input tree, including an alias. No recipe media is prepared here.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    try tmp.dir.createDir(io, "inputs", .default_dir);
    const sentinel = "retain-original-input\n";
    for ([_]struct { name: []const u8, data: []const u8 }{ .{ .name = "inputs/recipe.json", .data = "{}" }, .{ .name = "inputs/sentinel.json", .data = sentinel } }) |file| {
        const handle = try tmp.dir.createFile(io, file.name, .{ .exclusive = true });
        defer handle.close(io);
        try handle.writeStreamingAll(io, file.data);
    }
    // Exercise the actual cwd sentinel, not only tmp.dir's already-owned FD.
    // A single-component destination makes its parent the borrowed cwd root.
    // The invalid recipe must reach schema validation without reading any media.
    {
        const recipe_path = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}/inputs/recipe.json", .{&tmp.sub_path});
        defer a.free(recipe_path);
        const destination = try std.fmt.allocPrint(a, "scene-cwd-regression-{s}", .{&tmp.sub_path});
        defer a.free(destination);
        try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(io, destination, .{ .follow_symlinks = false }));
        var stdout: std.Io.Writer.Allocating = .init(a);
        defer stdout.deinit();
        var stderr: std.Io.Writer.Allocating = .init(a);
        defer stderr.deinit();
        const result = cli.run(a, io, .cwd(), &.{ "create-scene", recipe_path, "--into", destination }, &stdout.writer, &stderr.writer, .{});
        try std.testing.expectEqual(@as(u8, 3), result.exit_code);
        try std.testing.expectEqualStrings("scene.ProjectCreationRejected", result.primary.?.code);
        try std.testing.expectEqualStrings("InvalidSceneRecipe", result.primary.?.message);
        const detail = result.primary.?.args.create_scene_status.failure.detail;
        try std.testing.expectEqualStrings("schema", detail.path());
        try std.testing.expectEqualStrings("missing_field", detail.code);
        try std.testing.expectEqual(@as(usize, 0), result.output_count);
        try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(io, destination, .{ .follow_symlinks = false }));
    }
    try tmp.dir.symLink(io, "inputs", "alias", .{ .is_directory = true });
    for ([_][]const u8{ "inputs/report.json", "alias/report.json", "inputs/sentinel.json" }) |report_path| {
        var stdout: std.Io.Writer.Allocating = .init(a);
        defer stdout.deinit();
        var stderr: std.Io.Writer.Allocating = .init(a);
        defer stderr.deinit();
        const result = cli.run(a, io, tmp.dir, &.{ "--diagnostics-json", report_path, "create-scene", "inputs/recipe.json" }, &stdout.writer, &stderr.writer, .{});
        try std.testing.expectEqual(@as(u8, 4), result.exit_code);
        try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "inputs/report.json", .{ .follow_symlinks = false }));
        const handle = try tmp.dir.openFile(io, "inputs/sentinel.json", .{});
        defer handle.close(io);
        var reader = handle.reader(io, &.{});
        const after = try reader.interface.allocRemaining(a, .limited(64));
        defer a.free(after);
        try std.testing.expectEqualStrings(sentinel, after);
    }
    const r = recipe();
    const spec = try core.generateSpec(a, &r);
    defer a.free(spec);
    const script = try core.generateScript(a, &r);
    defer a.free(script);
    const s = try std.json.parseFromSlice(std.json.Value, a, spec, .{});
    defer s.deinit();
    try std.testing.expectEqualStrings("bugu.sme.scene-author/v1", s.value.object.get("schema").?.string);
    const scenes = s.value.object.get("scenes").?.array.items;
    try std.testing.expectEqual(@as(usize, 4), scenes.len);
    for (scenes, 0..) |scene, i| try std.testing.expectEqualStrings(names[i], scene.object.get("label").?.string);
    const p = try std.json.parseFromSlice(std.json.Value, a, script, .{});
    defer p.deinit();
    try std.testing.expectEqualStrings("bugu.sme.scene-cycle-script/v1", p.value.object.get("schema").?.string);
    const actions = p.value.object.get("actions").?.array.items;
    try std.testing.expectEqual(@as(usize, 10), actions.len);
    for (actions, 0..) |action, i| {
        try std.testing.expectEqual(@as(i64, @intCast(i + 1)), action.object.get("action_id").?.integer);
        try std.testing.expectEqualStrings(if (i == 0) "start" else if (i == 9) "stop" else "state", action.object.get("operation").?.string);
        if (i == 9) try std.testing.expect(action.object.get("scene").? == .null) else try std.testing.expectEqualStrings(names[i % 4], action.object.get("scene").?.string);
        try std.testing.expectEqualStrings("executed", action.object.get("expected").?.string);
    }
}

test "stem preflight accepts only a recipe and optional outside diagnostic report" {
    const inv = cli.arguments.parse(&.{ "check-scene", "inputs/recipe.json" });
    try std.testing.expectEqual(cli.arguments.Command.@"check-scene", inv.command.?);
    try std.testing.expect(inv.failure == null and inv.create_scene_output == null);
    try std.testing.expect(cli.arguments.parse(&.{ "--diagnostics-json", "checked.json", "check-scene", "inputs/recipe.json" }).failure == null);
    for ([_][]const []const u8{
        &.{"check-scene"},
        &.{ "check-scene", "inputs/recipe.json", "--into", "project" },
        &.{ "check-scene", "inputs/recipe.json", "extra" },
        &.{ "check-scene", "../recipe.json" },
        &.{ "check-scene", "inputs/recipe.json", "--source-only" },
        &.{ "--diagnostics-json", "one.json", "check-scene", "inputs/recipe.json", "--diagnostics-json", "two.json" },
    }) |args| try std.testing.expect(cli.arguments.parse(args).failure != null);
}

test "stem preflight real prepare rejects source bytes with exact identity" {
    const Rejecting = struct {
        reads: usize = 0,
        fn read(raw: *anyopaque, allocator: std.mem.Allocator, _: core.pipeline.compiler.SoundSource, _: usize) core.pipeline.media.Error![]u8 {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.reads += 1;
            return allocator.dupe(u8, "not a WAV; do not synthesize a replacement");
        }
    };
    var incoming: Rejecting = .{};
    const data = try bytes(recipe());
    defer a.free(data);
    var failure: core.Failure = .{};
    try std.testing.expectError(error.InvalidSceneRecipe, core.prepare(a, data, .{ .context = &incoming, .read = Rejecting.read }, &failure));
    try std.testing.expectEqual(@as(usize, 1), incoming.reads);
    try std.testing.expectEqualStrings("scenes[0].stems[0].path", failure.detail.path());
    try std.testing.expectEqualStrings("riff_wave_required", failure.detail.code);
    try std.testing.expect(failure.media == null);
    const diagnostic = cli.diagnostics.checkSceneFailure(error.InvalidSceneRecipe, failure, .open);
    const text = try std.json.Stringify.valueAlloc(a, diagnostic, .{});
    defer a.free(text);
    try std.testing.expect(std.mem.indexOf(u8, text, "scenes[0].stems[0].path") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "scene.StemPreflightRejected") != null);
}

test "stem preflight has no output or staging and guards diagnostics before reading input" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const io = std.testing.io;
    try tmp.dir.createDir(io, "inputs", .default_dir);
    const data = "{}";
    {
        const file = try tmp.dir.createFile(io, "inputs/recipe.json", .{ .exclusive = true });
        defer file.close(io);
        try file.writeStreamingAll(io, data);
    }
    try tmp.dir.symLink(io, "inputs", "alias", .{ .is_directory = true });
    for ([_][]const u8{ "inputs/report.json", "alias/report.json" }) |report_path| {
        var stdout: std.Io.Writer.Allocating = .init(a);
        defer stdout.deinit();
        var stderr: std.Io.Writer.Allocating = .init(a);
        defer stderr.deinit();
        const result = cli.run(a, io, tmp.dir, &.{ "--diagnostics-json", report_path, "check-scene", "inputs/recipe.json" }, &stdout.writer, &stderr.writer, .{});
        try std.testing.expectEqual(@as(u8, 4), result.exit_code);
        try std.testing.expectEqual(@as(usize, 0), result.output_count);
        try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "inputs/report.json", .{ .follow_symlinks = false }));
    }
    var stdout: std.Io.Writer.Allocating = .init(a);
    defer stdout.deinit();
    var stderr: std.Io.Writer.Allocating = .init(a);
    defer stderr.deinit();
    const result = cli.run(a, io, tmp.dir, &.{ "check-scene", "inputs/recipe.json" }, &stdout.writer, &stderr.writer, .{});
    try std.testing.expectEqual(@as(u8, 3), result.exit_code);
    try std.testing.expectEqualStrings("scene.StemPreflightRejected", result.primary.?.code);
    const status = result.primary.?.args.create_scene_status;
    try std.testing.expectEqualStrings("schema", status.failure.detail.path());
    try std.testing.expectEqualStrings("missing_field", status.failure.detail.code);
    try std.testing.expect(!status.publication.container_retained and !status.publication.payload_published);
    try std.testing.expectEqual(@as(usize, 0), result.output_count);
    var entries = tmp.dir.iterate();
    var count: usize = 0;
    while (try entries.next(io)) |entry| {
        try std.testing.expect(std.mem.eql(u8, entry.name, "inputs") or std.mem.eql(u8, entry.name, "alias"));
        count += 1;
    }
    try std.testing.expectEqual(@as(usize, 2), count);
    const unchanged = try cli.scene_bundle.readFile(a, io, tmp.dir, "inputs/recipe.json", 64);
    defer a.free(unchanged);
    try std.testing.expectEqualStrings(data, unchanged);
}

test "stem preflight retains owned compiler quality facts without changing create diagnostics" {
    // Real scanner output over a bounded test vector, not a prepared project,
    // published artifact, runtime rendering or manufactured quality verdict.
    const q = core.pipeline.quality;
    const samples: [256]f32 = @splat(0.25);
    const quality = try q.scan(a, .{ .samples = &samples, .layout = .mono, .channel_mask = 4, .source_hash = q.hashPcm(&samples) }, .{ .dc_severity = .fail });
    try std.testing.expectError(error.AudioQualityGateFailed, quality.requirePassed());
    var failure: core.Failure = .{};
    const field = "project";
    @memcpy(failure.detail.field[0..field.len], field);
    failure.detail.len = field.len;
    failure.detail.code = "official_media_import";
    failure.compiler = .{ .stage = .media, .quality_report = quality };
    const checked = try std.json.Stringify.valueAlloc(a, cli.diagnostics.checkSceneFailure(error.AudioQualityGateFailed, failure, .open), .{});
    defer a.free(checked);
    const parsed = try std.json.parseFromSlice(std.json.Value, a, checked, .{});
    defer parsed.deinit();
    const args = parsed.value.object.get("args").?.object;
    try std.testing.expectEqualStrings("project", args.get("field").?.string);
    const compiler = args.get("compiler").?.object;
    try std.testing.expectEqualStrings("media", compiler.get("stage").?.string);
    try std.testing.expect(compiler.get("sound_id").? == .null);
    const actual = compiler.get("failed_quality_report").?.object;
    try std.testing.expectEqual(@as(i64, @intCast(quality.failures)), actual.get("failures").?.integer);
    try std.testing.expectEqual(@as(i64, 256), actual.get("frames").?.integer);
    failure.media = .{ .sample_rate_hz = 96000, .channels = 1, .source_frames = 384000 };
    const created = try std.json.Stringify.valueAlloc(a, cli.diagnostics.createSceneFailure(error.AudioQualityGateFailed, failure, .open, .{}), .{});
    defer a.free(created);
    try std.testing.expect(std.mem.indexOf(u8, created, "\"compiler\"") == null);
    try std.testing.expect(std.mem.indexOf(u8, created, "\"sample_rate_hz\"") == null);
    failure.compiler.sound_id = std.math.maxInt(u64);
    const identified = try std.json.Stringify.valueAlloc(a, cli.diagnostics.checkSceneFailure(error.AudioQualityGateFailed, failure, .open), .{});
    defer a.free(identified);
    try std.testing.expect(std.mem.indexOf(u8, identified, "\"sound_id\":\"18446744073709551615\"") != null);
}

test "stem preflight reports actual global media cause without inventing a source" {
    var failure: core.Failure = .{};
    const field = "project";
    @memcpy(failure.detail.field[0..field.len], field);
    failure.detail.len = field.len;
    failure.detail.code = "official_media_import";
    failure.compiler.stage = .media;
    const checked = cli.diagnostics.checkSceneFailure(error.SampleOutOfRange, failure, .open);
    const reported = checked.args.create_scene_status.failure;
    try std.testing.expectEqualStrings("project", reported.detail.path());
    try std.testing.expectEqualStrings("SampleOutOfRange", reported.detail.code);
    try std.testing.expect(reported.compiler.sound_id == null and reported.compiler.quality_report == null);
    try std.testing.expectEqualStrings("official_media_import", failure.detail.code);
    const created = cli.diagnostics.createSceneFailure(error.SampleOutOfRange, failure, .open, .{});
    try std.testing.expectEqualStrings("official_media_import", created.args.create_scene_status.failure.detail.code);
    // Specific existing native reasons are not replaced by generic error tags.
    failure.detail.code = "media_fixed_profile_mismatch";
    const specific = cli.diagnostics.checkSceneFailure(error.InvalidSceneRecipe, failure, .open);
    try std.testing.expectEqualStrings("media_fixed_profile_mismatch", specific.args.create_scene_status.failure.detail.code);
}

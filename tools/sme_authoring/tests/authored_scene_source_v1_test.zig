//! Source admission tests only; no media compiler, runtime or fixture processes.
const std = @import("std");
const audio = @import("bugu_audio");
const creator = @import("sme-author-create-scene");
const project = @import("sme-author-project");
const source = @import("sme-author-authored-scene-source-v1");

test "authored timing authenticates platform before compiling source grid" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var parsed = try fixture(a);
    defer parsed.deinit();
    var ast = parsed.sourceAST().*;
    var platform = ast.tables.platforms[0];
    platform.max_grid_entries = std.math.maxInt(u32);
    platform.max_bank_bytes = 128 * 1024 * 1024;
    platform.profile_hash = audio.runtime.virtual_voice.platformHash(platform);
    ast.tables.platforms = &.{platform};
    var span = ast.tables.tempo_spans[0];
    // Even a source requesting a huge grid must fail at platform admission,
    // not inside tempo allocation, query generation or later media validation.
    span.end_tick = 3840 * 1_000_000;
    ast.tables.tempo_spans = &.{span};
    var tempo = ast.tables.tempos[0];
    tempo.loop_end_tick = span.end_tick;
    ast.tables.tempos = &.{tempo};
    var diagnostic: source.Diagnostic = .{};
    try std.testing.expectError(error.InvalidGraphSourceV3, source.projectTiming(a, &ast, .{}, &diagnostic));
    try std.testing.expectEqualStrings("unsupported_platform_budget", diagnostic.code);
    try std.testing.expectEqualStrings("profile", diagnostic.field);
    platform.profile_hash[0] ^= 1;
    ast.tables.platforms = &.{platform};
    try std.testing.expectError(error.InvalidGraphSourceV3, source.projectTiming(a, &ast, .{}, &diagnostic));
    try std.testing.expectEqualStrings("invalid_platform_hash", diagnostic.code);
}

fn fixture(a: std.mem.Allocator) !project.Project {
    var recipe: creator.Recipe = .{ .schema = creator.constant_recipe_schema, .profile = "bounded-directed-constant-tempo/v1", .bpm = 120, .generation = 1, .project_name = "authored-budget-boundary", .timing = .{ .sample_rate_hz = 48000, .channels = 1, .loop_start = 0, .loop_end = 384000, .entry_frame = 0, .exit_frame = 96000, .fade_frames = 6000, .render_quantum = 256 }, .preview_preset = "two-cycles-v1", .scenes = undefined };
    inline for ([_][]const u8{ "dawn", "pursuit", "siege", "aftermath" }, 0..) |name, i| {
        recipe.scenes[i] = .{ .name = name, .stems = undefined };
        inline for ([_][]const u8{ "harmony", "bass", "motif", "percussion" }, 0..) |stem, j| recipe.scenes[i].stems[j] = .{ .name = stem, .path = std.fmt.comptimePrint("input/{d}-{d}.wav", .{ i, j }), .license = "synthetic test" };
    }
    const raw = try creator.generateProject(a, &recipe);
    return project.parse(a, raw);
}

test "authored source projects different region counts with real Map not fixed tick scaling" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var parsed = try fixture(a);
    defer parsed.deinit();
    const s = @import("sme-compiler").schema;
    const Case = struct { bpms: []const u32, frames: u64, exit_tick: u64, exit_frame: u64 };
    for ([_]Case{
        .{ .bpms = &.{ 120000, 150000, 120000 }, .frames = 268800, .exit_tick = 9600, .exit_frame = 220800 },
        .{ .bpms = &.{ 120000, 125000, 150000, 120000 }, .frames = 360960, .exit_tick = 13440, .exit_frame = 312960 },
    }) |case| {
        var ast = parsed.sourceAST().*;
        const spans = try a.alloc(s.TempoSpan, case.bpms.len);
        for (case.bpms, 0..) |bpm, i| spans[i] = .{ .start_tick = i * 3840, .end_tick = (i + 1) * 3840, .start_milli_bpm = bpm, .end_milli_bpm = bpm };
        const tempo: s.Tempo = .{ .key = ast.tables.tempos[0].key, .spans = .{ .first = 0, .count = @intCast(spans.len) }, .loop_present = 1, .loop_end_tick = case.bpms.len * 3840 };
        ast.tables.tempos = &.{tempo};
        ast.tables.tempo_spans = spans;
        const segments = try a.dupe(s.Segment, ast.tables.segments);
        for (segments) |*segment| {
            segment.frames = 0;
            segment.loop_end = case.frames;
        }
        ast.tables.segments = segments;
        const sounds = try a.dupe(s.Sound, ast.tables.sounds);
        for (sounds) |*sound| sound.frames = 0;
        ast.tables.sounds = sounds;
        const cues = try a.dupe(s.Cue, ast.tables.cues);
        for (cues) |*cue| {
            cue.frame = 0;
            cue.tick = if (cue.kind == .exit) case.exit_tick else 0;
        }
        ast.tables.cues = cues;
        const transitions = try a.dupe(s.Transition, ast.tables.transitions);
        for (transitions) |*rule| rule.fade_ticks = 240;
        ast.tables.transitions = transitions;
        const actual = try source.projectTiming(a, &ast, .{}, null);
        try std.testing.expectEqual(case.frames, actual.loop_frames);
        try std.testing.expectEqual(case.exit_frame, actual.states[0].exit_frame);
        try std.testing.expect(actual.states[0].exit_frame != case.exit_tick * 25);
        // Same syntactically valid source must not enter a smaller policy.
        try std.testing.expectError(error.ResourceLimitExceeded, source.projectTiming(a, &ast, .{ .max_source_frames = case.frames - 1 }, null));
    }
}

test "generic author pipeline cannot supply authored timing frames as an authority flag" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var parsed = try fixture(a);
    defer parsed.deinit();
    const pipeline = @import("sme-author-pipeline");
    const NeverRead = struct {
        calls: usize = 0,
        fn read(raw: *anyopaque, _: std.mem.Allocator, _: pipeline.compiler.SoundSource, _: usize) pipeline.media.Error![]u8 {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.calls += 1;
            return error.SourceReadFailed;
        }
    };
    var resolver: NeverRead = .{};
    var failure: pipeline.Failure = .{};
    const options: pipeline.Options = .{ .sound_options = &.{.{ .sound = 0, .authored_timing_library_frames = 384000 }} };
    try std.testing.expectError(error.InvalidStorageDecision, pipeline.build(a, &parsed, .{ .context = &resolver, .read = NeverRead.read }, options, &failure));
    try std.testing.expectError(error.InvalidStorageDecision, pipeline.importMedia(a, &parsed, .{ .context = &resolver, .read = NeverRead.read }, options, &failure));
    try std.testing.expectEqual(@as(usize, 0), resolver.calls);
}

test "authored source declarations lower once while conflicting caller metadata stays rejected" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var plain = try fixture(a);
    defer plain.deinit();
    const pipeline = @import("sme-author-pipeline");
    const declaration: pipeline.compiler.SourceImportV1 = .{ .source_hash = @splat(0), .source_rate_hz = 48000, .source_layout = .mono, .source_channel_mask = 4, .loop = .{ .start = 0, .end = 384000 } };
    var edits: [16]project.SoundImportEdit = undefined;
    for (plain.sourceAST().sound_sources, 0..) |src, i| {
        const key = plain.sourceAST().tables.sounds[src.sound].key;
        const range = plain.sourceAST().tables.strings[key.name].bytes;
        edits[i] = .{ .id = plain.sourceAST().tables.string_data[range.first..][0..range.count], .source = src.path, .import = declaration };
    }
    var declared = try project.editSoundImports(a, &plain, &edits);
    defer declared.deinit();
    const FailRead = struct {
        calls: usize = 0,
        fn read(raw: *anyopaque, _: std.mem.Allocator, _: pipeline.compiler.SoundSource, _: usize) pipeline.media.Error![]u8 {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.calls += 1;
            return error.SourceReadFailed;
        }
    };
    const policy = "{\"schema\":\"bugu.sme.authored-scene-policy/v1\",\"max_regions\":8,\"max_source_frames\":384000}";
    // Both genuine entry paths must reach the first resolver after option
    // merging. It fails deliberately: no bytes are decoded/encoded and no bank
    // is built. Double lowering would instead fail ConflictingMetadata at zero
    // reads. The declaration-free case preserves the existing default branch.
    for ([_]*const project.Project{ &plain, &declared }) |input| {
        var resolver: FailRead = .{};
        var failure: pipeline.Failure = .{};
        try std.testing.expectError(error.SourceReadFailed, pipeline.buildAuthoredScene(a, .{ .project_source = input.originalSource(), .policy = policy }, .{ .context = &resolver, .read = FailRead.read }, &failure));
        try std.testing.expectEqual(@as(usize, 1), resolver.calls);
        try std.testing.expectEqual(pipeline.Stage.media, failure.stage);
        try std.testing.expectEqual(@as(?u64, input.sourceAST().tables.sounds[0].key.id), failure.sound_id);
    }
    const once = try pipeline.media.sourceOptions(a, declaration, .{ .sound = 0, .authored_timing_library_frames = 384000 });
    try std.testing.expectEqual(@as(u64, 384000), once.import.loop.?.end);
    try std.testing.expectError(error.ConflictingMetadata, pipeline.media.sourceOptions(a, declaration, once));
    var no_loop = declaration;
    no_loop.loop = null;
    const unfilled = try pipeline.media.sourceOptions(a, no_loop, .{ .sound = 0, .authored_timing_library_frames = 384000 });
    try std.testing.expect(unfilled.import.loop == null);
    // Keep the original conflict contract: a caller loop and a source
    // declaration must not silently merge, even when the loop values agree.
    try std.testing.expectError(error.ConflictingMetadata, pipeline.media.sourceOptions(a, declaration, .{ .sound = 0, .import = .{ .loop = .{ .start = 0, .end = 384000 } } }));
}

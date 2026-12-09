//! TASK-009 narrow source-producer and source-fidelity tests. These deliberately
//! invoke registered producers/validators without buildSource/whole-bank build.
const std = @import("std");
const bank = @import("sme-bank");
const s = bank.schema;
const compiler = @import("sme-compiler");
const transitions = @import("sme-transition-compiler");
const tempo = @import("sme-tempo");
const pipeline = @import("sme-media-pipeline");
const inputs = @import("sme-media-pipeline-fixtures");
const fixtures = @import("sme-planner-compiler-fixture");
const v = bank.transition_validation;
const a = std.testing.allocator;

const Memory = struct {
    reads: usize = 0,
    fn read(context: *anyopaque, allocator: std.mem.Allocator, source: compiler.SoundSource, limit: usize) pipeline.Error![]u8 {
        const self: *Memory = @ptrCast(@alignCast(context));
        self.reads += 1;
        const bytes = if (std.mem.eql(u8, source.path, "original-mono.wav")) inputs.mono else if (std.mem.eql(u8, source.path, "meter-original.wav")) fixtures.meter_wav else return error.SourceReadFailed;
        if (bytes.len > limit) return error.ResourceLimitExceeded;
        return allocator.dupe(u8, bytes);
    }
};
fn registry() !compiler.Registry {
    var r: compiler.Registry = .{};
    try tempo.install(&r);
    try transitions.install(&r);
    return r;
}
fn mediaTempo(allocator: std.mem.Allocator, ast: *const compiler.SourceAST) !compiler.OwnedIR {
    var memory: Memory = .{};
    var producer: pipeline.Pipeline = .{ .resolver = .{ .context = &memory, .read = Memory.read }, .seek_interval_frames = 480, .target_chunk_bytes = 512 };
    var r = try registry();
    try r.registerMediaProviderContext(producer.provider());
    const provider = r.media_provider_context.?;
    var owned = try provider.compile(provider.context, allocator, ast);
    errdefer owned.deinit();
    try std.testing.expectEqual(@as(usize, 1), memory.reads);
    // Admit only the genuine producer's individual media records and storage
    // decisions. This is not validateIR and does not accept a whole bank.
    try compiler.validateStorageDecisions(allocator, ast, &owned);
    for (owned.ir.tables.import_reports) |report| try bank.validateImportRecord(allocator, report, owned.ir.tables.import_policies[report.policy], try v.items(s.Remap, owned.ir.tables.remaps, report.remaps));
    for (owned.ir.tables.quality_reports) |report| try bank.validateQualityRecord(report);
    try r.passes[@intFromEnum(compiler.Pass.tempo)].?(&owned, ast);
    try r.validators[@intFromEnum(s.Table.tempos)].?(allocator, ast, &owned.ir);
    const frames: u64 = if (std.mem.eql(u8, ast.sound_sources[0].path, "meter-original.wav")) 192000 else 2400;
    try std.testing.expectEqual(frames, owned.ir.tables.sounds[0].frames);
    try std.testing.expectEqual(frames, owned.ir.tables.tempos[0].total_frames);
    return owned;
}
fn produce(allocator: std.mem.Allocator, ast: *const compiler.SourceAST) !compiler.OwnedIR {
    var owned = try mediaTempo(allocator, ast);
    errdefer owned.deinit();
    const r = try registry();
    try r.passes[@intFromEnum(compiler.Pass.transitions)].?(&owned, ast);
    try r.validators[@intFromEnum(s.Table.transitions)].?(allocator, ast, &owned.ir);
    return owned;
}
fn changedSource(old: []const u8, new: []const u8) !compiler.SourceAST {
    try std.testing.expect(std.mem.indexOf(u8, fixtures.source, old) != null);
    const text = try std.mem.replaceOwned(u8, a, fixtures.source, old, new);
    defer a.free(text);
    return compiler.parse(a, text);
}
fn rejectSource(expected: anyerror, old: []const u8, new: []const u8) !void {
    var ast = try changedSource(old, new);
    defer ast.deinit();
    var prior = try mediaTempo(a, &ast);
    defer prior.deinit();
    const before = prior.ir.tables;
    var snapshot = try compiler.OwnedIR.clone(a, prior.ir);
    defer snapshot.deinit();
    try std.testing.expectError(expected, transitions.runPass(&prior, &ast));
    inline for (std.meta.fields(s.Tables)) |field| {
        try std.testing.expect(@field(before, field.name).ptr == @field(prior.ir.tables, field.name).ptr);
        try std.testing.expectEqual(@field(before, field.name).len, @field(prior.ir.tables, field.name).len);
        try std.testing.expectEqualDeep(@field(snapshot.ir.tables, field.name), @field(prior.ir.tables, field.name));
    }
}
fn mutate(comptime T: type, value: T) T {
    return switch (@typeInfo(T)) {
        .int => value ^ 1,
        .@"enum" => @enumFromInt((@intFromEnum(value) + 1) % std.meta.fields(T).len),
        .@"struct" => blk: {
            var out = value;
            const first = std.meta.fields(T)[0];
            @field(out, first.name) = mutate(first.type, @field(out, first.name));
            break :blk out;
        },
        else => @compileError("unsupported source mutation type: " ++ @typeName(T)),
    };
}
fn rejectsMutation(ast: *const compiler.SourceAST, owned: *compiler.OwnedIR, comptime table: []const u8, comptime field: []const u8) !void {
    const rows = @constCast(@field(owned.ir.tables, table));
    const old = @field(rows[0], field);
    @field(rows[0], field) = mutate(@TypeOf(old), old);
    defer @field(rows[0], field) = old;
    if (transitions.validateCompiledSource(a, ast, &owned.ir)) |_| {
        std.debug.print("SOURCE FIDELITY HOLE: {s}[0].{s}\n", .{ table, field });
        return error.TestExpectedError;
    } else |err| try std.testing.expect(err != error.OutOfMemory);
}

test "actual registered source producers preserve authored zero one and N fill paths" {
    var ast = try compiler.parse(a, fixtures.source);
    defer ast.deinit();
    const r = try registry();
    try std.testing.expect(r.passes[@intFromEnum(compiler.Pass.transitions)].? == transitions.runPass);
    try std.testing.expect(r.validators[@intFromEnum(s.Table.transitions)].? == transitions.validateCompiledSource);
    var result = try produce(a, &ast);
    defer result.deinit();
    const t = result.ir.tables;
    try std.testing.expectEqual(@as(usize, 4), t.transition_paths.len);
    try std.testing.expectEqual(@as(u32, 4), t.transitions[0].paths.count);
    try std.testing.expectEqual(@as(u64, 240), t.cues[0].frame);
    try std.testing.expectEqual(@as(u64, 0), ast.tables.cues[0].frame);
    try std.testing.expectEqual(s.Storage.resident, t.sounds[0].storage);
    for (t.fills, 0..) |route, i| try std.testing.expectEqual(@as(u32, @intCast(i)), route.steps.count);
    for (t.transition_paths, 0..) |path, i| {
        if (i > 0) try std.testing.expect(t.transition_paths[i - 1].key.id < path.key.id);
        const steps: u16 = if (path.fill == s.none) 0 else @intCast(t.fills[path.fill].steps.count);
        try std.testing.expectEqual(@as(u16, 3) * (steps + 1), try v.phaseCount(t, path, t.platforms[0]));
        try std.testing.expectEqual(@as(usize, 0), try v.requiredChunkCount(t, path, t.platforms[0]));
    }
}

test "every cue and owned segment authored metadata mutation is source-bound" {
    var ast = try compiler.parse(a, fixtures.source);
    defer ast.deinit();
    var result = try produce(a, &ast);
    defer result.deinit();
    var missed: usize = 0;
    inline for (std.meta.fields(s.Cue)) |field| rejectsMutation(&ast, &result, "cues", field.name) catch |err| {
        if (err != error.TestExpectedError) return err;
        missed += 1;
    };
    inline for (.{ "key", "theme", "tempo", "layers", "cues", "pickup_ticks", "emergency", "fallback_segment", "harmony", "phrase", "energy" }) |field| rejectsMutation(&ast, &result, "segments", field) catch |err| {
        if (err != error.TestExpectedError) return err;
        missed += 1;
    };
    try std.testing.expectEqual(@as(usize, 0), missed);
    // Name is an independent part of the authored key, not just its numeric ID.
    const cues = @constCast(result.ir.tables.cues);
    cues[0].key.name ^= 1;
    try std.testing.expectError(error.InvalidMusicGraph, transitions.validateCompiledSource(a, &ast, &result.ir));
}

test "every transition path fill and step field is bound to parsed authored source" {
    var ast = try compiler.parse(a, fixtures.source);
    defer ast.deinit();
    var result = try produce(a, &ast);
    defer result.deinit();
    inline for (std.meta.fields(s.Transition)) |field| try rejectsMutation(&ast, &result, "transitions", field.name);
    inline for (std.meta.fields(s.TransitionPath)) |field| try rejectsMutation(&ast, &result, "transition_paths", field.name);
    inline for (std.meta.fields(s.Fill)) |field| try rejectsMutation(&ast, &result, "fills", field.name);
    inline for (std.meta.fields(s.FillStep)) |field| try rejectsMutation(&ast, &result, "fill_steps", field.name);
}

test "orphan malformed paths fills and steps fail without publishing partial products" {
    try rejectSource(error.InvalidMusicGraph, "exit=\"fill-two-exit\"", "exit=\"fill-two-entry\"");
    const orphan = fixtures.source ++ "\n[[fill_steps]]\nid='orphan'\nsegment='target'\nentry='target-entry'\nexit='target-entry'\n";
    var ast = try compiler.parse(a, orphan);
    defer ast.deinit();
    var result = try mediaTempo(a, &ast);
    defer result.deinit();
    try std.testing.expectError(error.InvalidMusicGraph, transitions.runPass(&result, &ast));
    @constCast(ast.tables.fill_steps)[2].segment = s.none;
    try std.testing.expectError(error.InvalidReference, transitions.runPass(&result, &ast));
}

test "unknown compatibility bits and nonprogressive route steps fail closed" {
    try rejectSource(error.InvalidMusicGraph, "compatibility=31", "compatibility=32");
    try rejectSource(error.InvalidMusicGraph, "compatibility=31", "compatibility=4294967295");
    try rejectSource(error.InvalidMusicGraph, "kind=\"fill_exit\"", "kind=\"entry\"");
    try rejectSource(error.InvalidMusicGraph, "\ntick=96\n", "\ntick=0\n");
    try rejectSource(error.InvalidMusicGraph, "tail_frames=24", "tail_frames=11");
}

test "selected phase and fill route quotas admit exact bounds and reject one less" {
    var ast = try compiler.parse(a, fixtures.source);
    defer ast.deinit();
    const platforms = @constCast(ast.tables.platforms);
    platforms[0].max_planner_phases = 9;
    platforms[0].max_fill_steps = 2;
    var result = try produce(a, &ast);
    defer result.deinit();
    platforms[0].max_planner_phases = 8;
    try rejectedCompilation(error.ResourceLimitExceeded, &ast);
    platforms[0].max_planner_phases = 9;
    platforms[0].max_fill_steps = 1;
    try rejectedCompilation(error.ResourceLimitExceeded, &ast);
    platforms[0].max_fill_steps = 17;
    try rejectedCompilation(error.ResourceLimitExceeded, &ast);
    platforms[0].max_fill_steps = 2;
    platforms[0].max_planner_phases = s.Limits.planner_phases + 1;
    try rejectedCompilation(error.ResourceLimitExceeded, &ast);
}

test "selected candidate quota is per rule exact and adjacency canonicalizes shuffled source" {
    var ast = try compiler.parse(a, fixtures.source);
    defer ast.deinit();
    var first = try produce(a, &ast);
    defer first.deinit();
    const paths = @constCast(ast.tables.transition_paths);
    std.mem.reverse(s.TransitionPath, paths);
    @constCast(ast.tables.transitions)[0].paths = .{ .first = 1000, .count = 1000 };
    @constCast(ast.tables.platforms)[0].max_planner_candidates = 4;
    var second = try produce(a, &ast);
    defer second.deinit();
    try std.testing.expectEqualDeep(first.ir.tables.transition_paths, second.ir.tables.transition_paths);
    try std.testing.expectEqualDeep(first.ir.tables.transitions, second.ir.tables.transitions);
    @constCast(ast.tables.platforms)[0].max_planner_candidates = 3;
    try rejectedCompilation(error.ResourceLimitExceeded, &ast);
}

test "no authored path derives exactly one explicit source rule path" {
    var ast = try compiler.parse(a, fixtures.source);
    defer ast.deinit();
    ast.tables.transition_paths = &.{};
    var result = try produce(a, &ast);
    defer result.deinit();
    try std.testing.expectEqual(@as(usize, 1), result.ir.tables.transition_paths.len);
    const row = result.ir.tables.transition_paths[0];
    try std.testing.expectEqual(ast.tables.transitions[0].key.id, row.key.id);
    try std.testing.expectEqual(ast.tables.transitions[0].source_exit, row.source_exit);
    try std.testing.expectEqual(ast.tables.transitions[0].target_entry, row.target_entry);
    try std.testing.expectEqual(@as(u32, 1), result.ir.tables.transitions[0].paths.count);
}

test "structural duplicates reject while different handoffs remain query-time alternatives" {
    var ast = try compiler.parse(a, fixtures.source);
    defer ast.deinit();
    const paths = @constCast(ast.tables.transition_paths);
    paths[1] = paths[0];
    paths[1].key = .{ .id = paths[0].key.id ^ 1, .name = paths[0].key.name };
    ast.tables.transition_paths = paths[0..2];
    var result = try mediaTempo(a, &ast);
    defer result.deinit();
    try std.testing.expectError(error.InvalidMusicGraph, transitions.runPass(&result, &ast));
    // Handoff can change audible time or complete-window readiness, so this
    // structural pass cannot prove that all eight runtime score values tie.
    // The actual planner remains responsible for exact query-time tie rejection.
    paths[1].handoff = .tempo_handoff;
    try transitions.runPass(&result, &ast);
    try transitions.validateCompiledSource(a, &ast, &result.ir);
    paths[1].authored_rank += 1;
    try transitions.runPass(&result, &ast);
    try transitions.validateCompiledSource(a, &ast, &result.ir);
}

test "source and produced products own their data across source text and AST destruction" {
    const text = try a.dupe(u8, fixtures.source);
    defer a.free(text);
    var ast = try compiler.parse(a, text);
    @memset(text, 0xa5);
    var result = try produce(a, &ast);
    defer result.deinit();
    const cue = result.ir.tables.cues[0];
    const path = result.ir.tables.transition_paths[0];
    @constCast(ast.tables.cues)[0].harmony = 999;
    @constCast(ast.tables.transition_paths)[0].authored_rank = 999;
    ast.deinit();
    try std.testing.expectEqualDeep(cue, result.ir.tables.cues[0]);
    try std.testing.expectEqualDeep(path, result.ir.tables.transition_paths[0]);
    try v.validate(a, result.ir.tables, result.ir.tables.platforms[0], true);
}

fn allocationProbe(allocator: std.mem.Allocator, ast: *const compiler.SourceAST, baseline: s.ValidatedIR) !void {
    var owned = try compiler.OwnedIR.clone(allocator, baseline);
    defer owned.deinit();
    const before = owned.ir.tables;
    transitions.runPass(&owned, ast) catch |err| {
        inline for (std.meta.fields(s.Tables)) |field| {
            try std.testing.expect(@field(before, field.name).ptr == @field(owned.ir.tables, field.name).ptr);
            try std.testing.expectEqual(@field(before, field.name).len, @field(owned.ir.tables, field.name).len);
            try std.testing.expectEqualDeep(@field(baseline.tables, field.name), @field(owned.ir.tables, field.name));
        }
        return err;
    };
    try transitions.validateCompiledSource(allocator, ast, &owned.ir);
}
test "producer and source verifier allocation failures release ownership and publish atomically" {
    var ast = try compiler.parse(a, fixtures.source);
    defer ast.deinit();
    var prior = try mediaTempo(a, &ast);
    defer prior.deinit();
    try std.testing.checkAllAllocationFailures(a, allocationProbe, .{ &ast, prior.ir });
}

fn replaceText(text: *[]u8, old: []const u8, new: []const u8) !void {
    const next = try std.mem.replaceOwned(u8, a, text.*, old, new);
    a.free(text.*);
    text.* = next;
}
fn layeredSource(counts: [4]u32) ![]u8 {
    var text = try a.dupe(u8, fixtures.source);
    errdefer a.free(text);
    try replaceText(&text, "pickup_ticks=0", "pickup_ticks=0\nstorage=\"streaming\"");
    try replaceText(&text, "\"core\",\"tempo\"", "\"core\",\"streaming\",\"tempo\"");
    const names = [_][]const u8{ "source", "fill-one", "fill-two", "target" };
    var offset: u32 = 0;
    for (names, counts, 0..) |name, count, index| {
        const from = try std.fmt.allocPrint(a, "layers={{first={d},count=1}}", .{index});
        defer a.free(from);
        // Temporary marker prevents this edit matching a later source offset.
        const to = try std.fmt.allocPrint(a, "layers={{first={d},count={d}}} # layer ownership {s}", .{ offset, count, name });
        defer a.free(to);
        try replaceText(&text, from, to);
        const old = try std.fmt.allocPrint(a, "[[layers]]\nid=\"{s}-layer\"\nsegment=\"{s}\"\nsound=\"original-mono\"", .{ name, name });
        defer a.free(old);
        var writer: std.Io.Writer.Allocating = .init(a);
        defer writer.deinit();
        for (0..count) |i| try writer.writer.print("[[layers]]\nid=\"{s}-layer-{d}\"\nsegment=\"{s}\"\nsound=\"original-mono\"\n", .{ name, i, name });
        try replaceText(&text, old, writer.written());
        offset += count;
    }
    return text;
}
fn selectPath(ast: *compiler.SourceAST, id: []const u8) void {
    const index = ast.lookup(.transition_paths, id).?;
    ast.tables.transition_paths = ast.tables.transition_paths[index..][0..1];
}

test "actual Opus media enforces 48 readiness references while deduplicating chunks" {
    const text = try layeredSource(.{ 16, 16, 1, 16 });
    defer a.free(text);
    var ast = try compiler.parse(a, text);
    defer ast.deinit();
    const all_paths = ast.tables.transition_paths;
    selectPath(&ast, "path-one");
    var result = try produce(a, &ast);
    defer result.deinit();
    try std.testing.expectEqual(s.Storage.streaming, result.ir.tables.sounds[0].storage);
    try std.testing.expectEqual(s.CodecKind.ogg_opus, result.ir.tables.codecs[result.ir.tables.sounds[0].codec].kind);
    try std.testing.expect(result.ir.tables.chunks.len > 0);
    try std.testing.expect(result.ir.tables.seeks.len > 0);
    try admitStreamingAsset(result.ir.tables);
    const exact = try v.requiredChunkCount(result.ir.tables, result.ir.tables.transition_paths[0], result.ir.tables.platforms[0]);
    try std.testing.expect(exact > 0 and exact < 48);
    var cap = result.ir.tables.platforms[0];
    cap.max_required_chunks = @intCast(exact);
    try std.testing.expectEqual(exact, try v.requiredChunkCount(result.ir.tables, result.ir.tables.transition_paths[0], cap));
    cap.max_required_chunks -= 1;
    try std.testing.expectError(error.ResourceLimitExceeded, v.requiredChunkCount(result.ir.tables, result.ir.tables.transition_paths[0], cap));
    // Same real sound/chunks, but the second fill adds the 49th immutable
    // occurrence/layer window. Chunk deduplication must not hide that reference.
    ast.tables.transition_paths = all_paths;
    selectPath(&ast, "path-many");
    try rejectedCompilation(error.ResourceLimitExceeded, &ast);
    try std.testing.expectEqual(@as(usize, 48), v.max_readiness_references);
    cap.max_required_chunks = 257;
    try std.testing.expectError(error.ResourceLimitExceeded, v.validateLimits(result.ir.tables, cap));
}

test "orphan path invalid transition and malformed owner range cannot be dropped" {
    var ast = try compiler.parse(a, fixtures.source);
    defer ast.deinit();
    var result = try mediaTempo(a, &ast);
    defer result.deinit();
    @constCast(ast.tables.transition_paths)[3].transition = s.none;
    try std.testing.expectError(error.InvalidReference, transitions.runPass(&result, &ast));
    @constCast(ast.tables.transition_paths)[3].transition = 0;
    @constCast(ast.tables.fills)[0].steps = .{ .first = 0xffffffff, .count = 0 };
    try std.testing.expectError(error.InvalidReference, transitions.runPass(&result, &ast));
}

test "actual source meter changes use cue-time meter rather than initial span meter" {
    var ast = try compiler.parse(a, fixtures.meter_source);
    defer ast.deinit();
    selectPath(&ast, "path-direct");
    var result = try mediaTempo(a, &ast);
    defer result.deinit();
    const t = result.ir.tables;
    try std.testing.expectEqual(@as(u64, 120000), t.cues[0].frame);
    try std.testing.expectEqual(@as(u8, 4), t.tempo_spans[0].numerator);
    try std.testing.expectEqual(@as(u8, 3), (try v.meter(t, 0, t.cues[0].tick)).numerator);
    try std.testing.expectEqual(@as(u8, 4), (try v.meter(t, 3, t.cues[5].tick)).numerator);
    try std.testing.expectError(error.InvalidMusicGraph, transitions.runPass(&result, &ast));
    @constCast(ast.tables.transitions)[0].compatibility = 15;
    // Continuous handoff independently rejects different meters even when
    // the explicit same-meter compatibility bit is absent.
    try std.testing.expectError(error.InvalidMusicGraph, transitions.runPass(&result, &ast));
    @constCast(ast.tables.transition_paths)[0].handoff = .tempo_handoff;
    try transitions.runPass(&result, &ast);
    try transitions.validateCompiledSource(a, &ast, &result.ir);
    @constCast(ast.tables.transitions)[0].compatibility = 31;
    try std.testing.expectError(error.InvalidMusicGraph, transitions.runPass(&result, &ast));
}

test "sixteen positive fill occurrences require exactly 51 phases and never truncate" {
    var ast = try compiler.parse(a, fixtures.source);
    defer ast.deinit();
    selectPath(&ast, "path-many");
    const steps = try ast.arena.allocator().alloc(s.FillStep, 17);
    @memset(steps, ast.tables.fill_steps[0]);
    ast.tables.fill_steps = steps[0..16];
    @constCast(ast.tables.fills)[2].steps = .{ .count = 16 };
    @constCast(ast.tables.platforms)[0].max_planner_phases = 51;
    var result = try produce(a, &ast);
    defer result.deinit();
    try std.testing.expectEqual(@as(u16, 51), try v.phaseCount(result.ir.tables, result.ir.tables.transition_paths[0], ast.tables.platforms[0]));
    @constCast(ast.tables.platforms)[0].max_planner_phases = 50;
    try rejectedCompilation(error.ResourceLimitExceeded, &ast);
    @constCast(ast.tables.platforms)[0].max_planner_phases = 64;
    ast.tables.fill_steps = steps;
    @constCast(ast.tables.fills)[2].steps.count = 17;
    try rejectedCompilation(error.ResourceLimitExceeded, &ast);
}

test "explicit source cue frame is checked against genuine tempo-produced frame" {
    var correct = try changedSource("min_lead_frames=7", "min_lead_frames=7\nframe=240");
    defer correct.deinit();
    var result = try produce(a, &correct);
    defer result.deinit();
    try std.testing.expectEqual(@as(u64, 240), result.ir.tables.cues[0].frame);
    try rejectSource(error.AnchorMismatch, "min_lead_frames=7", "min_lead_frames=7\nframe=239");
}

fn admitStreamingAsset(t: s.Tables) !void {
    const streaming = @import("sme-streaming");
    const real_media = @import("sme-planner-media-fixture");
    const service = try streaming.Service.create(a, real_media.profile());
    defer service.destroy() catch unreachable;
    const sound = t.sounds[0];
    var memory: real_media.MemorySource = .{ .bytes = t.blob[@intCast(sound.blob_offset)..][0..@intCast(sound.blob_length)] };
    var asset = try service.prepareAsset(.{
        .sound_index = 0,
        .sound = sound,
        .codec = t.codecs[sound.codec],
        .chunks = try v.items(s.Chunk, t.chunks, sound.chunks),
        .seeks = try v.items(s.SeekEntryV1, t.seeks, sound.seeks),
        .source = memory.source(),
    });
    defer asset.retire();
    try std.testing.expect(memory.read_calls > 0);
    try std.testing.expectEqual(sound.frames, asset.sound.frames);
}

test "multi-chunk real Opus windows admit selected exact quota and reject one less" {
    var text = try a.dupe(u8, fixtures.meter_source);
    defer a.free(text);
    try replaceText(&text, "pickup_ticks=0", "pickup_ticks=0\nstorage=\"streaming\"");
    try replaceText(&text, "\"core\",\"tempo\"", "\"core\",\"streaming\",\"tempo\"");
    try replaceText(&text, "compatibility=31", "compatibility=15");
    var ast = try compiler.parse(a, text);
    defer ast.deinit();
    selectPath(&ast, "path-one");
    @constCast(ast.tables.transition_paths)[0].handoff = .tempo_handoff;
    var result = try produce(a, &ast);
    defer result.deinit();
    const t = result.ir.tables;
    try admitStreamingAsset(t);
    const count = try v.requiredChunkCount(t, t.transition_paths[0], t.platforms[0]);
    try std.testing.expect(count > 1);
    const profile = @constCast(ast.tables.platforms);
    profile[0].max_required_chunks = @intCast(count);
    var exact = try produce(a, &ast);
    defer exact.deinit();
    profile[0].max_required_chunks -= 1;
    try rejectedCompilation(error.ResourceLimitExceeded, &ast);
}

test "selected authored planner profile cannot be silently changed after source compilation" {
    var ast = try changedSource("id=\"compiler-test\"", "id=\"compiler-test\"\nmax_planner_candidates=4\nmax_planner_phases=12\nmax_fill_steps=3\nmax_required_chunks=64\nplanner_minimum_window_frames=256\nmax_table_records=128");
    defer ast.deinit();
    var result = try produce(a, &ast);
    defer result.deinit();
    var missed: usize = 0;
    inline for (.{ "max_planner_candidates", "max_planner_phases", "max_fill_steps", "max_required_chunks", "planner_minimum_window_frames", "max_table_records" }) |field| rejectsMutation(&ast, &result, "platforms", field) catch |err| {
        if (err != error.TestExpectedError) return err;
        missed += 1;
    };
    try std.testing.expectEqual(@as(usize, 0), missed);
}

fn rejectedCompilation(expected: anyerror, ast: *const compiler.SourceAST) !void {
    if (produce(a, ast)) |value| {
        var owned = value;
        owned.deinit();
        return error.TestExpectedError;
    } else |err| try std.testing.expectEqual(expected, err);
}

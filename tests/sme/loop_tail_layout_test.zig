//! Focused transition-consumer tests. These synthetic admitted-dependency maps
//! exercise exact integer query geometry; they do not qualify whole-bank media.
const std = @import("std");
const bank = @import("sme-bank");
const s = bank.schema;
const v = bank.transition_validation;
const compiler = @import("sme-compiler");
const transitions = @import("sme-transition-compiler");
const t = std.testing;

const Fixture = struct {
    segments: [2]s.Segment = undefined,
    cues: [2]s.Cue = .{
        .{ .key = .{ .id = 20 }, .segment = 0, .kind = .exit, .tick = 768, .frame = 3840, .tail_frames = 1280 },
        .{ .key = .{ .id = 21 }, .segment = 1, .kind = .entry },
    },
    rules: [1]s.Transition = .{.{ .key = .{ .id = 30 }, .from = 0, .to = 1, .source_exit = 0, .target_entry = 1, .fade_ticks = 256, .overlap_frames = 1280, .paths = .{ .count = 1 } }},
    paths: [1]s.TransitionPath = .{.{ .key = .{ .id = 40 }, .source_exit = 0, .target_entry = 1 }},
    layers: [8]s.Layer = undefined,
    sounds: [8]s.Sound = undefined,
    chunks: [16]s.Chunk = undefined,
    tempos: [2]s.Tempo = undefined,
    spans: [2]s.TempoSpan = undefined,
    queries: [2]s.TempoQuery = undefined,
    meters: [2]s.TempoMeter = [_]s.TempoMeter{.{ .numerator = 1, .groups = .{ .count = 1 } }} ** 2,

    fn init() Fixture {
        var self: Fixture = .{};
        for (0..2) |index| {
            self.segments[index] = .{ .key = .{ .id = 10 + index }, .tempo = @intCast(index), .frames = 4800, .loop_end = 4800, .storage = .streaming, .layers = .{ .first = @intCast(index * 4), .count = 4 } };
            self.tempos[index] = .{ .key = .{ .id = 50 + index }, .ppq = 960, .total_ticks = 960, .total_frames = 4800, .loop_present = 1, .loop_end_tick = 960, .spans = .{ .first = @intCast(index), .count = 1 }, .queries = .{ .first = @intCast(index), .count = 1 }, .meters = .{ .first = @intCast(index), .count = 1 } };
            self.spans[index] = .{ .end_tick = 960, .end_frame = 4800, .start_milli_bpm = 600000, .end_milli_bpm = 600000, .numerator = 1, .groups = .{ .count = 1 } };
            self.queries[index] = .{ .end_tick = 960, .step_numerator = 5 };
        }
        for (0..8) |index| {
            self.layers[index] = .{ .key = .{ .id = 60 + index }, .segment = @intCast(index / 4), .sound = @intCast(index) };
            self.sounds[index] = .{ .key = .{ .id = 70 + index }, .frames = 4800, .storage = .streaming, .chunks = .{ .first = @intCast(index * 2), .count = 2 } };
            for (0..2) |part| self.chunks[index * 2 + part] = .{ .sound = @intCast(index), .first_frame = part * 2400, .frame_count = 2400 };
        }
        return self;
    }

    fn tables(self: *const Fixture) s.Tables {
        return .{
            .segments = &self.segments,
            .cues = &self.cues,
            .transitions = &self.rules,
            .transition_paths = &self.paths,
            .layers = &self.layers,
            .sounds = &self.sounds,
            .chunks = &self.chunks,
            .tempos = &self.tempos,
            .tempo_spans = &self.spans,
            .tempo_queries = &self.queries,
            .tempo_meters = &self.meters,
            .beat_groups = &.{1},
            .platforms = &.{.{}},
            .states = &.{ .{ .key = .{ .id = 80 } }, .{ .key = .{ .id = 81 } } },
            .selectors = &.{.{ .key = .{ .id = 90 } }},
        };
    }

    fn duration(self: *Fixture, ticks: u64, frames: u32) void {
        self.rules[0].fade_ticks = ticks;
        self.rules[0].overlap_frames = frames;
        self.cues[0].tail_frames = frames;
    }

    fn layout(self: *const Fixture) !v.BoundedDirectTailLayout {
        return v.boundedDirectTailLayout(self.tables(), self.paths[0], .{});
    }
};

test "one-loop layout admits physical EOF using two real spans and one epoch" {
    const f = Fixture.init();
    const layout = try f.layout();
    try t.expect(layout.crosses_loop);
    try t.expectEqual(@as(u64, 1280), layout.fade_frames);
    try t.expectEqual(@as(u8, 2), layout.span_count);
    try t.expectEqualDeep(v.TailSpan{ .first_frame = 3840, .end_frame = 4800 }, layout.spans[0]);
    try t.expectEqualDeep(v.TailSpan{ .first_frame = 0, .end_frame = 320 }, layout.spans[1]);
    try t.expectEqual(@as(u64, 320), layout.terminal_cursor);
    try t.expectEqual(@as(u8, 1), layout.terminal_epoch_increment);
    try v.cue(f.tables(), f.cues[0]);
    try v.validate(t.allocator, f.tables(), .{}, true);
}

test "one-loop layout handles interior logical ends and nonzero loop starts" {
    var f = Fixture.init();
    f.segments[0].loop_start = 960;
    f.segments[0].loop_end = 3840;
    f.tempos[0].loop_start_tick = 192;
    f.tempos[0].loop_end_tick = 768;
    f.cues[0].tick = 700;
    f.cues[0].frame = 3500;
    f.duration(128, 640);
    const layout = try f.layout();
    try t.expectEqualDeep(v.TailSpan{ .first_frame = 3500, .end_frame = 3840 }, layout.spans[0]);
    try t.expectEqualDeep(v.TailSpan{ .first_frame = 960, .end_frame = 1260 }, layout.spans[1]);
    try t.expectEqual(@as(u64, 1260), layout.terminal_cursor);
    try v.validate(t.allocator, f.tables(), .{}, true);
}

test "exact loop-end tails retain the legacy exclusive physical cursor" {
    var f = Fixture.init();
    f.duration(192, 960);
    const layout = try f.layout();
    try t.expect(!layout.crosses_loop);
    try t.expectEqual(@as(u8, 1), layout.span_count);
    try t.expectEqual(@as(u64, 4800), layout.terminal_cursor);
    try t.expectEqual(@as(u8, 0), layout.terminal_epoch_increment);
    try t.expectEqualDeep(v.TailSpan{}, layout.spans[1]);
    // No new four-layer/constant-rate restriction reaches the old branch.
    f.segments[0].layers.count = 1;
    f.spans[0].curve = .linear_seconds;
    _ = try f.layout();
}

test "one-loop duration is bounded by exactly one loop and the finite 6144 window" {
    var f = Fixture.init();
    f.duration(960, 4800);
    const full = try f.layout();
    try t.expectEqual(@as(u64, 3840), full.terminal_cursor);
    f.duration(961, 4805);
    try t.expectError(error.InvalidMusicGraph, f.layout());

    f = Fixture.init();
    for (&f.segments) |*segment| {
        segment.frames = 10000;
        segment.loop_end = 10000;
    }
    for (&f.sounds) |*sound| sound.frames = 10000;
    for (&f.tempos) |*tempo| {
        tempo.total_ticks = 10000;
        tempo.total_frames = 10000;
        tempo.loop_end_tick = 10000;
    }
    for (&f.queries) |*query| {
        query.end_tick = 10000;
        query.step_numerator = 1;
    }
    for (&f.spans) |*region| {
        region.end_tick = 10000;
        region.end_frame = 10000;
    }
    f.cues[0].tick = 9000;
    f.cues[0].frame = 9000;
    f.duration(6144, 6144);
    try t.expectEqual(@as(u64, 6144), (try f.layout()).fade_frames);
    f.duration(6145, 6145);
    try t.expectError(error.InvalidMusicGraph, f.layout());
}

test "one-loop beat duration uses split compiled rounding rather than after-loop timeline" {
    var f = Fixture.init();
    // Exact nearest-ties-even map: frame(tick) = round(tick * 5 / 2).
    // 9->10 then 1->3 consumes (25-22)+(8-2)=9. Extending the physical
    // timeline to tick 12 or multiplying three ticks would instead give 8.
    f.queries[0].denominator = 2;
    f.queries[0].end_tick = 10;
    f.tempos[0].total_ticks = 10;
    f.tempos[0].total_frames = 25;
    f.tempos[0].loop_start_tick = 1;
    f.tempos[0].loop_end_tick = 10;
    f.segments[0].frames = 25;
    f.segments[0].loop_start = 2;
    f.segments[0].loop_end = 25;
    f.spans[0].end_tick = 10;
    f.spans[0].end_frame = 25;
    for (f.sounds[0..4]) |*sound| sound.frames = 25;
    f.cues[0].tick = 9;
    f.cues[0].frame = 22;
    f.duration(3, 9);
    const layout = try f.layout();
    try t.expectEqual(@as(u64, 9), layout.fade_frames);
    try t.expectEqual(@as(u64, 8), layout.terminal_cursor);
    f.duration(3, 8);
    try t.expectError(error.InvalidMusicGraph, f.layout());
}

test "EOF cue widening requires one explicit source owner and rejects orphans and sharing" {
    var f = Fixture.init();
    var tables = f.tables();
    tables.transition_paths = &.{};
    try t.expectError(error.InvalidMusicGraph, v.cue(tables, f.cues[0]));
    try t.expectError(error.InvalidMusicGraph, v.validatePlanBounds(tables, .{}));
    tables = f.tables();
    var paths = [_]s.TransitionPath{ f.paths[0], f.paths[0] };
    paths[1].key.id += 1;
    tables.transition_paths = &paths;
    try t.expectError(error.InvalidMusicGraph, v.boundedDirectTailLayout(tables, f.paths[0], .{}));
    var rules = [_]s.Transition{ f.rules[0], f.rules[0] };
    rules[1].key.id += 1;
    tables = f.tables();
    tables.transitions = &rules;
    try t.expectError(error.InvalidMusicGraph, v.boundedDirectTailLayout(tables, f.paths[0], .{}));
    f.rules[0].source_exit = 1;
    try t.expectError(error.InvalidMusicGraph, f.layout());
}

test "old unused interior crossing cue retains its standalone acceptance" {
    var f = Fixture.init();
    f.segments[0].loop_end = 4000;
    f.cues[0].tail_frames = 640;
    var tables = f.tables();
    tables.transitions = &.{};
    tables.transition_paths = &.{};
    try v.cue(tables, f.cues[0]);
}

test "resident interior crossing retains old window and hop semantics" {
    var f = Fixture.init();
    f.segments[0].storage = .resident;
    f.segments[0].layers.count = 1;
    f.segments[0].loop_end = 4000;
    f.tempos[0].loop_end_tick = 800;
    for (f.sounds[0..4]) |*sound| sound.storage = .resident;
    f.paths[0].handoff = .tail_overlap;
    f.duration(128, 640);
    // The old resident window ends at 4480 within physical media, although it
    // passes the logical loop seam. It needs no new streamed source contract.
    try v.path(f.tables(), f.paths[0], .{});
    try t.expectEqual(@as(usize, 4), try v.requiredChunkCount(f.tables(), f.paths[0], .{}));
    try v.validate(t.allocator, f.tables(), .{}, true);
}

test "new crossing branch rejects fill usage unsupported handoffs and fallback" {
    var f = Fixture.init();
    for ([_]s.Handoff{ .hard_cut, .tail_overlap, .tempo_handoff }) |handoff| {
        f.paths[0].handoff = handoff;
        try t.expectError(error.InvalidMusicGraph, f.layout());
    }
    f = Fixture.init();
    f.rules[0].fallback = .next_boundary;
    try t.expectError(error.InvalidMusicGraph, f.layout());
    f = Fixture.init();
    var tables = f.tables();
    tables.fills = &.{.{ .source_exit = 0, .target_entry = 1 }};
    try t.expectError(error.InvalidMusicGraph, v.boundedDirectTailLayout(tables, f.paths[0], .{}));
    tables = f.tables();
    tables.fill_steps = &.{.{ .entry = 1, .exit = 0 }};
    try t.expectError(error.InvalidMusicGraph, v.boundedDirectTailLayout(tables, f.paths[0], .{}));
}

test "new crossing requires four real streamed layers and a noncrossing zero target prefix" {
    inline for (.{ @as(u32, 0), @as(u32, 1), @as(u32, 3), @as(u32, 5) }) |count| {
        var f = Fixture.init();
        f.segments[0].layers.count = count;
        try t.expectError(error.InvalidMusicGraph, f.layout());
        f = Fixture.init();
        f.segments[1].layers.count = count;
        try t.expectError(error.InvalidMusicGraph, f.layout());
    }
    var f = Fixture.init();
    f.layers[0].required = 0;
    try t.expectError(error.InvalidMusicGraph, f.layout());
    f = Fixture.init();
    f.sounds[4].storage = .resident;
    try t.expectError(error.InvalidMusicGraph, f.layout());
    f = Fixture.init();
    f.layers[0].source_start = 1;
    try t.expectError(error.InvalidMusicGraph, f.layout());
    f = Fixture.init();
    f.cues[1].frame = 1;
    try t.expectError(error.InvalidMusicGraph, f.layout());
    f = Fixture.init();
    f.segments[1].loop_end = 1279;
    try t.expectError(error.InvalidMusicGraph, f.layout());
    f.segments[1].loop_end = 1280;
    _ = try f.layout();
}

test "new crossing rejects rate ramps and tempo or grouped-meter changes" {
    var f = Fixture.init();
    f.spans[0].curve = .linear_seconds;
    try t.expectError(error.InvalidMusicGraph, f.layout());
    f = Fixture.init();
    f.spans[1].start_milli_bpm -= 1;
    f.spans[1].end_milli_bpm -= 1;
    try t.expectError(error.InvalidMusicGraph, f.layout());
    f = Fixture.init();
    f.meters[1].denominator = 8;
    try t.expectError(error.InvalidMusicGraph, f.layout());
    f = Fixture.init();
    var tables = f.tables();
    const meters = [_]s.TempoMeter{ f.meters[0], .{ .tick = 800, .numerator = 2, .groups = .{ .first = 1, .count = 1 } }, f.meters[1] };
    f.tempos[0].meters.count = 2;
    f.tempos[1].meters.first = 2;
    tables.tempo_meters = &meters;
    tables.beat_groups = &.{ 1, 2 };
    try t.expectError(error.InvalidMusicGraph, v.boundedDirectTailLayout(tables, f.paths[0], .{}));
}

test "two-span physical chunk union deduplicates reuse and preserves gap and quota checks" {
    var f = Fixture.init();
    try t.expectEqual(@as(usize, 12), try v.requiredChunkCount(f.tables(), f.paths[0], .{}));
    try t.expectError(error.ResourceLimitExceeded, v.requiredChunkCount(f.tables(), f.paths[0], .{ .max_required_chunks = 11 }));
    f.chunks[1].first_frame = 4000;
    try t.expectError(error.InvalidMusicGraph, v.requiredChunkCount(f.tables(), f.paths[0], .{}));
    f = Fixture.init();
    for (&f.sounds, 0..) |*sound, index| {
        sound.chunks.count = 1;
        f.chunks[index * 2].frame_count = 4800;
    }
    // Both source halves need the same physical chunk, once per sound. There
    // are four original source streams and four target streams, never aliases.
    try t.expectEqual(@as(usize, 8), try v.requiredChunkCount(f.tables(), f.paths[0], .{ .max_required_chunks = 8 }));
}

test "transition producer accepts pre-normalized explicit paths then checks canonical ownership" {
    var f = Fixture.init();
    f.rules[0].paths = .{};
    var ast: compiler.SourceAST = .{ .arena = .init(t.allocator), .metadata = .{}, .tables = f.tables(), .authors = &.{}, .sound_sources = &.{} };
    defer ast.deinit();
    var owned = compiler.OwnedIR.init(t.allocator);
    defer owned.deinit();
    owned.ir.tables = f.tables();
    owned.ir.tables.transitions = &.{};
    owned.ir.tables.transition_paths = &.{};
    try transitions.runPass(&owned, &ast);
    try t.expectEqual(@as(u32, 1), owned.ir.tables.transitions[0].paths.count);
    try transitions.validateCompiledSource(t.allocator, &ast, &owned.ir);
    const rules = @constCast(owned.ir.tables.transitions);
    rules[0].paths.first = 1;
    try t.expectError(error.InvalidReference, v.validate(t.allocator, owned.ir.tables, .{}, true));
}

test "authored empty fill must use unrelated reverse cues to preserve exclusive crossing ownership" {
    var f = Fixture.init();
    f.rules[0].paths = .{};
    var tables = f.tables();
    const cues = [_]s.Cue{
        f.cues[0], f.cues[1],
        .{ .key = .{ .id = 22 }, .segment = 1, .kind = .exit, .tick = 960, .frame = 4800 },
        .{ .key = .{ .id = 23 }, .segment = 0, .kind = .entry },
    };
    const rules = [_]s.Transition{
        f.rules[0],
        .{ .key = .{ .id = 31 }, .from = 1, .to = 0, .source_exit = 2, .target_entry = 3 },
    };
    const paths = [_]s.TransitionPath{
        f.paths[0],
        .{ .key = .{ .id = 41 }, .transition = 1, .source_exit = 2, .target_entry = 3 },
    };
    tables.cues = &cues;
    tables.transitions = &rules;
    tables.transition_paths = &paths;
    // This is the actual public fixture's schema-filler shape, not a route
    // invented by canonicalization. The crossing cue still has a second use.
    var fills = [_]s.Fill{.{ .key = .{ .id = 100 }, .source_exit = 0, .target_entry = 1, .steps = .{} }};
    tables.fills = &fills;
    try t.expect(s.mustBeNonempty(.fills));
    try t.expectEqual(s.bit(.transitions), s.requiredCapability(.fills));
    var ast: compiler.SourceAST = .{ .arena = .init(t.allocator), .metadata = .{}, .tables = tables, .authors = &.{}, .sound_sources = &.{} };
    defer ast.deinit();
    var owned = compiler.OwnedIR.init(t.allocator);
    defer owned.deinit();
    owned.ir.tables = tables;
    owned.ir.tables.transitions = &.{};
    owned.ir.tables.transition_paths = &.{};
    try t.expectError(error.InvalidMusicGraph, transitions.runPass(&owned, &ast));
    // Keep the schema-required row, but explicitly author its unrelated
    // reverse-cue relationship. No production exclusivity check is relaxed.
    fills[0].source_exit = 2;
    fills[0].target_entry = 3;
    try transitions.runPass(&owned, &ast);
    try transitions.validateCompiledSource(t.allocator, &ast, &owned.ir);
    try t.expectEqual(@as(usize, 1), owned.ir.tables.fills.len);
    try t.expectEqual(@as(u32, 0), owned.ir.tables.fills[0].steps.count);
}

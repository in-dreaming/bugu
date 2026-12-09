const std = @import("std");
const tempo = @import("sme-tempo");
const clock = @import("sme-clock");
const bank = @import("sme-bank");
const fixture = @import("sme-tempo-fixture");
const s = bank.schema;
const a = std.testing.allocator;
fn region(start: u64, end: u64, b0: u32, b1: u32) s.TempoSpan {
    return .{ .start_tick = start, .end_tick = end, .start_milli_bpm = b0, .end_milli_bpm = b1, .curve = if (b0 == b1) .constant else .linear_seconds };
}
fn constant(ppq: u16, bpm: u32, ticks: u64) !tempo.Compiled {
    return tempo.compile(a, .{ .header = .{ .ppq = ppq }, .regions = &.{region(0, ticks, bpm, bpm)} }, .{});
}

test "tempo independent 110-digit oracle covers ramps rational ties offsets and anchor redistribution" {
    const cases = [_]tempo.Source{
        .{ .regions = &.{region(0, 3840, 60000, 120000)} },
        .{ .regions = &.{region(0, 3840, 120000, 60000)} },
        .{ .regions = &.{region(0, 96000, 123456, 123456)} },
        .{ .header = .{ .ppq = 24 }, .regions = &.{region(0, 96, 640000, 640000)} },
        .{ .regions = &.{ region(0, 1920, 123456, 123456), region(1920, 5760, 60000, 120000), region(5760, 9600, 120000, 60000) } },
        .{ .header = .{ .ppq = 24 }, .regions = &.{region(0, 3, 640000, 640000)}, .anchors = &.{ .{ .tick = 0, .frame = 0 }, .{ .tick = 3, .frame = 562 } } },
        .{ .header = .{ .ppq = 24 }, .regions = &.{region(0, 3, 640000, 640000)}, .anchors = &.{ .{ .tick = 0, .frame = 0 }, .{ .tick = 3, .frame = 563 } } },
        .{ .regions = &.{region(0, 3840, 60000, 120000)}, .anchors = &.{ .{ .tick = 0, .frame = 0 }, .{ .tick = 960, .frame = 41329 }, .{ .tick = 3840, .frame = 128000 } } },
        .{ .regions = &.{region(0, 20, 640000, 960000)} },
        .{ .regions = &.{region(0, 60, 640000, 960000)} },
    };
    for (cases, 0..) |source, index| {
        var compiled = try tempo.compile(a, source, .{});
        defer compiled.deinit();
        const map = try compiled.map();
        for (fixture.rows) |row| if (row.case_index == index) try std.testing.expectEqual(row.frame, try map.frameAtTick(row.tick));
    }
    try std.testing.expect(std.mem.indexOf(u8, fixture.json, "precision_decimal_digits\": 110") != null);
}
test "tempo default minimum maximum PPQ and 60 120 123456 quarter BPM are explicit" {
    for ([_]u16{ 24, 960, 9600 }) |ppq| for ([_]u32{ 60000, 120000, 123456 }) |bpm| {
        var compiled = try constant(ppq, bpm, @as(u64, ppq) * 4);
        defer compiled.deinit();
        const expected = try clock.roundRational(@as(u512, 48_000) * 60_000 * 4, bpm);
        try std.testing.expectEqual(expected, compiled.report.total_frames);
        try std.testing.expectEqual(ppq, compiled.report.ppq);
        try std.testing.expectEqual(s.TempoBeatUnit.quarter_note, compiled.report.beat_unit);
        try std.testing.expectEqual(s.TempoRampDomain.seconds, compiled.report.ramp_domain);
        try std.testing.expectEqual(s.TempoRounding.nearest_ties_even, compiled.report.rounding);
        try std.testing.expectEqual(@as(u32, 0), compiled.report.materialized_ticks);
    };
}
test "tempo seconds-linear 60 to 120 four-quarter ramp is 128000 with nonlinear interior" {
    var compiled = try tempo.compile(a, .{ .regions = &.{region(0, 3840, 60000, 120000)} }, .{});
    defer compiled.deinit();
    const map = try compiled.map();
    try std.testing.expectEqual(@as(u64, 128000), try map.frameAtTick(3840));
    try std.testing.expectEqual(@as(u64, 41328), try map.frameAtTick(960));
    try std.testing.expect(try map.frameAtTick(480) != (try map.frameAtTick(960)) / 2);
    try std.testing.expectEqual(@as(u32, 3841), compiled.report.materialized_ticks);
}
test "tempo ties-even from origin catches rounding-every-tick mutation" {
    var compiled = try constant(24, 640000, 96);
    defer compiled.deinit();
    const map = try compiled.map();
    try std.testing.expectEqual(@as(u64, 188), try map.frameAtTick(1));
    try std.testing.expectEqual(@as(u64, 375), try map.frameAtTick(2));
    try std.testing.expectEqual(@as(u64, 562), try map.frameAtTick(3));
    try std.testing.expectEqual(@as(u64, 750), try map.frameAtTick(4));
    try std.testing.expectEqual(@as(u64, 18000), try map.frameAtTick(96));
    try std.testing.expect(try map.frameAtTick(96) != 96 * (try map.frameAtTick(1)));
}
test "tempo compound canonical and explicit eighth pulses remain distinct" {
    for ([_]u8{ 6, 9, 12 }) |numerator| {
        var compiled = try tempo.compile(a, .{ .regions = &.{region(0, @as(u64, numerator) * 480, 120000, 120000)}, .meters = &.{.{ .numerator = numerator, .denominator = 8 }} }, .{});
        defer compiled.deinit();
        const map = try compiled.map();
        try std.testing.expectEqual(@as(u64, numerator) * 12000, compiled.report.total_frames);
        try std.testing.expectEqual(@as(u64, 36000), (try map.strictNext(.beat, 0, .{ .earliest_submit_frame = 0 })).frame);
        try std.testing.expectEqual(@as(u32, numerator / 3), compiled.report.resolved_groups);
        for (compiled.tables.beat_groups) |group| try std.testing.expectEqual(@as(u8, 3), group);
    }
    var explicit = try tempo.compile(a, .{ .regions = &.{region(0, 2880, 120000, 120000)}, .meters = &.{.{ .numerator = 6, .denominator = 8, .beat_groups = &.{ 1, 1, 1, 1, 1, 1 } }} }, .{});
    defer explicit.deinit();
    try std.testing.expectEqual(@as(u64, 12000), (try (try explicit.map()).strictNext(.beat, 0, .{ .earliest_submit_frame = 0 })).frame);
}
test "tempo 3/4 to explicit 7/8 change in a ramp preserves original tempo origin" {
    const meters = [_]tempo.MeterChange{ .{ .numerator = 3 }, .{ .tick = 2880, .numerator = 7, .denominator = 8, .beat_groups = &.{ 2, 2, 3 } } };
    var compiled = try tempo.compile(a, .{ .regions = &.{region(0, 6240, 60000, 120000)}, .meters = &meters }, .{});
    defer compiled.deinit();
    var ordinary = try tempo.compile(a, .{ .regions = &.{region(0, 6240, 60000, 120000)} }, .{});
    defer ordinary.deinit();
    const map = try compiled.map();
    for ([_]u64{ 2879, 2880, 2881, 3840, 6240 }) |tick| try std.testing.expectEqual(try (try ordinary.map()).frameAtTick(tick), try map.frameAtTick(tick));
    try std.testing.expectEqual(@as(u64, 2880), compiled.tables.bars[1].tick);
    try std.testing.expectEqual(@as(u64, 6240), compiled.tables.bars[2].tick);
    const position = try map.positionAtFrame(try map.frameAtTick(3840));
    try std.testing.expectEqual(@as(u8, 1), position.beat);
    try std.testing.expectEqual(@as(i64, 1), position.bar);
}
test "tempo pickup has explicit negative first bar and legal first full bar" {
    var compiled = try tempo.compile(a, .{ .header = .{ .pickup_ticks = 960 }, .regions = &.{region(0, 4800, 120000, 120000)} }, .{});
    defer compiled.deinit();
    const map = try compiled.map();
    try std.testing.expectEqual(@as(i64, -1), (try map.positionAtFrame(0)).bar);
    try std.testing.expectEqual(@as(u8, 3), (try map.positionAtFrame(0)).beat);
    try std.testing.expectEqual(@as(u64, 24000), try map.frameAtBar(0));
    try std.testing.expectEqual(@as(i64, 0), (try map.positionAtFrame(24000)).bar);
    try std.testing.expectEqual(@as(u8, 0), (try map.positionAtFrame(24000)).beat);
    try std.testing.expectEqual(@as(u64, 960), compiled.tables.bars[1].tick);
}
test "tempo partial pulse pickup and denominator 32 use denominator note units" {
    var compiled = try tempo.compile(a, .{ .header = .{ .ppq = 24, .pickup_ticks = 5 }, .regions = &.{region(0, 14, 120000, 120000)}, .meters = &.{.{ .numerator = 3, .denominator = 32 }} }, .{});
    defer compiled.deinit();
    try std.testing.expectEqual(@as(u64, 2), compiled.tables.beats[1].tick);
    try std.testing.expectEqual(@as(u64, 5), compiled.tables.bars[1].tick);
    try std.testing.expectEqual(@as(u64, 14000), compiled.report.total_frames);
}
test "tempo exact zero 0.999 and 1 sample anchor residual gates" {
    // 5/8 + 7*(96/125) = 6.001 frames; authoritative 7 differs by +0.999.
    const source: tempo.Source = .{ .header = .{ .ppq = 9600 }, .regions = &.{ region(0, 1, 480000, 480000), region(1, 8, 390625, 390625) }, .anchors = &.{ .{ .tick = 0, .frame = 0 }, .{ .tick = 8, .frame = 7 } } };
    var good = try tempo.compile(a, source, .{});
    defer good.deinit();
    try std.testing.expectEqual(@as(u64, 7), try (try good.map()).frameAtTick(8));
    var exact = try tempo.compile(a, .{ .regions = &.{region(0, 3840, 120000, 120000)}, .anchors = &.{ .{ .tick = 0, .frame = 0 }, .{ .tick = 3840, .frame = 96000 } } }, .{});
    defer exact.deinit();
    try std.testing.expectEqual(@as(u32, 0), exact.report.materialized_ticks);
    try std.testing.expectError(error.AnchorMismatch, tempo.compile(a, .{ .regions = &.{region(0, 3840, 120000, 120000)}, .anchors = &.{.{ .tick = 3840, .frame = 96001 }} }, .{}));
    try std.testing.expectError(error.AnchorMismatch, tempo.compile(a, .{ .regions = &.{region(0, 3840, 120000, 120000)}, .anchors = &.{.{ .tick = 3840, .frame = 95999 }} }, .{}));
}
test "tempo cross-ramp inverse returns maximal rounded tick before on after boundaries" {
    var compiled = try tempo.compile(a, .{ .regions = &.{ region(0, 3840, 60000, 120000), region(3840, 7680, 120000, 60000) } }, .{});
    defer compiled.deinit();
    const map = try compiled.map();
    for ([_]u64{ 1, 17, 959, 960, 3839, 3840, 3841, 7679 }) |tick| {
        const frame = try map.frameAtTick(tick);
        try std.testing.expectEqual(tick - 1, try map.tickAtFrame(frame - 1));
        try std.testing.expectEqual(tick, try map.tickAtFrame(frame));
        try std.testing.expectEqual(tick, try map.tickAtFrame(frame + 1));
    }
    try std.testing.expectError(error.OutOfRange, map.frameAtTick(7681));
    try std.testing.expectError(error.OutOfRange, map.tickAtFrame(map.tempo.total_frames + 1));
}
test "tempo inverse handles multiple ticks rounded onto the same frame" {
    var compiled = try constant(9600, 1000000, 38400);
    defer compiled.deinit();
    const map = try compiled.map();
    try std.testing.expectEqual(@as(u64, 1), try map.tickAtFrame(0));
    for (0..100) |frame| {
        const tick = try map.tickAtFrame(frame);
        try std.testing.expect(try map.frameAtTick(tick) <= frame);
        try std.testing.expect(try map.frameAtTick(tick + 1) > frame);
    }
}
test "tempo strict-next pulse bar and cue respect actual submission frontier" {
    var compiled = try tempo.compile(a, .{ .regions = &.{region(0, 11520, 120000, 120000)}, .cues = &.{ .{ .key = .{ .id = 42 }, .tick = 960 }, .{ .key = .{ .id = 43 }, .tick = 7680 } } }, .{});
    defer compiled.deinit();
    const map = try compiled.map();
    try std.testing.expectEqual(@as(u64, 24000), (try map.strictNext(.beat, 23999, .{ .earliest_submit_frame = 0 })).frame);
    try std.testing.expectEqual(@as(u64, 48000), (try map.strictNext(.beat, 24000, .{ .earliest_submit_frame = 0 })).frame);
    try std.testing.expectEqual(@as(u64, 72000), (try map.strictNext(.beat, 24001, .{ .earliest_submit_frame = 48001 })).frame);
    try std.testing.expectEqual(@as(u64, 192000), (try map.strictNext(.bar, 96000, .{ .earliest_submit_frame = 0 })).frame);
    try std.testing.expectEqual(@as(u64, 192000), (try map.strictNext(.cue, 24000, .{ .earliest_submit_frame = 0 })).frame);
    try std.testing.expectEqual(@as(u64, 24000), try map.frameAtCue(0));
}
test "tempo integer transport pause resume seek and explicit device discontinuities" {
    var compiled = try constant(960, 120000, 38400);
    defer compiled.deinit();
    var transport = clock.Clock.init(try compiled.map(), 100);
    try std.testing.expectEqual(@as(u64, 960), (try transport.position(24100)).tick);
    try transport.pause(24100);
    try std.testing.expectEqual(@as(u64, 960), (try transport.position(99999)).tick);
    try std.testing.expectError(error.ClockPaused, transport.strictNext(.beat, 25000, .{ .earliest_submit_frame = 25000 }));
    try transport.resumeAt(50000);
    try std.testing.expectEqual(@as(u64, 74000), (try transport.strictNext(.beat, 50000, .{ .earliest_submit_frame = 50000 })).frame);
    try transport.deviceDiscontinuity(74000, 100000, 2, .preserve_position);
    try std.testing.expectEqual(@as(u64, 1920), (try transport.position(100000)).tick);
    try transport.deviceDiscontinuity(100000, 124000, 3, .advance_render_gap);
    try std.testing.expectEqual(@as(u64, 2880), (try transport.position(124000)).tick);
    try std.testing.expectError(error.DeviceDiscontinuity, transport.position(123999));
    try std.testing.expectError(error.DeviceDiscontinuity, transport.deviceDiscontinuity(124000, 125000, 3, .preserve_position));
    try transport.seek(0, 125000);
    try std.testing.expectEqual(@as(u64, 0), (try transport.position(125000)).tick);
    try std.testing.expectEqual(@as(u64, 6), transport.transport_epoch);
}
test "tempo full 24 hours stays one rational span with no tick allocation or accumulated drift" {
    var compiled = try constant(960, 1000, 1440 * 960);
    defer compiled.deinit();
    const map = try compiled.map();
    try std.testing.expectEqual(@as(u64, 4_147_200_000), compiled.report.total_frames);
    try std.testing.expectEqual(@as(u32, 0), compiled.report.materialized_ticks);
    try std.testing.expectEqual(@as(u32, 1), compiled.report.rational_spans);
    try std.testing.expectEqual(@as(u64, 4_147_200_000), try map.frameAtTick(1440 * 960));
    const ticks = @as(u64, 4_147_200_000) * 960 * 123456 / 2_880_000_000;
    var awkward = try constant(960, 123456, ticks);
    defer awkward.deinit();
    try std.testing.expectEqual(try clock.roundRational(@as(u512, ticks) * 2_880_000_000, 960 * 123456), awkward.report.total_frames);
    try std.testing.expectEqual(@as(u32, 0), awkward.report.materialized_ticks);
}
test "tempo million loop epochs have exactly zero skew and strict-next wraps once" {
    var compiled = try tempo.compile(a, .{ .header = .{ .loop_present = 1, .loop_end_tick = 3840 }, .regions = &.{region(0, 3840, 123456, 123456)} }, .{});
    defer compiled.deinit();
    const transport = clock.Clock.init(try compiled.map(), 123);
    const length = compiled.report.loop_frames;
    for (0..1_000_001) |epoch| try std.testing.expectEqual(123 + epoch * length, try transport.renderFrameForTick(0, epoch));
    const last = 123 + 1_000_000 * length;
    const p = try transport.position(last);
    try std.testing.expectEqual(@as(u64, 1_000_000), p.loop_epoch);
    try std.testing.expectEqual(@as(u64, 0), p.tick);
    const next = try transport.strictNext(.bar, last, .{ .earliest_submit_frame = last });
    try std.testing.expectEqual(last + length, next.frame);
    try std.testing.expectEqual(@as(u64, 1_000_001), next.loop_epoch);
}
test "tempo preflight aggregate profile and byte limits reject before dense allocation" {
    const source: tempo.Source = .{ .header = .{ .ppq = 24 }, .regions = &.{region(0, 96, 60000, 120000)} };
    var exact = try tempo.compile(a, source, .{ .max_grid_entries = 104 });
    defer exact.deinit();
    try std.testing.expectEqual(@as(u32, 97), exact.report.materialized_ticks);
    try std.testing.expectError(error.InvalidTempo, tempo.compile(a, source, .{ .max_grid_entries = 103 }));
    try std.testing.expectError(error.InvalidTempo, tempo.compile(a, source, .{ .max_peak_bytes = 1 }));
    try std.testing.expectError(error.InvalidTempo, tempo.compile(a, .{ .regions = &.{region(0, 2_000_000, 60000, 120000)} }, .{}));
    try std.testing.expectError(error.InvalidTempo, tempo.compile(a, source, .{ .max_regions = 65537 }));
    try std.testing.expectError(error.InvalidTempo, tempo.compile(a, source, .{ .max_grid_entries = 16777217 }));
}
test "tempo malformed tempo meter grouping anchor loop and overflow fail closed" {
    for ([_]u16{ 0, 23, 25, 9601 }) |ppq| try std.testing.expectError(error.InvalidTempo, constant(ppq, 120000, 3840));
    for ([_]u32{ 0, 999, 1000001 }) |bpm| try std.testing.expectError(error.InvalidTempo, constant(960, bpm, 3840));
    try std.testing.expectError(error.InvalidTempo, constant(960, 1000, std.math.maxInt(u64)));
    try std.testing.expectError(error.InvalidMeter, tempo.compile(a, .{ .regions = &.{region(0, 3840, 120000, 120000)}, .meters = &.{.{ .denominator = 3 }} }, .{}));
    try std.testing.expectError(error.AmbiguousBeatGrouping, tempo.compile(a, .{ .regions = &.{region(0, 3840, 120000, 120000)}, .meters = &.{.{ .numerator = 7, .denominator = 8 }} }, .{}));
    try std.testing.expectError(error.InvalidMeter, tempo.compile(a, .{ .regions = &.{region(0, 3840, 120000, 120000)}, .meters = &.{ .{}, .{ .tick = 960, .numerator = 3 } } }, .{}));
    try std.testing.expectError(error.InvalidMeter, tempo.compile(a, .{ .header = .{ .pickup_ticks = 3840 }, .regions = &.{region(0, 3840, 120000, 120000)} }, .{}));
    try std.testing.expectError(error.AnchorMismatch, tempo.compile(a, .{ .regions = &.{region(0, 3840, 120000, 120000)}, .anchors = &.{ .{ .tick = 960, .frame = 24000 }, .{ .tick = 959, .frame = 23975 } } }, .{}));
    try std.testing.expectError(error.NonClosingLoop, tempo.compile(a, .{ .header = .{ .loop_present = 1, .loop_end_tick = 960 }, .regions = &.{region(0, 3840, 120000, 120000)} }, .{}));
}
test "tempo repeated compiler builds are byte-identical with fixed wide query encoding" {
    const source: tempo.Source = .{ .regions = &.{region(0, 3840, 60000, 120000)} };
    var first = try tempo.compile(a, source, .{});
    defer first.deinit();
    var second = try tempo.compile(a, source, .{});
    defer second.deinit();
    try std.testing.expectEqualSlices(u64, first.tables.tempo_tick_frames, second.tables.tempo_tick_frames);
    try std.testing.expectEqualDeep(first.tables.beats, second.tables.beats);
    try std.testing.expectEqual(@as(usize, 121), bank.wireSize(s.TempoQuery));
    var bytes: [121]u8 = undefined;
    const q: s.TempoQuery = .{ .origin_numerator = std.math.maxInt(u256), .step_numerator = @as(u256, 1) << 255, .denominator = std.math.maxInt(u256) };
    bank.encode(s.TempoQuery, q, &bytes);
    try std.testing.expectEqualDeep(q, try bank.decode(s.TempoQuery, &bytes));
}

test "tempo negative 0.999 anchor residual and adjacent incompatible anchors" {
    // 7*(5/8) + 118*(96/125) = 94.999; anchor94 has -0.999 residual.
    var negative = try tempo.compile(a, .{ .header = .{ .ppq = 9600 }, .regions = &.{ region(0, 7, 480000, 480000), region(7, 125, 390625, 390625) }, .anchors = &.{ .{ .tick = 0, .frame = 0 }, .{ .tick = 125, .frame = 94 } } }, .{});
    defer negative.deinit();
    try std.testing.expectEqual(@as(u64, 94), try (try negative.map()).frameAtTick(125));
    try std.testing.expectError(error.AnchorMismatch, tempo.compile(a, .{ .header = .{ .ppq = 9600 }, .regions = &.{region(0, 9600, 1000000, 1000000)}, .anchors = &.{ .{ .tick = 1, .frame = 1 }, .{ .tick = 2, .frame = 1 } } }, .{}));
}
test "tempo realistic three minute ramp materializes by explicit tick budget" {
    // 270 quarters at average90 BPM is180 seconds. Minimum supportedPPQ
    // gives6481 tick entries, with no coarse-grid interpolation compromise.
    var compiled = try tempo.compile(a, .{ .header = .{ .ppq = 24 }, .regions = &.{region(0, 6480, 60000, 120000)} }, .{});
    defer compiled.deinit();
    try std.testing.expectEqual(@as(u64, 8_640_000), compiled.report.total_frames);
    try std.testing.expectEqual(@as(u32, 6481), compiled.report.materialized_ticks);
    try std.testing.expect(compiled.report.estimated_peak_bytes < 1024 * 1024);
}
test "tempo full24h affine anchor correction stays rational and exact" {
    const ticks = @as(u64, 4_147_200_000) * 960 * 123456 / 2_880_000_000;
    const end = try clock.roundRational(@as(u512, ticks) * 2_880_000_000, 960 * 123456);
    var compiled = try tempo.compile(a, .{ .regions = &.{region(0, ticks, 123456, 123456)}, .anchors = &.{ .{ .tick = 0, .frame = 0 }, .{ .tick = ticks, .frame = end } } }, .{});
    defer compiled.deinit();
    try std.testing.expectEqual(@as(u32, 0), compiled.report.materialized_ticks);
    try std.testing.expectEqual(@as(u32, 1), compiled.report.rational_spans);
    try std.testing.expectEqual(end, try (try compiled.map()).frameAtTick(ticks));
    try std.testing.expectEqual(try clock.roundRational(@as(u512, end) * (ticks / 2), ticks), try (try compiled.map()).frameAtTick(ticks / 2));
}
test "tempo narrow table validator rejects malformed ranges queries grids meters and loops" {
    var compiled = try constant(960, 120000, 7680);
    defer compiled.deinit();
    const original = compiled.tables.tempos[0];
    const queries = @constCast(compiled.tables.tempo_queries);
    const saved_query = queries[0];
    queries[0].denominator = 0;
    try std.testing.expectError(error.InvalidTempo, compiled.map());
    queries[0] = saved_query;
    queries[0].end_tick += 1;
    try std.testing.expectError(error.InvalidTempo, compiled.map());
    queries[0] = saved_query;
    queries[0].origin_numerator = std.math.maxInt(u256);
    try std.testing.expectError(error.InvalidTempo, compiled.map());
    queries[0] = saved_query;
    const beats = @constCast(compiled.tables.beats);
    const saved_beat = beats[1];
    beats[1].frame += 1;
    try std.testing.expectError(error.InvalidTempo, compiled.map());
    beats[1] = saved_beat;
    beats[1].span = std.math.maxInt(u32);
    try std.testing.expectError(error.InvalidTempo, compiled.map());
    beats[1] = saved_beat;
    const headers = @constCast(compiled.tables.tempos);
    headers[0].queries.first = std.math.maxInt(u32);
    try std.testing.expectError(error.InvalidTempo, compiled.map());
    headers[0] = original;
    headers[0].loop_start_tick = 1;
    try std.testing.expectError(error.InvalidTempo, compiled.map());
    headers[0] = original;
    const meters = @constCast(compiled.tables.tempo_meters);
    meters[0].groups.count = 0;
    try std.testing.expectError(error.InvalidTempo, compiled.map());
    meters[0].groups.count = 4;
    _ = try compiled.map();
}
const source_compiler = @import("sme-compiler");
const source_root =
    \\schema="bugu.music.source/v1"
    \\generation=1
    \\initial_state="idle"
    \\profile="base"
    \\required_capabilities=["core","tempo"]
    \\[[states]]
    \\id="idle"
    \\[[platforms]]
    \\id="base"
    \\
;
const simple_source = source_root ++
    \\[[tempos]]
    \\id="main"
    \\ppq=24
    \\beat_unit="quarter_note"
    \\ramp_domain="seconds"
    \\rounding="nearest_ties_even"
    \\spans={first=0,count=1}
    \\[[tempo_spans]]
    \\id="ramp"
    \\start_tick=0
    \\end_tick=96
    \\start_milli_bpm=60000
    \\end_milli_bpm=120000
    \\curve="linear_seconds"
    \\
;
test "tempo real registered source pass generates tables and source-bound validator rejects mutation" {
    var ast = try source_compiler.parse(a, simple_source);
    defer ast.deinit();
    var owned = try source_compiler.OwnedIR.clone(a, .{ .metadata = ast.metadata, .tables = ast.tables });
    defer owned.deinit();
    var registry: source_compiler.Registry = .{};
    try tempo.install(&registry);
    try std.testing.expectError(error.DuplicatePass, tempo.install(&registry));
    const callback = registry.passes[@intFromEnum(source_compiler.Pass.tempo)].?;
    try callback(&owned, &ast);
    try std.testing.expectEqual(@as(u64, 128000), owned.ir.tables.tempos[0].total_frames);
    try std.testing.expectEqual(@as(usize, 97), owned.ir.tables.tempo_tick_frames.len);
    try tempo.validateCompiledSource(a, &ast, &owned.ir);
    @constCast(owned.ir.tables.tempo_tick_frames)[1] += 1;
    try std.testing.expectError(error.InvalidTempo, tempo.validateCompiledSource(a, &ast, &owned.ir));
    // No media provider or fake success callback is installed in this focused
    // slice: the whole source-to-bank pipeline must still fail its missing gate.
    try std.testing.expectError(error.MissingRequiredPass, registry.compileAST(a, &ast));
}
test "tempo source explicit u256 maximum roundtrip and one-above overflow reject" {
    const maximum = "115792089237316195423570985008687907853269984665640564039457584007913129639935";
    const too_large = "115792089237316195423570985008687907853269984665640564039457584007913129639936";
    const prefix = source_root ++ "[[tempo_queries]]\nid=\"wide\"\norigin_numerator=";
    const good = try std.mem.concat(a, u8, &.{ prefix, maximum, "\nstep_numerator=1\ndenominator=1\n" });
    defer a.free(good);
    var parsed = try source_compiler.parse(a, good);
    defer parsed.deinit();
    try std.testing.expectEqual(std.math.maxInt(u256), parsed.tables.tempo_queries[0].origin_numerator);
    const bad = try std.mem.concat(a, u8, &.{ prefix, too_large, "\n" });
    defer a.free(bad);
    try std.testing.expectError(error.FieldOutOfRange, source_compiler.parse(a, bad));
}

const AllocationMeter = struct {
    backing: std.mem.Allocator,
    live: usize = 0,
    peak: usize = 0,
    calls: usize = 0,
    fn allocator(self: *AllocationMeter) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }
    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret: usize) ?[*]u8 {
        const self: *AllocationMeter = @ptrCast(@alignCast(ctx));
        const ptr = self.backing.rawAlloc(len, alignment, ret) orelse return null;
        self.live += len;
        self.peak = @max(self.peak, self.live);
        self.calls += 1;
        return ptr;
    }
    fn resize(ctx: *anyopaque, bytes: []u8, alignment: std.mem.Alignment, len: usize, ret: usize) bool {
        const self: *AllocationMeter = @ptrCast(@alignCast(ctx));
        if (!self.backing.rawResize(bytes, alignment, len, ret)) return false;
        self.live = self.live - bytes.len + len;
        self.peak = @max(self.peak, self.live);
        self.calls += 1;
        return true;
    }
    fn remap(ctx: *anyopaque, bytes: []u8, alignment: std.mem.Alignment, len: usize, ret: usize) ?[*]u8 {
        const self: *AllocationMeter = @ptrCast(@alignCast(ctx));
        const ptr = self.backing.rawRemap(bytes, alignment, len, ret) orelse return null;
        self.live = self.live - bytes.len + len;
        self.peak = @max(self.peak, self.live);
        self.calls += 1;
        return ptr;
    }
    fn free(ctx: *anyopaque, bytes: []u8, alignment: std.mem.Alignment, ret: usize) void {
        const self: *AllocationMeter = @ptrCast(@alignCast(ctx));
        self.live -= bytes.len;
        self.backing.rawFree(bytes, alignment, ret);
    }
};
test "tempo measured compiler peak bounds and allocation-free queries are real" {
    var meter: AllocationMeter = .{ .backing = a };
    const ticks = @as(u64, 4_147_200_000) * 960 * 123456 / 2_880_000_000;
    var compiled = try tempo.compile(meter.allocator(), .{ .regions = &.{region(0, ticks, 123456, 123456)} }, .{});
    const peak = meter.peak;
    try std.testing.expect(peak <= compiled.report.estimated_peak_bytes);
    const calls = meter.calls;
    const map = try compiled.map();
    for (0..1000) |index| {
        const frame = try map.frameAtTick(index * 960);
        _ = try map.tickAtFrame(frame);
        _ = try map.positionAtFrame(frame);
        _ = try map.strictNext(.beat, frame, .{ .earliest_submit_frame = frame + 100 });
    }
    try std.testing.expectEqual(calls, meter.calls);
    std.debug.print("tempo capacity: grid_size={d} query_size={d} query_wire={d} long_constant_peak={d} estimated_peak={d} grids={d} tick_entries={d}\n", .{ @sizeOf(s.Grid), @sizeOf(s.TempoQuery), bank.wireSize(s.TempoQuery), peak, compiled.report.estimated_peak_bytes, compiled.report.beat_entries + compiled.report.bar_entries, compiled.report.materialized_ticks });
    compiled.deinit();
    try std.testing.expectEqual(@as(usize, 0), meter.live);
    meter = .{ .backing = a };
    try std.testing.expectError(error.InvalidTempo, tempo.compile(meter.allocator(), .{ .regions = &.{region(0, 2_000_000, 60000, 120000)} }, .{}));
    try std.testing.expect(meter.peak < 65_536); // rejected before allocating the forbidden tick table
    try std.testing.expectEqual(@as(usize, 0), meter.live);
}

test "tempo production scheduler frontier skips already uncommittable pulse and executes exact next" {
    const audio = @import("bugu_audio");
    const runtime = audio.runtime;
    const control = try runtime.ControlRuntime.create(a);
    defer a.destroy(control);
    var renderer = runtime.RuntimeRenderer.init(control, 48_000);
    var compiled = try constant(960, 120000, 3840);
    defer compiled.deinit();
    const map = try compiled.map();
    const before = try a.alloc(f32, 23900 * 2);
    defer a.free(before);
    renderer.render(before, 23900, 2);
    const actual_frontier = try control.earliestPlanFrame();
    try std.testing.expectEqual(@as(u64, 23900), renderer.renderFrame());
    try std.testing.expect(actual_frontier > 24000);
    const next = try map.strictNext(.beat, 23899, .{ .earliest_submit_frame = actual_frontier });
    try std.testing.expectEqual(@as(u64, 48000), next.frame);
    const command: runtime.ScheduledCommand = .{
        .identity = .{ .command_id = 1, .token = .{ .context = @enumFromInt(1), .transport_epoch = @enumFromInt(1), .plan_id = @enumFromInt(1), .plan_epoch = @enumFromInt(1), .phase_id = @enumFromInt(1), .asset_generation = @enumFromInt(1) }, .phase_order = 0, .execute_frame = next.frame, .group_id = 1 },
        .payload = .{ .bus = .{ .bus = .music, .gain = 0.5, .ramp_frames = 1 } },
    };
    const block = try control.prepareSchedule(next.frame, next.frame + 1, &.{command});
    try control.submitSchedule(block);
    _ = try control.controlTick(runtime.max_control_drain);
    const after = try a.alloc(f32, 24200 * 2);
    defer a.free(after);
    renderer.render(after, 24200, 2);
    const result = (try control.scheduleResult(block)).?;
    try std.testing.expectEqual(next.frame, result.receipts[0].executed_frame);
    try result.receipts[0].validate();
    try control.releaseSchedule(block);
    _ = try control.controlTick(runtime.max_control_drain);
    try control.submitShutdown();
    _ = try control.controlTick(runtime.max_control_drain);
    var tail: [512]f32 = undefined;
    renderer.render(&tail, 256, 2);
    _ = try control.controlTick(runtime.max_control_drain);
    try control.destroy();
}

test "tempo loop and transport overflow reject atomically without wrapping" {
    var compiled = try tempo.compile(a, .{ .header = .{ .loop_present = 1, .loop_end_tick = 3840 }, .regions = &.{region(0, 3840, 120000, 120000)} }, .{});
    defer compiled.deinit();
    var transport = clock.Clock.init(try compiled.map(), 0);
    try std.testing.expectError(error.OutOfRange, transport.renderFrameForTick(0, std.math.maxInt(u64)));
    transport.transport_epoch = std.math.maxInt(u64);
    try std.testing.expectError(error.OutOfRange, transport.pause(100));
    try std.testing.expect(!transport.paused);
    try std.testing.expectEqual(@as(u64, 0), transport.anchor_render);
    try std.testing.expectError(error.OutOfRange, transport.strictNext(.beat, std.math.maxInt(u64), .{ .earliest_submit_frame = 0 }));
}

test "tempo source verifier binds original span BPM and curve metadata" {
    var ast = try source_compiler.parse(a, simple_source);
    defer ast.deinit();
    var owned = try source_compiler.OwnedIR.clone(a, .{ .metadata = ast.metadata, .tables = ast.tables });
    defer owned.deinit();
    try tempo.runPass(&owned, &ast);
    const spans = @constCast(owned.ir.tables.tempo_spans);
    const saved = spans[0];
    spans[0].start_milli_bpm = 120000;
    spans[0].end_milli_bpm = 120000;
    spans[0].curve = .constant;
    try std.testing.expectError(error.InvalidTempo, tempo.validateCompiledSource(a, &ast, &owned.ir));
    spans[0] = saved;
    try tempo.validateCompiledSource(a, &ast, &owned.ir);
}
test "tempo looping transport rejects unreachable epoch-zero endpoint and tail" {
    var compiled = try tempo.compile(a, .{ .header = .{ .loop_present = 1, .loop_start_tick = 3840, .loop_end_tick = 7680 }, .regions = &.{region(0, 11520, 120000, 120000)} }, .{});
    defer compiled.deinit();
    const map = try compiled.map();
    const transport = clock.Clock.init(map, 0);
    try std.testing.expectError(error.OutOfRange, transport.renderFrameForTick(7680, 0));
    try std.testing.expectError(error.OutOfRange, transport.renderFrameForTick(9000, 0));
    try std.testing.expectError(error.OutOfRange, transport.renderFrameForTick(11520, 0));
    try std.testing.expectError(error.OutOfRange, transport.renderFrameForTick(0, 1));
    try std.testing.expectEqual(@as(u64, 192000), try map.frameAtTick(7680));
    try std.testing.expectEqual(@as(u64, 192000), try transport.renderFrameForTick(3840, 1));
    try std.testing.expectEqual(@as(u64, 0), try transport.renderFrameForTick(0, 0));
}
test "tempo registry aggregate byte budget includes retained arena allocations across maps" {
    var headers: [200]s.Tempo = undefined;
    var regions: [200]s.TempoSpan = undefined;
    for (&headers, &regions, 0..) |*header, *span, index| {
        header.* = .{ .key = .{ .id = index + 1 }, .spans = .{ .first = @intCast(index), .count = 1 } };
        span.* = region(0, 3840, 120000, 120000);
    }
    const limit: u64 = 131072;
    var ast: source_compiler.SourceAST = .{
        .arena = .init(a),
        .metadata = .{},
        .tables = .{ .tempos = &headers, .tempo_spans = &regions, .platforms = &.{.{ .max_bank_bytes = limit }} },
        .authors = &.{},
        .sound_sources = &.{},
    };
    defer ast.deinit();
    var meter: AllocationMeter = .{ .backing = a };
    var owned = try source_compiler.OwnedIR.clone(meter.allocator(), .{ .metadata = ast.metadata, .tables = ast.tables });
    const baseline = meter.live;
    meter.peak = baseline;
    try std.testing.expectError(error.InvalidTempo, tempo.runPass(&owned, &ast));
    try std.testing.expect(meter.peak <= baseline + limit);
    try std.testing.expectEqual(@as(usize, 0), owned.ir.tables.tempo_queries.len);
    owned.deinit();
    try std.testing.expectEqual(@as(usize, 0), meter.live);
}

test "tempo fresh compiled cue is bound to authoritative frame in shared bank validator" {
    var compiled = try tempo.compile(a, .{ .regions = &.{region(0, 3840, 60000, 120000)}, .cues = &.{.{ .key = .{ .id = 99 }, .tick = 960 }} }, .{});
    defer compiled.deinit();
    const header = compiled.tables.tempos[0];
    try bank.tempo_validation.validateCue(compiled.tables, header, compiled.tables.cues[0]);
    _ = try compiled.map();
    const cues = @constCast(compiled.tables.cues);
    cues[0].frame += 1;
    try std.testing.expectError(error.InvalidTempo, bank.tempo_validation.validateCue(compiled.tables, header, cues[0]));
    try std.testing.expectError(error.InvalidTempo, compiled.map());
}

test "tempo incompatible loop endpoint meters retain NonClosingLoop diagnostic" {
    try std.testing.expectError(error.NonClosingLoop, tempo.compile(a, .{ .header = .{ .loop_present = 1, .loop_end_tick = 6720 }, .regions = &.{region(0, 6720, 120000, 120000)}, .meters = &.{ .{ .numerator = 3 }, .{ .tick = 2880, .numerator = 4 } } }, .{}));
}

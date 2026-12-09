const std = @import("std");
const compiler = @import("sme-layer-span-compile");
const spans = @import("sme-layer-spans");
const tempo = @import("sme-tempo");
const clock = @import("sme-clock");
const a = std.testing.allocator;
fn anchor(frames: u64, cursor: u64) spans.Anchor {
    return .{ .context = 1, .group = .{ .index = 0, .generation = 1 }, .bank_generation = 1, .mutation_epoch = 1, .transport_epoch = 1, .install_frame = 128, .cursor = cursor, .loop_epoch = 0, .source_frames = frames, .sample_rate = 48_000, .channels = 2 };
}
fn region(start: u64, end: u64, b0: u32, b1: u32) clock.schema.TempoSpan {
    return .{ .start_tick = start, .end_tick = end, .start_milli_bpm = b0, .end_milli_bpm = b1, .curve = if (b0 == b1) .constant else .linear_seconds };
}
fn request(n: u64, d: u64) compiler.TrackRequest {
    return .{ .ordinal = 0, .stable_layer_id = 13, .from = 0.125, .to = 3.125, .duration = .{ .quarter_beats = .{ .numerator = n, .denominator = d } } };
}
fn framesRequest(n: u64) compiler.TrackRequest {
    var r = request(1, 1);
    r.duration = .{ .frames = n };
    return r;
}
fn expectBits(expected: f32, actual: f32) !void {
    try std.testing.expectEqual(@as(u32, @bitCast(expected)), @as(u32, @bitCast(actual)));
}
fn constant(ppq: u16, bpm: u32, ticks: u64) !tempo.Compiled {
    return tempo.compile(a, .{ .header = .{ .ppq = ppq }, .regions = &.{region(0, ticks, bpm, bpm)} }, .{});
}

// Independent small-fixture oracle: eagerly enumerate a finite unfolded grid,
// collapse it in an array, then locate brackets by a fresh linear search.
// f128 arithmetic and separately implemented ties-even avoid reusing compiler
// rational interpolation, iteration, endpoint rounding or helper functions.
const Oracle = struct {
    const Point = struct { f: u64, t: u64 };
    points: [8192]Point = undefined,
    len: usize = 0,
    fn push(self: *Oracle, point: Point) !void {
        if (self.len > 0 and self.points[self.len - 1].f == point.f) {
            self.points[self.len - 1] = point;
            return;
        }
        try std.testing.expect(self.len < self.points.len);
        self.points[self.len] = point;
        self.len += 1;
    }
    fn init(map: clock.Map, epochs: u64) !Oracle {
        var result: Oracle = .{};
        const looping = map.tempo.loop_present == 1;
        const stop = if (looping) map.tempo.loop_end_tick else map.tempo.total_ticks;
        for (0..@intCast(stop + 1)) |tick| try result.push(.{ .f = try map.frameAtTick(tick), .t = tick });
        if (looping) {
            const ft = try map.frameAtTick(map.tempo.loop_end_tick) - try map.frameAtTick(map.tempo.loop_start_tick);
            const tt = map.tempo.loop_end_tick - map.tempo.loop_start_tick;
            for (1..@intCast(epochs + 1)) |epoch| {
                for (@intCast(map.tempo.loop_start_tick)..@intCast(map.tempo.loop_end_tick + 1)) |tick| try result.push(.{ .f = try map.frameAtTick(tick) + epoch * ft, .t = tick + epoch * tt });
            }
        }
        return result;
    }
    fn tickForFrame(self: *const Oracle, frame: u64) !f128 {
        for (self.points[0 .. self.len - 1], self.points[1..self.len]) |lo, hi| {
            if (frame >= lo.f and frame <= hi.f) return @as(f128, @floatFromInt(lo.t)) + @as(f128, @floatFromInt(frame - lo.f)) * @as(f128, @floatFromInt(hi.t - lo.t)) / @as(f128, @floatFromInt(hi.f - lo.f));
        }
        return error.OracleOutOfRange;
    }
    fn frameForTick(self: *const Oracle, tick_: f128) !f128 {
        for (self.points[0 .. self.len - 1], self.points[1..self.len]) |lo, hi| {
            const lt: f128 = @floatFromInt(lo.t);
            const ht: f128 = @floatFromInt(hi.t);
            if (tick_ >= lt and tick_ <= ht) return @as(f128, @floatFromInt(lo.f)) + (tick_ - lt) * @as(f128, @floatFromInt(hi.f - lo.f)) / (ht - lt);
        }
        return error.OracleOutOfRange;
    }
    fn rounded(x: f128) u64 {
        const floor = @floor(x);
        const integer: u64 = @intFromFloat(floor);
        return integer + @intFromBool(x - floor > 0.5 or (x - floor == 0.5 and integer % 2 == 1));
    }
    fn endpointFloat(value: u256) !f128 {
        // This eager small-fixture oracle needs at most u128 endpoints. Check
        // that boundary before narrowing; preserve the integer exactly and let
        // f128 perform the same rounding as the original wide conversion.
        // Fixed Zig 0.16 LLVM does not lower @floatFromInt(u256).
        const bounded = std.math.cast(u128, value) orelse return error.OracleIntegerRange;
        return @floatFromInt(bounded);
    }
    fn check(self: *const Oracle, map: clock.Map, origin: u64, r: compiler.TrackRequest, program: spans.ProgramDesc) !void {
        const q0 = try self.tickForFrame(origin);
        const qd = @as(f128, @floatFromInt(r.duration.quarter_beats.numerator)) * @as(f128, @floatFromInt(map.tempo.ppq)) / @as(f128, @floatFromInt(r.duration.quarter_beats.denominator));
        const endpoint = rounded(try self.frameForTick(q0 + qd) - @as(f128, @floatFromInt(origin)));
        const t = program.tracks[0];
        try std.testing.expectEqual(endpoint, t.source_endpoint);
        const ideal = (try endpointFloat(t.endpoint_tick_numerator)) / (try endpointFloat(t.endpoint_tick_denominator));
        try std.testing.expectApproxEqAbs(q0 + qd, ideal, @as(f128, 1e-27));
        var previous: u64 = 0;
        for (program.spans, 0..) |span, i| {
            try std.testing.expect(span.end_offset > previous);
            try std.testing.expect(span.end_offset - previous <= std.math.maxInt(u32));
            if (i + 1 == program.spans.len) {
                try expectBits(r.to, span.target);
            } else {
                const progress = (try self.tickForFrame(origin + span.end_offset) - q0) / qd;
                const gain: f32 = @floatCast(@as(f128, r.from) + (@as(f128, r.to) - r.from) * progress);
                try std.testing.expectApproxEqAbs(gain, span.target, @as(f32, 2e-7));
            }
            previous = span.end_offset;
        }
        // This is the represented analytic curve, not accumulated Render f32
        // DSP. Test every preterminal integer frame with a separate eager-grid
        // bracket cursor; rounded endpoint forcing is confined to the last hop.
        var point_index: usize = 0;
        var span_index: usize = 0;
        var f: u64 = 0;
        while (f < endpoint) : (f += 1) {
            while (self.points[point_index + 1].f < origin + f) point_index += 1;
            const lo = self.points[point_index];
            const hi = self.points[point_index + 1];
            const q_at_frame = @as(f128, @floatFromInt(lo.t)) + @as(f128, @floatFromInt(origin + f - lo.f)) * @as(f128, @floatFromInt(hi.t - lo.t)) / @as(f128, @floatFromInt(hi.f - lo.f));
            const expected: f32 = @floatCast(@as(f128, r.from) + (@as(f128, r.to) - r.from) * (q_at_frame - q0) / qd);
            while (span_index + 1 < program.spans.len and f >= program.spans[span_index].end_offset) span_index += 1;
            const begin: u64 = if (span_index == 0) 0 else program.spans[span_index - 1].end_offset;
            const from: f32 = if (span_index == 0) r.from else program.spans[span_index - 1].target;
            const end = program.spans[span_index];
            const represented: f32 = @floatCast(@as(f128, from) + (@as(f128, end.target) - from) * @as(f128, @floatFromInt(f - begin)) / @as(f128, @floatFromInt(end.end_offset - begin)));
            try std.testing.expectApproxEqAbs(expected, represented, @as(f32, 5e-7));
        }
        try spans.validate(program);
    }
};

test "independent endpoint oracle preserves f128 rounding and rejects out-of-range integers" {
    try std.testing.expectEqual(@as(f128, 0), try Oracle.endpointFloat(0));
    try std.testing.expectEqual(@as(f128, 1), try Oracle.endpointFloat(1));
    const halfway: u256 = @as(u256, 1) << 113;
    try std.testing.expectEqual(@as(f128, 0x1p113), try Oracle.endpointFloat(halfway + 1));
    try std.testing.expectEqual(@as(f128, 0x1p113) + 4, try Oracle.endpointFloat(halfway + 3));
    try std.testing.expectEqual(@as(f128, 0x1p128), try Oracle.endpointFloat(std.math.maxInt(u128)));
    try std.testing.expectError(error.OracleIntegerRange, Oracle.endpointFloat(@as(u256, std.math.maxInt(u128)) + 1));
    try std.testing.expectError(error.OracleIntegerRange, Oracle.endpointFloat(@as(u256, 1) << 255));
}

test "prepared frames instant u32 splitting and exact final target" {
    for ([_]u64{ 0, 1, 1000, std.math.maxInt(u32), @as(u64, std.math.maxInt(u32)) + 1, @as(u64, std.math.maxInt(u32)) * 2 + 17 }) |duration| {
        var owned = try compiler.compile(a, anchor(100, 0), &.{framesRequest(duration)}, null, .{});
        defer owned.deinit();
        try spans.validate(owned.desc);
        const track = owned.desc.tracks[0];
        try std.testing.expectEqual(duration, track.source_endpoint);
        try std.testing.expectEqual(duration == 0, track.instant);
        try std.testing.expectEqual(if (duration == 0) 0 else (duration - 1) / std.math.maxInt(u32) + 1, owned.desc.spans.len);
        if (duration != 0) try expectBits(3.125, owned.desc.spans[owned.desc.spans.len - 1].target);
    }
}
test "prepared quarters follow both real tempo regions and quarter units in 6 8" {
    var source = try tempo.compile(a, .{ .header = .{ .ppq = 24 }, .regions = &.{ region(0, 24, 120000, 120000), region(24, 72, 60000, 60000) }, .meters = &.{.{ .numerator = 6, .denominator = 8 }} }, .{});
    defer source.deinit();
    const map = try source.map();
    var owned = try compiler.compile(a, anchor(map.tempo.total_frames, 0), &.{request(2, 1)}, map, .{});
    defer owned.deinit();
    try std.testing.expectEqual(@as(u64, 72000), owned.desc.tracks[0].source_endpoint);
    var found_midpoint = false;
    for (owned.desc.spans) |span| if (span.end_offset == 24000) {
        try expectBits(1.625, span.target);
        found_midpoint = true;
    };
    try std.testing.expect(found_midpoint);
    const oracle = try Oracle.init(map, 0);
    try oracle.check(map, 0, request(2, 1), owned.desc);
}
test "prepared materialized seconds-linear tempo and arbitrary source starts match independent f128 oracle" {
    var source = try tempo.compile(a, .{ .header = .{ .ppq = 24 }, .regions = &.{region(0, 96, 60000, 120000)} }, .{});
    defer source.deinit();
    const map = try source.map();
    try std.testing.expect(source.report.materialized_ticks != 0);
    const oracle = try Oracle.init(map, 0);
    for ([_]u64{ 0, 1, 117, 1324, 40000 }) |cursor| {
        const r = request(11, 7);
        var owned = try compiler.compile(a, anchor(map.tempo.total_frames, cursor), &.{r}, map, .{});
        defer owned.deinit();
        try oracle.check(map, cursor, r, owned.desc);
        try std.testing.expect(owned.desc.spans.len > 30);
    }
    var whole = try compiler.compile(a, anchor(map.tempo.total_frames, 0), &.{request(4, 1)}, map, .{});
    defer whole.deinit();
    try std.testing.expectEqual(@as(u64, 128000), whole.desc.tracks[0].source_endpoint);
    // A seconds-linear tempo ramp is not a gain line across its endpoints.
    try std.testing.expect(whole.desc.spans[23].end_offset != 32000);
    try expectBits(0.875, whole.desc.spans[23].target);
}
test "prepared sub-tick offsets round ties even relative to installation not absolute frame" {
    var source = try constant(24, 120000, 96);
    defer source.deinit();
    const map = try source.map();
    const Case = struct { n: u64, d: u64, expected: u64 };
    for ([_]u64{ 0, 1, 17 }) |cursor| for ([_]Case{
        .{ .n = 0, .d = 1, .expected = 0 },
        .{ .n = 1, .d = 48000, .expected = 0 },
        .{ .n = 3, .d = 48000, .expected = 2 },
        .{ .n = 5, .d = 48000, .expected = 2 },
        .{ .n = 7, .d = 48000, .expected = 4 },
    }) |case| {
        var owned = try compiler.compile(a, anchor(map.tempo.total_frames, cursor), &.{request(case.n, case.d)}, map, .{});
        defer owned.deinit();
        const track = owned.desc.tracks[0];
        try std.testing.expectEqual(case.expected, track.source_endpoint);
        try std.testing.expectEqual(case.expected == 0, track.instant);
        if (case.n > 0) try std.testing.expectEqual(if (case.expected == 0) spans.Rounding.rounded_instant else spans.Rounding.nearest_ties_even, track.endpoint_rounding);
    };
}
test "prepared endpoint quantization only forces the final sample including rounding back onto a knot" {
    var source = try constant(24, 120000, 96);
    defer source.deinit();
    const map = try source.map();
    const oracle = try Oracle.init(map, 0);
    for ([_]u64{ 1999, 2001, 4001 }) |numerator| {
        const r = request(numerator, 48000);
        var owned = try compiler.compile(a, anchor(map.tempo.total_frames, 0), &.{r}, map, .{});
        defer owned.deinit();
        try oracle.check(map, 0, r, owned.desc);
        const last = owned.desc.spans.len - 1;
        try std.testing.expect(last > 0);
        try std.testing.expectEqual(owned.desc.spans[last].end_offset - 1, owned.desc.spans[last - 1].end_offset);
        try expectBits(r.to, owned.desc.spans[last].target);
    }
}
test "prepared duplicate rounded ticks retain greatest tick and terminal collapse never emits zero spans" {
    var source = try constant(9600, 1000000, 1000);
    defer source.deinit();
    const map = try source.map();
    const oracle = try Oracle.init(map, 0);
    for ([_]u64{ 0, 1, 17, 93 }) |cursor| for ([_]u64{ 1, 2, 3, 7, 90 }) |ticks| {
        const r = request(ticks, 9600);
        var owned = try compiler.compile(a, anchor(map.tempo.total_frames, cursor), &.{r}, map, .{});
        defer owned.deinit();
        try oracle.check(map, cursor, r, owned.desc);
    };
}
test "prepared loop unfolding handles intro existing epochs fractional starts and seam knots" {
    var source = try tempo.compile(a, .{ .header = .{ .ppq = 24, .loop_present = 1, .loop_start_tick = 96, .loop_end_tick = 192 }, .regions = &.{ region(0, 96, 120000, 120000), region(96, 192, 60000, 120000) } }, .{});
    defer source.deinit();
    const map = try source.map();
    const oracle = try Oracle.init(map, 4);
    const loop: spans.Loop = .{ .start = try map.frameAtTick(96), .end = try map.frameAtTick(192) };
    for ([_]u64{ 0, 1, loop.start + 17, loop.end - 1 }) |cursor| {
        var bind = anchor(map.tempo.total_frames, cursor);
        bind.loop = loop;
        const r = request(19, 2);
        var owned = try compiler.compile(a, bind, &.{r}, map, .{});
        defer owned.deinit();
        try oracle.check(map, cursor, r, owned.desc);
    }
    var bind = anchor(map.tempo.total_frames, loop.start + 7);
    bind.loop = loop;
    bind.loop_epoch = 2;
    const r = request(7, 2);
    var owned = try compiler.compile(a, bind, &.{r}, map, .{});
    defer owned.deinit();
    try oracle.check(map, bind.cursor + 2 * (loop.end - loop.start), r, owned.desc);
}
test "prepared duplicate-frame loop seam coalesces the end and next start once" {
    var source = try tempo.compile(a, .{ .header = .{ .ppq = 9600, .loop_present = 1, .loop_end_tick = 1200 }, .regions = &.{region(0, 1200, 1000000, 1000000)}, .meters = &.{.{ .numerator = 1, .denominator = 32 }} }, .{});
    defer source.deinit();
    const map = try source.map();
    var bind = anchor(map.tempo.total_frames, map.tempo.total_frames - 2);
    bind.loop = .{ .start = 0, .end = map.tempo.total_frames };
    const r = request(100, 9600);
    var owned = try compiler.compile(a, bind, &.{r}, map, .{});
    defer owned.deinit();
    const oracle = try Oracle.init(map, 3);
    try oracle.check(map, bind.cursor, r, owned.desc);
}
test "prepared map extent sample rate loop and epoch bindings reject" {
    var source = try constant(24, 120000, 96);
    defer source.deinit();
    const map = try source.map();
    var bind = anchor(map.tempo.total_frames, 0);
    bind.source_frames += 1;
    try std.testing.expectError(error.InvalidLayerProgram, compiler.compile(a, bind, &.{request(1, 1)}, map, .{}));
    bind = anchor(map.tempo.total_frames, 0);
    bind.sample_rate = 44100;
    try std.testing.expectError(error.InvalidLayerProgram, compiler.compile(a, bind, &.{request(1, 1)}, map, .{}));
    bind = anchor(map.tempo.total_frames, 0);
    bind.loop = .{ .start = 0, .end = map.tempo.total_frames };
    try std.testing.expectError(error.InvalidLayerProgram, compiler.compile(a, bind, &.{request(1, 1)}, map, .{}));
    bind = anchor(map.tempo.total_frames, 0);
    bind.loop_epoch = 1; // Real setLoop(null) leaves this epoch intact.
    var unlooped = try compiler.compile(a, bind, &.{request(1, 1)}, map, .{});
    defer unlooped.deinit();
    try std.testing.expectEqual(@as(u64, 24000), unlooped.desc.tracks[0].source_endpoint);
    try std.testing.expectEqual(@as(u64, 1), unlooped.desc.anchor.loop_epoch);
}
test "prepared rejects invalid gains duration identity and arithmetic without allocation" {
    var failing: std.testing.FailingAllocator = .init(a, .{ .fail_index = 0 });
    const allocator = failing.allocator();
    var r = framesRequest(1);
    for ([_]f32{ -1, 4.1, std.math.inf(f32), std.math.nan(f32) }) |gain| {
        r.from = gain;
        try std.testing.expectError(error.InvalidGain, compiler.compile(allocator, anchor(100, 0), &.{r}, null, .{}));
    }
    r = framesRequest(1);
    try std.testing.expectError(error.InvalidLayerProgram, compiler.compile(allocator, anchor(100, 0), &.{ r, r }, null, .{}));
    r.ordinal = 16;
    try std.testing.expectError(error.InvalidLayerProgram, compiler.compile(allocator, anchor(100, 0), &.{r}, null, .{}));
    try std.testing.expectError(error.InvalidDuration, compiler.compile(allocator, anchor(100, 0), &.{request(1, 0)}, null, .{}));
    try std.testing.expectError(error.InvalidDuration, compiler.compile(allocator, anchor(100, 0), &.{request(1, 1)}, null, .{}));
    try std.testing.expectError(error.UnsafeFrameRange, compiler.compile(allocator, anchor(100, 0), &.{framesRequest(std.math.maxInt(u64))}, null, .{}));
    var bind = anchor(100, 0);
    bind.install_frame = std.math.maxInt(u64) - 64;
    try std.testing.expectError(error.UnsafeFrameRange, compiler.compile(allocator, bind, &.{framesRequest(0)}, null, .{}));
    try std.testing.expectEqual(@as(usize, 0), failing.alloc_index);
}
test "prepared span metadata track and work bounds reject before allocation" {
    var source = try constant(24, 120000, 96);
    defer source.deinit();
    const map = try source.map();
    var failing: std.testing.FailingAllocator = .init(a, .{ .fail_index = 0 });
    const allocator = failing.allocator();
    try std.testing.expectError(error.LayerProgramBudgetExceeded, compiler.compile(allocator, anchor(map.tempo.total_frames, 0), &.{request(2, 1)}, map, .{ .spans = 47 }));
    try std.testing.expectError(error.LayerProgramBudgetExceeded, compiler.compile(allocator, anchor(100, 0), &.{framesRequest(1)}, null, .{ .metadata_bytes = 1 }));
    var second = framesRequest(1);
    second.ordinal = 1;
    second.stable_layer_id = 14;
    try std.testing.expectError(error.LayerProgramBudgetExceeded, compiler.compile(allocator, anchor(100, 0), &.{ framesRequest(1), second }, null, .{ .tracks = 1 }));
    try std.testing.expectError(error.LayerProgramBudgetExceeded, compiler.compile(allocator, anchor(map.tempo.total_frames, 0), &.{request(2, 1)}, map, .{ .tick_visits = 212 }));
    try std.testing.expectEqual(@as(usize, 0), failing.alloc_index);
    // 3 map admission/fingerprint visits plus 105 visits in each count/write
    // pass. A total-work ceiling must not grant the second pass a fresh budget.
    var visits_exact = try compiler.compile(a, anchor(map.tempo.total_frames, 0), &.{request(2, 1)}, map, .{ .tick_visits = 213 });
    defer visits_exact.deinit();
    var exact = try compiler.compile(a, anchor(map.tempo.total_frames, 0), &.{request(2, 1)}, map, .{ .spans = 48 });
    defer exact.deinit();
    try std.testing.expectEqual(@as(usize, 48), exact.desc.spans.len);
    const bytes: u32 = @sizeOf(spans.ProgramDesc) + @sizeOf(spans.TrackDesc) + @sizeOf(spans.Span);
    var bytes_exact = try compiler.compile(a, anchor(100, 0), &.{framesRequest(1)}, null, .{ .metadata_bytes = bytes });
    defer bytes_exact.deinit();
    try std.testing.expectError(error.LayerProgramBudgetExceeded, compiler.compile(allocator, anchor(100, 0), &.{framesRequest(1)}, null, .{ .metadata_bytes = bytes - 1 }));
}
test "prepared loop seam and fingerprint scans consume real compile work" {
    var source = try tempo.compile(a, .{ .header = .{ .ppq = 24, .loop_present = 1, .loop_end_tick = 96 }, .regions = &.{region(0, 96, 60000, 120000)} }, .{});
    defer source.deinit();
    const map = try source.map();
    var bind = anchor(map.tempo.total_frames, 0);
    bind.loop = .{ .start = 0, .end = map.tempo.total_frames };
    var failing: std.testing.FailingAllocator = .init(a, .{ .fail_index = 0 });
    try std.testing.expectError(error.LayerProgramBudgetExceeded, compiler.compile(failing.allocator(), bind, &.{request(8, 1)}, map, .{ .loop_seams = 1 }));
    try std.testing.expectError(error.LayerProgramBudgetExceeded, compiler.compile(failing.allocator(), bind, &.{request(0, 1)}, map, .{ .tick_visits = 96 }));
    try std.testing.expectEqual(@as(usize, 0), failing.alloc_index);
}
fn allocationCase(allocator: std.mem.Allocator, map: clock.Map) !void {
    var owned = try compiler.compile(allocator, anchor(map.tempo.total_frames, 17), &.{request(7, 3)}, map, .{});
    defer owned.deinit();
    try spans.validate(owned.desc);
}
test "prepared construction unwinds every allocation failure and owns everything after map destruction" {
    var source = try tempo.compile(a, .{ .header = .{ .ppq = 24 }, .regions = &.{region(0, 96, 60000, 120000)} }, .{});
    const map = try source.map();
    try std.testing.checkAllAllocationFailures(a, allocationCase, .{map});
    var owned = try compiler.compile(a, anchor(map.tempo.total_frames, 17), &.{request(7, 3)}, map, .{});
    const original_hash = owned.desc.content_hash;
    source.deinit();
    defer owned.deinit();
    try spans.validate(owned.desc);
    try std.testing.expectEqualSlices(u8, &original_hash, &spans.contentHash(owned.desc));
}
test "prepared mixed tracks have disjoint owned ranges and exact aggregate masks" {
    var source = try constant(24, 120000, 96);
    defer source.deinit();
    const map = try source.map();
    var instant = framesRequest(0);
    instant.ordinal = 15;
    instant.stable_layer_id = 91;
    var musical = request(1, 1);
    musical.ordinal = 5;
    musical.stable_layer_id = 92;
    var owned = try compiler.compile(a, anchor(map.tempo.total_frames, 0), &.{ framesRequest(17), instant, musical }, map, .{});
    defer owned.deinit();
    try spans.validate(owned.desc);
    try std.testing.expectEqual(@as(u16, 1 | (1 << 15) | (1 << 5)), owned.desc.target_mask);
    try std.testing.expectEqual(@as(u32, 0), owned.desc.tracks[0].spans.first);
    try std.testing.expectEqual(@as(u32, 1), owned.desc.tracks[0].spans.count);
    try std.testing.expectEqual(@as(u32, 1), owned.desc.tracks[1].spans.first);
    try std.testing.expectEqual(@as(u32, 0), owned.desc.tracks[1].spans.count);
    try std.testing.expectEqual(@as(u32, 1), owned.desc.tracks[2].spans.first);
    try std.testing.expectEqual(@as(u32, 24), owned.desc.tracks[2].spans.count);
    for (owned.desc.spans) |span| try expectBits(4, span.remaining_max);
}
test "prepared wide rational duration and high historical epochs preserve source offsets" {
    var source = try tempo.compile(a, .{ .header = .{ .ppq = 24, .loop_present = 1, .loop_start_tick = 96, .loop_end_tick = 192 }, .regions = &.{region(0, 192, 120000, 120000)} }, .{});
    defer source.deinit();
    const map = try source.map();
    var bind = anchor(map.tempo.total_frames, 17);
    bind.loop = .{ .start = 96000, .end = 192000 };
    bind.loop_epoch = std.math.maxInt(u64) - 1;
    const r = request(std.math.maxInt(u64), std.math.maxInt(u64));
    // A real seek may put the cursor back in the intro without resetting epoch.
    var owned = try compiler.compile(a, bind, &.{r}, map, .{});
    defer owned.deinit();
    try std.testing.expectEqual(@as(u64, 24000), owned.desc.tracks[0].source_endpoint);
    const ideal_n = (@as(u256, bind.loop_epoch) * 96 + 24) * 1000 + 17;
    try std.testing.expectEqual(ideal_n, owned.desc.tracks[0].endpoint_tick_numerator);
    try std.testing.expectEqual(@as(u256, 1000), owned.desc.tracks[0].endpoint_tick_denominator);
    bind.cursor = 96000;
    try std.testing.expectError(error.UnsafeFrameRange, compiler.compile(a, bind, &.{request(12, 1)}, map, .{}));
    var ordinary = try constant(24, 120000, 96);
    defer ordinary.deinit();
    const plain = try ordinary.map();
    try std.testing.expectError(error.OutOfRange, compiler.compile(a, anchor(plain.tempo.total_frames, 0), &.{request(std.math.maxInt(u64), 1)}, plain, .{}));
}
test "prepared retained content hashes bind gains profile anchor and mapping" {
    var source = try constant(24, 120000, 96);
    defer source.deinit();
    const map = try source.map();
    const bind = anchor(map.tempo.total_frames, 0);
    var first = try compiler.compile(a, bind, &.{request(1, 1)}, map, .{});
    defer first.deinit();
    var second = try compiler.compile(a, bind, &.{request(1, 1)}, map, .{});
    defer second.deinit();
    try std.testing.expectEqualSlices(u8, &first.desc.content_hash, &second.desc.content_hash);
    second.desc.anchor.binding_revision += 1;
    try std.testing.expectError(error.InvalidLayerProgram, spans.validate(second.desc));
    var r = request(1, 1);
    r.to = 2;
    var third = try compiler.compile(a, bind, &.{r}, map, .{});
    defer third.deinit();
    try std.testing.expect(!std.mem.eql(u8, &first.desc.content_hash, &third.desc.content_hash));
}
test "prepared cursor old-value command frame and f32 step drift are distinct from analytic interior" {
    var r = framesRequest(1000);
    r.from = 0.12345;
    r.to = 3.12345;
    var owned = try compiler.compile(a, anchor(2000, 0), &.{r}, null, .{});
    defer owned.deinit();
    var cursor: spans.RenderCursor = .{ .program = .{ .context = 1, .index = 0, .generation = 1 }, .track = &owned.desc.tracks[0], .spans = owned.desc.spans };
    var actual: f32 = r.from;
    var step: f32 = 0;
    var remaining: u32 = 0;
    var different_from_analytic = false;
    for (0..1001) |frame| {
        if (cursor.beforeCapture()) |primitive| {
            remaining = primitive.frames;
            step = (primitive.target - actual) / @as(f32, @floatFromInt(remaining));
        }
        if (frame == 0) try expectBits(r.from, actual);
        if (frame == 1000) try expectBits(r.to, actual);
        const analytic: f32 = @floatCast(@as(f64, r.from) + (@as(f64, r.to) - r.from) * (@as(f64, @floatFromInt(frame)) / 1000));
        if (@as(u32, @bitCast(analytic)) != @as(u32, @bitCast(actual))) different_from_analytic = true;
        const terminal = cursor.afterCapture(128 + frame, actual, true);
        try std.testing.expectEqual(frame == 1000, terminal);
        if (remaining > 0) {
            remaining -= 1;
            actual = if (remaining == 0) r.to else actual + step;
        }
    }
    try std.testing.expect(different_from_analytic);
    try std.testing.expectEqual(@as(u64, 1128), cursor.terminal.?.frame);
    try std.testing.expectEqual(@as(u64, 1129), cursor.terminal.?.release_frontier);
    try std.testing.expectEqual(@as(u64, 1), cursor.transitions);
}

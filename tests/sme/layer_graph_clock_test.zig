const std = @import("std");
const audio = @import("bugu_audio");
const rt = audio.runtime;
const br = @import("sme-bus-runtime");
const ch = @import("sme-channels");
const layers = @import("sme-layer-graph-targets");
const gc = @import("sme-layer-graph-clock");
const gr = @import("sme-graph-clock-runtime");
const scheduler = @import("sme-scheduler");
const tempo = @import("sme-tempo");
const a = std.testing.allocator;
fn command(plan: u64, phase: u32, frame: u64, payload: rt.ScheduledPayload) rt.ScheduledCommand {
    return .{ .identity = .{ .command_id = phase + 1, .token = .{ .context = @enumFromInt(1), .transport_epoch = @enumFromInt(1), .plan_id = @enumFromInt(plan), .plan_epoch = @enumFromInt(1), .phase_id = @enumFromInt(phase + 1), .asset_generation = @enumFromInt(1) }, .phase_order = phase, .execute_frame = frame, .group_id = phase + 1 }, .payload = payload };
}
const Fixture = struct {
    control: *rt.ControlRuntime,
    renderer: rt.RuntimeRenderer,
    owner: rt.SampleOwner,
    pcm: []f32,
    group: rt.GroupHandle,
    graph: br.Handle,
    binding: layers.Binding,
    fn create(frames: usize, filtered: bool, virtual: bool, looping: bool) !*Fixture {
        return createSource(frames, filtered, virtual, looping, null);
    }
    fn createSource(frames: usize, filtered: bool, virtual: bool, looping: bool, source: ?rt.streaming.Source) !*Fixture {
        const self = try a.create(Fixture);
        errdefer a.destroy(self);
        self.pcm = try a.alloc(f32, frames);
        errdefer a.free(self.pcm);
        @memset(self.pcm, 0.125);
        if (filtered) for (self.pcm, 0..) |*sample_, i| {
            sample_.* = if (i % 2 == 0) 0.125 else -0.125;
        };
        self.control = try rt.ControlRuntime.create(a);
        errdefer a.destroy(self.control);
        if (virtual) try self.control.admitVoiceCapacity(rt.virtual_voice.releasePlatform(), rt.virtual_voice.releaseProfile());
        self.owner = if (source != null) rt.SampleOwner.initStreamToken() else try rt.SampleOwner.init(self.pcm);
        self.group = try self.control.prepareMusicGroup(.{ .segment = 1, .generation = 1, .layout = ch.mono, .loop = if (looping) .{ .start = 0, .end = frames } else null, .layers = &.{.{ .owner = &self.owner, .layout = ch.mono, .generation = 1, .authored = .{ .layer_id = 500 }, .required = !virtual, .initial_state = if (virtual) .virtual else .real, .stream = source }} }, ch.mono, 48000);
        self.graph = try self.control.prepareBusGraph(a, .{ .buses = &.{ .{ .id = 1, .layout = ch.mono }, .{ .id = 10, .layout = ch.mono, .effects = if (filtered) &.{.{ .id = 1001, .kind = .{ .lowpass_hz = 20000 } }} else &.{} }, .{ .id = 99, .layout = ch.mono } }, .audio_edges = &.{ .{ .id = 1, .source = 1, .destination = 99 }, .{ .id = 101, .source = 10, .destination = 99 } }, .output_bus = 99 }, .{}, .{ .music_bus = 1 });
        self.binding = try layers.Binding.prepare(self.control, .{ .layer_id = 500, .graph = self.graph, .group = self.group, .ordinal = 0, .ingress_bus = 10, .lowpass = if (filtered) 1001 else null, .sends = &.{.{ .id = 8001, .edge = 101 }} });
        self.renderer = try rt.RuntimeRenderer.initWithLayout(self.control, 48000, ch.mono);
        const start = try self.submit(&.{ command(1, 0, 0, .{ .graph_install = .{ .graph = self.graph } }), command(1, 1, 0, .{ .group_start = .{ .group = self.group } }), command(1, 2, 0, self.binding.routeCommand()) });
        self.advance(64);
        try self.expectSuccess(start);
        try self.control.releaseSchedule(start);
        return self;
    }
    fn submit(self: *Fixture, commands: []const rt.ScheduledCommand) !scheduler.Handle {
        const block = try self.control.prepareSchedule(commands[0].identity.execute_frame, commands[commands.len - 1].identity.execute_frame + 1, commands);
        try self.control.submitSchedule(block);
        _ = try self.control.controlTick(rt.max_control_drain);
        return block;
    }
    fn expectSuccess(self: *Fixture, block: scheduler.Handle) !void {
        const result = (try self.control.scheduleResult(block)).?;
        for (result.receipts[0..result.count]) |receipt| try std.testing.expectEqual(scheduler.trace.Reason.none, receipt.reason);
    }
    fn frame(self: *Fixture) !u64 {
        return self.control.earliestPlanFrame();
    }
    fn advance(self: *Fixture, end: u64) void {
        var output: [257]f32 = undefined;
        while (self.renderer.renderFrame() < end) {
            const n: u32 = @intCast(@min(output.len, end - self.renderer.renderFrame()));
            self.renderer.render(output[0..n], n, 1);
        }
    }
    fn sample(self: *Fixture) f32 {
        var output: [1]f32 = undefined;
        self.renderer.render(&output, 1, 1);
        return output[0];
    }
    fn prepare(self: *Fixture, frame_: u64, duration: gc.contract.Duration, target: gc.contract.LayerTarget, previous: ?gc.Handle, musical: ?gc.clock.Map) !rt.ScheduledPayload {
        const anchor = try self.control.graphProgramAnchor(self.group, frame_, 1, 1, null);
        return (try self.binding.prepareSourceClock(self.control, a, target, .{ .anchor = anchor, .duration = duration, .previous = previous, .musical = musical })).?;
    }
    fn install(self: *Fixture, frame_: u64, frames: u64, to: f32) !struct { payload: rt.ScheduledPayload, block: scheduler.Handle } {
        const payload = try self.prepare(frame_, .{ .frames = frames }, .{ .channel_trim = &.{.{ .channel = 0, .gain = to }} }, null, null);
        return .{ .payload = payload, .block = try self.submit(&.{command(2, 0, frame_, payload)}) };
    }
    fn close(self: *Fixture) !void {
        // Unconditional real shutdown/drain makes assertion failures leak-safe.
        try self.control.submitShutdown();
        _ = try self.control.controlTick(rt.max_control_drain);
        self.advance(self.renderer.renderFrame() + 128);
        _ = try self.control.controlTick(rt.max_control_drain);
        try self.control.destroy();
        self.owner.retire();
        try std.testing.expect(self.owner.canDestroy());
        a.destroy(self.control);
        a.free(self.pcm);
        a.destroy(self);
    }
};
fn expectBits(expected: f32, actual: f32) !void {
    try std.testing.expectEqual(@as(u32, @bitCast(expected)), @as(u32, @bitCast(actual)));
}
fn mix(start: f32, end: f32, k: u64, n: u64) f32 {
    if (n == 0 or k == n) return end;
    if (k == 0) return start;
    const delta: f32 = end - start;
    const scaled: f32 = delta * (@as(f32, @floatFromInt(k)) / @as(f32, @floatFromInt(n)));
    return std.math.clamp(start + scaled, @min(start, end), @max(start, end));
}

test "TASK012 graph source clock preserves existing in-memory tags and reports measured component sizes" {
    inline for (.{ "play", "update", "stop", "bus", "group_start", "group_seek", "group_loop", "group_gain", "group_stop", "group_layer", "group_pause", "group_layer_gain", "graph_install", "graph_retire", "graph_targets", "group_bus_route", "group_layer_automation", "group_layer_automation_stop", "graph_source_program", "graph_source_program_stop" }, 0..) |name, tag| try std.testing.expectEqual(tag, @intFromEnum(@field(std.meta.Tag(rt.ScheduledPayload), name)));
    try std.testing.expect(@sizeOf(gr.Manager) < gc.max_metadata_bytes);
    std.debug.print("GRAPH_CLOCK_ABI manager={d} slot={d} progress={d} target={d} span={d} bridge={d} profile_programs={d} targets={d} spans={d} metadata={d} original_source_tombstones={d}\n", .{ @sizeOf(gr.Manager), @sizeOf(gr.Slot), @sizeOf(gc.Progress), @sizeOf(gc.Write), @sizeOf(gc.spans.Span), @sizeOf(audio.mixer.GraphProgramBridge), gc.max_programs, gc.max_targets, gc.max_retained_spans, gc.max_metadata_bytes, rt.graph_source_tombstone_bytes });
}

test "TASK012 graph source clock actual trim PCM keeps F and exact zero one tiny endpoints" {
    for ([_]u64{ 0, 1, 17 }) |duration| for ([_]f32{ 0, 0.000000001, 0.25 }) |target| {
        const f = try Fixture.create(64, false, false, true);
        defer f.close() catch unreachable;
        const frame = try f.frame();
        const installed = try f.install(frame, duration, target);
        const program = installed.payload.graph_source_program.program;
        f.advance(frame);
        for (0..duration + 1) |k| {
            try expectBits(0.125 * mix(1, target, k, duration), f.sample());
            if (k == 0 and duration != 0) {
                try std.testing.expectError(error.DrainPending, f.control.releaseSchedule(installed.block));
                try std.testing.expectError(error.DrainPending, f.control.releaseGraphSourceProgram(program));
                try std.testing.expectError(error.GraphBusy, f.control.releaseBusGraph(f.graph));
            }
        }
        const result = (try f.control.graphProgramResult(program)).?;
        try std.testing.expectEqual(gc.Reason.completed, result.reason);
        try std.testing.expectEqual(frame + duration, result.frame);
        try std.testing.expectEqual(frame + duration + 1, result.release_frontier);
        try std.testing.expectEqual(@as(u32, @bitCast(target)), result.value_bits[0]);
        try f.expectSuccess(installed.block);
        try f.control.releaseSchedule(installed.block);
        try f.control.releaseGraphSourceProgram(program);
    };
}

test "TASK012 graph source clock simultaneous cutoff trim send run actual existing DSP" {
    const f = try Fixture.create(64, true, false, true);
    defer f.close() catch unreachable;
    const frame = try f.frame();
    const payload = try f.prepare(frame, .{ .frames = 8 }, .{ .channel_trim = &.{.{ .channel = 0, .gain = 0.5 }}, .filter_cutoff = 1000, .effect_sends = &.{.{ .send_id = 8001, .gain = 0.25 }} }, null, null);
    const block = try f.submit(&.{command(2, 0, frame, payload)});
    f.advance(frame);
    // Independent one-pole history on a genuinely nonconstant input. The real
    // graph filters before channel trim, then applies the send edge.
    var state: f32 = 0;
    const initial_alpha: f32 = 1 - @exp(-2 * std.math.pi * @as(f32, 20000) / 48000);
    for (0..frame) |i| {
        const input: f32 = if (i % 2 == 0) 0.125 else -0.125;
        state += initial_alpha * (input - state);
    }
    for (0..9) |k| {
        const trim = mix(1, 0.5, k, 8);
        const cutoff = mix(20000, 1000, k, 8);
        const send = mix(1, 0.25, k, 8);
        const alpha: f32 = 1 - @exp(-2 * std.math.pi * cutoff / 48000);
        const input: f32 = if ((frame + k) % 2 == 0) 0.125 else -0.125;
        state += alpha * (input - state);
        const wet: f32 = 1;
        const filtered: f32 = input + (state - input) * wet;
        const bus_output: f32 = (filtered * @as(f32, 1)) * trim;
        // Keep the actual mono route matrix and edge/send branch order. The
        // separate f32 steps are the oracle; no combined gain or tolerance.
        const matrix_sum: f32 = @as(f32, 0) + bus_output * @as(f32, 1);
        const routed: f32 = @as(f32, 0) + matrix_sum * @as(f32, 1);
        const edge: f32 = routed * send;
        const output: f32 = (@as(f32, 0) + edge) * @as(f32, 1) * @as(f32, 1);
        try expectBits(output, f.sample());
    }
    const result = (try f.control.graphProgramResult(payload.graph_source_program.program)).?;
    try std.testing.expectEqual(@as(u8, 3), result.count);
    try expectBits(0.5, @bitCast(result.value_bits[0]));
    try expectBits(1000, @bitCast(result.value_bits[1]));
    try expectBits(0.25, @bitCast(result.value_bits[2]));
    try f.expectSuccess(block);
}

test "TASK012 graph source clock holds through pause and advances only successful shared captures" {
    const f = try Fixture.create(64, false, false, true);
    defer f.close() catch unreachable;
    const frame = try f.frame();
    const payload = try f.prepare(frame, .{ .frames = 4 }, .{ .channel_trim = &.{.{ .channel = 0, .gain = 0 }} }, null, null);
    const block = try f.submit(&.{ command(2, 0, frame, payload), command(2, 1, frame + 2, .{ .group_pause = .{ .group = f.group, .paused = true } }), command(2, 2, frame + 7, .{ .group_pause = .{ .group = f.group, .paused = false } }) });
    f.advance(frame);
    for ([_]f32{ 0.125, 0.09375, 0, 0, 0, 0, 0, 0.0625, 0.03125, 0 }) |expected| try expectBits(expected, f.sample());
    const result = (try f.control.graphProgramResult(payload.graph_source_program.program)).?;
    try std.testing.expectEqual(frame + 9, result.frame);
    try std.testing.expectEqual(@as(u64, 4), result.elapsed_source_frames);
    try f.expectSuccess(block);
}

test "TASK012 graph source clock can install while paused and zero remains immediate" {
    for ([_]u64{ 0, 2 }) |duration| {
        const f = try Fixture.create(64, false, false, true);
        defer f.close() catch unreachable;
        const pause_at = try f.frame();
        const pause = try f.submit(&.{command(2, 0, pause_at, .{ .group_pause = .{ .group = f.group, .paused = true } })});
        f.advance(pause_at + 1);
        try f.expectSuccess(pause);
        try f.control.releaseSchedule(pause);
        const frame = try f.frame();
        const payload = try f.prepare(frame, .{ .frames = duration }, .{ .channel_trim = &.{.{ .channel = 0, .gain = 0 }} }, null, null);
        _ = try f.submit(&.{ command(3, 0, frame, payload), command(3, 1, frame + 8, .{ .group_pause = .{ .group = f.group, .paused = false } }) });
        f.advance(frame + 1);
        if (duration == 0) try std.testing.expectEqual(frame, (try f.control.graphProgramResult(payload.graph_source_program.program)).?.frame) else try std.testing.expect((try f.control.graphProgramResult(payload.graph_source_program.program)) == null);
        f.advance(frame + 8);
        for (0..duration + 1) |k| try expectBits(0.125 * mix(1, 0, k, duration), f.sample());
        try std.testing.expectEqual(if (duration == 0) frame else frame + 8 + duration, (try f.control.graphProgramResult(payload.graph_source_program.program)).?.frame);
    }
}

test "TASK012 graph source clock virtual-only transport advances without audible sample reads" {
    const f = try Fixture.create(64, false, true, true);
    defer f.close() catch unreachable;
    const frame = try f.frame();
    const installed = try f.install(frame, 10, 0);
    f.advance(frame);
    for (0..11) |_| try expectBits(0, f.sample());
    const observed = try f.control.musicVoiceObservation(f.group);
    try std.testing.expectEqual(@as(u64, 0), observed.layers[0].sample_reads);
    const result = (try f.control.graphProgramResult(installed.payload.graph_source_program.program)).?;
    try std.testing.expectEqual(frame + 10, result.frame);
    try std.testing.expectEqual(@as(u64, 10), result.elapsed_source_frames);
}

test "TASK012 graph source clock retarget seeds actual Render value and retains exact predecessor" {
    const f = try Fixture.create(64, false, false, true);
    defer f.close() catch unreachable;
    const frame = try f.frame();
    const installed = try f.install(frame, 512, 0);
    const old = installed.payload.graph_source_program.program;
    f.advance(frame + 1);
    const retarget_at = frame + 256;
    const payload = try f.prepare(retarget_at, .{ .frames = 4 }, .{ .channel_trim = &.{.{ .channel = 0, .gain = 0.25 }} }, old, null);
    const block = try f.submit(&.{command(3, 0, retarget_at, payload)});
    f.advance(retarget_at);
    // Last actually emitted value is capture255, not predicted capture256.
    const actual: f32 = 1 - @as(f32, 255) / 512;
    for (0..5) |k| try expectBits(0.125 * mix(actual, 0.25, k, 4), f.sample());
    try std.testing.expectEqual(gc.Reason.superseded, (try f.control.graphProgramResult(old)).?.reason);
    try std.testing.expectError(error.DrainPending, f.control.releaseGraphSourceProgram(old));
    _ = (try f.control.scheduleResult(block)).?;
    try f.control.releaseSchedule(installed.block);
    try f.control.releaseGraphSourceProgram(old);
    try f.control.releaseSchedule(block);
    try f.control.releaseGraphSourceProgram(payload.graph_source_program.program);
}

test "TASK012 graph source clock raw aliases reject in both preparation orders before mutations" {
    const f = try Fixture.create(64, false, false, true);
    defer f.close() catch unreachable;
    const frame = try f.frame();
    const raw = (try f.binding.prepareTarget(f.control, .{ .channel_trim = &.{.{ .channel = 0, .gain = 0.25 }} }, .{ .graph_frames = 0 })).?;
    const payload = try f.prepare(frame, .{ .frames = 8 }, .{ .channel_trim = &.{.{ .channel = 0, .gain = 0 }} }, null, null);
    const before = (try f.control.graphProgramUsage()).?;
    try std.testing.expectError(error.GraphProgramBusy, f.control.prepareSchedule(frame, frame + 1, &.{command(2, 0, frame, raw)}));
    try std.testing.expectError(error.GraphProgramBusy, f.binding.prepareTarget(f.control, .{ .channel_trim = &.{.{ .channel = 0, .gain = 1 }} }, .{ .graph_frames = 0 }));
    try std.testing.expectError(error.GraphProgramBusy, f.prepare(frame, .{ .frames = 8 }, .{ .channel_trim = &.{.{ .channel = 0, .gain = 0.5 }} }, null, null));
    try std.testing.expectEqualDeep(before, (try f.control.graphProgramUsage()).?);
    try f.control.releaseGraphSourceProgram(payload.graph_source_program.program);
    const block = try f.control.prepareSchedule(frame, frame + 1, &.{command(2, 0, frame, raw)});
    try std.testing.expectError(error.GraphProgramBusy, f.prepare(frame, .{ .frames = 8 }, .{ .channel_trim = &.{.{ .channel = 0, .gain = 0.5 }} }, null, null));
    try f.control.submitSchedule(block);
    _ = try f.control.controlTick(rt.max_control_drain);
    f.advance(frame + 1);
    try f.expectSuccess(block);
}

test "TASK012 graph source clock exact stop and clock discontinuity retain held DSP value" {
    for ([_]bool{ false, true }) |seek| {
        const f = try Fixture.create(64, false, false, true);
        defer f.close() catch unreachable;
        const frame = try f.frame();
        const installed = try f.install(frame, 512, 0);
        f.advance(frame + 1);
        const stop_at = frame + 192;
        const operation: rt.ScheduledPayload = if (seek) .{ .group_seek = .{ .group = f.group, .cursor = 0 } } else .{ .graph_source_program_stop = .{ .group = f.group, .program = installed.payload.graph_source_program.program } };
        const block = try f.submit(&.{command(3, 0, stop_at, operation)});
        f.advance(stop_at);
        const held: f32 = 1 - @as(f32, 191) / 512;
        for (0..8) |_| try expectBits(0.125 * held, f.sample());
        const result = (try f.control.graphProgramResult(installed.payload.graph_source_program.program)).?;
        try std.testing.expectEqual(if (seek) gc.Reason.clock_discontinuity else gc.Reason.stopped, result.reason);
        try std.testing.expectEqual(stop_at, result.frame);
        try f.expectSuccess(block);
    }
}

test "TASK012 graph source clock recording marks incomplete without fabricating old graph ramp records" {
    const f = try Fixture.create(64, false, false, true);
    defer f.close() catch unreachable;
    const sink = try a.create(rt.MusicGroupTrace);
    defer a.destroy(sink);
    sink.* = .{};
    f.renderer.music_trace = sink;
    defer f.renderer.music_trace = null;
    const frame = try f.frame();
    const installed = try f.install(frame, 1, 0);
    f.advance(frame);
    try expectBits(0.125, f.sample());
    try expectBits(0, f.sample());
    try std.testing.expectError(error.IncompleteTrace, sink.requireComplete());
    try std.testing.expectEqual(gc.Reason.completed, (try f.control.graphProgramResult(installed.payload.graph_source_program.program)).?.reason);
}

test "TASK012 graph source clock budget includes exact retained and producer-copy coexistence bytes" {
    const f = try Fixture.create(64, false, false, true);
    defer f.close() catch unreachable;
    const frame = try f.frame();
    const payload = try f.prepare(frame, .{ .frames = 8 }, .{ .channel_trim = &.{.{ .channel = 0, .gain = 0 }} }, null, null);
    const usage = (try f.control.graphProgramUsage()).?;
    const copies = @sizeOf(gc.spans.TrackDesc) + @sizeOf(gc.spans.Span) + @sizeOf(gc.Write);
    try std.testing.expectEqual(usage.retained_metadata_bytes + copies, usage.last_prepare_peak_bytes);
    try std.testing.expect(usage.retained_metadata_bytes > @sizeOf(gr.Manager));
    try std.testing.expectEqual(@as(usize, 1), usage.reserved_stop_credits);
    try f.control.releaseGraphSourceProgram(payload.graph_source_program.program);
    try std.testing.expectEqual(usage.retained_metadata_bytes - copies, (try f.control.graphProgramUsage()).?.retained_metadata_bytes);
}

test "TASK012 graph source musical ramp crosses real tempo boundary and is callback invariant" {
    var grid = try tempo.compile(a, .{ .header = .{ .ppq = 24 }, .regions = &.{ .{ .start_tick = 0, .end_tick = 2, .start_milli_bpm = 120000, .end_milli_bpm = 120000 }, .{ .start_tick = 2, .end_tick = 8, .start_milli_bpm = 60000, .end_milli_bpm = 60000 } }, .meters = &.{.{ .numerator = 6, .denominator = 8 }} }, .{});
    defer grid.deinit();
    const map = try grid.map();
    var reference: ?[]f32 = null;
    defer if (reference) |pcm| a.free(pcm);
    for ([_]usize{ 1, 7, 257 }) |chunk| {
        const f = try Fixture.create(@intCast(map.tempo.total_frames), false, false, false);
        defer f.close() catch unreachable;
        const frame = try f.frame();
        const anchor = try f.control.graphProgramAnchor(f.group, frame, 1, 1, null);
        try std.testing.expect(anchor.cursor < 1000);
        const payload = try f.prepare(frame, .{ .quarter_beats = .{ .numerator = 1, .denominator = 8 } }, .{ .channel_trim = &.{.{ .channel = 0, .gain = 0 }} }, null, map);
        const program = payload.graph_source_program.program;
        _ = try f.submit(&.{command(2, 0, frame, payload)});
        // Independent grid arithmetic: tick lengths 1000 before tick2, 2000
        // thereafter. 1/8 quarter is exactly three ticks at ppq24, also in6/8.
        const duration = 4000 + anchor.cursor;
        const output = try a.alloc(f32, @intCast(duration + 1));
        defer a.free(output);
        f.advance(frame);
        var cursor: usize = 0;
        while (cursor < output.len) {
            const n = @min(chunk, output.len - cursor);
            f.renderer.render(output[cursor..][0..n], @intCast(n), 1);
            cursor += n;
        }
        const tick0 = @as(f64, @floatFromInt(anchor.cursor)) / 1000;
        for (output, 0..) |sample, i| {
            const source = anchor.cursor + i;
            const tick = if (source <= 2000) @as(f64, @floatFromInt(source)) / 1000 else 2 + @as(f64, @floatFromInt(source - 2000)) / 2000;
            const expected = 0.125 * (1 - std.math.clamp((tick - tick0) / 3, 0, 1));
            // Analytic f64 reference versus represented f32 span arithmetic.
            // Endpoints below are bit-exact; this is not an endpoint tolerance.
            try std.testing.expectApproxEqAbs(expected, @as(f64, sample), 0.0000002);
        }
        try expectBits(0.125, output[0]);
        try expectBits(0, output[output.len - 1]);
        if (reference) |prior| try std.testing.expectEqualSlices(f32, prior, output) else reference = try a.dupe(f32, output);
        const result = (try f.control.graphProgramResult(program)).?;
        try std.testing.expectEqual(frame + duration, result.frame);
        try std.testing.expectEqual(duration, result.elapsed_source_frames);
        try std.testing.expectEqual(@as(u32, 0), result.value_bits[0]);
    }
}

test "TASK012 graph source musical loop and rounded instant use actual shared source coordinate" {
    var grid = try tempo.compile(a, .{ .header = .{ .ppq = 9600, .loop_present = 1, .loop_end_tick = 1200 }, .regions = &.{.{ .start_tick = 0, .end_tick = 1200, .start_milli_bpm = 1000000, .end_milli_bpm = 1000000 }}, .meters = &.{.{ .numerator = 1, .denominator = 32 }} }, .{});
    defer grid.deinit();
    const map = try grid.map();
    for ([_]u64{ 1, 100 }) |denominator| {
        const f = try Fixture.create(@intCast(map.tempo.total_frames), false, false, true);
        defer f.close() catch unreachable;
        const frame = try f.frame();
        const payload = try f.prepare(frame, .{ .quarter_beats = .{ .numerator = 1, .denominator = denominator } }, .{ .effect_sends = &.{.{ .send_id = 8001, .gain = 0 }} }, null, map);
        const block = try f.submit(&.{command(2, 0, frame, payload)});
        f.advance(frame);
        const slot = try f.control.graph_clock_manager.?.get(payload.graph_source_program.program);
        const duration = slot.desc.progress.tracks[0].source_endpoint;
        // Constant tempo: one quarter is2880 frames; source loop is360 frames.
        try std.testing.expectEqual(if (denominator == 1) @as(u64, 2880) else 29, duration);
        for (0..duration + 1) |_| _ = f.sample();
        const result = (try f.control.graphProgramResult(payload.graph_source_program.program)).?;
        try std.testing.expectEqual(frame + duration, result.frame);
        try std.testing.expectEqual(@as(u32, 0), result.value_bits[0]);
        try f.expectSuccess(block);
    }
    // Less than half a frame rounds to the existing compiler's instant result.
    const f = try Fixture.create(@intCast(map.tempo.total_frames), false, false, true);
    defer f.close() catch unreachable;
    const frame = try f.frame();
    const payload = try f.prepare(frame, .{ .quarter_beats = .{ .numerator = 1, .denominator = 100000 } }, .{ .effect_sends = &.{.{ .send_id = 8001, .gain = 0 }} }, null, map);
    _ = try f.submit(&.{command(2, 0, frame, payload)});
    f.advance(frame);
    try expectBits(0, f.sample());
    try std.testing.expectEqual(frame, (try f.control.graphProgramResult(payload.graph_source_program.program)).?.frame);
}

test "TASK012 graph source real streaming ring is consumed exactly once per shared frame" {
    try @import("layer_graph_source_fixture.zig").realStreamingSharedFrameCase(mix);
}

test "TASK012 graph source emergency-enabled preparation fails closed before allocation or lane lookup" {
    const f = try Fixture.create(64, false, false, true);
    defer f.close() catch unreachable;
    const group = try f.control.prepareMusicGroup(.{ .segment = 2, .generation = 1, .layout = ch.mono, .layers = &.{.{ .owner = &f.owner, .layout = ch.mono, .generation = 1, .authored = .{ .layer_id = 500 } }}, .emergency = .{ .segment = 99, .layout = ch.mono, .layers = &.{.{ .owner = &f.owner, .layout = ch.mono, .generation = 1 }} } }, ch.mono, 48000);
    const before = try f.control.busResourceUsage();
    const frame = try f.frame();
    const anchor = try f.control.graphProgramAnchor(f.group, frame, 1, 1, null);
    var failing = std.testing.FailingAllocator.init(a, .{ .fail_index = 0 });
    try std.testing.expectError(error.InvalidLayerLane, f.control.prepareGraphSourceProgram(failing.allocator(), .{ .graph = f.graph, .group = group, .ordinal = 0, .stable_layer_id = 500, .anchor = anchor, .duration = .{ .frames = 8 }, .targets = &.{.{ .target = .{ .channel_gain = .{ .bus = 10, .channel = 0 } }, .value = 0 }} }));
    try std.testing.expectEqual(@as(usize, 0), failing.alloc_index);
    try std.testing.expectEqualDeep(before, try f.control.busResourceUsage());
    try std.testing.expect((try f.control.graphProgramUsage()) == null);
    try f.control.releaseMusicGroup(group);
}

test "TASK012 graph source stale anchor rejects entire phase before gain seek or target mutation" {
    const f = try Fixture.create(64, false, false, true);
    defer f.close() catch unreachable;
    const frame = try f.frame();
    const payload = try f.prepare(frame, .{ .frames = 8 }, .{ .channel_trim = &.{.{ .channel = 0, .gain = 0 }} }, null, null);
    var gain = command(2, 0, frame, .{ .group_gain = .{ .group = f.group, .gain = 0.5, .ramp_frames = 0 } });
    var seek = command(2, 0, frame, .{ .group_seek = .{ .group = f.group, .cursor = 1 } });
    var install = command(2, 0, frame, payload);
    gain.ordinal = 0;
    seek.ordinal = 1;
    install.ordinal = 2;
    seek.identity.command_id = 2;
    install.identity.command_id = 3;
    const block = try f.submit(&.{ gain, seek, install });
    f.advance(frame);
    try expectBits(0.125, f.sample());
    const result = (try f.control.scheduleResult(block)).?;
    for (result.receipts[0..result.count]) |receipt| try std.testing.expectEqual(scheduler.trace.Reason.stale_epoch, receipt.reason);
    try f.control.releaseSchedule(block);
    const rejected = (try f.control.graphProgramResult(payload.graph_source_program.program)).?;
    try std.testing.expectEqual(gc.Reason.install_rejected, rejected.reason);
    try std.testing.expectEqual(@as(u8, 0), rejected.count);
}

test "TASK012 graph source explicit seek rebase binds post-phase clock with actual DSP seed" {
    const f = try Fixture.create(64, false, false, true);
    defer f.close() catch unreachable;
    const frame = try f.frame();
    const rebase: rt.ControlRuntime.LayerProgramRebase = .{ .seek = 1 };
    const anchor = try f.control.graphProgramAnchor(f.group, frame, 1, 2, rebase);
    const payload = (try f.binding.prepareSourceClock(f.control, a, .{ .channel_trim = &.{.{ .channel = 0, .gain = 0 }} }, .{ .anchor = anchor, .duration = .{ .frames = 4 }, .rebase = rebase })).?;
    var seek = command(2, 0, frame, .{ .group_seek = .{ .group = f.group, .cursor = 1 } });
    var install = command(2, 0, frame, payload);
    seek.ordinal = 0;
    install.ordinal = 1;
    install.identity.command_id = 2;
    const block = try f.submit(&.{ seek, install });
    f.advance(frame);
    for (0..5) |k| try expectBits(0.125 * mix(1, 0, k, 4), f.sample());
    try f.expectSuccess(block);
    try std.testing.expectEqual(frame + 4, (try f.control.graphProgramResult(payload.graph_source_program.program)).?.frame);
    try std.testing.expectEqual(@as(u64, 6), (try f.control.musicVoiceObservation(f.group)).cursor);
}

test "TASK012 graph source unsupported fields aliases and too-small component budgets allocate nothing" {
    const f = try Fixture.create(64, true, false, true);
    defer f.close() catch unreachable;
    const frame = try f.frame();
    const anchor = try f.control.graphProgramAnchor(f.group, frame, 1, 1, null);
    var failing = std.testing.FailingAllocator.init(a, .{ .fail_index = 0 });
    try std.testing.expectError(error.UnsupportedField, f.binding.prepareSourceClock(f.control, failing.allocator(), .{ .filter_bypass = false }, .{ .anchor = anchor, .duration = .{ .frames = 2 } }));
    try std.testing.expectError(error.ConflictingWriters, f.binding.prepareSourceClock(f.control, failing.allocator(), .{ .channel_trim = &.{ .{ .channel = 0, .gain = 0 }, .{ .channel = 0, .gain = 1 } } }, .{ .anchor = anchor, .duration = .{ .frames = 2 } }));
    try std.testing.expectError(error.GraphProgramBudgetExceeded, f.binding.prepareSourceClock(f.control, failing.allocator(), .{ .channel_trim = &.{.{ .channel = 0, .gain = 0 }} }, .{ .anchor = anchor, .duration = .{ .frames = 2 }, .profile = .{ .metadata_bytes = 1 } }));
    try std.testing.expectEqual(@as(usize, 0), failing.alloc_index);
    try std.testing.expect((try f.control.graphProgramUsage()) == null);
}

test "TASK012 graph source reserved stop remains publishable with ordinary ingress full" {
    const f = try Fixture.create(64, false, false, true);
    defer f.close() catch unreachable;
    const frame = try f.frame();
    const installed = try f.install(frame, 100000, 0);
    f.advance(frame + 1);
    const stop_at = try f.frame();
    for (0..rt.normal_command_capacity) |_| try f.control.submitBus(.{ .bus = .sfx, .gain = 1, .ramp_frames = 0 });
    try std.testing.expectError(error.CommandQueueFull, f.control.submitBus(.{ .bus = .sfx, .gain = 1, .ramp_frames = 0 }));
    const block = try f.control.prepareSchedule(stop_at, stop_at + 1, &.{command(3, 0, stop_at, .{ .graph_source_program_stop = .{ .group = f.group, .program = installed.payload.graph_source_program.program } })});
    try f.control.submitSchedule(block);
    for (0..12) |_| _ = try f.control.controlTick(rt.max_control_drain);
    f.advance(stop_at + 1);
    try f.expectSuccess(block);
    try std.testing.expectEqual(gc.Reason.stopped, (try f.control.graphProgramResult(installed.payload.graph_source_program.program)).?.reason);
}

test "TASK012 graph source installation samples running graph ramp actual state before graph next" {
    const f = try Fixture.create(64, false, false, true);
    defer f.close() catch unreachable;
    const first = try f.frame();
    const raw = (try f.binding.prepareTarget(f.control, .{ .channel_trim = &.{.{ .channel = 0, .gain = 0 }} }, .{ .graph_frames = 512 })).?;
    const raw_block = try f.submit(&.{command(2, 0, first, raw)});
    f.advance(first + 1);
    try f.expectSuccess(raw_block);
    try f.control.releaseSchedule(raw_block);
    const frame = first + 256;
    const payload = try f.prepare(frame, .{ .frames = 4 }, .{ .channel_trim = &.{.{ .channel = 0, .gain = 0.25 }} }, null, null);
    const block = try f.submit(&.{command(3, 0, frame, payload)});
    f.advance(frame);
    // The old graph-domain ramp advanced at first. Last output was its256th
    // step, exactly0.5. Source capture0 must not advance it for a257th step.
    for (0..5) |k| try expectBits(0.125 * mix(0.5, 0.25, k, 4), f.sample());
    try f.expectSuccess(block);
}

test "TASK012 graph source resident virtual to real change preserves the shared clock" {
    const f = try Fixture.create(64, false, true, true);
    defer f.close() catch unreachable;
    const hold: u64 = rt.virtual_voice.releaseProfile().minimum_hold_frames;
    const duration = hold + 512;
    const frame = try f.frame();
    const installed = try f.install(frame, duration, 0);
    f.advance(frame);
    const before = try f.control.musicVoiceObservation(f.group);
    f.advance(frame + hold);
    _ = try f.control.controlTick(rt.max_control_drain);
    const held = try f.control.musicVoiceObservation(f.group);
    try std.testing.expectEqual(hold, held.frame - before.frame);
    try std.testing.expectEqual(hold, held.loop_epoch * 64 + held.cursor - (before.loop_epoch * 64 + before.cursor));
    try std.testing.expectEqual(rt.virtual_voice.State.virtual, held.layers[0].state);
    try std.testing.expectEqual(@as(u64, 0), held.layers[0].sample_reads);
    // Preserve the default minimum hold and use the actual post-render frontier.
    const at = try f.frame();
    try std.testing.expect(at - held.layers[0].last_change_frame >= hold);
    try std.testing.expect(at - frame < duration);
    const change = try f.control.prepareMusicLayerState(f.group, 0, .real, at);
    const block = try f.submit(&.{command(3, 0, at, .{ .group_layer = .{ .group = f.group, .change = change } })});
    f.advance(at);
    try expectBits(0.125 * mix(1, 0, at - frame, duration), f.sample());
    f.advance(frame + duration + 1);
    const result = (try f.control.graphProgramResult(installed.payload.graph_source_program.program)).?;
    try std.testing.expectEqual(gc.Reason.completed, result.reason);
    try std.testing.expectEqual(frame + duration, result.frame);
    try std.testing.expectEqual(duration, result.elapsed_source_frames);
    try std.testing.expectEqual(@as(u32, @bitCast(@as(f32, 0))), result.value_bits[0]);
    try f.expectSuccess(block);
}

test "TASK012 graph source pending first install cannot affect a replacement incarnation" {
    try @import("layer_graph_source_fixture.zig").pendingReplacementCase(false);
}
test "TASK012 graph source pending successor cannot cross an active predecessor replacement" {
    try @import("layer_graph_source_fixture.zig").pendingReplacementCase(true);
}
test "TASK012 graph source failed replacement admission leaves original ownership eligible" {
    try @import("layer_graph_source_fixture.zig").failedReplacementCase(false);
}
test "TASK012 graph source failed replacement phase leaves original ownership eligible" {
    try @import("layer_graph_source_fixture.zig").failedReplacementCase(true);
}
test "TASK012 graph source sticky ownership survives replacement override clearing ABA" {
    try @import("layer_graph_source_fixture.zig").replacementAbaCase();
}
test "TASK012 graph source naturally completed predecessor permits a fresh original-source rebase" {
    const f = try Fixture.create(64, false, false, true);
    defer f.close() catch unreachable;
    const first = try f.frame();
    const installed = try f.install(first, 4, 0.5);
    const prior = installed.payload.graph_source_program.program;
    f.advance(first + 5);
    try std.testing.expectEqual(gc.Reason.completed, (try f.control.graphProgramResult(prior)).?.reason);
    const at = try f.frame();
    const payload = try f.prepare(at, .{ .frames = 4 }, .{ .channel_trim = &.{.{ .channel = 0, .gain = 0.25 }} }, prior, null);
    const block = try f.submit(&.{command(3, 0, at, payload)});
    f.advance(at);
    for (0..5) |k| try expectBits(0.125 * mix(0.5, 0.25, k, 4), f.sample());
    try f.expectSuccess(block);
    try std.testing.expectEqual(gc.Reason.completed, (try f.control.graphProgramResult(prior)).?.reason);
    try std.testing.expectEqual(gc.Reason.completed, (try f.control.graphProgramResult(payload.graph_source_program.program)).?.reason);
}

test "TASK012 graph source prepared unbound program cannot be admitted after replacement" {
    try @import("layer_graph_source_fixture.zig").lateBindAfterReplacementCase();
}

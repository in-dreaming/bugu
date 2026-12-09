const std = @import("std");
const audio = @import("bugu_audio");
const runtime = audio.runtime;
const scheduler = @import("sme-scheduler");
const channels = @import("sme-channels");
const layers = @import("sme-layers");
const c = @import("sme-layer-contract");
const timeline = @import("sme-layer-timeline");
const tempo = @import("sme-tempo");
const s = @import("sme-bank").schema;
const a = std.testing.allocator;
const curve_table = [_]s.Curve{.{ .key = .{ .id = 70 }, .points = .{ .first = 0, .count = 2 } }};
const curve_points = [_]s.CurvePoint{ .{ .position = 0, .value = 0 }, .{ .position = 1, .value = 1 } };
fn binding(i: usize) layers.Binding {
    return .{ .layer = .{ .key = .{ .id = 100 + i }, .gain_curve = 0 }, .ordinal = @intCast(i) };
}
fn token(plan: u64, frame: u64) scheduler.CommandIdentity {
    return .{ .command_id = 1, .token = .{ .context = @enumFromInt(1), .transport_epoch = @enumFromInt(1), .plan_id = @enumFromInt(plan), .plan_epoch = @enumFromInt(1), .phase_id = @enumFromInt(1), .asset_generation = @enumFromInt(1) }, .phase_order = 0, .execute_frame = frame, .group_id = 1 };
}
fn request(plan: u64, frame: u64) layers.Request {
    return .{ .execute_frame = frame, .plan_id = plan, .input_order = plan, .bank_generation = 1 };
}
fn submit(control: *runtime.ControlRuntime, plan: u64, frame: u64, payload: runtime.ScheduledPayload) !scheduler.Handle {
    const handle = try control.prepareSchedule(frame, frame + 1, &.{.{ .identity = token(plan, frame), .payload = payload }});
    try control.submitSchedule(handle);
    _ = try control.controlTick(runtime.max_control_drain);
    return handle;
}
const Fixture = struct {
    control: *runtime.ControlRuntime,
    renderer: runtime.RuntimeRenderer,
    owner: runtime.SampleOwner,
    group: runtime.GroupHandle,
    // Owner address is stable only after the fixture itself is allocated.
    fn create(count: usize) !*Fixture {
        return createWithRate(count, 48_000);
    }
    fn createWithRate(count: usize, rate: u32) !*Fixture {
        const self = try a.create(Fixture);
        errdefer a.destroy(self);
        self.control = try runtime.ControlRuntime.create(a);
        errdefer a.destroy(self.control);
        self.owner = try runtime.SampleOwner.init(&.{ 0.125, 0.125, 0.125, 0.125 });
        var sources: [16]runtime.MusicGroupLayer = undefined;
        for (sources[0..count], 0..) |*source, i| source.* = .{ .owner = &self.owner, .layout = channels.mono, .sample_rate = rate, .generation = 1, .authored = .{ .layer_id = 100 + i } };
        self.group = try self.control.prepareMusicGroup(.{ .segment = 1, .generation = 1, .layout = channels.mono, .layers = sources[0..count], .loop = .{ .start = 0, .end = 4 } }, channels.mono, rate);
        self.renderer = try runtime.RuntimeRenderer.initWithLayout(self.control, rate, channels.mono);
        const start = try submit(self.control, 1, 0, .{ .group_start = .{ .group = self.group } });
        self.advance(64);
        _ = (try self.control.scheduleResult(start)).?;
        try self.control.releaseSchedule(start);
        return self;
    }
    fn controller(self: *Fixture, bindings: []const layers.Binding, profile: c.Profile) !layers.LayerController {
        return layers.LayerController.init(a, .{ .group = self.group, .bank_generation = 1 }, bindings, &curve_table, &curve_points, .{}, profile);
    }
    fn advance(self: *Fixture, end: u64) void {
        var buffer: [64]f32 = undefined;
        while (self.renderer.renderFrame() < end) {
            const n: u32 = @intCast(@min(64, end - self.renderer.renderFrame()));
            self.renderer.render(buffer[0..n], n, 1);
        }
    }
    fn sample(self: *Fixture) f32 {
        var output: [1]f32 = undefined;
        self.renderer.render(&output, 1, 1);
        return output[0];
    }
    fn destroy(self: *Fixture) !void {
        if (self.renderer.musicGroup(self.group).?.state == .playing) {
            const frame = try self.control.earliestPlanFrame();
            const stop = try submit(self.control, 9000, frame, .{ .group_stop = .{ .group = self.group, .release_frames = 0 } });
            self.advance(frame + 1);
            _ = (try self.control.scheduleResult(stop)).?;
            try self.control.releaseSchedule(stop);
        }
        _ = try self.control.controlTick(runtime.max_control_drain);
        try self.control.releaseMusicGroup(self.group);
        self.owner.retire();
        try self.control.destroy();
        try std.testing.expect(self.owner.canDestroy());
        a.destroy(self.control);
        a.destroy(self);
    }
};
fn region(start: u64, end: u64, bpm: u32) s.TempoSpan {
    return .{ .start_tick = start, .end_tick = end, .start_milli_bpm = bpm, .end_milli_bpm = bpm, .curve = .constant };
}

test "TASK012 complete field presence distinguishes explicit false zero and empty from inherit" {
    try std.testing.expectEqual(@as(c.FieldMask, 0), (c.LayerTarget{}).present());
    try std.testing.expectEqual(c.bit(.gain), (c.LayerTarget{ .gain = 0 }).present());
    try std.testing.expectEqual(c.bit(.active) | c.bit(.channel_trim) | c.bit(.filter_bypass), (c.LayerTarget{ .active = false, .channel_trim = &.{}, .filter_bypass = false }).unsupported());
    try std.testing.expect(!c.full_controller_implemented);
    try std.testing.expectEqual(@as(c.FieldMask, 0), (c.LayerTarget{ .gain = 1, .attack = .{ .frames = 0 }, .release = .{ .quarter_beats = .{ .numerator = 1, .denominator = 2 } } }).unsupported());
}

test "TASK012 numeric curve binding owns source and normalization clamps only finite inputs" {
    var source_curves = curve_table;
    var source_points = curve_points;
    var source_bindings = [_]layers.Binding{binding(0)};
    source_bindings[0].input_minimum = -10;
    source_bindings[0].input_maximum = 10;
    var controller = try layers.LayerController.init(a, .{ .group = .{ .index = 0, .generation = 1 }, .bank_generation = 1 }, &source_bindings, &source_curves, &source_points, .{}, .{});
    defer controller.deinit() catch unreachable;
    source_points[1].value = 4;
    source_curves[0].points.count = 0;
    source_bindings[0].layer.key.id = 999;
    var result: [1]layers.Update = undefined;
    try std.testing.expectEqual(@as(f32, 0.5), (try controller.evaluate(0, &result))[0].target.gain.?);
    try std.testing.expectEqual(@as(u64, 100), result[0].layer_id);
    try std.testing.expectEqual(@as(f32, 0), (try controller.evaluate(-100, &result))[0].target.gain.?);
    try std.testing.expectEqual(@as(f32, 1), (try controller.evaluate(100, &result))[0].target.gain.?);
    try std.testing.expectError(error.NonFiniteInput, controller.evaluate(std.math.nan(f64), &result));
    try std.testing.expectError(error.NonFiniteInput, controller.evaluate(std.math.inf(f64), &result));
}

test "TASK012 rejects ambiguous writer bindings bad ranges and finite out of range output" {
    const instance: layers.Instance = .{ .group = .{ .index = 0, .generation = 1 }, .bank_generation = 1 };
    try std.testing.expectError(error.ConflictingWriters, layers.LayerController.init(a, instance, &.{ binding(0), binding(0) }, &curve_table, &curve_points, .{}, .{}));
    var bad = binding(0);
    bad.input_maximum = 0;
    try std.testing.expectError(error.InvalidInputRange, layers.LayerController.init(a, instance, &.{bad}, &curve_table, &curve_points, .{}, .{}));
    const out = [_]s.CurvePoint{ .{ .position = 0, .value = -1 }, .{ .position = 1, .value = 5 } };
    try std.testing.expectError(error.InvalidGain, layers.LayerController.init(a, instance, &.{binding(0)}, &curve_table, &out, .{}, .{}));
    bad = binding(0);
    bad.output_policy = .clamp;
    var controller = try layers.LayerController.init(a, instance, &.{bad}, &curve_table, &out, .{}, .{});
    defer controller.deinit() catch unreachable;
    var result: [1]layers.Update = undefined;
    try std.testing.expectEqual(@as(f32, 0), (try controller.evaluate(0, &result))[0].target.gain.?);
    try std.testing.expectEqual(@as(f32, 4), (try controller.evaluate(1, &result))[0].target.gain.?);
    try std.testing.expectEqual(@as(f32, 2), (try controller.evaluate(0.5, &result))[0].target.gain.?);
}

test "TASK012 frame timeline checked bounds instant and explicit primitive subdivision" {
    const instant = try timeline.compile(100, 0, 1, .{ .frames = 0 }, null, 32);
    try std.testing.expectEqual(@as(u16, 1), instant.count);
    try std.testing.expectEqual(@as(f32, 1), instant.spans[0].valueAt(100));
    const long = try timeline.compile(0, 0, 1, .{ .frames = @as(u64, std.math.maxInt(u32)) + 5 }, null, 32);
    try std.testing.expectEqual(@as(u16, 2), long.count);
    try std.testing.expectEqual(std.math.maxInt(u32), long.spans[0].frames());
    try std.testing.expectEqual(@as(u32, 5), long.spans[1].frames());
    try std.testing.expectError(error.TimelineBudgetExceeded, timeline.compile(0, 0, 1, .{ .frames = @as(u64, std.math.maxInt(u32)) + 5 }, null, 1));
    try std.testing.expectError(error.UnsafeFrameRange, timeline.compile(std.math.maxInt(u64) - 3, 0, 1, .{ .frames = 8 }, null, 32));
    try std.testing.expectError(error.UnsafeFrameRange, timeline.compile(std.math.maxInt(u64) - 3, 0, 1, .{ .frames = 0 }, null, 32));
}

test "TASK012 quarter spans use actual constant tempo boundaries and musical progress" {
    var compiled = try tempo.compile(a, .{ .regions = &.{ region(0, 960, 120000), region(960, 1920, 60000) } }, .{});
    defer compiled.deinit();
    const spans = try timeline.compile(256, 0, 1, .{ .quarter_beats = .{ .numerator = 2, .denominator = 1 } }, .{ .map = try compiled.map(), .tick = 0 }, 32);
    try std.testing.expectEqual(@as(u16, 2), spans.count);
    try std.testing.expectEqual(@as(u64, 24256), spans.spans[0].end_frame);
    try std.testing.expectEqual(@as(f32, 0.5), spans.spans[0].to);
    try std.testing.expectEqual(@as(u64, 72256), spans.spans[1].end_frame);
    try std.testing.expectApproxEqAbs(@as(f32, 0.625), spans.spans[1].valueAt(36256), 0.000001);
    try std.testing.expectError(error.TimelineBudgetExceeded, timeline.compile(0, 0, 1, .{ .quarter_beats = .{ .numerator = 2, .denominator = 1 } }, .{ .map = try compiled.map(), .tick = 0 }, 1));
}

test "TASK012 six eighth pulse is not a quarter and supported fractional quarters retain ticks" {
    var compiled = try tempo.compile(a, .{ .regions = &.{region(0, 2880, 120000)}, .meters = &.{.{ .numerator = 6, .denominator = 8 }} }, .{});
    defer compiled.deinit();
    const map = try compiled.map();
    try std.testing.expectEqual(@as(u64, 36000), (try map.strictNext(.beat, 0, .{ .earliest_submit_frame = 0 })).frame);
    const quarter = try timeline.compile(0, 0, 1, .{ .quarter_beats = .{ .numerator = 1, .denominator = 1 } }, .{ .map = map, .tick = 0 }, 32);
    try std.testing.expectEqual(@as(u64, 24000), quarter.spans[0].end_frame);
    const half = try timeline.compile(0, 0, 1, .{ .quarter_beats = .{ .numerator = 1, .denominator = 2 } }, .{ .map = map, .tick = 240 }, 32);
    try std.testing.expectEqual(@as(u64, 12000), half.spans[0].end_frame);
    try std.testing.expectError(error.UnsupportedFractionalTick, timeline.compile(0, 0, 1, .{ .quarter_beats = .{ .numerator = 1, .denominator = 7 } }, .{ .map = map, .tick = 0 }, 32));
    try std.testing.expectError(error.InvalidDuration, timeline.compile(0, 0, 1, .{ .quarter_beats = .{ .numerator = 1, .denominator = 0 } }, .{ .map = map, .tick = 0 }, 32));
}

test "TASK012 varying tempo and collapsed internal knots are explicit unsupported results" {
    var compiled = try tempo.compile(a, .{ .regions = &.{.{ .start_tick = 0, .end_tick = 3840, .start_milli_bpm = 60000, .end_milli_bpm = 120000, .curve = .linear_seconds }} }, .{});
    defer compiled.deinit();
    try std.testing.expectError(error.UnsupportedTempoAutomation, timeline.compile(0, 0, 1, .{ .quarter_beats = .{ .numerator = 1, .denominator = 1 } }, .{ .map = try compiled.map(), .tick = 0 }, 32));
    var fast = try tempo.compile(a, .{ .header = .{ .ppq = 9600 }, .regions = &.{region(0, 38400, 1000000)} }, .{});
    defer fast.deinit();
    const tiny = try timeline.compile(0, 0, 1, .{ .quarter_beats = .{ .numerator = 1, .denominator = 9600 } }, .{ .map = try fast.map(), .tick = 0 }, 32);
    try std.testing.expect(tiny.rounded_instant);
    try std.testing.expectEqual(@as(u32, 0), tiny.spans[0].frames());
}

test "TASK012 real PCM obeys command frame endpoint receipts and no change suppression" {
    const f = try Fixture.create(1);
    defer f.destroy() catch unreachable;
    var b = binding(0);
    b.ramps.release = .{ .frames = 8 };
    var controller = try f.controller(&.{b}, .{});
    defer controller.deinit() catch unreachable;
    const submission = try controller.submitInput(f.control, 0, request(100, 256));
    try std.testing.expectEqual(@as(u16, 1), submission.scheduled.commands);
    try std.testing.expectEqual(@as(f32, 0), (try controller.state(100)).desired.gain);
    try std.testing.expectEqual(@as(f32, 1), (try controller.state(100)).effective.gain);
    _ = try f.control.controlTick(runtime.max_control_drain);
    f.advance(256);
    for (0..10) |offset| {
        const expected: f32 = if (offset < 8) 0.125 * (1 - @as(f32, @floatFromInt(offset)) / 8) else 0;
        try std.testing.expectEqual(expected, f.sample());
    }
    const polled = try controller.poll(f.control);
    try std.testing.expect(polled.complete);
    try std.testing.expectEqual(@as(u16, 1), polled.successful);
    try std.testing.expectEqual(@as(u64, 256), (try controller.state(100)).effective_frame);
    try std.testing.expectEqual(@as(f32, 0), (try controller.state(100)).effective.gain);
    for (0..1000) |_| try std.testing.expect((try controller.submitInput(f.control, -1, request(101, 512))) == .unchanged);
    try std.testing.expectEqual(@as(u64, 1), controller.submitted_commands);
    const observation = try f.control.musicVoiceObservation(f.group);
    try std.testing.expectEqual(@as(u64, 266 % 4), observation.cursor);
    try std.testing.expectEqual(@as(u64, 266), observation.layers[0].sample_reads);
}

test "TASK012 real PCM instant gain and two independent layer targets retain shared cursor" {
    const f = try Fixture.create(2);
    defer f.destroy() catch unreachable;
    var controller = try f.controller(&.{ binding(0), binding(1) }, .{});
    defer controller.deinit() catch unreachable;
    const submission = try controller.submitTargets(f.control, &.{ .{ .layer_id = 100, .target = .{ .gain = 0 } }, .{ .layer_id = 101, .target = .{ .gain = 0.5 } } }, request(100, 256));
    try std.testing.expectEqual(@as(u16, 2), submission.scheduled.commands);
    try std.testing.expectEqual(@as(u16, 1), submission.scheduled.phases);
    _ = try f.control.controlTick(runtime.max_control_drain);
    f.advance(255);
    try std.testing.expectEqual(@as(f32, 0.25), f.sample());
    try std.testing.expectEqual(@as(f32, 0.0625), f.sample());
    const polled = try controller.poll(f.control);
    try std.testing.expectEqual(@as(u16, 2), polled.successful);
    const observation = try f.control.musicVoiceObservation(f.group);
    try std.testing.expectEqual(observation.layers[0].sample_reads, observation.layers[1].sample_reads);
    try std.testing.expectEqual(@as(u64, 257), observation.layers[0].sample_reads);
    try std.testing.expectEqual(@as(f32, 0), observation.layers[0].gain);
    try std.testing.expectEqual(@as(f32, 0.5), observation.layers[1].gain);
}

test "TASK012 real midway retarget starts at current value and uses directional attack" {
    const f = try Fixture.create(1);
    defer f.destroy() catch unreachable;
    var b = binding(0);
    b.ramps = .{ .attack = .{ .frames = 256 }, .release = .{ .frames = 1024 } };
    var controller = try f.controller(&.{b}, .{});
    defer controller.deinit() catch unreachable;
    _ = try controller.submitInput(f.control, 0, request(100, 256));
    _ = try f.control.controlTick(runtime.max_control_drain);
    f.advance(512);
    try std.testing.expect((try controller.poll(f.control)).complete);
    _ = try controller.submitInput(f.control, 1, request(101, 768));
    _ = try f.control.controlTick(runtime.max_control_drain);
    f.advance(768);
    try std.testing.expectEqual(@as(f32, 0.0625), f.sample());
    f.advance(896);
    try std.testing.expectEqual(@as(f32, 0.09375), f.sample());
    f.advance(1024);
    try std.testing.expectEqual(@as(f32, 0.125), f.sample());
    try std.testing.expect((try controller.poll(f.control)).complete);
    try std.testing.expectEqual(@as(u64, 2), controller.submitted_commands);
}

test "TASK012 rejection receipt preserves previous effective target and desired remains visible" {
    const f = try Fixture.create(1);
    defer f.destroy() catch unreachable;
    var controller = try f.controller(&.{binding(0)}, .{});
    defer controller.deinit() catch unreachable;
    _ = try controller.submitInput(f.control, 0, request(100, 320));
    _ = try f.control.controlTick(runtime.max_control_drain);
    const stop = try submit(f.control, 200, 256, .{ .group_stop = .{ .group = f.group, .release_frames = 0 } });
    f.advance(321);
    _ = (try f.control.scheduleResult(stop)).?;
    try f.control.releaseSchedule(stop);
    const polled = try controller.poll(f.control);
    try std.testing.expectEqual(@as(u16, 1), polled.rejected);
    try std.testing.expect(polled.complete);
    const state = try controller.state(100);
    try std.testing.expectEqual(@as(f32, 0), state.desired.gain);
    try std.testing.expectEqual(@as(f32, 1), state.effective.gain);
    try std.testing.expectEqual(scheduler.trace.Reason.invalid_state, state.last_reason);
    try std.testing.expectEqual(@as(f32, 0), f.sample());
}

test "TASK012 unsupported fields stale generation and invalid gains fail before state publication" {
    const f = try Fixture.create(1);
    defer f.destroy() catch unreachable;
    var controller = try f.controller(&.{binding(0)}, .{});
    defer controller.deinit() catch unreachable;
    const invalid = [_]c.LayerTarget{ .{ .active = false }, .{ .audibility = 0 }, .{ .virtual_policy = .keep_real }, .{ .variant = 3 }, .{ .articulation = 4 }, .{ .channel_trim = &.{} }, .{ .filter_cutoff = 1000 }, .{ .filter_bypass = false }, .{ .effect_sends = &.{} }, .{ .bus_route = 5 }, .{ .protection_class = .optional }, .{ .retention_priority = 0 }, .{ .drop_rank = 0 } };
    for (invalid) |target| {
        try std.testing.expectError(error.UnsupportedField, controller.submitTargets(f.control, &.{.{ .layer_id = 100, .target = target }}, request(100, 256)));
        try std.testing.expectEqual(target.present(), controller.last_unsupported);
    }
    var stale = request(100, 256);
    stale.bank_generation = 2;
    try std.testing.expectError(error.StaleAssetGeneration, controller.submitInput(f.control, 0, stale));
    for ([_]f32{ -1, 5, std.math.nan(f32), std.math.inf(f32) }) |gain| try std.testing.expectError(error.InvalidGain, controller.submitTargets(f.control, &.{.{ .layer_id = 100, .target = .{ .gain = gain } }}, request(100, 256)));
    try std.testing.expectEqual(@as(u64, 0), controller.submitted_commands);
    try std.testing.expectEqual(@as(f32, 1), (try controller.state(100)).desired.gain);
    try std.testing.expectEqual(@as(f32, 0.125), f.sample());
}

test "TASK012 nine simultaneous writes reject as one transaction without partial gain change" {
    const f = try Fixture.create(9);
    defer f.destroy() catch unreachable;
    var bindings: [9]layers.Binding = undefined;
    for (&bindings, 0..) |*b, i| b.* = binding(i);
    var controller = try f.controller(&bindings, .{});
    defer controller.deinit() catch unreachable;
    try std.testing.expectError(error.TimelineBudgetExceeded, controller.submitInput(f.control, 0, request(100, 256)));
    try std.testing.expectEqual(@as(u64, 0), controller.submitted_commands);
    try std.testing.expect(controller.pending == null);
    for (controller.states[0..9]) |state| try std.testing.expectEqual(@as(f32, 1), state.desired.gain);
    f.advance(257);
    const observation = try f.control.musicVoiceObservation(f.group);
    for (observation.layers[0..9]) |layer| try std.testing.expectEqual(@as(f32, 1), layer.gain);
}

test "TASK012 bounded tempo schedule reaches actual PCM musical midpoint and endpoint" {
    const f = try Fixture.create(1);
    defer f.destroy() catch unreachable;
    var compiled = try tempo.compile(a, .{ .regions = &.{ region(0, 960, 120000), region(960, 1920, 60000) } }, .{});
    defer compiled.deinit();
    var b = binding(0);
    b.ramps.release = .{ .quarter_beats = .{ .numerator = 2, .denominator = 1 } };
    var controller = try f.controller(&.{b}, .{});
    defer controller.deinit() catch unreachable;
    var req = request(100, 256);
    req.musical = .{ .map = try compiled.map(), .tick = 0 };
    const submitted = try controller.submitInput(f.control, 0, req);
    try std.testing.expectEqual(@as(u16, 2), submitted.scheduled.phases);
    try std.testing.expectError(error.PendingAutomation, controller.submitInput(f.control, 0.25, request(101, 512)));
    try std.testing.expect((try controller.submitInput(f.control, 0, request(101, 512))) == .unchanged);
    _ = try f.control.controlTick(runtime.max_control_drain);
    f.advance(256);
    try std.testing.expectEqual(@as(f32, 0.125), f.sample());
    f.advance(24256);
    // Existing primitive accumulates f32 every source frame; M1 preserves it.
    try std.testing.expectApproxEqAbs(@as(f32, 0.0625), f.sample(), 0.0002);
    try std.testing.expect((try controller.poll(f.control)).complete);
    f.advance(72256);
    try std.testing.expectEqual(@as(f32, 0), f.sample());
    const observation = try f.control.musicVoiceObservation(f.group);
    try std.testing.expectEqual(@as(u64, 72257), observation.layers[0].sample_reads);
    try std.testing.expectEqual(@as(u64, 1), observation.cursor);
}

fn allocateController(allocator: std.mem.Allocator) !void {
    var controller = try layers.LayerController.init(allocator, .{ .group = .{ .index = 0, .generation = 1 }, .bank_generation = 1 }, &.{binding(0)}, &curve_table, &curve_points, .{}, .{});
    defer controller.deinit() catch unreachable;
    var result: [1]layers.Update = undefined;
    _ = try controller.evaluate(0.5, &result);
}
test "TASK012 all controller construction allocations roll back without leaks" {
    try std.testing.checkAllAllocationFailures(a, allocateController, .{});
}

test "TASK012 tempo budget and late prepare fail without accepted target or retained schedule" {
    const f = try Fixture.create(1);
    defer f.destroy() catch unreachable;
    var compiled = try tempo.compile(a, .{ .regions = &.{ region(0, 960, 120000), region(960, 1920, 60000) } }, .{});
    defer compiled.deinit();
    var b = binding(0);
    b.ramps.release = .{ .quarter_beats = .{ .numerator = 2, .denominator = 1 } };
    var controller = try f.controller(&.{b}, .{ .max_commands = 1 });
    defer controller.deinit() catch unreachable;
    var req = request(100, 256);
    req.musical = .{ .map = try compiled.map(), .tick = 0 };
    try std.testing.expectError(error.TimelineBudgetExceeded, controller.submitInput(f.control, 0, req));
    try std.testing.expectEqual(@as(f32, 1), (try controller.state(100)).desired.gain);
    try std.testing.expect(controller.pending == null);
    try std.testing.expectEqual(@as(u64, 0), controller.submitted_commands);
    // Frame 64 exists but is inside the production scheduler's safety frontier.
    try std.testing.expectError(error.LateCommand, controller.submitTargets(f.control, &.{.{ .layer_id = 100, .target = .{ .gain = 0, .release = .{ .frames = 0 } } }}, request(101, 64)));
    try std.testing.expectEqual(@as(u64, 0), controller.last_input_order);
    try std.testing.expect(controller.pending == null);
    try std.testing.expectEqual(@as(f32, 0.125), f.sample());
}

test "TASK012 terminal publication after empty receipt drain is retained until next reconciliation" {
    const f = try Fixture.create(1);
    defer f.destroy() catch unreachable;
    var controller = try f.controller(&.{binding(0)}, .{});
    defer controller.deinit() catch unreachable;
    _ = try controller.submitInput(f.control, 0, request(100, 256));
    _ = try f.control.controlTick(runtime.max_control_drain);
    controller.test_hook = .{
        .context = f,
        .call = struct {
            fn call(ptr: *anyopaque, stage: layers.TestStage) void {
                if (stage == .after_receipt_drain) {
                    const fixture: *Fixture = @ptrCast(@alignCast(ptr));
                    fixture.advance(257); // Real Render publishes the final receipt now.
                }
            }
        }.call,
    };
    const first = try controller.poll(f.control);
    try std.testing.expectEqual(@as(u16, 0), first.receipts);
    try std.testing.expect(!first.complete);
    try std.testing.expect(controller.pending != null);
    try std.testing.expectEqual(@as(f32, 1), (try controller.state(100)).effective.gain);
    controller.test_hook = null;
    const second = try controller.poll(f.control);
    try std.testing.expectEqual(@as(u16, 1), second.successful);
    try std.testing.expect(second.complete);
    try std.testing.expect(controller.pending == null);
    try std.testing.expectEqual(@as(f32, 0), (try controller.state(100)).effective.gain);
    try std.testing.expectEqual(@as(f32, 0), f.sample());
}

test "TASK012 full ingress submit failure and transient rollback release failure preserve all leases" {
    const f = try Fixture.create(1);
    defer f.destroy() catch unreachable;
    var controller = try f.controller(&.{binding(0)}, .{});
    defer controller.deinit() catch unreachable;
    for (0..runtime.normal_command_capacity) |_| try f.control.submitBus(.{ .bus = .music, .gain = 1, .ramp_frames = 0 });
    try std.testing.expectError(error.CommandQueueFull, f.control.submitBus(.{ .bus = .music, .gain = 1, .ramp_frames = 0 }));
    const references = f.owner.referenceCount();
    controller.test_hook = .{
        .context = f.control,
        .call = struct {
            fn call(ptr: *anyopaque, stage: layers.TestStage) void {
                if (stage == .after_rollback_cancel) {
                    const control: *runtime.ControlRuntime = @ptrCast(@alignCast(ptr));
                    // Inject one control-ownership conflict at the exact release,
                    // after a genuine failed submit and real local cancellation.
                    control.control_active.store(true, .release);
                }
            }
        }.call,
    };
    try std.testing.expectError(error.ConcurrentControl, controller.submitInput(f.control, 0, request(100, 256)));
    f.control.control_active.store(false, .release);
    controller.test_hook = null;
    try std.testing.expect(controller.rollback != null);
    try std.testing.expectError(error.RollbackPending, controller.submitInput(f.control, 0, request(101, 256)));
    try std.testing.expectEqual(@as(f32, 1), (try controller.state(100)).desired.gain);
    try std.testing.expectEqual(@as(u64, 0), controller.submitted_commands);
    try controller.retryRollback(f.control);
    try std.testing.expect(controller.rollback == null);
    try std.testing.expectEqual(references, f.owner.referenceCount());
    for (&f.control.scheduled.intents) |*intent| try std.testing.expectEqual(@as(u8, 0), intent.state.load(.acquire));
    var drained: usize = 0;
    while (drained < runtime.normal_command_capacity) {
        drained += try f.control.controlTick(runtime.max_control_drain);
        f.advance(f.renderer.renderFrame() + 64);
    }
    try std.testing.expectEqual(@as(usize, runtime.normal_command_capacity), drained);
    const frame = try f.control.earliestPlanFrame();
    _ = try controller.submitInput(f.control, 0, request(101, frame));
    _ = try f.control.controlTick(runtime.max_control_drain);
    f.advance(frame + 1);
    try std.testing.expect((try controller.poll(f.control)).complete);
    try std.testing.expectEqual(@as(f32, 0), f.sample());
}

test "TASK012 48kHz musical map rejects 44100 renderer without changing ordinary frame support" {
    const f = try Fixture.createWithRate(1, 44100);
    defer f.destroy() catch unreachable;
    var compiled = try tempo.compile(a, .{ .regions = &.{region(0, 3840, 120000)} }, .{});
    defer compiled.deinit();
    var b = binding(0);
    b.ramps.release = .{ .quarter_beats = .{ .numerator = 1, .denominator = 1 } };
    var controller = try f.controller(&.{b}, .{});
    defer controller.deinit() catch unreachable;
    var req = request(100, 256);
    req.musical = .{ .map = try compiled.map(), .tick = 0 };
    try std.testing.expectError(error.UnsupportedSampleRate, controller.submitInput(f.control, 0, req));
    try std.testing.expectEqual(@as(f32, 1), (try controller.state(100)).desired.gain);
    try std.testing.expectEqual(@as(u64, 0), controller.submitted_commands);
    _ = try controller.submitTargets(f.control, &.{.{ .layer_id = 100, .target = .{ .gain = 0, .release = .{ .frames = 8 } } }}, req);
    _ = try f.control.controlTick(runtime.max_control_drain);
    f.advance(256);
    try std.testing.expectEqual(@as(f32, 0.125), f.sample());
    f.advance(264);
    try std.testing.expectEqual(@as(f32, 0), f.sample());
    try std.testing.expect((try controller.poll(f.control)).complete);
}

test "TASK012 actual zero-frame internal constant-tempo knot rejects without dropping musical endpoint" {
    var compiled = try tempo.compile(a, .{ .header = .{ .ppq = 9600 }, .regions = &.{ region(0, 1, 1000000), region(1, 38400, 500000) } }, .{});
    defer compiled.deinit();
    const map = try compiled.map();
    try std.testing.expectEqual(@as(u64, 0), try map.frameAtTick(1));
    try std.testing.expectError(error.UnsupportedTempoAutomation, timeline.compile(0, 0, 1, .{ .quarter_beats = .{ .numerator = 1, .denominator = 1 } }, .{ .map = map, .tick = 0 }, 32));
}

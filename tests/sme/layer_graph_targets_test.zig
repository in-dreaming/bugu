const std = @import("std");
const audio = @import("bugu_audio");
const rt = audio.runtime;
const br = @import("sme-bus-runtime");
const ch = @import("sme-channels");
const scheduler = @import("sme-scheduler");
const layers = @import("sme-layer-graph-targets");
const a = std.testing.allocator;
fn command(index: u32, frame: u64, payload: rt.ScheduledPayload) rt.ScheduledCommand {
    return .{ .identity = .{ .command_id = index + 1, .token = .{ .context = @enumFromInt(1), .transport_epoch = @enumFromInt(1), .plan_id = @enumFromInt(1), .plan_epoch = @enumFromInt(1), .phase_id = @enumFromInt(index + 1), .asset_generation = @enumFromInt(1) }, .phase_order = index, .execute_frame = frame, .group_id = index + 1 }, .payload = payload };
}
// A failed assertion must not strand scheduled ownership or manufacture leak
// reports. This cleanup uses the actual shutdown/Render drain on failure paths.
fn cleanupRuntime(control: *rt.ControlRuntime, renderer: *rt.RuntimeRenderer, layout: ch.ChannelLayout) !void {
    try control.submitShutdown();
    _ = try control.controlTick(rt.max_control_drain);
    var scratch: [64 * 8]f32 = undefined;
    renderer.render(scratch[0 .. 64 * layout.count], 64, layout.count);
    _ = try control.controlTick(rt.max_control_drain);
    try control.destroy();
}
const Fixture = struct {
    control: *rt.ControlRuntime,
    renderer: *rt.RuntimeRenderer,
    owner: rt.SampleOwner,
    samples: [64 * 8]f32 = @splat(0.125),
    graph: br.Handle,
    group: rt.GroupHandle,
    layout: ch.ChannelLayout,
    fn create(layout: ch.ChannelLayout, filtered: bool) !*Fixture {
        const self = try a.create(Fixture);
        errdefer a.destroy(self);
        self.* = .{ .control = undefined, .renderer = undefined, .owner = undefined, .graph = undefined, .group = undefined, .layout = layout };
        self.control = try rt.ControlRuntime.create(a);
        errdefer a.destroy(self.control);
        self.owner = try rt.SampleOwner.init(self.samples[0 .. 64 * layout.count]);
        self.group = try self.control.prepareMusicGroup(.{ .segment = 1, .generation = 1, .layout = layout, .loop = .{ .start = 0, .end = 64 }, .layers = &.{ .{ .owner = &self.owner, .layout = layout, .generation = 1 }, .{ .owner = &self.owner, .layout = layout, .generation = 1 } } }, layout, 48000);
        self.owner.retire();
        self.graph = try self.control.prepareBusGraph(a, .{ .buses = &.{
            .{ .id = 1, .layout = layout },
            .{ .id = 10, .layout = layout, .effects = if (filtered) &.{.{ .id = 1001, .kind = .{ .lowpass_hz = 20000 } }} else &.{} },
            .{ .id = 20, .layout = layout },
            .{ .id = 99, .layout = layout },
        }, .audio_edges = &.{ .{ .id = 1, .source = 1, .destination = 99 }, .{ .id = 101, .source = 10, .destination = 99 }, .{ .id = 201, .source = 20, .destination = 99 } }, .output_bus = 99 }, .{}, .{ .music_bus = 1 });
        self.renderer = try a.create(rt.RuntimeRenderer);
        self.renderer.* = try rt.RuntimeRenderer.initWithLayout(self.control, 48000, layout);
        return self;
    }
    fn binding(self: *Fixture, ordinal: u16, filtered: bool) !layers.Binding {
        return layers.Binding.prepare(self.control, .{ .layer_id = 500 + @as(u64, ordinal), .graph = self.graph, .group = self.group, .ordinal = ordinal, .ingress_bus = if (ordinal == 0) 10 else 20, .lowpass = if (filtered) 1001 else null, .sends = if (ordinal == 0) &.{.{ .id = 8001, .edge = 101 }} else &.{} });
    }
    fn run(self: *Fixture, middle: []const rt.ScheduledCommand, end: u32) ![]f32 {
        var commands: [32]rt.ScheduledCommand = undefined;
        @memcpy(commands[0..middle.len], middle);
        commands[middle.len] = command(@intCast(middle.len), end - 4, .{ .group_stop = .{ .group = self.group, .release_frames = 0 } });
        commands[middle.len + 1] = command(@intCast(middle.len + 1), end - 2, .{ .graph_retire = .{ .graph = self.graph } });
        const handle = try self.control.prepareSchedule(0, end, commands[0 .. middle.len + 2]);
        try std.testing.expectError(error.GraphBusy, self.control.releaseBusGraph(self.graph));
        try self.control.submitSchedule(handle);
        _ = try self.control.controlTick(rt.max_control_drain);
        var backend = try audio.RuntimeOfflineBackend.init(self.renderer, 1, self.layout.count);
        const output = try backend.renderFrames(a, end);
        errdefer a.free(output);
        const result = (try self.control.scheduleResult(handle)).?;
        for (result.receipts[0..result.count]) |receipt| try std.testing.expectEqual(scheduler.trace.Reason.none, receipt.reason);
        try self.control.releaseSchedule(handle);
        _ = try self.control.controlTick(rt.max_control_drain);
        return output;
    }
    fn destroy(self: *Fixture) !void {
        try self.control.releaseMusicGroup(self.group);
        try self.control.releaseBusGraph(self.graph);
        try self.control.destroy();
        try std.testing.expect(self.owner.canDestroy());
        a.destroy(self.renderer);
        a.destroy(self.control);
        a.destroy(self);
    }
};

test "TASK012 M3 typed graph trim is isolated in actual PCM across canonical layouts" {
    for (ch.canonical_layouts) |layout| {
        const f = try Fixture.create(layout, false);
        defer f.destroy() catch unreachable;
        const first = try f.binding(0, false);
        const second = try f.binding(1, false);
        const update = (try first.prepareTarget(f.control, .{ .channel_trim = &.{.{ .channel = 0, .gain = 0 }} }, .{ .graph_frames = 4 })).?;
        const output = try f.run(&.{ command(0, 0, .{ .graph_install = .{ .graph = f.graph } }), command(1, 0, .{ .group_start = .{ .group = f.group } }), command(2, 0, first.routeCommand()), command(3, 0, second.routeCommand()), command(4, 4, update) }, 24);
        defer a.free(output);
        for (0..20) |frame| for (0..layout.count) |channel| {
            const trim: f32 = if (channel != 0 or frame < 4) 1 else if (frame < 8) 1 - @as(f32, @floatFromInt(frame - 3)) / 4 else 0;
            try std.testing.expectEqual(@as(f32, 0.125) * (1 + trim), output[frame * layout.count + channel]);
        };
        const observation = try f.control.musicVoiceObservation(f.group);
        try std.testing.expectEqual(@as(u64, 20), observation.layers[0].sample_reads);
        try std.testing.expectEqual(observation.layers[0].sample_reads, observation.layers[1].sample_reads);
    }
}

test "TASK012 M3 real lowpass cutoff and bypass use independent one pole PCM oracle" {
    const f = try Fixture.create(ch.mono, true);
    defer f.destroy() catch unreachable;
    const first = try f.binding(0, true);
    const second = try f.binding(1, false);
    const cutoff = (try first.prepareTarget(f.control, .{ .filter_cutoff = 1000 }, .{ .graph_frames = 4 })).?;
    const bypass = (try first.prepareTarget(f.control, .{ .filter_bypass = true }, .{ .graph_frames = 4 })).?;
    const output = try f.run(&.{ command(0, 0, .{ .graph_install = .{ .graph = f.graph } }), command(1, 0, .{ .group_start = .{ .group = f.group } }), command(2, 0, first.routeCommand()), command(3, 0, second.routeCommand()), command(4, 4, cutoff), command(5, 8, bypass) }, 24);
    defer a.free(output);
    var state: f32 = 0;
    for (0..20) |frame| {
        const hz: f32 = if (frame < 4) 20000 else if (frame < 8) 20000 - 19000 * @as(f32, @floatFromInt(frame - 3)) / 4 else 1000;
        const wet: f32 = if (frame < 8) 1 else if (frame < 12) 1 - @as(f32, @floatFromInt(frame - 7)) / 4 else 0;
        const alpha: f32 = 1 - @exp(-2 * std.math.pi * hz / 48000);
        state += alpha * (0.125 - state);
        const expected: f32 = 0.25 + (state - 0.125) * wet;
        try std.testing.expectApproxEqAbs(expected, output[frame], 0.0000001);
    }
}

test "TASK012 M3 sends use actual edge ramp and retarget actual current value" {
    const f = try Fixture.create(ch.mono, false);
    defer f.destroy() catch unreachable;
    const first = try f.binding(0, false);
    const second = try f.binding(1, false);
    const down = (try first.prepareTarget(f.control, .{ .effect_sends = &.{.{ .send_id = 8001, .gain = 0 }} }, .{ .graph_frames = 8 })).?;
    const up = (try first.prepareTarget(f.control, .{ .effect_sends = &.{.{ .send_id = 8001, .gain = 1 }} }, .{ .graph_frames = 4 })).?;
    const output = try f.run(&.{ command(0, 0, .{ .graph_install = .{ .graph = f.graph } }), command(1, 0, .{ .group_start = .{ .group = f.group } }), command(2, 0, first.routeCommand()), command(3, 0, second.routeCommand()), command(4, 4, down), command(5, 8, up) }, 24);
    defer a.free(output);
    for (0..20) |frame| {
        const gain: f32 = if (frame < 4) 1 else if (frame < 8) 1 - @as(f32, @floatFromInt(frame - 3)) / 8 else if (frame < 12) 0.5 + 0.5 * @as(f32, @floatFromInt(frame - 7)) / 4 else 1;
        try std.testing.expectEqual(@as(f32, 0.125) * (1 + gain), output[frame]);
    }
}

test "TASK012 M3 physical lane and writer aliases reject before preparation" {
    const f = try Fixture.create(ch.stereo, true);
    defer f.destroy() catch unreachable;
    const first = try f.binding(0, true);
    try std.testing.expectError(error.LayerLaneConflict, f.binding(0, true));
    try std.testing.expectError(error.LayerLaneConflict, layers.Binding.prepare(f.control, .{ .layer_id = 999, .graph = f.graph, .group = f.group, .ordinal = 1, .ingress_bus = 10 }));
    try std.testing.expectError(error.LayerLaneConflict, f.control.prepareBusRoutes(f.graph, ch.stereo, &.{.{ .bus = 10 }}));
    try std.testing.expectError(error.LayerLaneConflict, f.control.prepareBusTargetBatch(f.graph, &.{.{ .target = .{ .target = .{ .channel_gain = .{ .bus = 10, .channel = 0 } }, .value = 0 } }}));
    try std.testing.expectError(error.LayerLaneConflict, f.control.prepareLayerGraphTargetBatch(f.graph, f.group, 0, &.{.{ .target = .{ .target = .{ .channel_gain = .{ .bus = 20, .channel = 0 } }, .value = 0 } }}));
    try std.testing.expectError(error.GraphBusy, f.control.releaseBusRoutes(first.lane.route));
    try std.testing.expectError(error.ConflictingWriters, first.compile(.{ .channel_trim = &.{ .{ .channel = 0, .gain = 1 }, .{ .channel = 0, .gain = 0 } } }, .{ .graph_frames = 4 }));
    try std.testing.expectError(error.ConflictingWriters, first.compile(.{ .effect_sends = &.{ .{ .send_id = 8001, .gain = 1 }, .{ .send_id = 8001, .gain = 0 } } }, .{ .graph_frames = 4 }));
    const wrong = command(0, 0, .{ .group_bus_route = .{ .group = f.group, .layer = 1, .route = first.lane.route } });
    try std.testing.expectError(error.LayerLaneConflict, f.control.prepareSchedule(0, 1, &.{wrong}));
    const batch = (try first.prepareTarget(f.control, .{ .filter_cutoff = 1000 }, .{ .graph_frames = 1 })).?;
    try std.testing.expectError(error.InvalidLayerLane, f.control.prepareSchedule(0, 1, &.{command(0, 0, .{ .graph_targets = .{ .batch = batch.graph_targets.batch } })}));
}

test "TASK012 M3 unsupported domains and invalid numeric inputs never lower" {
    const f = try Fixture.create(ch.mono, true);
    defer f.destroy() catch unreachable;
    const first = try f.binding(0, true);
    try std.testing.expectError(error.UnsupportedRampDomain, first.compile(.{ .filter_cutoff = 1000 }, .{ .source_clock = .{ .quarter_beats = .{ .numerator = 1, .denominator = 1 } } }));
    try std.testing.expectError(error.UnsupportedRampDomain, first.compile(.{ .filter_cutoff = 1000 }, .{ .source_clock = .{ .frames = 4 } }));
    try std.testing.expectError(error.UnsupportedField, first.compile(.{ .active = false }, .{ .graph_frames = 0 }));
    try std.testing.expectError(error.UnsupportedField, first.compile(.{ .attack = .{ .frames = 4 } }, .{ .graph_frames = 0 }));
    try std.testing.expectError(error.InvalidFilter, first.compile(.{ .filter_cutoff = std.math.nan(f32) }, .{ .graph_frames = 4 }));
    try std.testing.expectError(error.InvalidGain, first.compile(.{ .channel_trim = &.{.{ .channel = 0, .gain = std.math.inf(f32) }} }, .{ .graph_frames = 4 }));
    try std.testing.expectError(error.InvalidFilter, first.compile(.{ .filter_cutoff = 1 }, .{ .graph_frames = 4 }));
    var clamped = first;
    clamped.output_policy = .clamp;
    const compiled = try clamped.compile(.{ .channel_trim = &.{.{ .channel = 0, .gain = 7 }}, .filter_cutoff = 1 }, .{ .graph_frames = 0 });
    try std.testing.expectEqual(@as(f32, 4), compiled.operations[0].target.value);
    try std.testing.expectEqual(@as(f32, 20), compiled.operations[1].target.value);
    try std.testing.expectEqual(@as(u8, 0), (try first.compile(.{ .channel_trim = &.{}, .effect_sends = &.{} }, .{ .graph_frames = 0 })).count);
}

test "TASK012 M3 exact layer endpoints preserve ordinary TASK013 arithmetic" {
    const f = try Fixture.create(ch.mono, false);
    defer f.destroy() catch unreachable;
    const first = try f.binding(0, false);
    const second = try f.binding(1, false);
    const tiny: f32 = 0.00001;
    const silence = (try second.prepareTarget(f.control, .{ .channel_trim = &.{.{ .channel = 0, .gain = 0 }} }, .{ .graph_frames = 0 })).?;
    const update = (try first.prepareTarget(f.control, .{ .channel_trim = &.{.{ .channel = 0, .gain = tiny }} }, .{ .graph_frames = 4 })).?;
    const output = try f.run(&.{ command(0, 0, .{ .graph_install = .{ .graph = f.graph } }), command(1, 0, .{ .group_start = .{ .group = f.group } }), command(2, 0, first.routeCommand()), command(3, 0, second.routeCommand()), command(4, 0, silence), command(5, 4, update) }, 24);
    defer a.free(output);
    try std.testing.expectEqual(@as(f32, 0.125) * tiny, output[7]);
    try std.testing.expectEqual(output[7], output[8]);
    var raw = br.bg.Ramp.init(1);
    raw.set(tiny, 4);
    for (0..4) |_| _ = raw.next();
    try std.testing.expect(raw.current != tiny);
}

test "TASK012 M3 preexisting route batch and foreign filter block claim without mutation" {
    const f = try Fixture.create(ch.stereo, true);
    defer f.destroy() catch unreachable;
    const route = try f.control.prepareBusRoutes(f.graph, ch.stereo, &.{.{ .bus = 10 }});
    try std.testing.expectError(error.LayerLaneConflict, f.binding(0, true));
    try f.control.releaseBusRoutes(route);
    const batch = try f.control.prepareBusTargetBatch(f.graph, &.{.{ .target = .{ .target = .{ .lowpass_hz = 1001 }, .value = 1000 } }});
    try std.testing.expectError(error.LayerLaneConflict, f.binding(0, true));
    try f.control.releaseBusTargetBatch(batch);
    try std.testing.expectError(error.InvalidLayerLane, layers.Binding.prepare(f.control, .{ .layer_id = 501, .graph = f.graph, .group = f.group, .ordinal = 1, .ingress_bus = 20, .lowpass = 1001 }));
    _ = try f.binding(1, false);
    _ = try f.binding(0, true);
}

test "TASK012 M3 real precompiled route blend retains delayed tails and output latency" {
    const control = try rt.ControlRuntime.create(a);
    defer a.destroy(control);
    const renderer = try a.create(rt.RuntimeRenderer);
    defer a.destroy(renderer);
    renderer.* = try rt.RuntimeRenderer.initWithLayout(control, 48000, ch.stereo);
    var cleaned = false;
    defer if (!cleaned) cleanupRuntime(control, renderer, ch.stereo) catch unreachable;
    var owner = try rt.SampleOwner.init(&.{0.125});
    defer if (!owner.retired.load(.acquire)) owner.retire();
    const group = try control.prepareMusicGroup(.{ .segment = 1, .generation = 1, .layout = ch.mono, .loop = .{ .start = 0, .end = 1 }, .layers = &.{.{ .owner = &owner, .layout = ch.mono, .generation = 1 }} }, ch.stereo, 48000);
    owner.retire();
    const matrix = try ch.Matrix.compile(ch.mono, ch.stereo);
    const graph = try control.prepareBusGraph(a, .{ .buses = &.{
        .{ .id = 1, .layout = ch.stereo },
        .{ .id = 10, .layout = ch.mono },
        .{ .id = 30, .layout = ch.stereo },
        .{ .id = 40, .layout = ch.stereo, .gain = 0.5, .effects = &.{.{ .id = 4001, .kind = .{ .delay_frames = 3 } }} },
        .{ .id = 99, .layout = ch.stereo },
    }, .audio_edges = &.{
        .{ .id = 1, .source = 1, .destination = 99 },
        .{ .id = 301, .source = 10, .destination = 30, .matrix = matrix, .route_group = 77 },
        .{ .id = 401, .source = 10, .destination = 40, .matrix = matrix, .route_group = 77, .route_selected = false },
        .{ .id = 309, .source = 30, .destination = 99 },
        .{ .id = 409, .source = 40, .destination = 99 },
    }, .output_bus = 99 }, .{}, .{ .music_bus = 1 });
    const binding = try layers.Binding.prepare(control, .{ .layer_id = 501, .graph = graph, .group = group, .ordinal = 0, .ingress_bus = 10, .routes = &.{ .{ .id = 9001, .target = .{ .group = 77, .edge = 301 } }, .{ .id = 9002, .target = .{ .group = 77, .edge = 401 } } } });
    const update = (try binding.prepareTarget(control, .{ .bus_route = 9002 }, .{ .graph_frames = 4 })).?;
    const handle = try control.prepareSchedule(0, 32, &.{ command(0, 0, .{ .graph_install = .{ .graph = graph } }), command(1, 0, .{ .group_start = .{ .group = group } }), command(2, 0, binding.routeCommand()), command(3, 4, update), command(4, 20, .{ .group_stop = .{ .group = group, .release_frames = 0 } }), command(5, 28, .{ .graph_retire = .{ .graph = graph } }) });
    try control.submitSchedule(handle);
    _ = try control.controlTick(rt.max_control_drain);
    var backend = try audio.RuntimeOfflineBackend.init(renderer, 1, 2);
    const output = try backend.renderFrames(a, 32);
    defer a.free(output);
    for (0..32) |frame| {
        const source_frame = frame -| 3;
        const input: f32 = if (frame < 3 or source_frame >= 20) 0 else 0.125;
        const new_weight: f32 = if (source_frame < 4) 0 else if (source_frame < 8) @as(f32, @floatFromInt(source_frame - 3)) / 4 else 1;
        for (0..2) |channel| {
            // Independent branch oracle preserves the specified f32 operation
            // order. Algebraically folding both branches into one gain differs
            // by one ULP at the first blend sample; no tolerance is introduced.
            const mapped: f32 = input * matrix.coefficients[channel][0];
            const old_branch: f32 = mapped * (1 - new_weight);
            const new_branch: f32 = (mapped * new_weight) * 0.5;
            try std.testing.expectEqual(old_branch + new_branch, output[frame * 2 + channel]);
        }
    }
    const observed = try control.busObservation(graph, 99);
    try std.testing.expectEqual(@as(u32, 3), observed.output_latency);
    const result = (try control.scheduleResult(handle)).?;
    for (result.receipts[0..result.count]) |receipt| try std.testing.expectEqual(scheduler.trace.Reason.none, receipt.reason);
    try control.releaseSchedule(handle);
    _ = try control.controlTick(rt.max_control_drain);
    try control.releaseMusicGroup(group);
    try control.releaseBusGraph(graph);
    try control.destroy();
    cleaned = true;
    try std.testing.expect(owner.canDestroy());
}

test "TASK012 M3 graph clock continues through pause and one frame target is immediate" {
    const f = try Fixture.create(ch.mono, false);
    defer f.destroy() catch unreachable;
    const first = try f.binding(0, false);
    const second = try f.binding(1, false);
    const silence = (try second.prepareTarget(f.control, .{ .channel_trim = &.{.{ .channel = 0, .gain = 0 }} }, .{ .graph_frames = 0 })).?;
    const down = (try first.prepareTarget(f.control, .{ .channel_trim = &.{.{ .channel = 0, .gain = 0 }} }, .{ .graph_frames = 8 })).?;
    const instant = (try first.prepareTarget(f.control, .{ .channel_trim = &.{.{ .channel = 0, .gain = 0.5 }} }, .{ .graph_frames = 1 })).?;
    const output = try f.run(&.{ command(0, 0, .{ .graph_install = .{ .graph = f.graph } }), command(1, 0, .{ .group_start = .{ .group = f.group } }), command(2, 0, first.routeCommand()), command(3, 0, second.routeCommand()), command(4, 0, silence), command(5, 4, down), command(6, 6, .{ .group_pause = .{ .group = f.group, .paused = true } }), command(7, 12, .{ .group_pause = .{ .group = f.group, .paused = false } }), command(8, 16, instant) }, 24);
    defer a.free(output);
    for (0..20) |frame| {
        const gain: f32 = if (frame < 4) 1 else if (frame < 6) 1 - @as(f32, @floatFromInt(frame - 3)) / 8 else if (frame < 16) 0 else 0.5;
        try std.testing.expectEqual(@as(f32, 0.125) * gain, output[frame]);
    }
    const observed = try f.control.musicVoiceObservation(f.group);
    try std.testing.expectEqual(@as(u64, 14), observed.layers[0].sample_reads);
}

test "TASK012 M3 stale graph route and recycled group identities cannot alias a lane" {
    const f = try Fixture.create(ch.mono, false);
    defer f.destroy() catch unreachable;
    const first = try f.binding(0, false);
    var stale = first;
    stale.graph.generation += 1;
    try std.testing.expectError(error.StaleGraph, stale.prepareTarget(f.control, .{ .channel_trim = &.{.{ .channel = 0, .gain = 0 }} }, .{ .graph_frames = 1 }));
    var stale_route = first.routeCommand();
    stale_route.group_bus_route.route.generation += 1;
    try std.testing.expectError(error.StaleRoute, f.control.prepareSchedule(0, 1, &.{command(0, 0, stale_route)}));
    try f.control.releaseMusicGroup(f.group);
    try std.testing.expect(f.owner.canDestroy());
    f.owner = try rt.SampleOwner.init(f.samples[0..64]);
    f.group = try f.control.prepareMusicGroup(.{ .segment = 1, .generation = 1, .layout = ch.mono, .layers = &.{.{ .owner = &f.owner, .layout = ch.mono, .generation = 1 }} }, ch.mono, 48000);
    f.owner.retire();
    try std.testing.expectEqual(first.group.index, f.group.index);
    try std.testing.expect(first.group.generation != f.group.generation);
    try std.testing.expectError(error.StaleInstance, first.prepareTarget(f.control, .{ .channel_trim = &.{.{ .channel = 0, .gain = 0 }} }, .{ .graph_frames = 1 }));
    try std.testing.expectError(error.LayerLaneConflict, f.control.prepareSchedule(0, 1, &.{command(0, 0, .{ .group_bus_route = .{ .group = f.group, .layer = 0, .route = first.lane.route } })}));
}

test "TASK012 M3 owned intensity mapping reaches PCM and reports component storage" {
    const schema = @import("sme-bank").schema;
    const f = try Fixture.create(ch.mono, false);
    defer f.destroy() catch unreachable;
    const first = try f.binding(0, false);
    const second = try f.binding(1, false);
    var points = [_]schema.CurvePoint{ .{ .position = 0, .value = 0 }, .{ .position = 1, .value = 1 } };
    const descriptors = [_]schema.Curve{.{ .key = .{ .id = 800 }, .points = .{ .first = 0, .count = 2 } }};
    const writers = [_]layers.CurveWriter{.{ .target = .{ .channel_trim = 0 }, .curve = 0, .input_minimum = 0, .input_maximum = 100 }};
    var program = try layers.CurveProgram.init(a, first, &writers, &descriptors, &points, .{});
    defer program.deinit();
    points[1].value = 0;
    try std.testing.expectEqual(@as(f32, 0.5), (try program.evaluate(50, .{ .graph_frames = 4 })).operations[0].target.value);
    try std.testing.expectError(error.NonFiniteInput, program.evaluate(std.math.nan(f64), .{ .graph_frames = 4 }));
    try std.testing.expectError(error.ConflictingWriters, layers.CurveProgram.init(a, first, &.{ writers[0], writers[0] }, &descriptors, &points, .{}));
    try std.testing.expect(program.ownedMetadataBytes() > @sizeOf(layers.CurveProgram));
    const before = try f.control.busResourceUsage();
    try std.testing.expectEqual(@as(usize, 2), before.claimed_lanes);
    try std.testing.expectEqual(@as(usize, 2), before.routes);
    const update = try program.prepareInput(f.control, 50, .{ .graph_frames = 4 });
    const after = try f.control.busResourceUsage();
    try std.testing.expectEqual(before.batches + 1, after.batches);
    try std.testing.expectEqual(before.retained_metadata_bytes + @sizeOf(br.Batch), after.retained_metadata_bytes);
    const output = try f.run(&.{ command(0, 0, .{ .graph_install = .{ .graph = f.graph } }), command(1, 0, .{ .group_start = .{ .group = f.group } }), command(2, 0, first.routeCommand()), command(3, 0, second.routeCommand()), command(4, 4, update) }, 24);
    defer a.free(output);
    try std.testing.expectEqual(@as(f32, 0.1875), output[7]);
}

test "TASK012 M3 missing actual ingress rejects an entire mixed target phase" {
    const f = try Fixture.create(ch.mono, false);
    defer f.destroy() catch unreachable;
    const first = try f.binding(0, false);
    const second = try f.binding(1, false);
    const update = (try first.prepareTarget(f.control, .{ .channel_trim = &.{.{ .channel = 0, .gain = 0 }} }, .{ .graph_frames = 0 })).?;
    var bad = command(4, 4, update);
    bad.identity.command_id = 6;
    bad.ordinal = 1;
    const bad_block = try f.control.prepareSchedule(0, 8, &.{ command(0, 0, .{ .graph_install = .{ .graph = f.graph } }), command(1, 0, .{ .group_start = .{ .group = f.group } }), command(2, 0, second.routeCommand()), command(3, 0, .{ .group_gain = .{ .group = f.group, .gain = 1, .ramp_frames = 0 } }), command(4, 4, .{ .group_gain = .{ .group = f.group, .gain = 0.5, .ramp_frames = 0 } }), bad });
    var stop = command(0, 12, .{ .group_stop = .{ .group = f.group, .release_frames = 0 } });
    stop.identity.token.plan_id = @enumFromInt(2);
    var retire = command(1, 14, .{ .graph_retire = .{ .graph = f.graph } });
    retire.identity.token.plan_id = @enumFromInt(2);
    const cleanup = try f.control.prepareSchedule(12, 16, &.{ stop, retire });
    try f.control.submitSchedule(bad_block);
    try f.control.submitSchedule(cleanup);
    _ = try f.control.controlTick(rt.max_control_drain);
    var backend = try audio.RuntimeOfflineBackend.init(f.renderer, 1, 1);
    const output = try backend.renderFrames(a, 16);
    defer a.free(output);
    for (output[0..12]) |sample| try std.testing.expectEqual(@as(f32, 0.25), sample);
    const result = (try f.control.scheduleResult(bad_block)).?;
    try std.testing.expectEqual(scheduler.trace.Reason.invalid_state, result.receipts[4].reason);
    try std.testing.expectEqual(scheduler.trace.Reason.invalid_state, result.receipts[5].reason);
    const completed = (try f.control.scheduleResult(cleanup)).?;
    for (completed.receipts[0..completed.count]) |receipt| try std.testing.expectEqual(scheduler.trace.Reason.none, receipt.reason);
    try f.control.releaseSchedule(bad_block);
    try f.control.releaseSchedule(cleanup);
    _ = try f.control.controlTick(rt.max_control_drain);
}

test "TASK012 M3 emergency enabled source rejects before lane mutation and genuine fallback remains intact" {
    const stream = rt.streaming;
    var backing: [8]f32 = undefined;
    var ring: stream.Ring = .{ .generation = 1, .pcm = &backing, .channels = 1, .capacity_frames = 8, .start_cursor = 0, .start_loop_epoch = 0, .frames = 8, .loop = null };
    try ring.publish(&.{0.125});
    const source: stream.Source = .{ .ring = &ring, .identity = .{ .asset = 1, .asset_generation = 1, .transport_epoch = 1, .stream_generation = 1, .profile_id = 1, .profile_hash = @splat(0), .encoded_hash = @splat(0), .start_cursor = 0, .start_loop_epoch = 0, .frame_count = 8, .channels = 1, .minimum_playable_frames = 1, .loop = null } };
    const control = try rt.ControlRuntime.create(a);
    defer a.destroy(control);
    const renderer = try a.create(rt.RuntimeRenderer);
    defer a.destroy(renderer);
    renderer.* = try rt.RuntimeRenderer.initWithLayout(control, 48000, ch.mono);
    var cleaned = false;
    defer if (!cleaned) cleanupRuntime(control, renderer, ch.mono) catch unreachable;
    var stream_owner = rt.SampleOwner.initStreamToken();
    defer if (!stream_owner.retired.load(.acquire)) stream_owner.retire();
    const emergency_pcm = [_]f32{0.25} ** 16;
    var emergency_owner = try rt.SampleOwner.init(&emergency_pcm);
    defer if (!emergency_owner.retired.load(.acquire)) emergency_owner.retire();
    const group = try control.prepareMusicGroup(.{ .segment = 1, .generation = 1, .layout = ch.mono, .layers = &.{.{ .owner = &stream_owner, .layout = ch.mono, .generation = 1, .stream = source }}, .emergency = .{ .segment = 99, .layout = ch.mono, .layers = &.{.{ .owner = &emergency_owner, .layout = ch.mono, .generation = 1 }} } }, ch.mono, 48000);
    stream_owner.retire();
    emergency_owner.retire();
    const graph = try control.prepareBusGraph(a, .{ .buses = &.{ .{ .id = 1, .layout = ch.mono }, .{ .id = 10, .layout = ch.mono }, .{ .id = 99, .layout = ch.mono } }, .audio_edges = &.{ .{ .id = 1, .source = 1, .destination = 99 }, .{ .id = 101, .source = 10, .destination = 99 } }, .output_bus = 99 }, .{}, .{ .music_bus = 1 });
    const before = try control.busResourceUsage();
    const generation_before = control.bus_manager.?.next_generation;
    try std.testing.expectError(error.InvalidLayerLane, layers.Binding.prepare(control, .{ .layer_id = 1, .graph = graph, .group = group, .ordinal = 0, .ingress_bus = 10 }));
    try std.testing.expect(std.meta.eql(before, try control.busResourceUsage()));
    try std.testing.expectEqual(generation_before, control.bus_manager.?.next_generation);
    try std.testing.expectEqual(@as(usize, 0), before.claimed_lanes);
    const block = try control.prepareSchedule(0, 12, &.{ command(0, 0, .{ .graph_install = .{ .graph = graph } }), command(1, 0, .{ .group_start = .{ .group = group } }), command(2, 8, .{ .group_stop = .{ .group = group, .release_frames = 0 } }), command(3, 10, .{ .graph_retire = .{ .graph = graph } }) });
    try control.submitSchedule(block);
    _ = try control.controlTick(rt.max_control_drain);
    var output: [12]f32 = undefined;
    renderer.render(&output, 12, 1);
    try std.testing.expectEqual(@as(f32, 0.125), output[0]);
    for (output[1..8]) |sample| try std.testing.expectEqual(@as(f32, 0.25), sample);
    const current = renderer.musicGroup(group).?;
    try std.testing.expect(current.degraded);
    try std.testing.expectEqual(@as(u64, 99), current.segment);
    const fault = control.pollStreamFault().?;
    try std.testing.expect(fault.degraded);
    try std.testing.expectEqual(@as(u64, 1), fault.frame);
    const result = (try control.scheduleResult(block)).?;
    for (result.receipts[0..result.count]) |receipt| try std.testing.expectEqual(scheduler.trace.Reason.none, receipt.reason);
    try control.releaseSchedule(block);
    _ = try control.controlTick(rt.max_control_drain);
    try control.releaseMusicGroup(group);
    try control.releaseBusGraph(graph);
    try control.destroy();
    cleaned = true;
    try std.testing.expectEqual(@as(u32, 0), ring.references.load(.acquire));
    try std.testing.expect(stream_owner.canDestroy() and emergency_owner.canDestroy());
}

test "TASK012 M3 active graph Control preparation uses immutable physical ownership" {
    const control = try rt.ControlRuntime.create(a);
    defer a.destroy(control);
    const renderer = try a.create(rt.RuntimeRenderer);
    defer a.destroy(renderer);
    renderer.* = try rt.RuntimeRenderer.initWithLayout(control, 48000, ch.mono);
    var cleaned = false;
    defer if (!cleaned) cleanupRuntime(control, renderer, ch.mono) catch unreachable;
    var owner = try rt.SampleOwner.init(&.{0.125});
    defer if (!owner.retired.load(.acquire)) owner.retire();
    const group = try control.prepareMusicGroup(.{ .segment = 1, .generation = 1, .layout = ch.mono, .loop = .{ .start = 0, .end = 1 }, .layers = &.{ .{ .owner = &owner, .layout = ch.mono, .generation = 1 }, .{ .owner = &owner, .layout = ch.mono, .generation = 1 } } }, ch.mono, 48000);
    owner.retire();
    const graph = try control.prepareBusGraph(a, .{ .buses = &.{
        .{ .id = 1, .layout = ch.mono },
        .{ .id = 10, .layout = ch.mono, .effects = &.{.{ .id = 1001, .kind = .{ .lowpass_hz = 20000 } }} },
        .{ .id = 20, .layout = ch.mono },
        .{ .id = 30, .layout = ch.mono },
        .{ .id = 40, .layout = ch.mono },
        .{ .id = 99, .layout = ch.mono },
    }, .audio_edges = &.{
        .{ .id = 1, .source = 1, .destination = 99 },
        .{ .id = 101, .source = 10, .destination = 30, .route_group = 77 },
        .{ .id = 102, .source = 10, .destination = 40, .route_group = 77, .route_selected = false },
        .{ .id = 201, .source = 20, .destination = 99 },
        .{ .id = 309, .source = 30, .destination = 99 },
        .{ .id = 409, .source = 40, .destination = 99 },
    }, .output_bus = 99 }, .{}, .{ .music_bus = 1 });
    const first = try layers.Binding.prepare(control, .{ .layer_id = 500, .graph = graph, .group = group, .ordinal = 0, .ingress_bus = 10, .lowpass = 1001, .sends = &.{ .{ .id = 8001, .edge = 101 }, .{ .id = 8002, .edge = 102 } }, .routes = &.{ .{ .id = 9001, .target = .{ .group = 77, .edge = 101 } }, .{ .id = 9002, .target = .{ .group = 77, .edge = 102 } } } });
    const second = try layers.Binding.prepare(control, .{ .layer_id = 501, .graph = graph, .group = group, .ordinal = 1, .ingress_bus = 20 });
    const bypass = (try first.prepareTarget(control, .{ .filter_bypass = true }, .{ .graph_frames = 0 })).?;
    const down = (try first.prepareTarget(control, .{ .channel_trim = &.{.{ .channel = 0, .gain = 0 }} }, .{ .graph_frames = 512 })).?;
    const startup = try control.prepareSchedule(0, 8, &.{ command(0, 0, .{ .graph_install = .{ .graph = graph } }), command(1, 0, .{ .group_start = .{ .group = group } }), command(2, 0, first.routeCommand()), command(3, 0, second.routeCommand()), command(4, 0, bypass), command(5, 0, down) });
    try control.submitSchedule(startup);
    _ = try control.controlTick(rt.max_control_drain);
    var output: [272]f32 = undefined;
    renderer.render(output[0..4], 4, 1);
    const prepared = try control.bus_manager.?.get(graph);
    try std.testing.expect(prepared.active.load(.acquire));
    // A producer after Render has advanced must obey the actual scheduler's
    // committed horizon plus lead/race budget. Keep the old ramp running until
    // a legal future retarget, whose actual value at frame 255 is exactly 0.5.
    const horizon = control.scheduled.commit_horizon.load(.acquire);
    try std.testing.expect(horizon > 0);
    try std.testing.expect(horizon + scheduler.default_profile.min_plan_lead_frames + scheduler.default_profile.late_race_budget_frames <= 256);
    // No test reads or writes live graph DSP. Render has started the graph and
    // its ramp; all following producer calls run against that active graph.
    const before = try control.busResourceUsage();
    const generation_before = control.bus_manager.?.next_generation;
    const aliases = [_]br.Operation{
        .{ .target = .{ .target = .{ .bus_gain = 10 }, .value = 1 } },
        .{ .target = .{ .target = .{ .bus_mute = 10 }, .value = 0 } },
        .{ .target = .{ .target = .{ .channel_gain = .{ .bus = 10, .channel = 0 } }, .value = 1 } },
        .{ .target = .{ .target = .{ .channel_gain = .{ .bus = 10, .channel = 8 } }, .value = 1 } },
        .{ .target = .{ .target = .{ .send_gain = 101 }, .value = 1 } },
        .{ .target = .{ .target = .{ .lowpass_hz = 1001 }, .value = 1000 } },
        .{ .target = .{ .target = .{ .effect_bypass = 1001 }, .value = 1 } },
        .{ .target = .{ .target = .{ .effect_gain = 1001 }, .value = 1 } },
        .{ .target = .{ .target = .{ .compressor_ratio = 1001 }, .value = 2 } },
        .{ .target = .{ .target = .{ .prepared_route = .{ .group = 77, .edge = 102 } }, .value = 1 } },
        .{ .target = .{ .target = .{ .prepared_route = .{ .group = 77, .edge = 999 } }, .value = 1 } },
        .{ .target = .{ .target = .{ .prepared_route = .{ .group = 0, .edge = 201 } }, .value = 1 } },
        .{ .begin_duck = .{ .bus = 10, .target = .{ .id = 1, .reduction_db = 6 } } },
        .{ .end_duck = .{ .bus = 10, .id = 1 } },
    };
    for (aliases) |op| try std.testing.expectError(error.LayerLaneConflict, control.prepareBusTargetBatch(graph, &.{op}));
    try std.testing.expectError(error.UnsupportedTarget, control.prepareLayerGraphTargetBatch(graph, group, 0, &.{aliases[3]}));
    try std.testing.expectError(error.UnsupportedTarget, control.prepareLayerGraphTargetBatch(graph, group, 0, &.{aliases[7]}));
    try std.testing.expectError(error.UnsupportedTarget, control.prepareLayerGraphTargetBatch(graph, group, 0, &.{aliases[10]}));
    try std.testing.expectError(error.UnsupportedTarget, control.prepareLayerGraphTargetBatch(graph, group, 1, &.{aliases[11]}));
    try std.testing.expectError(error.LayerLaneConflict, control.prepareLayerGraphTargetBatch(graph, group, 1, &.{aliases[4]}));
    try std.testing.expectError(error.LayerLaneConflict, control.prepareLayerGraphTargetBatch(graph, group, 1, &.{aliases[5]}));
    try std.testing.expectError(error.LayerLaneConflict, control.prepareLayerGraphTargetBatch(graph, group, 1, &.{aliases[9]}));
    const unknown: br.Operation = .{ .target = .{ .target = .{ .send_gain = 999 }, .value = 1 } };
    try std.testing.expectError(error.UnsupportedTarget, control.prepareBusTargetBatch(graph, &.{unknown}));
    try std.testing.expectError(error.LayerLaneConflict, control.prepareLayerGraphTargetBatch(graph, group, 0, &.{unknown}));
    try std.testing.expectEqual(generation_before, control.bus_manager.?.next_generation);
    try std.testing.expect(std.meta.eql(before, try control.busResourceUsage()));
    // Unclaimed targets remain available to the ordinary producer after install.
    const raw = try control.prepareBusTargetBatch(graph, &.{.{ .target = .{ .target = .{ .bus_gain = 1 }, .value = 1 } }});
    try control.releaseBusTargetBatch(raw);
    const update = (try first.prepareTarget(control, .{ .channel_trim = &.{.{ .channel = 0, .gain = 0.25 }}, .filter_cutoff = 1000, .filter_bypass = true, .effect_sends = &.{ .{ .send_id = 8001, .gain = 0.5 }, .{ .send_id = 8002, .gain = 0.5 } }, .bus_route = 9002 }, .{ .graph_frames = 4 })).?;
    const after = try control.busResourceUsage();
    try std.testing.expectEqual(before.retained_metadata_bytes + @sizeOf(br.Batch), after.retained_metadata_bytes);
    // Control charges only the cleanup-ingress cells beyond the 24 gain and
    // 16 graph cells already owned by their component ledgers. Ring headers
    // are identical at both capacities, so only this cell-array delta remains.
    const prior_cleanup_cells = @import("sme-layer-spans").max_programs + @import("sme-layer-graph-clock").max_programs;
    const cleanup_bridge_bytes = (rt.cleanup_ingress_capacity - prior_cleanup_cells) * @sizeOf(@TypeOf(control.layer_stop_ingress.cells[0]));
    try std.testing.expectEqual(@sizeOf(br.Manager) + after.graphs * @sizeOf(br.PreparedGraph) + after.routes * @sizeOf(br.RouteSlot) + after.batches * @sizeOf(br.Batch) + cleanup_bridge_bytes, after.retained_metadata_bytes);
    try std.testing.expectEqual(@as(usize, 352), br.ownership_capacity);
    try std.testing.expectEqual(@as(u16, 19), prepared.catalog.owner_count);
    std.debug.print("immutable ownership bytes: key={d} entry={d} table={d} catalog={d} prepared_graph={d}\n", .{ @sizeOf(br.OwnershipKey), @sizeOf(br.TargetOwner), @sizeOf([br.ownership_capacity]br.TargetOwner), @sizeOf(br.Catalog), @sizeOf(br.PreparedGraph) });
    var commands = [_]rt.ScheduledCommand{ command(0, 256, update), command(1, 268, .{ .group_stop = .{ .group = group, .release_frames = 0 } }), command(2, 270, .{ .graph_retire = .{ .graph = graph } }) };
    for (&commands) |*c| c.identity.token.plan_id = @enumFromInt(2);
    const continuation = try control.prepareSchedule(256, 272, &commands);
    try control.submitSchedule(continuation);
    _ = try control.controlTick(rt.max_control_drain);
    renderer.render(output[4..], 268, 1);
    for (0..268) |frame| {
        if (frame < 256) {
            const trim: f32 = 1 - @as(f32, @floatFromInt(frame + 1)) / 512;
            try std.testing.expectEqual(@as(f32, 0.125) * trim + 0.125, output[frame]);
        } else {
            const progress: f32 = @as(f32, @floatFromInt(@min(frame - 255, 4))) / 4;
            const trimmed: f32 = 0.125 * (0.5 - 0.25 * progress);
            const send: f32 = 1 - 0.5 * progress;
            const old: f32 = (trimmed * (1 - progress)) * send;
            const new: f32 = (trimmed * progress) * send;
            try std.testing.expectEqual(@as(f32, 0.125) + old + new, output[frame]);
        }
    }
    for (output[268..]) |sample| try std.testing.expectEqual(@as(f32, 0), sample);
    for ([_]@TypeOf(startup){ startup, continuation }) |block| {
        const result = (try control.scheduleResult(block)).?;
        for (result.receipts[0..result.count]) |receipt| try std.testing.expectEqual(scheduler.trace.Reason.none, receipt.reason);
        try control.releaseSchedule(block);
    }
    _ = try control.controlTick(rt.max_control_drain);
    try control.releaseMusicGroup(group);
    try control.releaseBusGraph(graph);
    const released = try control.busResourceUsage();
    try std.testing.expectEqual(@as(usize, 0), released.graphs);
    try std.testing.expectEqual(@as(usize, 0), released.routes);
    try std.testing.expectEqual(@as(usize, 0), released.batches);
    try std.testing.expectEqual(@as(usize, 0), released.claimed_lanes);
    try std.testing.expectEqual(@as(usize, 0), released.graph_dsp_charged_bytes);
    try std.testing.expectEqual(@sizeOf(br.Manager) + cleanup_bridge_bytes, released.retained_metadata_bytes);
    try control.destroy();
    cleaned = true;
    try std.testing.expect(owner.canDestroy());
}

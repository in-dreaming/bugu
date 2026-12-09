const std = @import("std");
const bg = @import("sme-bus-graph");
const sc = @import("sme-sidechain");
const ch = @import("sme-channels");
const a = std.testing.allocator;
const fixtures = @import("sme-bus-fixtures");
fn near(expected: f32, actual: f32) !void {
    try std.testing.expectApproxEqAbs(expected, actual, 0.00003);
}
fn preset() sc.SidechainPreset {
    return .{ .rms_window_frames = 1, .peak_window_frames = 1, .attack_frames = 0, .hold_frames = 0, .release_frames = 0, .lookahead_frames = 0 };
}
fn render(graph: *bg.Graph, input_id: u32, input: []const f32, output: []f32) !void {
    try graph.beginFrame();
    try graph.addInputFrame(input_id, input, 1);
    try graph.processFrame(output);
}

test "admission rejects unknown IDs, cycles including detector cycles, invalid matrices and profiles" {
    const buses = [_]bg.BusDesc{ .{ .id = 1, .layout = ch.mono }, .{ .id = 2, .layout = ch.mono } };
    try std.testing.expectError(error.UnknownBus, bg.Graph.init(a, .{ .buses = &buses, .output_bus = 99 }, .{}));
    try std.testing.expectError(error.UnknownBus, bg.Graph.init(a, .{ .buses = &buses, .output_bus = 2, .audio_edges = &.{.{ .id = 1, .source = 99, .destination = 2 }} }, .{}));
    try std.testing.expectError(error.Cycle, bg.Graph.init(a, .{ .buses = &buses, .output_bus = 2, .audio_edges = &.{ .{ .id = 1, .source = 1, .destination = 2 }, .{ .id = 2, .source = 2, .destination = 1 } } }, .{}));
    var controls = buses;
    controls[0].effects = &.{.{ .id = 10, .kind = .{ .compressor = .{ .detector_bus = 2, .preset = preset() } } }};
    try std.testing.expectError(error.Cycle, bg.Graph.init(a, .{ .buses = &controls, .output_bus = 2, .audio_edges = &.{.{ .id = 1, .source = 1, .destination = 2 }} }, .{}));
    var layouts = buses;
    layouts[1].layout = ch.stereo;
    try std.testing.expectError(error.InvalidMatrix, bg.Graph.init(a, .{ .buses = &layouts, .output_bus = 2, .audio_edges = &.{.{ .id = 1, .source = 1, .destination = 2 }} }, .{}));
    try std.testing.expectError(error.ProfileExceeded, bg.Graph.init(a, .{ .buses = &buses, .output_bus = 2 }, .{ .buses = 1 }));
    try std.testing.expectError(error.InvalidProfile, bg.Graph.init(a, .{ .buses = &buses, .output_bus = 2 }, .{ .latency_frames = 2049 }));
    try std.testing.expectError(error.StateBudgetExceeded, bg.Graph.init(a, .{ .buses = &buses, .output_bus = 2 }, .{ .state_bytes = 1 }));
    var duplicate = buses;
    duplicate[1].id = 1;
    try std.testing.expectError(error.DuplicateId, bg.Graph.init(a, .{ .buses = &duplicate, .output_bus = 1 }, .{}));
}

test "1 2 6 8 channel dry send return impulses align without hidden stereo" {
    for (ch.canonical_layouts) |layout| {
        const buses = [_]bg.BusDesc{
            .{ .id = 1, .layout = layout },
            .{ .id = 2, .layout = layout, .effects = &.{.{ .id = 20, .kind = .{ .delay_frames = 5 } }} },
            .{ .id = 3, .layout = layout },
        };
        const edges = [_]bg.AudioEdgeDesc{ .{ .id = 1, .source = 1, .destination = 3 }, .{ .id = 2, .source = 1, .destination = 2 }, .{ .id = 3, .source = 2, .destination = 3 } };
        const graph = try bg.Graph.init(a, .{ .buses = &buses, .audio_edges = &edges, .output_bus = 3 }, .{});
        defer graph.deinit(a);
        try std.testing.expectEqual(@as(u32, 5), graph.snapshot().latency_frames);
        try std.testing.expectEqual(@as(u32, 5), try graph.edgeLatency(1));
        for (0..12) |frame| {
            var input: [8]f32 = @splat(0);
            var output: [8]f32 = undefined;
            if (frame == 0) for (0..layout.count) |i| {
                input[i] = @as(f32, @floatFromInt(i + 1)) / 8;
            };
            try render(graph, 1, input[0..layout.count], output[0..layout.count]);
            for (0..layout.count) |i| try near(fixtures.impulse_delay_5[frame] * @as(f32, @floatFromInt(i + 1)) / 8, output[i]);
        }
    }
}

test "explicit surround matrix produces exact canonical route" {
    const graph = try bg.Graph.init(a, .{ .buses = &.{ .{ .id = 1, .layout = ch.surround_7_1 }, .{ .id = 2, .layout = ch.stereo } }, .audio_edges = &.{.{ .id = 1, .source = 1, .destination = 2, .matrix = try ch.Matrix.compile(ch.surround_7_1, ch.stereo) }}, .output_bus = 2 }, .{});
    defer graph.deinit(a);
    var output: [2]f32 = undefined;
    try render(graph, 1, &.{ 0, 0, 1, 100, 0, 0, 0, 0 }, &output);
    try near(ch.half_power, output[0]);
    try near(ch.half_power, output[1]);
}

test "real dialogue sidechain reduces music and never leaks detector audio" {
    const graph = try bg.Graph.init(a, .{ .buses = &.{
        .{ .id = 2, .layout = ch.stereo, .effects = &.{.{ .id = 20, .kind = .{ .compressor = .{ .detector_bus = 1, .preset = preset() } } }} },
        .{ .id = 1, .layout = ch.stereo },
    }, .output_bus = 2 }, .{});
    defer graph.deinit(a);
    var output: [2]f32 = undefined;
    try graph.beginFrame();
    try graph.addInputFrame(1, &.{ 1, -1 }, 1);
    try graph.processFrame(&output);
    try near(0, output[0]);
    try near(0, output[1]);
    try graph.beginFrame();
    try graph.addInputFrame(1, &.{ 1, -1 }, 1);
    try graph.addInputFrame(2, &.{ 0.5, -0.5 }, 1);
    try graph.processFrame(&output);
    try near(0.5 * sc.dbToLinear(-12), output[0]);
    try near(-output[0], output[1]);
    const snap = try graph.compressorSnapshot(20);
    try near(1, snap.detector.envelope);
    try near(12, snap.signal_reduction_db);
    try render(graph, 2, &.{ 0.5, -0.5 }, &output);
    try near(0.5, output[0]);
}

test "lookahead and detector upstream latency join are both compiled" {
    var p = preset();
    p.lookahead_frames = 3;
    const graph = try bg.Graph.init(a, .{ .buses = &.{
        .{ .id = 1, .layout = ch.mono, .effects = &.{.{ .id = 10, .kind = .{ .delay_frames = 4 } }} },
        .{ .id = 2, .layout = ch.mono, .effects = &.{.{ .id = 20, .kind = .{ .compressor = .{ .detector_bus = 1, .preset = p } } }} },
        .{ .id = 3, .layout = ch.mono },
        .{ .id = 4, .layout = ch.mono },
    }, .audio_edges = &.{ .{ .id = 1, .source = 2, .destination = 4 }, .{ .id = 2, .source = 3, .destination = 4 } }, .output_bus = 4 }, .{});
    defer graph.deinit(a);
    try std.testing.expectEqual(@as(u32, 7), graph.snapshot().latency_frames);
    try std.testing.expectEqual(@as(u32, 7), try graph.edgeLatency(2));
    var output: [1]f32 = undefined;
    for (0..10) |frame| {
        try graph.beginFrame();
        try graph.addInputFrame(2, &.{if (frame == 0) @as(f32, 1) else 0}, 1);
        try graph.addInputFrame(3, &.{if (frame == 0) @as(f32, 1) else 0}, 1);
        try graph.processFrame(&output);
        try near(if (frame == 7) 2 else 0, output[0]);
    }
}

test "latency budget checks cumulative paths including sidechains" {
    var p = preset();
    p.lookahead_frames = 1024;
    const buses = [_]bg.BusDesc{
        .{ .id = 1, .layout = ch.mono, .effects = &.{.{ .id = 10, .kind = .{ .delay_frames = 1025 } }} },
        .{ .id = 2, .layout = ch.mono, .effects = &.{.{ .id = 20, .kind = .{ .compressor = .{ .detector_bus = 1, .preset = p } } }} },
    };
    try std.testing.expectError(error.LatencyExceeded, bg.Graph.init(a, .{ .buses = &buses, .output_bus = 2 }, .{}));
    try std.testing.expectError(error.ProfileExceeded, bg.Graph.init(a, .{ .buses = &buses, .output_bus = 2 }, .{ .sidechains = 0 }));
}

test "registry gain channel send mute and effect targets change real samples" {
    const graph = try bg.Graph.init(a, .{ .buses = &.{ .{ .id = 1, .layout = ch.stereo, .effects = &.{.{ .id = 10, .kind = .{ .gain = 1 } }} }, .{ .id = 2, .layout = ch.stereo } }, .audio_edges = &.{.{ .id = 5, .source = 1, .destination = 2 }}, .output_bus = 2 }, .{});
    defer graph.deinit(a);
    var out: [2]f32 = undefined;
    try graph.applyTarget(.{ .bus_gain = 1 }, 0.5, 0);
    try graph.applyTarget(.{ .channel_gain = .{ .bus = 1, .channel = 1 } }, 0.25, 0);
    try graph.applyTarget(.{ .send_gain = 5 }, 0.5, 0);
    try graph.applyTarget(.{ .effect_gain = 10 }, 2, 0);
    try render(graph, 1, &.{ 1, 1 }, &out);
    try near(0.5, out[0]);
    try near(0.125, out[1]);
    try graph.applyTarget(.{ .effect_bypass = 10 }, 1, 0);
    try render(graph, 1, &.{ 1, 1 }, &out);
    try near(0.25, out[0]);
    try graph.applyTarget(.{ .bus_mute = 2 }, 1, 2);
    try render(graph, 1, &.{ 1, 1 }, &out);
    try near(0.125, out[0]);
    try render(graph, 1, &.{ 1, 1 }, &out);
    try near(0, out[0]);
    try std.testing.expectError(error.UnknownBus, graph.applyTarget(.{ .bus_gain = 99 }, 1, 0));
    try std.testing.expectError(error.InvalidParameter, graph.applyTarget(.{ .bus_gain = 1 }, std.math.nan(f32), 0));
    try std.testing.expectError(error.TargetTypeMismatch, graph.applyTarget(.{ .lowpass_hz = 10 }, 100, 0));
    try std.testing.expectError(error.InvalidParameter, graph.applyTarget(.{ .bus_mute = 1 }, 0.5, 0));
}

test "lowpass target obeys analytic one-pole and bypass retains state" {
    const graph = try bg.Graph.init(a, .{ .buses = &.{.{ .id = 1, .layout = ch.mono, .effects = &.{.{ .id = 10, .kind = .{ .lowpass_hz = 1000 } }} }}, .output_bus = 1 }, .{});
    defer graph.deinit(a);
    const alpha: f32 = 1 - @exp(-2 * std.math.pi * @as(f32, 1000) / 48000);
    var out: [1]f32 = undefined;
    try render(graph, 1, &.{1}, &out);
    try near(alpha, out[0]);
    try render(graph, 1, &.{0}, &out);
    try near(alpha * (1 - alpha), out[0]);
    try graph.applyTarget(.{ .lowpass_hz = 10 }, 2000, 0);
    const alpha2: f32 = 1 - @exp(-2 * std.math.pi * @as(f32, 2000) / 48000);
    try render(graph, 1, &.{0}, &out);
    try near(alpha * (1 - alpha) * (1 - alpha2), out[0]);
    try graph.applyTarget(.{ .effect_bypass = 10 }, 1, 0);
    try render(graph, 1, &.{1}, &out);
    try near(1, out[0]);
}

test "prepared route crossfades aligned audible alternatives" {
    const graph = try bg.Graph.init(a, .{ .buses = &.{ .{ .id = 1, .layout = ch.mono }, .{ .id = 2, .layout = ch.mono, .effects = &.{.{ .id = 20, .kind = .{ .delay_frames = 2 } }} }, .{ .id = 3, .layout = ch.mono } }, .audio_edges = &.{ .{ .id = 1, .source = 1, .destination = 3, .route_group = 5 }, .{ .id = 2, .source = 1, .destination = 2, .route_group = 5, .route_selected = false }, .{ .id = 3, .source = 2, .destination = 3 } }, .output_bus = 3 }, .{});
    defer graph.deinit(a);
    var out: [1]f32 = undefined;
    for (0..4) |_| try render(graph, 1, &.{1}, &out);
    try near(1, out[0]);
    try graph.applyTarget(.{ .prepared_route = .{ .group = 5, .edge = 2 } }, 1, 4);
    // Every route is latency-prepared even when its gain is zero.
    for (0..8) |_| {
        try render(graph, 1, &.{1}, &out);
        try near(1, out[0]);
    }
    try near(1, out[0]);
    try std.testing.expectEqual(@as(u32, 2), graph.snapshot().latency_frames);
    try std.testing.expectError(error.UnknownRoute, graph.applyTarget(.{ .prepared_route = .{ .group = 99, .edge = 2 } }, 1, 0));
}

test "graph automation updates samples independently of compressor and enforces caps" {
    const graph = try bg.Graph.init(a, .{ .buses = &.{.{ .id = 1, .layout = ch.mono, .meter_window_frames = 2 }}, .output_bus = 1 }, .{ .duck_requests = 1 });
    defer graph.deinit(a);
    try graph.beginDuck(1, .{ .id = 1, .reduction_db = 24, .attack_frames = 0, .hold_frames = 3, .release_frames = 0 });
    try std.testing.expectError(error.ProfileExceeded, graph.beginDuck(1, .{ .id = 2, .reduction_db = 2 }));
    var out: [1]f32 = undefined;
    try render(graph, 1, &.{1}, &out);
    try near(sc.dbToLinear(-12), out[0]);
    try render(graph, 1, &.{1}, &out);
    const meter = try graph.busMeter(1, false);
    try near(sc.dbToLinear(-12), meter.meter.rms);
    try std.testing.expect(!meter.meter.partial);
    try graph.endDuck(1, 1);
    try render(graph, 1, &.{1}, &out);
    try near(1, out[0]);
}

test "init failure cleans every allocated state and render does not allocate" {
    const desc: bg.BusGraphDesc = .{ .buses = &.{ .{ .id = 1, .layout = ch.mono }, .{ .id = 2, .layout = ch.stereo, .effects = &.{.{ .id = 20, .kind = .{ .compressor = .{ .detector_bus = 1 } } }} } }, .output_bus = 2 };
    try std.testing.checkAllAllocationFailures(a, allocationCase, .{desc});
    var buffer: [262144]u8 align(@alignOf(bg.Graph)) = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&buffer);
    const graph = try bg.Graph.init(fixed.allocator(), desc, .{});
    defer graph.deinit(fixed.allocator());
    const used = fixed.end_index;
    var output: [2]f32 = undefined;
    for (0..1000) |_| try render(graph, 2, &.{ 0.2, -0.2 }, &output);
    try std.testing.expectEqual(used, fixed.end_index);
    try std.testing.expect(used <= graph.snapshot().state_bytes);
    try std.testing.expectError(error.InvalidFrameState, graph.processFrame(&output));
}
fn allocationCase(allocator: std.mem.Allocator, desc: bg.BusGraphDesc) !void {
    const graph = try bg.Graph.init(allocator, desc, .{});
    defer graph.deinit(allocator);
}

test "each compressor registry field changes actual PCM and snapshots" {
    const cases = [_]struct { target: bg.Target, value: f32, detector: f32, expected_reduction: f32, expected_makeup: f32 = 0 }{
        .{ .target = .{ .compressor_threshold_dbfs = 20 }, .value = 0, .detector = 1, .expected_reduction = 0.5625 },
        .{ .target = .{ .compressor_ratio = 20 }, .value = 1, .detector = 1, .expected_reduction = 0 },
        .{ .target = .{ .compressor_knee_db = 20 }, .value = 0, .detector = sc.dbToLinear(-18), .expected_reduction = 0 },
        .{ .target = .{ .compressor_attack_frames = 20 }, .value = 2, .detector = 1, .expected_reduction = 12 * (1 - @exp(@as(f32, -0.5))) },
        .{ .target = .{ .compressor_makeup_db = 20 }, .value = 6, .detector = 0, .expected_reduction = 0, .expected_makeup = 6 },
    };
    for (cases) |case| {
        const graph = try compressorGraph(preset());
        defer graph.deinit(a);
        try graph.applyTarget(case.target, case.value, 0);
        var out: [1]f32 = undefined;
        try graph.beginFrame();
        try graph.addInputFrame(1, &.{case.detector}, 1);
        try graph.addInputFrame(2, &.{1}, 1);
        try graph.processFrame(&out);
        const snapshot = try graph.compressorSnapshot(20);
        try near(case.expected_reduction, snapshot.signal_reduction_db);
        try near(sc.dbToLinear(case.expected_makeup - case.expected_reduction), out[0]);
    }
    const graph = try compressorGraph(preset());
    defer graph.deinit(a);
    try graph.applyTarget(.{ .compressor_hold_frames = 20 }, 2, 0);
    var out: [1]f32 = undefined;
    try graph.beginFrame();
    try graph.addInputFrame(1, &.{1}, 1);
    try graph.addInputFrame(2, &.{1}, 1);
    try graph.processFrame(&out);
    for (0..2) |_| {
        try render(graph, 2, &.{1}, &out);
        try near(sc.dbToLinear(-12), out[0]);
    }
    try graph.applyTarget(.{ .compressor_release_frames = 20 }, 2, 0);
    try render(graph, 2, &.{1}, &out);
    try near(sc.dbToLinear(-12 * @exp(@as(f32, -0.5))), out[0]);
    const actual = try graph.compressorSnapshot(20);
    try std.testing.expectEqual(@as(u32, 2), actual.preset.hold_frames);
    try std.testing.expectEqual(@as(u32, 2), actual.preset.release_frames);
}
fn compressorGraph(p: sc.SidechainPreset) !*bg.Graph {
    return bg.Graph.init(a, .{ .buses = &.{ .{ .id = 1, .layout = ch.mono }, .{ .id = 2, .layout = ch.mono, .effects = &.{.{ .id = 20, .kind = .{ .compressor = .{ .detector_bus = 1, .preset = p } } }} } }, .output_bus = 2 }, .{});
}

test "refined bounds and unsupported multi compressor chains reject explicitly" {
    try std.testing.expectError(error.InvalidParameter, bg.Graph.init(a, .{ .sample_rate = 44100, .buses = &.{.{ .id = 1, .layout = ch.mono }}, .output_bus = 1 }, .{}));
    try std.testing.expectError(error.InvalidParameter, bg.Graph.init(a, .{ .buses = &.{.{ .id = 1, .layout = ch.mono, .gain = 4.001 }}, .output_bus = 1 }, .{}));
    try std.testing.expectError(error.InvalidParameter, bg.Graph.init(a, .{ .buses = &.{.{ .id = 1, .layout = ch.mono, .effects = &.{.{ .id = 10, .kind = .{ .lowpass_hz = 19 } }} }}, .output_bus = 1 }, .{}));
    try std.testing.expectError(error.UnsupportedEffectChain, bg.Graph.init(a, .{ .buses = &.{ .{ .id = 1, .layout = ch.mono }, .{ .id = 2, .layout = ch.mono, .effects = &.{ .{ .id = 10, .kind = .{ .compressor = .{ .detector_bus = 1 } } }, .{ .id = 20, .kind = .{ .compressor = .{ .detector_bus = 1 } } } } } }, .output_bus = 2 }, .{}));
}

test "prepared static registry is complete typed and each entry resolves" {
    const graph = try bg.Graph.init(a, .{ .buses = &.{
        .{ .id = 1, .layout = ch.stereo, .effects = &.{ .{ .id = 10, .kind = .{ .gain = 1 } }, .{ .id = 11, .kind = .{ .lowpass_hz = 1000 } }, .{ .id = 12, .kind = .{ .delay_frames = 2 } } } },
        .{ .id = 2, .layout = ch.stereo, .effects = &.{.{ .id = 20, .kind = .{ .compressor = .{ .detector_bus = 1, .preset = preset() } } }} },
    }, .audio_edges = &.{.{ .id = 100, .source = 1, .destination = 2, .route_group = 50 }}, .output_bus = 2 }, .{});
    defer graph.deinit(a);
    // Two stereo buses: 8 targets; edge send+route: 2; gain:2, filter:2,
    // pure latency:1, compressor bypass+seven parameters:8.
    try std.testing.expectEqual(@as(usize, 23), graph.registry().len);
    for (graph.registry()) |target| {
        const info = try graph.targetInfo(target);
        try std.testing.expect(info.latency_preserving);
        try std.testing.expect(std.math.isFinite(info.minimum));
        try std.testing.expect(std.math.isFinite(info.maximum));
    }
}

test "sidechain lookahead dry send rejoin aligns every canonical channel" {
    for (ch.canonical_layouts) |layout| {
        var p = preset();
        p.lookahead_frames = 3;
        const graph = try bg.Graph.init(a, .{ .buses = &.{
            .{ .id = 1, .layout = layout },                                                                                               .{ .id = 2, .layout = layout },
            .{ .id = 3, .layout = layout, .effects = &.{.{ .id = 30, .kind = .{ .compressor = .{ .detector_bus = 1, .preset = p } } }} }, .{ .id = 4, .layout = layout },
        }, .audio_edges = &.{ .{ .id = 1, .source = 2, .destination = 3 }, .{ .id = 2, .source = 2, .destination = 4 }, .{ .id = 3, .source = 3, .destination = 4 } }, .output_bus = 4 }, .{});
        defer graph.deinit(a);
        var out: [8]f32 = undefined;
        for (0..8) |frame| {
            var input: [8]f32 = @splat(0);
            if (frame == 0) for (0..layout.count) |i| {
                input[i] = @as(f32, @floatFromInt(i + 1)) / 8;
            };
            try render(graph, 2, input[0..layout.count], out[0..layout.count]);
            for (0..layout.count) |i| try near(if (frame == 3) @as(f32, @floatFromInt(i + 1)) / 4 else 0, out[i]);
        }
    }
}

test "exact owned-state budget admits equality and rejects one byte less" {
    const desc: bg.BusGraphDesc = .{ .buses = &.{ .{ .id = 1, .layout = ch.mono }, .{ .id = 2, .layout = ch.stereo, .effects = &.{.{ .id = 20, .kind = .{ .compressor = .{ .detector_bus = 1 } } }} } }, .output_bus = 2 };
    const initial = try bg.Graph.init(a, desc, .{});
    const required = initial.snapshot().state_bytes;
    initial.deinit(a);
    const exact = try bg.Graph.init(a, desc, .{ .state_bytes = required });
    defer exact.deinit(a);
    try std.testing.expectError(error.StateBudgetExceeded, bg.Graph.init(a, desc, .{ .state_bytes = required - 1 }));
}

test "compressor bypass preserves independent automation and reports actual applied attenuation" {
    for ([_]f32{ 18, 24 }) |cap| {
        var p = preset();
        p.lookahead_frames = 2;
        p.combined_cap_db = cap;
        const graph = try compressorGraph(p);
        defer graph.deinit(a);
        try graph.beginDuck(2, .{ .id = 1, .reduction_db = 12, .attack_frames = 0, .hold_frames = 30 });
        var out: [1]f32 = undefined;
        for (0..4) |_| {
            try graph.beginFrame();
            try graph.addInputFrame(1, &.{1}, 1);
            try graph.addInputFrame(2, &.{1}, 1);
            try graph.processFrame(&out);
        }
        try near(sc.dbToLinear(-cap), out[0]);
        try graph.applyTarget(.{ .effect_bypass = 20 }, 1, 4);
        for (0..4) |i| {
            try graph.beginFrame();
            try graph.addInputFrame(1, &.{1}, 1);
            try graph.addInputFrame(2, &.{1}, 1);
            try graph.processFrame(&out);
            const requested_signal: f32 = 12 * (1 - @as(f32, @floatFromInt(i + 1)) / 4);
            const expected_signal = @min(requested_signal, cap - 12);
            try near(sc.dbToLinear(-12 - expected_signal), out[0]);
            const snap = try graph.compressorSnapshot(20);
            try near(12, snap.signal_reduction_db);
            try near(expected_signal, snap.applied_signal_reduction_db);
            try near(12, snap.applied_automation_reduction_db);
            try near(12 + expected_signal, snap.combined_reduction_db);
        }
        try graph.beginFrame();
        try graph.addInputFrame(1, &.{1}, 1);
        try graph.addInputFrame(2, &.{1}, 1);
        try graph.processFrame(&out);
        try near(sc.dbToLinear(-12), out[0]);
        try std.testing.expectEqual(@as(u32, 2), graph.snapshot().latency_frames);
    }
}

test "nonfinite input and overflow become counted silence without poisoning filter delay state" {
    const graph = try bg.Graph.init(a, .{ .buses = &.{.{ .id = 1, .layout = ch.mono, .effects = &.{ .{ .id = 10, .kind = .{ .gain = 4 } }, .{ .id = 11, .kind = .{ .lowpass_hz = 20000 } }, .{ .id = 12, .kind = .{ .delay_frames = 1 } } } }}, .output_bus = 1 }, .{});
    defer graph.deinit(a);
    var out: [1]f32 = undefined;
    try render(graph, 1, &.{std.math.nan(f32)}, &out);
    try near(0, out[0]);
    try render(graph, 1, &.{std.math.floatMax(f32)}, &out);
    try near(0, out[0]);
    try render(graph, 1, &.{0}, &out);
    try near(0, out[0]);
    try std.testing.expectEqual(@as(u64, 2), graph.snapshot().invalid_samples);
    try render(graph, 1, &.{0.25}, &out);
    try render(graph, 1, &.{0}, &out);
    try std.testing.expect(std.math.isFinite(out[0]) and out[0] > 0);
}

const std = @import("std");
const br = @import("sme-bus-runtime");
const ch = @import("sme-channels");
const a = std.testing.allocator;
fn desc() br.bg.BusGraphDesc {
    return .{ .buses = &.{.{ .id = 1, .layout = ch.mono, .meter_window_frames = 2 }}, .output_bus = 1 };
}
test "TASK013 prepared graph route batch ownership and immutable generation catalog" {
    const manager = try br.Manager.create(a);
    defer manager.deinit() catch unreachable;
    const graph = try manager.prepareGraph(desc(), .{}, .{ .music_bus = 1 });
    const routes = try manager.prepareRoutes(graph, ch.mono, &.{.{ .bus = 1 }});
    const batch = try manager.prepareBatch(graph, &.{.{ .target = .{ .target = .{ .bus_gain = 1 }, .value = 0.5 } }});
    try manager.retainBatch(batch);
    try std.testing.expectError(error.GraphBusy, manager.releaseGraph(graph));
    manager.releaseBatchReference(batch);
    const slot = try manager.get(graph);
    var trial = br.Trial.init(slot.graph);
    try manager.preflightBatch(batch, graph, &trial);
    manager.applyBatch(batch);
    try slot.graph.beginFrame();
    try slot.graph.addInputFrame(1, &.{1}, 1);
    var out: [1]f32 = undefined;
    try slot.graph.processFrame(&out);
    try std.testing.expectEqual(@as(f32, 0.5), out[0]);
    slot.active.store(true, .release);
    try std.testing.expectError(error.GraphBusy, manager.releaseRoutes(routes));
    slot.active.store(false, .release);
    try manager.releaseGraph(graph);
    try std.testing.expectError(error.StaleGraph, manager.get(graph));
    try std.testing.expectError(error.StaleRoute, manager.route(routes));
}
test "TASK013 dynamic atomic batch trial never mutates real state on invalid final request" {
    const manager = try br.Manager.create(a);
    defer manager.deinit() catch unreachable;
    const graph = try manager.prepareGraph(desc(), .{ .duck_requests = 1 }, .{ .music_bus = 1 });
    const batch = try manager.prepareBatch(graph, &.{ .{ .target = .{ .target = .{ .bus_gain = 1 }, .value = 0.1 } }, .{ .begin_duck = .{ .bus = 1, .target = .{ .id = 1, .reduction_db = 6 } } }, .{ .begin_duck = .{ .bus = 1, .target = .{ .id = 2, .reduction_db = 6 } } } });
    const slot = try manager.get(graph);
    var trial = br.Trial.init(slot.graph);
    try std.testing.expectError(error.ProfileExceeded, manager.preflightBatch(batch, graph, &trial));
    try std.testing.expectEqual(@as(usize, 0), slot.graph.buses[0].automation.count());
    try std.testing.expectEqual(@as(f32, 1), slot.graph.buses[0].gain.current);
}
test "TASK013 actual graph transfer and completed partial publication" {
    const manager = try br.Manager.create(a);
    defer manager.deinit() catch unreachable;
    const graph = try manager.prepareGraph(desc(), .{}, .{ .music_bus = 1 });
    const slot = try manager.get(graph);
    try std.testing.expectEqual(@as(f64, 64), slot.binding.defaults[0].transfer_bound);
    slot.origin = 11;
    var out: [1]f32 = undefined;
    for (0..3) |_| {
        try slot.graph.beginFrame();
        try slot.graph.addInputFrame(1, &.{0.25}, 1);
        try slot.graph.processFrame(&out);
    }
    manager.publish(graph, 14);
    const observation = try manager.observe(graph, 1);
    try std.testing.expectEqual(@as(u64, 3), observation.graph_rendered_frames);
    try std.testing.expectEqual(@as(u64, 0), observation.invalid_samples);
    try std.testing.expectEqual(@as(u64, 11), observation.completed.start_frame);
    try std.testing.expectEqual(@as(u64, 13), observation.completed.end_frame);
    try std.testing.expectEqual(@as(u32, 1), observation.partial.valid_frames);
    try std.testing.expectEqual(@as(f32, 0.25), observation.completed.rms);
}
test "TASK013 manager context prevents cross-runtime handle rebinding" {
    const first = try br.Manager.create(a);
    defer first.deinit() catch unreachable;
    const second = try br.Manager.create(a);
    defer second.deinit() catch unreachable;
    const x = try first.prepareGraph(desc(), .{}, .{ .music_bus = 1 });
    _ = try second.prepareGraph(desc(), .{}, .{ .music_bus = 1 });
    try std.testing.expectError(error.StaleGraph, second.get(x));
}
test "TASK013 sealed route universe includes future detector and larger audio paths" {
    const manager = try br.Manager.create(a);
    defer manager.deinit() catch unreachable;
    const graph = try manager.prepareGraph(.{ .buses = &.{
        .{ .id = 1, .layout = ch.mono, .effects = &.{.{ .id = 7, .kind = .{ .compressor = .{ .detector_bus = 3 } } }} },
        .{ .id = 2, .layout = ch.mono },
        .{ .id = 3, .layout = ch.mono },
        .{ .id = 4, .layout = ch.mono },
    }, .audio_edges = &.{ .{ .id = 8, .source = 2, .destination = 3 }, .{ .id = 9, .source = 4, .destination = 1 } }, .output_bus = 1 }, .{}, .{ .music_bus = 1 });
    const slot = try manager.get(graph);
    const original_bound = slot.binding.metric_bounds[0];
    try std.testing.expect(!slot.binding.detector_dependencies[0]);
    const detector = try manager.prepareRoutes(graph, ch.mono, &.{.{ .bus = 2 }});
    try std.testing.expectEqual(@as(f64, 0), (try manager.route(detector)).prepared.transfer_bound);
    try std.testing.expect(slot.binding.detector_dependencies[0]);
    _ = try manager.prepareRoutes(graph, ch.mono, &.{.{ .bus = 4 }});
    try std.testing.expect(slot.binding.metric_bounds[0] > original_bound);
    try manager.retainGraph(graph);
    manager.releaseGraphReference(graph);
    try std.testing.expectError(error.GraphBusy, manager.prepareRoutes(graph, ch.mono, &.{.{ .bus = 1 }}));
}
const TestProfile = struct {
    audibility_window_frames: u64 = 100,
    pub fn validate(_: @This()) !void {}
};
const TestAmplitude = struct { value_q24: u32 = 0, initialized: bool = false, frame: u64 = 0 };
test "TASK013 quiet layer multiplies full graph bound before final Q24 saturation" {
    var state: TestAmplitude = .{};
    const quiet: f32 = 0.000001;
    const expected: u32 = @intFromFloat(@as(f64, quiet) * 1_000_000 * (1 << 24));
    try std.testing.expectEqual(expected, try br.sampleComposed(&state, TestProfile{}, 0, quiet, 1, 1, 1, 1_000_000));
    try std.testing.expectEqual(@as(u32, 64 << 24), try br.sampleComposed(&state, TestProfile{}, 100, 1, 1, 1, 1, 1_000_000));
}
fn allocationLifecycle(allocator: std.mem.Allocator) !void {
    const manager = try br.Manager.create(allocator);
    defer manager.deinit() catch unreachable;
    const graph = try manager.prepareGraph(desc(), .{}, .{ .music_bus = 1 });
    _ = try manager.prepareRoutes(graph, ch.mono, &.{.{ .bus = 1 }});
    const batch = try manager.prepareBatch(graph, &.{.{ .target = .{ .target = .{ .bus_gain = 1 }, .value = 0.5 } }});
    try manager.retainBatch(batch);
    manager.releaseBatchReference(batch);
}
test "TASK013 every Control preparation allocation failpoint releases owned heap" {
    try std.testing.checkAllAllocationFailures(a, allocationLifecycle, .{});
}
test "TASK013 render frames targets trials and meter publication allocate nothing" {
    var failing = std.testing.FailingAllocator.init(a, .{});
    const manager = try br.Manager.create(failing.allocator());
    defer manager.deinit() catch unreachable;
    const graph = try manager.prepareGraph(desc(), .{}, .{ .music_bus = 1 });
    const batch = try manager.prepareBatch(graph, &.{.{ .target = .{ .target = .{ .bus_gain = 1 }, .value = 0.5, .ramp_frames = 8 } }});
    failing.fail_index = failing.alloc_index;
    const before = failing.alloc_index;
    const slot = try manager.get(graph);
    var trial = br.Trial.init(slot.graph);
    try manager.preflightBatch(batch, graph, &trial);
    manager.applyBatch(batch);
    var output: [1]f32 = undefined;
    for (0..64) |frame| {
        try slot.graph.beginFrame();
        try slot.graph.addInputFrame(1, &.{1}, 1);
        try slot.graph.processFrame(&output);
        manager.publish(graph, frame + 1);
        _ = try manager.observe(graph, 1);
    }
    try std.testing.expectEqual(before, failing.alloc_index);
    try std.testing.expectEqual(@as(f32, 0.5), output[0]);
}
test "TASK013 exhausted prepared generations fail without replacing live identities" {
    const manager = try br.Manager.create(a);
    defer manager.deinit() catch unreachable;
    const graph = try manager.prepareGraph(desc(), .{}, .{ .music_bus = 1 });
    manager.next_generation = std.math.maxInt(u64);
    try std.testing.expectError(error.GenerationExhausted, manager.prepareRoutes(graph, ch.mono, &.{.{ .bus = 1 }}));
    try std.testing.expectError(error.GenerationExhausted, manager.prepareGraph(desc(), .{}, .{ .music_bus = 1 }));
    try std.testing.expectEqual(graph.generation, (try manager.get(graph)).generation);
}
test "TASK013 initial publication exposes configured empty windows at activation origin" {
    const manager = try br.Manager.create(a);
    defer manager.deinit() catch unreachable;
    const graph = try manager.prepareGraph(desc(), .{}, .{ .music_bus = 1 });
    (try manager.get(graph)).origin = 100;
    try std.testing.expectError(error.InvalidState, manager.observe(graph, 1));
    manager.publish(graph, 100);
    const value = try manager.observe(graph, 1);
    try std.testing.expectEqual(@as(u64, 0), value.graph_rendered_frames);
    for ([_]br.sc.MeterSnapshot{ value.partial, value.completed }) |meter| {
        try std.testing.expectEqual(@as(u32, 2), meter.window_frames);
        try std.testing.expectEqual(@as(u32, 0), meter.valid_frames);
        try std.testing.expectEqual(@as(u64, 100), meter.start_frame);
        try std.testing.expectEqual(@as(u64, 100), meter.end_frame);
        try std.testing.expect(meter.partial);
    }
}
test "TASK013 every legacy adapter retains actual detector dependency metadata" {
    const manager = try br.Manager.create(a);
    defer manager.deinit() catch unreachable;
    const graph = try manager.prepareGraph(.{ .buses = &.{
        .{ .id = 1, .layout = ch.mono, .effects = &.{.{ .id = 1, .kind = .{ .compressor = .{ .detector_bus = 2 } } }} },
        .{ .id = 2, .layout = ch.mono },
    }, .output_bus = 1 }, .{}, .{ .music_bus = 1, .sfx_bus = 2, .legacy_music_bus = 1, .legacy_master_bus = 1 });
    const binding = &(try manager.get(graph)).binding;
    try std.testing.expect(binding.sfx.?.detector_dependency);
    try std.testing.expectEqual(@as(f64, 0), binding.sfx.?.transfer_bound);
    try std.testing.expect(binding.legacyDetectorDependency(.sfx));
    try std.testing.expect(!binding.legacyDetectorDependency(.music));
    try std.testing.expect(!binding.legacyDetectorDependency(.master));
}
test "TASK013 detector-fed reverb protects admitted future sends even before a send is enabled" {
    const manager = try br.Manager.create(a);
    defer manager.deinit() catch unreachable;
    const graph = try manager.prepareGraph(.{ .buses = &.{
        .{ .id = 1, .layout = ch.mono, .effects = &.{.{ .id = 1, .kind = .{ .compressor = .{ .detector_bus = 2 } } }} },
        .{ .id = 2, .layout = ch.mono },
    }, .output_bus = 1 }, .{}, .{ .music_bus = 1, .sfx_bus = 1, .legacy_music_bus = 1, .legacy_master_bus = 1, .reverb_bus = 2 });
    const binding = &(try manager.get(graph)).binding;
    try std.testing.expect(!binding.sfx.?.detector_dependency);
    try std.testing.expect(binding.reverb.?.detector_dependency);
    inline for (.{ br.Binding.LegacyBus.sfx, br.Binding.LegacyBus.music, br.Binding.LegacyBus.master }) |bus| try std.testing.expect(binding.legacyDetectorDependency(bus));
}

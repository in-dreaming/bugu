//! Partial production Ring order integration. No complete recording profile.
const std = @import("std");
const order = @import("sme-capture-order");
const Ring = @import("sme-streaming").Ring;
const expect = std.testing.expect;
const equal = std.testing.expectEqual;
fn makeRing(pcm: []f32, generation: u64) Ring {
    return .{ .generation = generation, .pcm = pcm, .channels = 1, .capacity_frames = @intCast(pcm.len), .start_cursor = 0, .start_loop_epoch = 0, .frames = 64, .loop = null };
}

test "order capture retains actual A B A sample release order across rings" {
    if (!order.supported_target) return error.SkipZigTest;
    var a_pcm: [4]f32 = undefined;
    var b_pcm: [4]f32 = undefined;
    var a = makeRing(&a_pcm, 7);
    var b = makeRing(&b_pcm, 9);
    try a.publish(&.{ 1, 2, 3 });
    try b.publish(&.{ 4, 5, 6 });
    var storage: order.Storage(16) = .{};
    try storage.initInPlace(.render);
    a.order_render = .{ .collector = &storage.collector, .index = 4, .generation = 7 };
    b.order_render = .{ .collector = &storage.collector, .index = 1, .generation = 9 };
    storage.collector.begin(1);
    var output: [1]f32 = undefined;
    try expect(a.peek(0, 0, &output));
    try equal(@as(f32, 1), output[0]);
    a.consume();
    try expect(b.peek(0, 0, &output));
    try equal(@as(f32, 4), output[0]);
    b.consume();
    try expect(a.peek(1, 0, &output));
    try equal(@as(f32, 2), output[0]);
    a.consume();
    storage.collector.end(0);
    const begin = storage.collector.pop().?;
    try equal(order.Role.render, begin.role);
    try equal(@as(u64, 1), begin.point_ordinal);
    const indices = [_]u64{ 4, 4, 1, 1, 4, 4 };
    const generations = [_]u64{ 7, 7, 9, 9, 7, 7 };
    const values = [_]u64{ 1, 1, 1, 1, 2, 2 };
    for (indices, generations, values, 0..) |index, generation, value, i| {
        const point = storage.collector.pop().?;
        try equal(order.Site.consumed_release, point.site.?);
        try equal(if (i % 2 == 0) order.Edge.before else order.Edge.after, point.edge);
        try equal(index, point.index);
        try equal(generation, point.generation);
        try equal(value, point.value.?);
        try equal(@as(u64, @intCast(i + 2)), point.point_ordinal);
    }
    const end = storage.collector.pop().?;
    try equal(@as(u64, 8), end.point_count);
    try expect(storage.collector.pop() == null);
    try expect(!storage.collector.incomplete());
    // Only after all producers and the consumer are quiescent.
    a.order_render = null;
    b.order_render = null;
    b.consume();
    try expect(storage.collector.pop() == null);
}

test "order capture observes actual Control loads and publish while RingFull preserves its error" {
    if (!order.supported_target) return error.SkipZigTest;
    var pcm: [4]f32 = undefined;
    var ring = makeRing(&pcm, 3);
    var storage: order.Storage(32) = .{};
    try storage.initInPlace(.control);
    ring.order_control = .{ .collector = &storage.collector, .index = 2, .generation = 3 };
    storage.collector.begin(1);
    try ring.publish(&.{ 3, 4, 5, 6 });
    storage.collector.end(0);
    _ = storage.collector.pop().?;
    const sites = [_]order.Site{ .ring_consumed, .ring_consumed, .ring_produced, .ring_produced, .produced_release, .produced_release };
    const values = [_]?u64{ null, 0, null, 0, 4, 4 };
    for (sites, values, 0..) |site, value, i| {
        const point = storage.collector.pop().?;
        try equal(site, point.site.?);
        try equal(value, point.value);
        try equal(if (i % 2 == 0) order.Edge.before else order.Edge.after, point.edge);
    }
    try equal(@as(u64, 8), storage.collector.pop().?.point_count);
    storage.collector.begin(2);
    try std.testing.expectError(error.RingFull, ring.publish(&.{9}));
    storage.collector.end(17);
    _ = storage.collector.pop().?;
    for (0..4) |_| _ = storage.collector.pop().?;
    const failed = storage.collector.pop().?;
    try equal(@as(u32, 17), failed.result_code);
    try equal(@as(u64, 6), failed.point_count);
    try equal(@as(u64, 4), ring.produced.load(.acquire));
    try expect(!storage.collector.incomplete());
}

test "paused order consumer fills finite queue but actual PCM releases continue permanently incomplete" {
    if (!order.supported_target) return error.SkipZigTest;
    var pcm: [16]f32 = undefined;
    var ring = makeRing(&pcm, 1);
    try ring.publish(&@as([16]f32, @splat(1)));
    var storage: order.Storage(2) = .{};
    try storage.initInPlace(.render);
    ring.order_render = .{ .collector = &storage.collector, .index = 0, .generation = 1 };
    storage.collector.begin(1);
    for (0..8) |_| ring.consume();
    try equal(@as(u64, 8), ring.consumed.load(.acquire));
    try expect(storage.collector.incomplete());
    const first_failure = storage.collector.failureValue();
    while (storage.collector.pop() != null) {}
    for (0..8) |_| ring.consume();
    storage.collector.end(0);
    try equal(@as(u64, 16), ring.consumed.load(.acquire));
    try equal(first_failure, storage.collector.failureValue());
    try expect(storage.collector.incomplete());
}

test "default rings have no order attachment and preserve ordinary PCM cursor behavior" {
    if (!order.supported_target) return error.SkipZigTest;
    var pcm: [2]f32 = undefined;
    var ring = makeRing(&pcm, 1);
    try expect(ring.order_control == null and ring.order_render == null);
    try ring.publish(&.{ 7, 8 });
    var output: [1]f32 = undefined;
    try expect(ring.peek(0, 0, &output));
    try equal(@as(f32, 7), output[0]);
    ring.consume();
    try equal(@as(u64, 1), ring.available());
    try expect(ring.peek(1, 0, &output));
    try equal(@as(f32, 8), output[0]);
    ring.consume();
    try equal(@as(u64, 0), ring.available());
}

test "wrong role bindings fail capture while actual Control publish and Render consume continue" {
    if (!order.supported_target) return error.SkipZigTest;
    var pcm: [4]f32 = undefined;
    var ring = makeRing(&pcm, 1);
    var wrong_control: order.Storage(8) = .{};
    var wrong_render: order.Storage(8) = .{};
    try wrong_control.initInPlace(.render);
    try wrong_render.initInPlace(.control);
    wrong_control.collector.begin(1);
    ring.order_control = .{ .collector = &wrong_control.collector, .index = 0, .generation = 1 };
    try ring.publish(&.{ 11, 12 });
    try equal(order.Failure.role_mismatch, wrong_control.collector.failureValue());
    try equal(@as(u64, 2), ring.produced.load(.acquire));
    _ = wrong_control.collector.pop().?; // Only the actual begin was published.
    try expect(wrong_control.collector.pop() == null);
    wrong_render.collector.begin(1);
    ring.order_render = .{ .collector = &wrong_render.collector, .index = 0, .generation = 1 };
    var output: [1]f32 = undefined;
    try expect(ring.peek(0, 0, &output));
    try equal(@as(f32, 11), output[0]);
    ring.consume();
    try equal(@as(u64, 1), ring.consumed.load(.acquire));
    try equal(order.Failure.role_mismatch, wrong_render.collector.failureValue());
    _ = wrong_render.collector.pop().?;
    try expect(wrong_render.collector.pop() == null);
}

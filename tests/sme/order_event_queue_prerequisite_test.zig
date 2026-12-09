//! Partial observation of actual group-event queue operations. These tests own
//! every producer and consumer on one thread; lifecycle changes are quiescent.
//! No complete capture, engine execution, or cross-role causal clock is claimed.
const std = @import("std");
const trace = @import("sme-trace");
const order = @import("sme-capture-order");
const PcmRing = @import("sme-streaming").Ring;
const t = std.testing;
const Queue = trace.Ring(u32, 2);

const Point = struct {
    site: order.Site,
    edge: order.Edge,
    value: ?u64,
    index: u64 = 0,
    generation: u64 = 1,
};

fn expectOperation(lane: *order.RoleCollector, role: order.Role, operation: u64, points: []const Point, result_code: u32) !void {
    const first = lane.pop() orelse return error.MissingBegin;
    try t.expectEqual(order.Kind.begin, first.kind);
    try t.expectEqual(role, first.role);
    try t.expectEqual(operation, first.operation);
    try t.expectEqual(@as(u64, 1), first.point_ordinal);
    for (points, 0..) |expected, i| {
        const actual = lane.pop() orelse return error.MissingPoint;
        try t.expectEqual(order.Kind.point, actual.kind);
        try t.expectEqual(role, actual.role);
        try t.expectEqual(operation, actual.operation);
        try t.expectEqual(first.sequence + i + 1, actual.sequence);
        try t.expectEqual(@as(u64, @intCast(i + 2)), actual.point_ordinal);
        try t.expectEqual(expected.site, actual.site.?);
        try t.expectEqual(expected.edge, actual.edge);
        try t.expectEqual(expected.value, actual.value);
        try t.expectEqual(expected.index, actual.index);
        try t.expectEqual(expected.generation, actual.generation);
    }
    const last = lane.pop() orelse return error.MissingEnd;
    try t.expectEqual(order.Kind.end, last.kind);
    try t.expectEqual(role, last.role);
    try t.expectEqual(operation, last.operation);
    try t.expectEqual(@as(u64, @intCast(points.len + 2)), last.point_count);
    try t.expectEqual(last.point_count, last.point_ordinal);
    try t.expectEqual(first.sequence + points.len + 1, last.sequence);
    try t.expectEqual(result_code, last.result_code);
    try t.expect(lane.pop() == null);
    try t.expect(!lane.incomplete());
}

fn binding(lane: *order.RoleCollector, queue: *const Queue) order.Binding {
    // Lifecycle-only observation, never a second read in the queue data path.
    return .{ .collector = lane, .index = 0, .generation = queue.reset_epoch.load(.acquire) };
}

test "event queue defaults preserve empty full disabled outcomes and quiescent reset" {
    var queue: Queue = .{};
    try t.expect(queue.order_render == null and queue.order_control == null);
    try t.expect(queue.offline_causal_hooks == null);
    try t.expect(queue.pop() == null);
    try t.expect(queue.push(11));
    try t.expect(queue.push(22));
    try t.expect(!queue.push(33));
    try t.expectEqual(@as(u64, 2), queue.head.load(.acquire));
    try t.expectEqual(@as(u64, 0), queue.tail.load(.acquire));
    try t.expectEqual(@as(u64, 1), queue.lost.load(.acquire));
    try t.expectEqual(@as(u64, 2), queue.high_water.load(.acquire));
    try t.expectEqual(@as(?u32, 11), queue.pop());
    try t.expectEqual(@as(?u32, 22), queue.pop());
    try t.expect(queue.pop() == null);
    try t.expectError(error.IncompleteTrace, queue.requireComplete());
    try queue.resetQuiescent(7);
    try queue.requireComplete();
    try t.expectEqual(@as(u64, 7), queue.reset_epoch.load(.acquire));
    try t.expectError(error.InvalidEvent, queue.resetQuiescent(7));
    queue.setEnabled(false);
    try t.expect(!queue.push(44));
    try t.expect(queue.pop() == null);
    try queue.resetQuiescent(8);
    try t.expectError(error.IncompleteTrace, queue.requireComplete());
}

test "event queue real empty push pop points distinguish absent from observed zero" {
    if (!order.supported_target) return error.SkipZigTest;
    var queue: Queue = .{};
    var render: order.Storage(32) = .{};
    var control: order.Storage(32) = .{};
    try render.initInPlace(.render);
    try control.initInPlace(.control);
    queue.order_render = binding(&render.collector, &queue);
    queue.order_control = binding(&control.collector, &queue);

    control.collector.begin(1);
    try t.expect(queue.pop() == null);
    control.collector.end(9);
    try expectOperation(&control.collector, .control, 1, &.{
        .{ .site = .group_event_pop, .edge = .before, .value = null },
        .{ .site = .group_event_pop, .edge = .after, .value = 0 },
    }, 9);

    render.collector.begin(1);
    try t.expect(queue.push(11));
    try t.expect(queue.push(22));
    render.collector.end(17);
    try expectOperation(&render.collector, .render, 1, &.{
        .{ .site = .group_event_space, .edge = .before, .value = null },
        .{ .site = .group_event_space, .edge = .after, .value = 0 },
        .{ .site = .group_event_publish, .edge = .before, .value = 1 },
        .{ .site = .group_event_publish, .edge = .after, .value = 1 },
        .{ .site = .group_event_space, .edge = .before, .value = null },
        .{ .site = .group_event_space, .edge = .after, .value = 0 },
        .{ .site = .group_event_publish, .edge = .before, .value = 2 },
        .{ .site = .group_event_publish, .edge = .after, .value = 2 },
    }, 17);
    try t.expectEqual(@as(u64, 2), queue.head.load(.acquire));
    try t.expectEqual(@as(u64, 0), queue.lost.load(.acquire));

    control.collector.begin(2);
    try t.expectEqual(@as(?u32, 11), queue.pop());
    try t.expectEqual(@as(?u32, 22), queue.pop());
    try t.expect(queue.pop() == null);
    control.collector.end(0);
    try expectOperation(&control.collector, .control, 2, &.{
        .{ .site = .group_event_pop, .edge = .before, .value = null },
        .{ .site = .group_event_pop, .edge = .after, .value = 2 },
        .{ .site = .group_event_return, .edge = .before, .value = 1 },
        .{ .site = .group_event_return, .edge = .after, .value = 1 },
        .{ .site = .group_event_pop, .edge = .before, .value = null },
        .{ .site = .group_event_pop, .edge = .after, .value = 2 },
        .{ .site = .group_event_return, .edge = .before, .value = 2 },
        .{ .site = .group_event_return, .edge = .after, .value = 2 },
        .{ .site = .group_event_pop, .edge = .before, .value = null },
        .{ .site = .group_event_pop, .edge = .after, .value = 2 },
    }, 0);
    try t.expectEqual(@as(u64, 2), queue.tail.load(.acquire));
    try t.expect(queue.offline_causal_hooks == null);
}

test "event queue and PCM releases share one genuine per-role sequence" {
    if (!order.supported_target) return error.SkipZigTest;
    var queue: Queue = .{};
    var pcm: [2]f32 = undefined;
    var ring: PcmRing = .{ .generation = 9, .pcm = &pcm, .channels = 1, .capacity_frames = 2, .start_cursor = 0, .start_loop_epoch = 0, .frames = 64, .loop = null };
    try ring.publish(&.{ 7, 8 });
    var render: order.Storage(16) = .{};
    try render.initInPlace(.render);
    queue.order_render = binding(&render.collector, &queue);
    ring.order_render = .{ .collector = &render.collector, .index = 3, .generation = 9 };
    render.collector.begin(1);
    try t.expect(queue.push(11));
    var output: [1]f32 = undefined;
    try t.expect(ring.peek(0, 0, &output));
    try t.expectEqual(@as(f32, 7), output[0]);
    ring.consume();
    try t.expect(queue.push(22));
    render.collector.end(0);
    try expectOperation(&render.collector, .render, 1, &.{
        .{ .site = .group_event_space, .edge = .before, .value = null },
        .{ .site = .group_event_space, .edge = .after, .value = 0 },
        .{ .site = .group_event_publish, .edge = .before, .value = 1 },
        .{ .site = .group_event_publish, .edge = .after, .value = 1 },
        .{ .site = .consumed_release, .edge = .before, .value = 1, .index = 3, .generation = 9 },
        .{ .site = .consumed_release, .edge = .after, .value = 1, .index = 3, .generation = 9 },
        .{ .site = .group_event_space, .edge = .before, .value = null },
        .{ .site = .group_event_space, .edge = .after, .value = 0 },
        .{ .site = .group_event_publish, .edge = .before, .value = 2 },
        .{ .site = .group_event_publish, .edge = .after, .value = 2 },
    }, 0);
    try t.expectEqual(@as(u64, 1), ring.consumed.load(.acquire));
    try t.expectEqual(@as(?u32, 11), queue.pop());
    try t.expectEqual(@as(?u32, 22), queue.pop());
}

test "event queue refuses attached reset and new capture uses the actual later epoch" {
    if (!order.supported_target) return error.SkipZigTest;
    var queue: Queue = .{};
    try queue.resetQuiescent(5);
    var render: order.Storage(8) = .{};
    var control: order.Storage(8) = .{};
    try render.initInPlace(.render);
    try control.initInPlace(.control);
    queue.order_render = binding(&render.collector, &queue);
    render.collector.begin(1);
    try t.expect(queue.push(11));
    render.collector.end(0);
    try expectOperation(&render.collector, .render, 1, &.{
        .{ .site = .group_event_space, .edge = .before, .value = null, .generation = 5 },
        .{ .site = .group_event_space, .edge = .after, .value = 0, .generation = 5 },
        .{ .site = .group_event_publish, .edge = .before, .value = 1, .generation = 5 },
        .{ .site = .group_event_publish, .edge = .after, .value = 1, .generation = 5 },
    }, 0);
    try t.expectError(error.InvalidState, queue.resetQuiescent(6));
    try t.expect(queue.order_render.?.collector == &render.collector);
    try t.expectEqual(@as(u64, 5), queue.order_render.?.generation);
    try t.expectEqual(@as(u64, 5), queue.reset_epoch.load(.acquire));
    try t.expectEqual(@as(u64, 1), queue.head.load(.acquire));
    try t.expectEqual(@as(u64, 0), queue.tail.load(.acquire));

    // Either live borrow is enough to forbid reset; neither rejection mutates it.
    queue.order_render = null;
    queue.order_control = binding(&control.collector, &queue);
    try t.expectError(error.InvalidState, queue.resetQuiescent(6));
    try t.expect(queue.order_control.?.collector == &control.collector);
    control.collector.begin(1);
    try t.expectEqual(@as(?u32, 11), queue.pop());
    control.collector.end(0);
    try expectOperation(&control.collector, .control, 1, &.{
        .{ .site = .group_event_pop, .edge = .before, .value = null, .generation = 5 },
        .{ .site = .group_event_pop, .edge = .after, .value = 1, .generation = 5 },
        .{ .site = .group_event_return, .edge = .before, .value = 1, .generation = 5 },
        .{ .site = .group_event_return, .edge = .after, .value = 1, .generation = 5 },
    }, 0);
    queue.order_control = null;
    try queue.resetQuiescent(6);
    var fresh: order.Storage(8) = .{};
    try fresh.initInPlace(.render);
    queue.order_render = binding(&fresh.collector, &queue);
    fresh.collector.begin(1);
    try t.expect(queue.push(22));
    fresh.collector.end(0);
    try expectOperation(&fresh.collector, .render, 1, &.{
        .{ .site = .group_event_space, .edge = .before, .value = null, .generation = 6 },
        .{ .site = .group_event_space, .edge = .after, .value = 0, .generation = 6 },
        .{ .site = .group_event_publish, .edge = .before, .value = 1, .generation = 6 },
        .{ .site = .group_event_publish, .edge = .after, .value = 1, .generation = 6 },
    }, 0);
    queue.order_render = null;
    try t.expectEqual(@as(?u32, 22), queue.pop());
    try t.expect(fresh.collector.pop() == null);
}

test "event queue order overflow stays sticky while all original queue outcomes continue" {
    if (!order.supported_target) return error.SkipZigTest;
    var queue: Queue = .{};
    var render: order.Storage(2) = .{};
    var control: order.Storage(2) = .{};
    try render.initInPlace(.render);
    try control.initInPlace(.control);
    queue.order_render = binding(&render.collector, &queue);
    queue.order_control = binding(&control.collector, &queue);
    render.collector.begin(1);
    try t.expect(queue.push(11));
    try t.expectEqual(order.Failure.queue_full, render.collector.failureValue());
    try t.expect(queue.push(22));
    render.collector.end(0);
    control.collector.begin(1);
    try t.expectEqual(@as(?u32, 11), queue.pop());
    try t.expectEqual(order.Failure.queue_full, control.collector.failureValue());
    try t.expectEqual(@as(?u32, 22), queue.pop());
    try t.expect(queue.pop() == null);
    control.collector.end(0);
    inline for (.{ &render.collector, &control.collector }) |lane| {
        try t.expectEqual(order.Kind.begin, lane.pop().?.kind);
        try t.expectEqual(@as(?u64, null), lane.pop().?.value);
        try t.expect(lane.pop() == null);
    }
    render.collector.begin(2);
    try t.expect(queue.push(44));
    try t.expect(queue.push(55));
    try t.expect(!queue.push(66));
    render.collector.end(17);
    control.collector.begin(2);
    try t.expectEqual(@as(?u32, 44), queue.pop());
    try t.expectEqual(@as(?u32, 55), queue.pop());
    control.collector.end(0);
    try t.expectEqual(@as(u64, 4), queue.head.load(.acquire));
    try t.expectEqual(@as(u64, 4), queue.tail.load(.acquire));
    try t.expectEqual(@as(u64, 1), queue.lost.load(.acquire));
    inline for (.{ &render.collector, &control.collector }) |lane| {
        try t.expectEqual(order.Failure.queue_full, lane.failureValue());
        try t.expect(lane.pop() == null);
    }
}

test "event queue rejects wrong role capture without changing successful push or pop" {
    if (!order.supported_target) return error.SkipZigTest;
    var queue: Queue = .{};
    var wrong_render: order.Storage(8) = .{};
    var wrong_control: order.Storage(8) = .{};
    try wrong_render.initInPlace(.control);
    try wrong_control.initInPlace(.render);
    queue.order_render = binding(&wrong_render.collector, &queue);
    queue.order_control = binding(&wrong_control.collector, &queue);
    wrong_render.collector.begin(1);
    try t.expect(queue.push(11));
    wrong_control.collector.begin(1);
    try t.expectEqual(@as(?u32, 11), queue.pop());
    inline for (.{ &wrong_render.collector, &wrong_control.collector }) |lane| {
        try t.expectEqual(order.Failure.role_mismatch, lane.failureValue());
        try t.expectEqual(order.Kind.begin, lane.pop().?.kind);
        try t.expect(lane.pop() == null);
    }
    try t.expectEqual(@as(u64, 1), queue.head.load(.acquire));
    try t.expectEqual(@as(u64, 1), queue.tail.load(.acquire));
}

test "event queue full publishes its actual acquire then invalidates both role lanes" {
    if (!order.supported_target) return error.SkipZigTest;
    var queue: Queue = .{};
    try t.expect(queue.push(11));
    try t.expect(queue.push(22));
    var render: order.Storage(8) = .{};
    var control: order.Storage(8) = .{};
    try render.initInPlace(.render);
    try control.initInPlace(.control);
    queue.order_render = binding(&render.collector, &queue);
    queue.order_control = binding(&control.collector, &queue);
    render.collector.begin(1);
    try t.expect(!queue.push(33));
    render.collector.end(17);
    try t.expectEqual(order.Kind.begin, render.collector.pop().?.kind);
    const before = render.collector.pop().?;
    const after = render.collector.pop().?;
    try t.expectEqual(order.Site.group_event_space, before.site.?);
    try t.expectEqual(order.Site.group_event_space, after.site.?);
    try t.expectEqual(order.Edge.before, before.edge);
    try t.expectEqual(order.Edge.after, after.edge);
    try t.expectEqual(@as(?u64, null), before.value);
    try t.expectEqual(@as(?u64, 0), after.value);
    try t.expectEqual(before.sequence + 1, after.sequence);
    try t.expectEqual(before.point_ordinal + 1, after.point_ordinal);
    try t.expectEqual(@as(u64, 0), before.index);
    try t.expectEqual(@as(u64, 1), before.generation);
    try t.expectEqual(@as(u64, 0), after.index);
    try t.expectEqual(@as(u64, 1), after.generation);
    try t.expectEqual(@as(u64, 2), queue.head.load(.acquire));
    try t.expectEqual(@as(u64, 0), queue.tail.load(.acquire));
    try t.expectEqual(@as(u64, 1), queue.lost.load(.acquire));
    try t.expectEqual(@as(?u32, 11), queue.pop());
    try t.expectEqual(@as(?u32, 22), queue.pop());
    try t.expect(queue.pop() == null);
    inline for (.{ &render.collector, &control.collector }) |lane| {
        try t.expectEqual(order.Failure.source_incomplete, lane.failureValue());
        try t.expect(lane.pop() == null);
    }
    // A later successful source operation cannot make the old capture healthy.
    try t.expect(queue.push(44));
    try t.expectEqual(@as(?u32, 44), queue.pop());
    try t.expectEqual(order.Failure.source_incomplete, render.collector.failureValue());
    try t.expectEqual(order.Failure.source_incomplete, control.collector.failureValue());
}

test "event queue disabled producer and explicit disable invalidate attached evidence" {
    if (!order.supported_target) return error.SkipZigTest;
    inline for (.{ false, true }) |disabled_before_attach| {
        var queue: Queue = .{};
        if (disabled_before_attach) queue.setEnabled(false);
        var render: order.Storage(8) = .{};
        var control: order.Storage(8) = .{};
        try render.initInPlace(.render);
        try control.initInPlace(.control);
        queue.order_render = binding(&render.collector, &queue);
        queue.order_control = binding(&control.collector, &queue);
        render.collector.begin(1);
        if (!disabled_before_attach) queue.setEnabled(false);
        try t.expect(!queue.push(11));
        render.collector.end(23);
        try t.expectEqual(order.Kind.begin, render.collector.pop().?.kind);
        try t.expectEqual(@as(u64, 0), queue.head.load(.acquire));
        try t.expectEqual(@as(u64, 0), queue.tail.load(.acquire));
        try t.expectEqual(@as(u64, 0), queue.lost.load(.acquire));
        try t.expect(queue.pop() == null);
        inline for (.{ &render.collector, &control.collector }) |lane| {
            try t.expectEqual(order.Failure.source_incomplete, lane.failureValue());
            try t.expect(lane.pop() == null);
        }
    }
}

test "event queue real wrapping atomics invalidate evidence and retain payload outcomes" {
    if (!order.supported_target) return error.SkipZigTest;
    inline for (.{ order.Role.render, order.Role.control }) |role| {
        var queue: Queue = .{};
        // Quiescent counter-boundary setup, not a manufactured engine event.
        // The payload enters and leaves through the ordinary queue methods.
        queue.head.store(std.math.maxInt(u64), .monotonic);
        queue.tail.store(std.math.maxInt(u64), .monotonic);
        var lane: order.Storage(8) = .{};
        try lane.initInPlace(role);
        if (role == .control) try t.expect(queue.push(11));
        if (role == .render) queue.order_render = binding(&lane.collector, &queue) else queue.order_control = binding(&lane.collector, &queue);
        lane.collector.begin(1);
        if (role == .render) try t.expect(queue.push(11)) else try t.expectEqual(@as(?u32, 11), queue.pop());
        lane.collector.end(0);
        try t.expectEqual(order.Failure.source_incomplete, lane.collector.failureValue());
        try t.expectEqual(order.Kind.begin, lane.collector.pop().?.kind);
        var count: usize = 0;
        while (lane.collector.pop()) |point| : (count += 1) {
            try t.expectEqual(order.Kind.point, point.kind);
            if (count >= 2) {
                try t.expectEqual(if (role == .render) order.Site.group_event_publish else order.Site.group_event_return, point.site.?);
                // Known wrapping write is a present zero on both sides.
                try t.expectEqual(@as(?u64, 0), point.value);
            }
        }
        try t.expectEqual(@as(usize, 4), count);
        if (role == .render) try t.expectEqual(@as(?u32, 11), queue.pop());
        try t.expectEqual(@as(u64, 0), queue.head.load(.acquire));
        try t.expectEqual(@as(u64, 0), queue.tail.load(.acquire));
        try t.expect(queue.pop() == null);
    }
}

test "event queue impossible binding identity fails capture but preserves queue operations" {
    if (!order.supported_target) return error.SkipZigTest;
    inline for (.{ order.Role.render, order.Role.control }) |role| {
        inline for (.{ false, true }) |zero_generation| {
            var queue: Queue = .{};
            var lane: order.Storage(8) = .{};
            try lane.initInPlace(role);
            const invalid: order.Binding = .{ .collector = &lane.collector, .index = if (zero_generation) 0 else 1, .generation = if (zero_generation) 0 else 1 };
            if (role == .render) queue.order_render = invalid else queue.order_control = invalid;
            lane.collector.begin(1);
            try t.expect(queue.push(11));
            try t.expectEqual(@as(?u32, 11), queue.pop());
            lane.collector.end(0);
            try t.expectEqual(order.Failure.binding_identity_mismatch, lane.collector.failureValue());
            try t.expectEqual(order.Kind.begin, lane.collector.pop().?.kind);
            try t.expect(lane.collector.pop() == null);
            try t.expectEqual(@as(u64, 1), queue.head.load(.acquire));
            try t.expectEqual(@as(u64, 1), queue.tail.load(.acquire));
        }
    }
}

const OfflineLog = struct {
    rows: [32]trace.QueueCheckpoint = undefined,
    count: usize = 0,

    fn checkpoint(context: *anyopaque, point: trace.QueueCheckpoint) void {
        const self: *OfflineLog = @ptrCast(@alignCast(context));
        self.rows[self.count] = point;
        self.count += 1;
    }
    fn hooks(self: *OfflineLog) trace.QueueHooks {
        return .{ .context = self, .epoch = 73, .checkpoint = checkpoint };
    }
};

fn exerciseQueue(queue: *Queue) !void {
    try t.expect(queue.pop() == null);
    try t.expect(queue.push(11));
    try t.expect(queue.push(22));
    try t.expect(!queue.push(33));
    try t.expectEqual(@as(?u32, 11), queue.pop());
    try t.expectEqual(@as(?u32, 22), queue.pop());
    try t.expect(queue.pop() == null);
}

test "independent offline queue hook order values and epoch remain identical" {
    if (!order.supported_target) return error.SkipZigTest;
    var baseline: Queue = .{};
    var observed: Queue = .{};
    var baseline_log: OfflineLog = .{};
    var observed_log: OfflineLog = .{};
    // Test-only legacy hooks. The prerequisite never installs a QueueHooks
    // callback, and receives the actual queue epoch instead of this legacy tag.
    baseline.offline_causal_hooks = baseline_log.hooks();
    observed.offline_causal_hooks = observed_log.hooks();
    var render: order.Storage(32) = .{};
    var control: order.Storage(32) = .{};
    try render.initInPlace(.render);
    try control.initInPlace(.control);
    observed.order_render = binding(&render.collector, &observed);
    observed.order_control = binding(&control.collector, &observed);
    render.collector.begin(1);
    control.collector.begin(1);
    try exerciseQueue(&baseline);
    try exerciseQueue(&observed);
    render.collector.end(17);
    control.collector.end(0);
    try t.expectEqual(@as(usize, 22), baseline_log.count);
    try t.expectEqual(baseline_log.count, observed_log.count);
    try t.expectEqualDeep(baseline_log.rows[0..baseline_log.count], observed_log.rows[0..observed_log.count]);
    try t.expectEqual(@as(u64, 0), observed_log.rows[0].value);
    try t.expectEqual(@as(u64, 0), observed_log.rows[1].value);
    try t.expectEqual(@as(u64, 73), observed_log.rows[0].generation);
    for ([_]*order.RoleCollector{ &render.collector, &control.collector }) |lane| {
        while (lane.pop()) |point| {
            if (point.kind != .point) continue;
            try t.expectEqual(@as(u64, 1), point.generation);
            try t.expectEqual(@as(u64, 0), point.index);
            if (point.edge == .before and (point.site.? == .group_event_space or point.site.? == .group_event_pop)) try t.expect(point.value == null);
        }
        // A true source-full failure invalidates both roles independently of
        // the unaffected legacy callback stream, and no end can reseal it.
        try t.expectEqual(order.Failure.source_incomplete, lane.failureValue());
    }
    try t.expectEqual(baseline.head.load(.acquire), observed.head.load(.acquire));
    try t.expectEqual(baseline.tail.load(.acquire), observed.tail.load(.acquire));
    try t.expectEqual(baseline.lost.load(.acquire), observed.lost.load(.acquire));
}

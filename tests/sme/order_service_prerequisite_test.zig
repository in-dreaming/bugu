//! Bounded production Service paths with no fabricated occupied stream slots.
//! One test thread owns every invocation and the consumer; no other producer
//! or consumer is launched, so lifecycle exclusion is established by the test.
const std = @import("std");
const streaming = @import("sme-streaming");
const order = @import("sme-capture-order");
const t = std.testing;

fn profile() streaming.StreamCapacityProfile {
    return .{
        .max_streams = 1,
        .max_channels = 1,
        .job_capacity = 1,
        .completion_capacity = 1,
        .visibility_capacity = 1,
        .ring_frames = 3,
        .decode_chunk_frames = 1,
        .critical_frames = 1,
        .low_frames = 1,
        .high_frames = 2,
        .prefetch_lead_frames = 2,
        .deadline_margin_frames = 1,
        .max_encoded_chunk_bytes = 1,
        .resident_limit_bytes = 1,
    };
}

const Lanes = struct {
    control: order.Storage(32) = .{},
    render: order.Storage(32) = .{},
    worker: order.Storage(32) = .{},

    fn initInPlace(self: *Lanes) !void {
        try self.control.initInPlace(.control);
        try self.render.initInPlace(.render);
        try self.worker.initInPlace(.worker);
    }
    fn roles(self: *Lanes) order.Roles {
        return .{ .control = &self.control.collector, .render = &self.render.collector, .worker = &self.worker.collector };
    }
};

const Point = struct {
    site: order.Site,
    edge: order.Edge,
    value: ?u64,
    index: u64 = 0,
    generation: u64 = 0,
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

test "Service prerequisite attachment rejects aliased wrong role stale and used collectors" {
    if (!order.supported_target) return error.SkipZigTest;
    const service = try streaming.Service.create(t.allocator, profile());
    defer service.destroy() catch unreachable;
    var lanes: Lanes = .{};
    try lanes.initInPlace();
    var other: Lanes = .{};
    try other.initInPlace();
    var used: Lanes = .{};
    try used.initInPlace();
    defer if (service.prerequisite_order != null) service.detachOrderPrerequisiteQuiescent() catch unreachable;

    var aliased = lanes.roles();
    aliased.worker = aliased.control;
    try t.expectError(error.InvalidState, service.attachOrderPrerequisiteQuiescent(aliased));
    var wrong_role = lanes.roles();
    wrong_role.control = &lanes.render.collector;
    wrong_role.render = &lanes.control.collector;
    try t.expectError(error.InvalidState, service.attachOrderPrerequisiteQuiescent(wrong_role));
    // Copying initialized storage cannot transfer the collector's pinned owner.
    var foreign_control = lanes.control;
    var foreign = lanes.roles();
    foreign.control = &foreign_control.collector;
    try t.expectError(error.InvalidState, service.attachOrderPrerequisiteQuiescent(foreign));
    used.control.collector.begin(1);
    used.control.collector.end(0);
    try expectOperation(&used.control.collector, .control, 1, &.{}, 0);
    try t.expectError(error.InvalidState, service.attachOrderPrerequisiteQuiescent(used.roles()));
    try t.expect(service.prerequisite_order == null);

    try service.attachOrderPrerequisiteQuiescent(lanes.roles());
    try t.expectError(error.InvalidState, service.attachOrderPrerequisiteQuiescent(lanes.roles()));
    try t.expectError(error.InvalidState, service.attachOrderPrerequisiteQuiescent(other.roles()));
    const attached = service.prerequisite_order.?;
    try t.expect(attached.control == &lanes.control.collector);
    try t.expect(attached.render == &lanes.render.collector);
    try t.expect(attached.worker == &lanes.worker.collector);
    try t.expectError(error.DrainPending, service.destroy());
    try service.detachOrderPrerequisiteQuiescent();
    try t.expect(service.prerequisite_order == null);
    try t.expectError(error.InvalidState, service.detachOrderPrerequisiteQuiescent());
}

test "Service empty Worker and failed Control requests retain actual roles values and results" {
    if (!order.supported_target) return error.SkipZigTest;
    const service = try streaming.Service.create(t.allocator, profile());
    defer service.destroy() catch unreachable;
    var lanes: Lanes = .{};
    try lanes.initInPlace();
    try service.attachOrderPrerequisiteQuiescent(lanes.roles());
    defer if (service.prerequisite_order != null) service.detachOrderPrerequisiteQuiescent() catch unreachable;

    lanes.worker.collector.begin(1);
    try t.expectEqual(@as(?u64, null), try service.workerOne());
    lanes.worker.collector.end(0);
    try expectOperation(&lanes.worker.collector, .worker, 1, &.{
        .{ .site = .service_worker_claim, .edge = .before, .value = null },
        .{ .site = .service_worker_claim, .edge = .after, .value = 0 },
        .{ .site = .service_worker_scan, .edge = .before, .value = null },
        .{ .site = .service_worker_scan, .edge = .after, .value = @intFromEnum(streaming.stream.observation.JobState.free) },
        .{ .site = .service_worker_idle, .edge = .before, .value = 0 },
        .{ .site = .service_worker_idle, .edge = .after, .value = 0 },
    }, 0);
    try t.expect(lanes.control.collector.pop() == null);
    try t.expect(lanes.render.collector.pop() == null);

    const stale: streaming.Handle = .{ .index = 0, .generation = 1 };
    const stale_code: u32 = @intFromError(error.StaleStream);
    lanes.control.collector.begin(1);
    try t.expectError(error.StaleStream, service.request(stale));
    lanes.control.collector.end(stale_code);
    // Validation fails before availability: no invented load checkpoints.
    try expectOperation(&lanes.control.collector, .control, 1, &.{}, stale_code);

    lanes.control.collector.begin(2);
    try t.expectError(error.StaleStream, service.closeObserved(stale, 9));
    lanes.control.collector.end(stale_code);
    try expectOperation(&lanes.control.collector, .control, 2, &.{
        .{ .site = .service_stream_close_claim, .edge = .before, .value = null, .generation = 1 },
        .{ .site = .service_stream_close_claim, .edge = .after, .value = 0, .generation = 1 },
        .{ .site = .service_stream_close_idle, .edge = .before, .value = 0, .generation = 1 },
        .{ .site = .service_stream_close_idle, .edge = .after, .value = 0, .generation = 1 },
    }, stale_code);

    lanes.control.collector.begin(3);
    try t.expect((try service.acceptCompleted(.{ .accepted_control_frame = 0, .control_tick = 1, .input_order = 0 })) == null);
    try t.expect(service.pollVisibility() == null);
    // No witness means no actual release-progress load and no new checkpoint.
    try t.expectEqual(@as(u64, 0), service.readWorkerReleaseProgress(7));
    lanes.control.collector.end(0);
    try expectOperation(&lanes.control.collector, .control, 3, &.{
        .{ .site = .service_acceptance_scan, .edge = .before, .value = null },
        .{ .site = .service_acceptance_scan, .edge = .after, .value = @intFromEnum(streaming.stream.observation.JobState.free) },
        .{ .site = .service_visibility_poll, .edge = .before, .value = null },
        .{ .site = .service_visibility_poll, .edge = .after, .value = 0 },
    }, 0);
    try t.expect(lanes.worker.collector.pop() == null);
    try service.detachOrderPrerequisiteQuiescent();
    try t.expectEqual(@as(?u64, null), try service.workerOne());
    try t.expect(lanes.worker.collector.pop() == null);
}

test "Service empty Render frontier and span emit only reached production checkpoints" {
    if (!order.supported_target) return error.SkipZigTest;
    const service = try streaming.Service.create(t.allocator, profile());
    defer service.destroy() catch unreachable;
    var lanes: Lanes = .{};
    try lanes.initInPlace();
    try service.attachOrderPrerequisiteQuiescent(lanes.roles());
    defer service.detachOrderPrerequisiteQuiescent() catch unreachable;

    lanes.render.collector.begin(1);
    const frontier = service.publicationFrontier();
    try t.expectEqual(@as(u64, 0), frontier);
    try t.expect((try service.admitPublication(frontier, 1, 13, 0)) == null);
    service.endRenderSpan(13);
    lanes.render.collector.end(0);
    try expectOperation(&lanes.render.collector, .render, 1, &.{
        .{ .site = .service_publication_frontier, .edge = .before, .value = null },
        .{ .site = .service_publication_frontier, .edge = .after, .value = 0 },
        .{ .site = .service_render_sequence_odd, .edge = .before, .value = null },
        .{ .site = .service_render_sequence_odd, .edge = .after, .value = 1 },
        .{ .site = .service_stream_observation_frame, .edge = .before, .value = 13 },
        .{ .site = .service_stream_observation_frame, .edge = .after, .value = 13 },
        .{ .site = .service_render_sequence_even, .edge = .before, .value = null },
        .{ .site = .service_render_sequence_even, .edge = .after, .value = 2 },
    }, 0);
    try t.expectEqual(@as(u64, 2), service.observation_sequence.load(.acquire));
    try t.expectEqual(@as(u64, 13), service.observation_frame.load(.acquire));
    try t.expect(lanes.control.collector.pop() == null);
    try t.expect(lanes.worker.collector.pop() == null);
}

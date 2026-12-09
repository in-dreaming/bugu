//! Narrow actual-Scheduler semantic invalidation seams. These are endpoint and
//! phase tests, not a complete semantic recording/replay qualification.
const std = @import("std");
const scheduler = @import("sme-scheduler");
const order = @import("sme-capture-order");
const t = std.testing;
const Tiny = scheduler.Scheduler(u8);

fn Lanes(comptime capacity: usize) type {
    return struct {
        control: order.Storage(capacity) = .{},
        render: order.Storage(capacity) = .{},
        worker: order.Storage(2) = .{},
        fn initInPlace(self: *@This()) !void {
            try self.control.initInPlace(.control);
            try self.render.initInPlace(.render);
            try self.worker.initInPlace(.worker);
        }
        fn roles(self: *@This()) order.Roles {
            return .{ .control = &self.control.collector, .render = &self.render.collector, .worker = &self.worker.collector };
        }
    };
}

fn prepareIntent(schedule: *Tiny) !scheduler.Handle {
    const command: Tiny.Command = .{
        .identity = .{
            .command_id = 1,
            .token = .{
                .context = @enumFromInt(1),
                .transport_epoch = @enumFromInt(1),
                .plan_id = @enumFromInt(1),
                .plan_epoch = @enumFromInt(1),
                .phase_id = @enumFromInt(1),
                .asset_generation = @enumFromInt(1),
            },
            .phase_order = 0,
            .execute_frame = 96,
            .group_id = 1,
        },
        .payload = 7,
    };
    const target = try schedule.prepare(96, 97, &.{command}, @splat(1), null);
    return schedule.prepareInvalidation(.{ .target = target, .requested_frame = 96 }, @splat(2));
}

const Expected = struct {
    site: order.Site,
    edge: order.Edge,
    index: u64,
    generation: u64,
    value: ?u64,
};
fn expectOperation(lane: *order.RoleCollector, role: order.Role, expected: []const Expected) !void {
    const begin = lane.pop() orelse return error.MissingBegin;
    try t.expectEqual(order.Kind.begin, begin.kind);
    try t.expectEqual(role, begin.role);
    try t.expectEqual(@as(u64, 1), begin.operation);
    try t.expectEqual(@as(u64, 1), begin.point_ordinal);
    for (expected, 0..) |point, i| {
        const actual = lane.pop() orelse return error.MissingPoint;
        try t.expectEqual(order.Kind.point, actual.kind);
        try t.expectEqual(role, actual.role);
        try t.expectEqual(begin.operation, actual.operation);
        try t.expectEqual(begin.sequence + i + 1, actual.sequence);
        try t.expectEqual(@as(u64, @intCast(i + 2)), actual.point_ordinal);
        try t.expectEqual(point.site, actual.site.?);
        try t.expectEqual(point.edge, actual.edge);
        try t.expectEqual(point.index, actual.index);
        try t.expectEqual(point.generation, actual.generation);
        try t.expectEqual(point.value, actual.value);
    }
    const end = lane.pop() orelse return error.MissingEnd;
    try t.expectEqual(order.Kind.end, end.kind);
    try t.expectEqual(role, end.role);
    try t.expectEqual(begin.operation, end.operation);
    try t.expectEqual(begin.sequence + expected.len + 1, end.sequence);
    try t.expectEqual(@as(u64, @intCast(expected.len + 2)), end.point_count);
    try t.expectEqual(end.point_count, end.point_ordinal);
    try t.expectEqual(@as(u32, 0), end.result_code);
    try t.expect(lane.pop() == null);
    try t.expect(!lane.incomplete());
}

const Audit = struct {
    points: [32]scheduler.OfflineCheckpoint = undefined,
    count: usize = 0,
    schedule: ?*Tiny = null,
    publication_before: ?usize = null,
    publication_after: ?usize = null,
    fn checkpoint(raw: *anyopaque, point: scheduler.OfflineCheckpoint) void {
        const self: *Audit = @ptrCast(@alignCast(raw));
        std.debug.assert(self.count < self.points.len);
        self.points[self.count] = point;
        self.count += 1;
        // Test-only read verifies each endpoint is on the correct side of the
        // real release. Production instrumentation never performs this read.
        if (point.site == .scheduler_invalidation_publication) if (self.schedule) |schedule| {
            const write = schedule.intent_write.load(.acquire);
            if (point.edge == .before) self.publication_before = write else self.publication_after = write;
        };
    }
};

test "semantic invalidation pass markers preserve empty and nonempty actual poll occurrences" {
    if (!order.supported_target) return error.SkipZigTest;
    const schedule = try t.allocator.create(Tiny);
    defer t.allocator.destroy(schedule);
    schedule.* = .{};
    const handle = try prepareIntent(schedule);
    schedule.beginGate(96);
    var lanes: Lanes(32) = .{};
    try lanes.initInPlace();
    schedule.prerequisite_order = lanes.roles();
    defer schedule.prerequisite_order = null;
    var audit: Audit = .{ .schedule = schedule };
    schedule.offline_causal_replay = .{ .context = &audit, .checkpoint = Audit.checkpoint, .semantic_invalidations = true };
    defer schedule.offline_causal_replay = null;

    const render = &lanes.render.collector;
    render.begin(1);
    schedule.markInvalidationPass(96, .before_scan, 0);
    var empty_before: scheduler.render_observation.InvalidationPoll = .{};
    try t.expect(schedule.nextInvalidationObserved(&empty_before) == null);
    schedule.markInvalidationPass(96, .after_scan, 0);
    var empty_after: scheduler.render_observation.InvalidationPoll = .{};
    try t.expect(schedule.nextInvalidationObserved(&empty_after) == null);
    try t.expectEqualDeep(empty_before, empty_after);
    try t.expectEqual(@as(u64, 0), empty_before.read_cursor);
    try t.expectEqual(@as(u64, 0), empty_before.write_prefix);
    try t.expect(empty_before.identity == null);

    // The actual Control publication is later than both empty passes, within
    // the same gate/frame. No command outcome or write prefix is injected.
    lanes.control.collector.begin(1);
    var publication: scheduler.render_observation.InvalidationPublication = .{};
    try schedule.publishInvalidationObserved(handle, 41, &publication);
    lanes.control.collector.end(0);
    schedule.markInvalidationPass(96, .pre_claim, 0);
    var nonempty: scheduler.render_observation.InvalidationPoll = .{};
    const intent = schedule.nextInvalidationObserved(&nonempty) orelse return error.MissingIntent;
    try t.expectEqual(&schedule.intents[handle.index], intent);
    try t.expectEqual(@as(u64, 0), nonempty.read_cursor);
    try t.expectEqual(@as(u64, 1), nonempty.write_prefix);
    try t.expectEqual(handle.index, nonempty.identity.?.intent.index);
    try t.expectEqual(handle.generation, nonempty.identity.?.intent.generation);
    try t.expectEqual(@as(u64, 41), nonempty.identity.?.sequence);
    try t.expectEqualDeep(publication.identity, nonempty.identity.?);
    try t.expectEqual(@as(u64, 0), publication.write_before);
    try t.expectEqual(@as(u64, 1), publication.write_after);
    schedule.claimExecution();
    schedule.applyInvalidation(intent, 96);
    var exhausted: scheduler.render_observation.InvalidationPoll = .{};
    try t.expect(schedule.nextInvalidationObserved(&exhausted) == null);
    try t.expectEqual(@as(u64, 1), exhausted.read_cursor);
    try t.expectEqual(@as(u64, 1), exhausted.write_prefix);
    schedule.markInvalidationPass(96, .pre_claim, 1);
    try t.expect(schedule.nextInvalidation() == null);
    render.end(0);
    try t.expectEqual(@as(u64, 1), schedule.gate_number);
    // Exactly the existing invalidation admission advanced this counter.
    try t.expectEqual(@as(u32, 1), schedule.gate_order);
    try t.expectEqual(@as(u64, 1), schedule.execution_ordinal);

    try expectOperation(render, .render, &.{
        .{ .site = .scheduler_invalidation_before_scan, .edge = .before, .index = 1, .generation = 96, .value = 0 },
        .{ .site = .scheduler_invalidation_poll, .edge = .before, .index = 0, .generation = 1, .value = null },
        .{ .site = .scheduler_invalidation_poll, .edge = .after, .index = 0, .generation = 1, .value = 0 },
        .{ .site = .scheduler_invalidation_after_scan, .edge = .before, .index = 1, .generation = 96, .value = 0 },
        .{ .site = .scheduler_invalidation_poll, .edge = .before, .index = 0, .generation = 1, .value = null },
        .{ .site = .scheduler_invalidation_poll, .edge = .after, .index = 0, .generation = 1, .value = 0 },
        .{ .site = .scheduler_invalidation_pre_claim, .edge = .before, .index = 1, .generation = 96, .value = 0 },
        .{ .site = .scheduler_invalidation_poll, .edge = .before, .index = 0, .generation = 1, .value = null },
        .{ .site = .scheduler_invalidation_poll, .edge = .after, .index = 0, .generation = 1, .value = 1 },
        .{ .site = .scheduler_invalidation_poll, .edge = .before, .index = 1, .generation = 1, .value = null },
        .{ .site = .scheduler_invalidation_poll, .edge = .after, .index = 1, .generation = 1, .value = 1 },
        .{ .site = .scheduler_invalidation_pre_claim, .edge = .before, .index = 1, .generation = 96, .value = 1 },
        .{ .site = .scheduler_invalidation_poll, .edge = .before, .index = 1, .generation = 1, .value = null },
        .{ .site = .scheduler_invalidation_poll, .edge = .after, .index = 1, .generation = 1, .value = 1 },
    });
    try expectOperation(&lanes.control.collector, .control, &.{
        .{ .site = .scheduler_invalidation_publication, .edge = .before, .index = handle.index, .generation = handle.generation, .value = 1 },
        .{ .site = .scheduler_invalidation_publication, .edge = .after, .index = handle.index, .generation = handle.generation, .value = 1 },
    });
    try t.expect(lanes.worker.collector.pop() == null);
    try t.expectEqual(@as(usize, 16), audit.count);
    try t.expectEqual(@as(?usize, 0), audit.publication_before);
    try t.expectEqual(@as(?usize, 1), audit.publication_after);
    try scheduler.PrerequisiteOrderTests.mapping();
}

const PublishAtPoll = struct {
    schedule: *Tiny,
    handle: scheduler.Handle,
    edge: @FieldType(scheduler.OfflineCheckpoint, "edge"),
    fired: bool = false,
    failure: ?anyerror = null,
    fn checkpoint(raw: *anyopaque, point: scheduler.OfflineCheckpoint) void {
        const self: *PublishAtPoll = @ptrCast(@alignCast(raw));
        if (self.fired or point.site != .scheduler_invalidation_poll or point.edge != self.edge) return;
        self.fired = true;
        // Deterministic offline cross-role interleaving through the genuine
        // Control API. This callback is never installed on a live owner.
        self.schedule.publishInvalidation(self.handle, 41) catch |err| {
            self.failure = err;
        };
    }
};

test "semantic poll endpoints bracket one actual acquire rather than diagnostic rereads" {
    inline for (.{ .before, .after }) |edge| {
        const schedule = try t.allocator.create(Tiny);
        defer t.allocator.destroy(schedule);
        schedule.* = .{};
        const handle = try prepareIntent(schedule);
        schedule.beginGate(96);
        var release: PublishAtPoll = .{ .schedule = schedule, .handle = handle, .edge = edge };
        schedule.offline_causal_replay = .{ .context = &release, .checkpoint = PublishAtPoll.checkpoint, .semantic_invalidations = true };
        defer schedule.offline_causal_replay = null;
        schedule.markInvalidationPass(96, .pre_claim, 0);
        var first: scheduler.render_observation.InvalidationPoll = .{};
        const initial = schedule.nextInvalidationObserved(&first);
        if (release.failure) |err| return err;
        try t.expect(release.fired);
        try t.expectEqual(@as(u64, 0), first.read_cursor);
        if (edge == .before) {
            try t.expect(initial != null);
            try t.expectEqual(@as(u64, 1), first.write_prefix);
        } else {
            // Publication from the after hook must not retroactively change
            // this empty decision, even though intent_write is now one.
            try t.expect(initial == null);
            try t.expectEqual(@as(u64, 0), first.write_prefix);
            try t.expect(first.identity == null);
        }
        var second: scheduler.render_observation.InvalidationPoll = .{};
        const actual = initial orelse (schedule.nextInvalidationObserved(&second) orelse return error.MissingIntent);
        if (initial == null) try t.expectEqual(@as(u64, 1), second.write_prefix);
        schedule.claimExecution();
        schedule.applyInvalidation(actual, 96);
        try t.expect(schedule.nextInvalidation() == null);
        try t.expectEqual(@as(usize, 1), schedule.intent_read.load(.monotonic));
    }
}

const Outcome = struct {
    read: usize,
    write: usize,
    state: u8,
    receipt: scheduler.trace.ScheduleRecord,
    gate: u64,
    gate_order: u32,
    ordinal: u64,
    telemetry: scheduler.Telemetry,
};
fn pollAndApply(roles: ?order.Roles, hooks: ?scheduler.OfflineReplayHooks) !Outcome {
    const schedule = try t.allocator.create(Tiny);
    defer t.allocator.destroy(schedule);
    schedule.* = .{};
    const handle = try prepareIntent(schedule);
    schedule.beginGate(96);
    schedule.prerequisite_order = roles;
    schedule.offline_causal_replay = hooks;
    defer {
        schedule.prerequisite_order = null;
        schedule.offline_causal_replay = null;
    }
    if (roles) |lanes| lanes.render.begin(1);
    schedule.markInvalidationPass(96, .before_scan, 0);
    try t.expect(schedule.nextInvalidation() == null);
    if (roles) |lanes| lanes.control.begin(1);
    try schedule.publishInvalidation(handle, 41);
    if (roles) |lanes| lanes.control.end(0);
    schedule.markInvalidationPass(96, .pre_claim, 0);
    const intent = schedule.nextInvalidation() orelse return error.MissingIntent;
    schedule.claimExecution();
    schedule.applyInvalidation(intent, 96);
    schedule.markInvalidationPass(96, .pre_claim, 1);
    try t.expect(schedule.nextInvalidation() == null);
    if (roles) |lanes| lanes.render.end(0);
    return .{
        .read = schedule.intent_read.load(.monotonic),
        .write = schedule.intent_write.load(.acquire),
        .state = schedule.intents[handle.index].state.load(.acquire),
        .receipt = schedule.intents[handle.index].receipt.?,
        .gate = schedule.gate_number,
        .gate_order = schedule.gate_order,
        .ordinal = schedule.execution_ordinal,
        .telemetry = schedule.telemetry(),
    };
}

test "semantic collector overflow fails evidence while original polling and apply continue" {
    if (!order.supported_target) return error.SkipZigTest;
    const plain = try pollAndApply(null, null);
    var lanes: Lanes(1) = .{};
    try lanes.initInPlace();
    const overflowed = try pollAndApply(lanes.roles(), null);
    try t.expectEqualDeep(plain, overflowed);
    try t.expectEqual(@as(usize, 1), overflowed.read);
    try t.expectEqual(@as(usize, 1), overflowed.write);
    try t.expectEqual(@as(u8, 3), overflowed.state);
    try t.expectEqual(order.Failure.queue_full, lanes.render.collector.failureValue());
    try t.expectEqual(order.Failure.queue_full, lanes.control.collector.failureValue());
    try t.expectEqual(order.Kind.begin, lanes.render.collector.pop().?.kind);
    try t.expectEqual(order.Kind.begin, lanes.control.collector.pop().?.kind);
    try t.expect(lanes.render.collector.pop() == null);
    try t.expect(lanes.control.collector.pop() == null);
    try t.expect(lanes.worker.collector.pop() == null);
}

test "default hooks retain legacy callback vocabulary and null-hook results" {
    var audit: Audit = .{};
    const hooks: scheduler.OfflineReplayHooks = .{ .context = &audit, .checkpoint = Audit.checkpoint };
    try t.expect(!hooks.semantic_invalidations);
    const plain = try pollAndApply(null, null);
    const legacy = try pollAndApply(null, hooks);
    try t.expectEqualDeep(plain, legacy);
    try t.expectEqual(@as(usize, 0), audit.count);
}

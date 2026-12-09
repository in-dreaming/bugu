//! Partial Scheduler prerequisite coverage through legal prepared, queued and
//! Render lifetimes. Tests serialize each real role and consume only after its
//! operation; no fabricated occupied slots or concurrent collector producers.
const std = @import("std");
const audio = @import("bugu_audio");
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

fn identity(plan: u64, phase: u32, frame: u64) scheduler.CommandIdentity {
    return .{
        .command_id = @as(u64, phase) + 1,
        .token = .{
            .context = @enumFromInt(1),
            .transport_epoch = @enumFromInt(1),
            .plan_id = @enumFromInt(plan),
            .plan_epoch = @enumFromInt(1),
            .phase_id = @enumFromInt(@as(u64, phase) + 1),
            .asset_generation = @enumFromInt(1),
        },
        .phase_order = phase,
        .execute_frame = frame,
        .group_id = @as(u64, phase) + 1,
    };
}
fn tinyCommand(plan: u64) Tiny.Command {
    return .{ .identity = identity(plan, 0, 0), .payload = 7 };
}
fn busCommand(plan: u64, phase: u32, frame: u64) audio.runtime.ScheduledCommand {
    return .{ .identity = identity(plan, phase, frame), .payload = .{ .bus = .{ .bus = .music, .gain = 0.75, .ramp_frames = 1 } } };
}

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

const Audit = struct {
    counts: [256]usize = @splat(0),
    sequence_count: u64 = 0,
    sequence_hash: u64 = 14695981039346656037,
    fn checkpoint(raw: *anyopaque, point: scheduler.OfflineCheckpoint) void {
        const self: *Audit = @ptrCast(@alignCast(raw));
        self.counts[@intFromEnum(point.site)] += 1;
        self.sequence_count += 1;
        for ([_]u64{ @intFromEnum(point.site), @intFromEnum(point.edge), point.index, point.generation, point.value }) |value| {
            self.sequence_hash = (self.sequence_hash ^ value) *% 1099511628211;
        }
    }
};

test "Scheduler prerequisite exhaustively maps source sites and value presence" {
    try scheduler.PrerequisiteOrderTests.mapping();
}

test "Scheduler captures reached Control loads independently of legacy observation gates" {
    if (!order.supported_target) return error.SkipZigTest;
    const schedule = try t.allocator.create(Tiny);
    defer t.allocator.destroy(schedule);
    schedule.* = .{};
    try t.expect(schedule.prerequisite_order == null);
    var lanes: Lanes(256) = .{};
    try lanes.initInPlace();
    schedule.prerequisite_order = lanes.roles();
    defer schedule.prerequisite_order = null;
    var audit: Audit = .{};
    schedule.offline_causal_replay = .{ .context = &audit, .checkpoint = Audit.checkpoint };
    const control = &lanes.control.collector;
    const hash: scheduler.trace.Hash = @splat(1);

    // Rejected arguments never reach a horizon acquire or any slot load.
    control.begin(1);
    try t.expectError(error.InvalidArgument, schedule.prepare(0, 1, &.{}, hash, null));
    control.end(@intFromError(error.InvalidArgument));
    try expectOperation(control, .control, 1, &.{}, @intFromError(error.InvalidArgument));

    control.begin(2);
    const handle = try schedule.prepare(0, 1, &.{tinyCommand(1)}, hash, null);
    control.end(0);
    try expectOperation(control, .control, 2, &.{
        .{ .site = .scheduler_prepare_horizon, .edge = .before, .value = null },
        .{ .site = .scheduler_prepare_horizon, .edge = .after, .value = 0 },
        .{ .site = .scheduler_control_scan, .edge = .before, .value = null },
        .{ .site = .scheduler_control_scan, .edge = .after, .value = @intFromEnum(scheduler.State.free) },
    }, 0);
    try t.expectEqual(@as(usize, 0), audit.counts[@intFromEnum(scheduler.OfflineSite.scheduler_prepare_horizon)]);
    try t.expectEqual(@as(usize, 0), audit.counts[@intFromEnum(scheduler.OfflineSite.scheduler_control_scan)]);

    // A generic access has no authenticated role and is deliberately omitted.
    // Its existing acquire/return is preserved and does not infer Control.
    control.begin(3);
    _ = try schedule.get(handle);
    try t.expectError(error.InvalidState, schedule.getObserved(.{ .index = scheduler.block_capacity, .generation = 1 }, null));
    control.end(@intFromError(error.InvalidState));
    try expectOperation(control, .control, 3, &.{}, @intFromError(error.InvalidState));

    control.begin(4);
    _ = try schedule.getObserved(handle, null);
    control.end(0);
    try expectOperation(control, .control, 4, &.{
        .{ .site = .scheduler_validate, .edge = .before, .value = null, .index = handle.index, .generation = handle.generation },
        .{ .site = .scheduler_validate, .edge = .after, .value = @intFromEnum(scheduler.State.prepared), .index = handle.index, .generation = handle.generation },
    }, 0);
    try t.expectEqual(@as(usize, 0), audit.counts[@intFromEnum(scheduler.OfflineSite.scheduler_validate)]);

    control.begin(5);
    try t.expectError(error.InvalidState, schedule.acknowledge(handle));
    control.end(@intFromError(error.InvalidState));
    try expectOperation(control, .control, 5, &.{
        .{ .site = .scheduler_validate, .edge = .before, .value = null, .index = handle.index, .generation = handle.generation },
        .{ .site = .scheduler_validate, .edge = .after, .value = @intFromEnum(scheduler.State.prepared), .index = handle.index, .generation = handle.generation },
        .{ .site = .scheduler_ack_terminal, .edge = .before, .value = null, .index = handle.index, .generation = handle.generation },
        .{ .site = .scheduler_ack_terminal, .edge = .after, .value = @intFromEnum(scheduler.State.prepared), .index = handle.index, .generation = handle.generation },
    }, @intFromError(error.InvalidState));
    try t.expectEqual(@as(usize, 2), audit.counts[@intFromEnum(scheduler.OfflineSite.scheduler_validate)]);
    try t.expectEqual(@as(usize, 2), audit.counts[@intFromEnum(scheduler.OfflineSite.scheduler_ack_terminal)]);
    try t.expectEqual(scheduler.State.prepared, schedule.slots[handle.index].state.load(.acquire));
    try t.expect(lanes.render.collector.pop() == null);
    try t.expect(lanes.worker.collector.pop() == null);
}

const Progress = struct {
    count: usize = 0,
    fn emit(raw: *anyopaque, _: scheduler.CausalProgress) void {
        const self: *Progress = @ptrCast(@alignCast(raw));
        self.count += 1;
    }
};

test "Scheduler prepared cancellation receipts terminal and return belong only to Control" {
    if (!order.supported_target) return error.SkipZigTest;
    const schedule = try t.allocator.create(Tiny);
    defer t.allocator.destroy(schedule);
    schedule.* = .{};
    const handle = try schedule.prepare(0, 1, &.{tinyCommand(1)}, @splat(1), null);
    const plan = try schedule.planHandle(handle);
    var lanes: Lanes(256) = .{};
    try lanes.initInPlace();
    schedule.prerequisite_order = lanes.roles();
    defer schedule.prerequisite_order = null;
    var progress: Progress = .{};
    schedule.public_causal_progress_sink = .{ .context = &progress, .emit = Progress.emit };
    const control = &lanes.control.collector;

    control.begin(1);
    try schedule.cancelPrepared(handle, 0, 0);
    control.end(0);
    var points: [4 + scheduler.block_capacity * 2 + 4]Point = undefined;
    var n: usize = 0;
    for (0..2) |_| {
        points[n] = .{ .site = .scheduler_validate, .edge = .before, .value = null, .index = handle.index, .generation = handle.generation };
        points[n + 1] = .{ .site = .scheduler_validate, .edge = .after, .value = @intFromEnum(scheduler.State.prepared), .index = handle.index, .generation = handle.generation };
        n += 2;
    }
    for (0..scheduler.block_capacity) |index| {
        points[n] = .{ .site = .scheduler_control_scan, .edge = .before, .value = null, .index = index };
        points[n + 1] = .{ .site = .scheduler_control_scan, .edge = .after, .value = @intFromEnum(if (index == handle.index) scheduler.State.prepared else scheduler.State.free), .index = index };
        n += 2;
        if (index == handle.index) {
            inline for ([_]order.Site{ .scheduler_receipt, .scheduler_terminal }) |site| {
                const value: u64 = if (site == .scheduler_receipt) 1 else @intFromEnum(scheduler.State.terminal);
                points[n] = .{ .site = site, .edge = .before, .value = value, .index = handle.index, .generation = handle.generation };
                points[n + 1] = .{ .site = site, .edge = .after, .value = value, .index = handle.index, .generation = handle.generation };
                n += 2;
            }
        }
    }
    try t.expectEqual(@as(usize, points.len), n);
    try expectOperation(control, .control, 1, &points, 0);
    try t.expectEqual(@as(usize, 0), progress.count);
    try t.expectEqual(scheduler.State.terminal, schedule.slots[handle.index].state.load(.acquire));
    try t.expectEqual(@as(u16, 1), schedule.slots[handle.index].published_receipts.load(.acquire));
    try t.expectEqual(scheduler.trace.Result.cancelled, schedule.slots[handle.index].receipts[0].result);

    control.begin(2);
    try schedule.acknowledge(handle);
    control.end(0);
    try expectOperation(control, .control, 2, &.{
        .{ .site = .scheduler_validate, .edge = .before, .value = null, .index = handle.index, .generation = handle.generation },
        .{ .site = .scheduler_validate, .edge = .after, .value = @intFromEnum(scheduler.State.terminal), .index = handle.index, .generation = handle.generation },
        .{ .site = .scheduler_ack_terminal, .edge = .before, .value = null, .index = handle.index, .generation = handle.generation },
        .{ .site = .scheduler_ack_terminal, .edge = .after, .value = @intFromEnum(scheduler.State.terminal), .index = handle.index, .generation = handle.generation },
        .{ .site = .scheduler_slot_return, .edge = .before, .value = @intFromEnum(scheduler.State.free), .index = handle.index, .generation = handle.generation },
        .{ .site = .scheduler_slot_return, .edge = .after, .value = @intFromEnum(scheduler.State.free), .index = handle.index, .generation = handle.generation },
        .{ .site = .scheduler_reap_readers, .edge = .before, .value = null, .index = plan.index, .generation = plan.generation },
        .{ .site = .scheduler_reap_readers, .edge = .after, .value = 0, .index = plan.index, .generation = plan.generation },
    }, 0);
    try t.expectEqual(scheduler.State.free, schedule.slots[handle.index].state.load(.acquire));
    try t.expect(!schedule.plans[plan.index].active);
    try t.expect(lanes.render.collector.pop() == null);
    try t.expect(lanes.worker.collector.pop() == null);
}

const Summary = struct {
    handle: scheduler.Handle,
    receipt: scheduler.trace.ScheduleRecord,
    state: scheduler.State,
    horizon: u64,
    frame: u64,
    gain: f32,
    telemetry: scheduler.Telemetry,
    legacy_count: u64,
    legacy_hash: u64,
};
fn runSuccessfulSchedule(roles: ?order.Roles) !Summary {
    const control = try audio.runtime.ControlRuntime.create(t.allocator);
    defer t.allocator.destroy(control);
    control.scheduled.prerequisite_order = roles;
    defer control.scheduled.prerequisite_order = null;
    var audit: Audit = .{};
    control.scheduled.offline_causal_replay = .{ .context = &audit, .checkpoint = Audit.checkpoint };
    if (roles) |value| value.control.begin(1);
    const handle = try control.prepareSchedule(0, 1, &.{busCommand(1, 0, 0)});
    try control.submitSchedule(handle);
    _ = try control.controlTick(audio.runtime.max_control_drain);
    if (roles) |value| value.control.end(0);

    var renderer = audio.runtime.RuntimeRenderer.init(control, 48_000);
    var output: [2]f32 = undefined;
    if (roles) |value| value.render.begin(1);
    renderer.render(&output, 1, 2);
    if (roles) |value| value.render.end(0);
    try t.expectEqualSlices(f32, &.{ 0, 0 }, &output);

    if (roles) |value| value.control.begin(2);
    const result = (try control.scheduleResult(handle)).?;
    try t.expectEqual(@as(u16, 1), result.count);
    const receipt = result.receipts[0];
    try control.releaseSchedule(handle);
    _ = try control.controlTick(audio.runtime.max_control_drain);
    if (roles) |value| value.control.end(0);
    const summary: Summary = .{
        .handle = handle,
        .receipt = receipt,
        .state = control.scheduled.slots[handle.index].state.load(.acquire),
        .horizon = control.scheduled.commit_horizon.load(.acquire),
        .frame = control.scheduled.render_frame.load(.acquire),
        .gain = renderer.mixer.music_gain,
        .telemetry = control.scheduled.telemetry(),
        .legacy_count = audit.sequence_count,
        .legacy_hash = audit.sequence_hash,
    };
    control.scheduled.prerequisite_order = null;
    try control.destroy();
    return summary;
}

// Exact semantic subsequence of the existing real Runtime fixture: its one
// fresh gate is frame zero, slot zero contains the published bus command, and
// the command completes between pre-claim iterations zero and one. Retain every
// scan endpoint and poll in this subsequence so swapping scan-adjacent tags or
// passing zero for every pre-claim iteration cannot satisfy the test.
fn expectedRuntimeCalendar() [scheduler.block_capacity * 2 + 14]Point {
    var points: [scheduler.block_capacity * 2 + 14]Point = undefined;
    points[0] = .{ .site = .scheduler_invalidation_before_scan, .edge = .before, .index = 1, .generation = 0, .value = 0 };
    points[1] = .{ .site = .scheduler_invalidation_poll, .edge = .before, .index = 0, .generation = 1, .value = null };
    points[2] = .{ .site = .scheduler_invalidation_poll, .edge = .after, .index = 0, .generation = 1, .value = 0 };
    for (0..scheduler.block_capacity) |index| {
        points[3 + index * 2] = .{ .site = .scheduler_scan, .edge = .before, .index = index, .value = null };
        points[4 + index * 2] = .{ .site = .scheduler_scan, .edge = .after, .index = index, .value = @intFromEnum(if (index == 0) scheduler.State.published else scheduler.State.free) };
    }
    const tail = [_]Point{
        .{ .site = .scheduler_invalidation_after_scan, .edge = .before, .index = 1, .generation = 0, .value = 0 },
        .{ .site = .scheduler_invalidation_poll, .edge = .before, .index = 0, .generation = 1, .value = null },
        .{ .site = .scheduler_invalidation_poll, .edge = .after, .index = 0, .generation = 1, .value = 0 },
        .{ .site = .scheduler_invalidation_pre_claim, .edge = .before, .index = 1, .generation = 0, .value = 0 },
        .{ .site = .scheduler_invalidation_poll, .edge = .before, .index = 0, .generation = 1, .value = null },
        .{ .site = .scheduler_invalidation_poll, .edge = .after, .index = 0, .generation = 1, .value = 0 },
        .{ .site = .scheduler_phase, .edge = .before, .index = 0, .generation = 1, .value = 1 },
        .{ .site = .scheduler_phase, .edge = .after, .index = 0, .generation = 1, .value = 1 },
        .{ .site = .scheduler_invalidation_pre_claim, .edge = .before, .index = 1, .generation = 0, .value = 1 },
        .{ .site = .scheduler_invalidation_poll, .edge = .before, .index = 0, .generation = 1, .value = null },
        .{ .site = .scheduler_invalidation_poll, .edge = .after, .index = 0, .generation = 1, .value = 0 },
    };
    @memcpy(points[3 + scheduler.block_capacity * 2 ..], &tail);
    return points;
}
const RuntimeCalendar = struct {
    expected: []const Point,
    cursor: usize = 0,
    fn observe(self: *@This(), record: order.Record) !void {
        switch (record.site.?) {
            .scheduler_invalidation_before_scan, .scheduler_invalidation_after_scan, .scheduler_invalidation_pre_claim, .scheduler_invalidation_poll, .scheduler_scan, .scheduler_phase => {},
            else => return,
        }
        try t.expect(self.cursor < self.expected.len);
        const wanted = self.expected[self.cursor];
        try t.expectEqual(wanted.site, record.site.?);
        try t.expectEqual(wanted.edge, record.edge);
        try t.expectEqual(wanted.index, record.index);
        try t.expectEqual(wanted.generation, record.generation);
        try t.expectEqual(wanted.value, record.value);
        self.cursor += 1;
    }
};

// Checks every record, including the contiguous lane sequence and each seal;
// counts permit checking real paths without assuming unrelated tick scan counts.
fn drainVerified(lane: *order.RoleCollector, role: order.Role) ![256]usize {
    return drainVerifiedCalendar(lane, role, null);
}
fn drainVerifiedCalendar(lane: *order.RoleCollector, role: order.Role, calendar: ?*RuntimeCalendar) ![256]usize {
    var counts: [256]usize = @splat(0);
    var sequence: u64 = 0;
    var operation: u64 = 0;
    var ordinal: u64 = 0;
    var active = false;
    while (lane.pop()) |record| {
        sequence += 1;
        try t.expectEqual(sequence, record.sequence);
        try t.expectEqual(role, record.role);
        switch (record.kind) {
            .begin => {
                try t.expect(!active);
                active = true;
                operation += 1;
                ordinal = 1;
            },
            .point => {
                try t.expect(active);
                ordinal += 1;
                counts[@intFromEnum(record.site.?)] += 1;
                if (calendar) |value| try value.observe(record);
                if (record.edge == .after) try t.expect(record.value != null);
                if (record.edge == .before) switch (record.site.?) {
                    .scheduler_validate, .scheduler_ack_terminal, .scheduler_control_scan, .scheduler_reap_phase, .scheduler_reap_readers, .scheduler_scan, .scheduler_prepare_horizon, .scheduler_invalidation_poll => try t.expectEqual(@as(?u64, null), record.value),
                    .scheduler_slot_return, .scheduler_publication, .scheduler_acquired, .scheduler_phase, .scheduler_terminal, .scheduler_receipt, .scheduler_horizon, .scheduler_invalidation_before_scan, .scheduler_invalidation_after_scan, .scheduler_invalidation_pre_claim, .scheduler_invalidation_publication => try t.expect(record.value != null),
                    else => return error.UnexpectedSite,
                };
                switch (record.site.?) {
                    .scheduler_validate, .scheduler_ack_terminal, .scheduler_control_scan, .scheduler_reap_phase, .scheduler_reap_readers, .scheduler_slot_return, .scheduler_publication, .scheduler_prepare_horizon, .scheduler_invalidation_publication => try t.expectEqual(order.Role.control, role),
                    .scheduler_scan, .scheduler_acquired, .scheduler_phase, .scheduler_horizon, .scheduler_invalidation_before_scan, .scheduler_invalidation_after_scan, .scheduler_invalidation_pre_claim, .scheduler_invalidation_poll => try t.expectEqual(order.Role.render, role),
                    .scheduler_terminal, .scheduler_receipt => {},
                    else => return error.UnexpectedSite,
                }
            },
            .end => {
                try t.expect(active);
                active = false;
                ordinal += 1;
                try t.expectEqual(ordinal, record.point_count);
                try t.expectEqual(@as(u32, 0), record.result_code);
            },
        }
        try t.expectEqual(operation, record.operation);
        try t.expectEqual(ordinal, record.point_ordinal);
    }
    try t.expect(!active);
    try t.expect(!lane.incomplete());
    if (calendar) |value| try t.expectEqual(value.expected.len, value.cursor);
    return counts;
}

test "Scheduler real publish execute and reclaim use separate Control and Render lanes" {
    if (!order.supported_target) return error.SkipZigTest;
    var lanes: Lanes(4096) = .{};
    try lanes.initInPlace();
    const observed = try runSuccessfulSchedule(lanes.roles());
    const plain = try runSuccessfulSchedule(null);
    try t.expectEqualDeep(plain, observed);
    try t.expectEqual(scheduler.State.free, observed.state);
    try t.expectEqual(@as(u64, 1), observed.frame);
    const control = try drainVerified(&lanes.control.collector, .control);
    const expected_calendar = expectedRuntimeCalendar();
    var calendar: RuntimeCalendar = .{ .expected = &expected_calendar };
    const render = try drainVerifiedCalendar(&lanes.render.collector, .render, &calendar);
    inline for ([_]order.Site{ .scheduler_validate, .scheduler_ack_terminal, .scheduler_control_scan, .scheduler_slot_return, .scheduler_prepare_horizon }) |site| try t.expect(control[@intFromEnum(site)] >= 2);
    inline for ([_]order.Site{ .scheduler_publication, .scheduler_reap_phase, .scheduler_reap_readers }) |site| try t.expectEqual(@as(usize, 2), control[@intFromEnum(site)]);
    inline for ([_]order.Site{ .scheduler_horizon, .scheduler_acquired, .scheduler_phase, .scheduler_receipt, .scheduler_terminal }) |site| try t.expectEqual(@as(usize, 2), render[@intFromEnum(site)]);
    try t.expectEqual(@as(usize, scheduler.block_capacity * 2), render[@intFromEnum(order.Site.scheduler_scan)]);
    try t.expectEqual(@as(usize, 1), render[@intFromEnum(order.Site.scheduler_invalidation_before_scan)]);
    try t.expectEqual(@as(usize, 1), render[@intFromEnum(order.Site.scheduler_invalidation_after_scan)]);
    // Iteration zero executes the bus command; iteration one finds no more work.
    try t.expectEqual(@as(usize, 2), render[@intFromEnum(order.Site.scheduler_invalidation_pre_claim)]);
    try t.expectEqual(@as(usize, 8), render[@intFromEnum(order.Site.scheduler_invalidation_poll)]);
    try t.expectEqual(@as(usize, 0), control[@intFromEnum(order.Site.scheduler_receipt)]);
    try t.expectEqual(@as(usize, 0), control[@intFromEnum(order.Site.scheduler_terminal)]);
    try t.expect(lanes.worker.collector.pop() == null);
}

test "Scheduler collector overflow leaves real publication execution receipts and returns unchanged" {
    if (!order.supported_target) return error.SkipZigTest;
    var lanes: Lanes(1) = .{};
    try lanes.initInPlace();
    const plain = try runSuccessfulSchedule(null);
    const overflowed = try runSuccessfulSchedule(lanes.roles());
    try t.expectEqualDeep(plain, overflowed);
    try t.expectEqual(order.Failure.queue_full, lanes.control.collector.failureValue());
    try t.expectEqual(order.Failure.queue_full, lanes.render.collector.failureValue());
    try t.expectEqual(order.Kind.begin, lanes.control.collector.pop().?.kind);
    try t.expectEqual(order.Kind.begin, lanes.render.collector.pop().?.kind);
    try t.expect(lanes.control.collector.pop() == null);
    try t.expect(lanes.render.collector.pop() == null);
    try t.expect(lanes.worker.collector.pop() == null);
}

test "Scheduler queued cancellation uses actual Control role while preserving legacy progress" {
    if (!order.supported_target) return error.SkipZigTest;
    const control = try audio.runtime.ControlRuntime.create(t.allocator);
    defer t.allocator.destroy(control);
    const first = try control.prepareSchedulePart(0, 1, &.{busCommand(1, 0, 0)}, 2);
    const second = try control.prepareSchedulePart(1, 2, &.{busCommand(1, 1, 1)}, 2);
    const plan = try control.schedulePlan(first);
    try control.submitSchedule(first);
    _ = try control.controlTick(audio.runtime.max_control_drain);
    try control.submitSchedule(second); // legal queued suffix still in Control ingress
    var lanes: Lanes(4096) = .{};
    try lanes.initInPlace();
    control.scheduled.prerequisite_order = lanes.roles();
    defer control.scheduled.prerequisite_order = null;
    var progress: Progress = .{};
    control.scheduled.public_causal_progress_sink = .{ .context = &progress, .emit = Progress.emit };

    lanes.render.collector.begin(1);
    control.scheduled.beginGate(0);
    // Real Render-owned plan cancellation retires the published prefix; queued
    // suffix storage remains Control-owned until its ingress ticket is consumed.
    try control.scheduled.cancelDevicePlanAtGate(plan, 0);
    lanes.render.collector.end(0);
    try t.expectEqual(scheduler.State.terminal, control.scheduled.slots[first.index].state.load(.acquire));
    try t.expectEqual(scheduler.State.queued, control.scheduled.slots[second.index].state.load(.acquire));
    try t.expectEqual(@as(usize, 2), progress.count);

    lanes.control.collector.begin(1);
    _ = try control.controlTick(audio.runtime.max_control_drain);
    lanes.control.collector.end(0);
    try t.expectEqual(scheduler.State.terminal, control.scheduled.slots[second.index].state.load(.acquire));
    // The legacy sink historically labels abortQueued as Render. This slice
    // preserves that old behavior but does not copy it into prerequisite order.
    try t.expectEqual(@as(usize, 4), progress.count);
    const control_counts = try drainVerified(&lanes.control.collector, .control);
    const render_counts = try drainVerified(&lanes.render.collector, .render);
    inline for ([_]order.Site{ .scheduler_receipt, .scheduler_terminal }) |site| {
        try t.expectEqual(@as(usize, 2), control_counts[@intFromEnum(site)]);
        try t.expectEqual(@as(usize, 2), render_counts[@intFromEnum(site)]);
    }
    try t.expect(lanes.worker.collector.pop() == null);
    control.scheduled.prerequisite_order = null;
    _ = (try control.scheduleResult(first)).?;
    _ = (try control.scheduleResult(second)).?;
    try control.releaseSchedule(first);
    try control.releaseSchedule(second);
    _ = try control.controlTick(audio.runtime.max_control_drain);
    try control.destroy();
}

const ReuseAfterTerminal = struct {
    control: *audio.runtime.ControlRuntime,
    lane: *order.RoleCollector,
    original: scheduler.Handle,
    replacement: ?scheduler.Handle = null,
    replacement_hash: scheduler.trace.Hash = undefined,
    legacy_terminal: ?scheduler.OfflineCheckpoint = null,
    release_counts: ?[256]usize = null,
    progress: [2]scheduler.CausalProgress = undefined,
    progress_count: usize = 0,
    fired: bool = false,
    failure: ?anyerror = null,

    fn checkpoint(raw: *anyopaque, point: scheduler.OfflineCheckpoint) void {
        const self: *@This() = @ptrCast(@alignCast(raw));
        if (self.fired or point.site != .scheduler_terminal or point.edge != .after or
            point.index != self.original.index or point.generation != self.original.generation) return;
        self.fired = true;
        self.legacy_terminal = point;
        self.reuseReturnedSlot() catch |err| {
            self.failure = err;
        };
    }

    fn reuseReturnedSlot(self: *@This()) !void {
        // Render's terminal store has actually executed, while its prerequisite
        // after-point is still pending. No Control operation is active here.
        // Complete the ordinary Control acknowledgement before preparing again;
        // do not reenter preparation from Control's own slot-return callback.
        {
            self.lane.begin(1);
            var result_code: u32 = 0;
            defer self.lane.end(result_code);
            errdefer |err| result_code = @intFromError(err);
            const result = (try self.control.scheduleResult(self.original)) orelse return error.MissingTerminalResult;
            try t.expectEqual(@as(u16, 1), result.count);
            try t.expectEqual(scheduler.trace.Result.cancelled, result.receipts[0].result);
            try self.control.releaseSchedule(self.original);
        }
        // Consume only after this Control operation ended. Preparation has its
        // own operation and is checked separately against its new generation.
        self.release_counts = try drainVerified(self.lane, .control);
        self.lane.begin(2);
        var result_code: u32 = 0;
        defer self.lane.end(result_code);
        errdefer |err| result_code = @intFromError(err);
        const replacement = try self.control.prepareSchedule(0, 1, &.{busCommand(2, 0, 0)});
        self.replacement = replacement;
        try t.expectEqual(self.original.index, replacement.index);
        try t.expectEqual(self.original.generation + 1, replacement.generation);
        const slot = &self.control.scheduled.slots[replacement.index];
        try t.expectEqual(scheduler.State.prepared, slot.state.load(.acquire));
        self.replacement_hash = slot.block.content_hash;
    }

    fn progressSink(raw: *anyopaque, point: scheduler.CausalProgress) void {
        const self: *@This() = @ptrCast(@alignCast(raw));
        if (self.progress_count >= self.progress.len) {
            self.failure = error.UnexpectedLegacyProgress;
            return;
        }
        self.progress[self.progress_count] = point;
        self.progress_count += 1;
    }
};

test "Scheduler terminal after point retains old identity across legal immediate slot reuse" {
    if (!order.supported_target) return error.SkipZigTest;
    const control = try audio.runtime.ControlRuntime.create(t.allocator);
    defer t.allocator.destroy(control);
    const original = try control.prepareSchedule(0, 1, &.{busCommand(1, 0, 0)});
    const plan = try control.schedulePlan(original);
    try control.submitSchedule(original);
    _ = try control.controlTick(audio.runtime.max_control_drain);
    try t.expectEqual(scheduler.State.published, control.scheduled.slots[original.index].state.load(.acquire));

    var lanes: Lanes(4096) = .{};
    try lanes.initInPlace();
    control.scheduled.prerequisite_order = lanes.roles();
    defer control.scheduled.prerequisite_order = null;
    var reuse: ReuseAfterTerminal = .{ .control = control, .lane = &lanes.control.collector, .original = original };
    control.scheduled.offline_causal_replay = .{ .context = &reuse, .checkpoint = ReuseAfterTerminal.checkpoint };
    defer control.scheduled.offline_causal_replay = null;
    control.scheduled.public_causal_progress_sink = .{ .context = &reuse, .emit = ReuseAfterTerminal.progressSink };
    defer control.scheduled.public_causal_progress_sink = null;

    // A deterministic cross-role interleaving at the existing legacy seam.
    // The serialized Render owner genuinely cancels a published block; the
    // callback invokes legal Control APIs after terminal publication. There are
    // no invented state stores, concurrent producer entries or binding changes.
    lanes.render.collector.begin(1);
    control.scheduled.beginGate(0);
    try control.scheduled.cancelDevicePlanAtGate(plan, 0);
    lanes.render.collector.end(0);
    if (reuse.failure) |err| return err;
    try t.expect(reuse.fired);
    const replacement = reuse.replacement orelse return error.MissingReplacement;
    const legacy_terminal = reuse.legacy_terminal orelse return error.MissingLegacyTerminal;
    try t.expectEqual(original.index, legacy_terminal.index);
    try t.expectEqual(original.generation, legacy_terminal.generation);
    try t.expectEqual(@as(u64, @intFromEnum(scheduler.State.terminal)), legacy_terminal.value);

    // Both the pending prerequisite point and subsequent historical progress
    // callback must retain the released generation, not reread the replacement.
    try expectOperation(&lanes.render.collector, .render, 1, &.{
        .{ .site = .scheduler_horizon, .edge = .before, .value = 0 },
        .{ .site = .scheduler_horizon, .edge = .after, .value = 0 },
        .{ .site = .scheduler_receipt, .edge = .before, .value = 1, .index = original.index, .generation = original.generation },
        .{ .site = .scheduler_receipt, .edge = .after, .value = 1, .index = original.index, .generation = original.generation },
        .{ .site = .scheduler_terminal, .edge = .before, .value = @intFromEnum(scheduler.State.terminal), .index = original.index, .generation = original.generation },
        .{ .site = .scheduler_terminal, .edge = .after, .value = @intFromEnum(scheduler.State.terminal), .index = original.index, .generation = original.generation },
    }, 0);
    try t.expectEqual(@as(usize, 2), reuse.progress_count);
    try t.expectEqual(scheduler.CausalProgress{ .site = .scheduler_receipt, .index = original.index, .generation = original.generation, .value = 1, .frame = 0, .command_id = 1 }, reuse.progress[0]);
    try t.expectEqual(scheduler.CausalProgress{ .site = .scheduler_terminal, .index = original.index, .generation = original.generation, .value = @intFromEnum(scheduler.State.terminal), .frame = 0 }, reuse.progress[1]);
    const release_counts = reuse.release_counts orelse return error.MissingReleaseObservations;
    inline for ([_]order.Site{ .scheduler_slot_return, .scheduler_reap_readers }) |site| {
        try t.expectEqual(@as(usize, 2), release_counts[@intFromEnum(site)]);
    }
    try t.expectEqual(@as(usize, 0), release_counts[@intFromEnum(order.Site.scheduler_receipt)]);
    try t.expectEqual(@as(usize, 0), release_counts[@intFromEnum(order.Site.scheduler_terminal)]);
    try t.expectEqual(@as(usize, 0), release_counts[@intFromEnum(order.Site.scheduler_prepare_horizon)]);
    try expectOperation(&lanes.control.collector, .control, 2, &.{
        .{ .site = .scheduler_prepare_horizon, .edge = .before, .value = null },
        .{ .site = .scheduler_prepare_horizon, .edge = .after, .value = 0 },
        .{ .site = .scheduler_control_scan, .edge = .before, .value = null, .index = replacement.index },
        .{ .site = .scheduler_control_scan, .edge = .after, .value = @intFromEnum(scheduler.State.free), .index = replacement.index },
        .{ .site = .scheduler_validate, .edge = .before, .value = null, .index = replacement.index, .generation = replacement.generation },
        .{ .site = .scheduler_validate, .edge = .after, .value = @intFromEnum(scheduler.State.prepared), .index = replacement.index, .generation = replacement.generation },
    }, 0);
    try t.expect(lanes.worker.collector.pop() == null);
    const binding = control.scheduled.prerequisite_order.?;
    try t.expect(binding.control == &lanes.control.collector);
    try t.expect(binding.render == &lanes.render.collector);
    try t.expect(binding.worker == &lanes.worker.collector);

    // Returning through the remainder of the old Render call must not overwrite
    // any of the new prepared command, receipt, phase or plan state.
    const slot = &control.scheduled.slots[replacement.index];
    try t.expectEqual(replacement.generation, slot.generation);
    try t.expectEqual(scheduler.State.prepared, slot.state.load(.acquire));
    try t.expectEqualDeep(busCommand(2, 0, 0), slot.block.commands[0]);
    try t.expectEqualSlices(u8, &reuse.replacement_hash, &slot.block.content_hash);
    try t.expectEqual(@as(u16, 1), slot.block.count);
    try t.expectEqual(@as(u16, 0), slot.next_command);
    try t.expectEqual(@as(u16, 0), slot.next_phase);
    try t.expectEqual(@as(u16, 0), slot.executed_count);
    try t.expectEqual(@as(u16, 0), slot.receipt_count);
    try t.expectEqual(@as(u16, 0), slot.published_receipts.load(.acquire));
    try t.expect(slot.admission == null);
    try t.expect(slot.cancellation == null);
    const replacement_plan = &control.scheduled.plans[slot.plan_index];
    try t.expect(replacement_plan.active);
    try t.expectEqual(@as(u64, 2), replacement_plan.token.plan_id.value());
    try t.expectEqual(@as(u16, 1), replacement_plan.block_refs);
    try t.expectEqual(@as(u16, 1), replacement_plan.prepared_phases);
    try t.expectEqual(@as(u16, 0), replacement_plan.executed_count.load(.acquire));
    try t.expect(!replacement_plan.cancelled.load(.acquire));
    try t.expect(!replacement_plan.acquired.load(.acquire));
    try t.expect(!replacement_plan.published.load(.acquire));

    // Detach only after both synchronous role invocations have returned, then
    // retire the real replacement through the ordinary Control lifetime.
    control.scheduled.offline_causal_replay = null;
    control.scheduled.public_causal_progress_sink = null;
    control.scheduled.prerequisite_order = null;
    try t.expectEqual(@as(?scheduler.Handle, null), try control.cancelSchedule(.{ .target = replacement, .requested_frame = 0 }));
    _ = (try control.scheduleResult(replacement)).?;
    try control.releaseSchedule(replacement);
    _ = try control.controlTick(audio.runtime.max_control_drain);
    try control.destroy();
}

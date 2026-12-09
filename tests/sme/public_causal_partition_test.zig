const std = @import("std");
const v = @import("music").CausalRecordingV1.Validation;
const t = std.testing;
const classes = [_]v.PendingClass{ .stop_identity, .consumed_identity, .live_stream, .live_job };
fn read(role: v.format.Role, operation: u64, index: u16) v.Point {
    return .{ .role = role, .operation = operation, .site = if (role == .control) .acceptance_scan else .worker_scan, .index = index, .generation = 0, .occurrence = 1, .edge = .before };
}
fn store(operation: u64, stage: v.JobStage) v.Point {
    return .{ .role = if (stage == .queued) .control else .worker, .operation = operation, .site = if (stage == .queued) .job_queued else .worker_running, .index = 0, .generation = 1, .occurrence = 1, .edge = .after };
}
test "partition ledger layout and default runtime accounting" {
    std.debug.print("partition layout enabled={} Dependencies={} Validator={} JobCuts={} partition_metadata={}\n", .{ v.partition_compiled, @sizeOf(v.Dependencies), @sizeOf(v.Validator), @sizeOf(v.JobCuts), @sizeOf(@FieldType(v.Dependencies, "partition")) });
    if (!v.partition_compiled) try t.expectEqual(@as(usize, 0), @sizeOf(@FieldType(v.Dependencies, "partition")));
    var deps = try v.Dependencies.init(2, 1000, null);
    try t.expect(!deps.partitioned());
    try deps.reserveClass(.stop_identity);
    try deps.reserveClass(.live_job);
    try t.expectError(error.DependencyCapacity, deps.reserveClass(.consumed_identity));
    try t.expectEqual(@as(usize, 2), deps.pending_total);
    try t.expect(deps.partitionConserved());
}
test "partition ledger independent quotas cannot borrow" {
    if (!v.partition_compiled) return error.SkipZigTest;
    for (classes) |class| {
        var deps = try v.Dependencies.init(544, 1000, null);
        for (0..48) |_| try deps.reserveClass(class);
        try t.expectError(error.DependencyCapacity, deps.reserveClass(class));
        try t.expectEqual(@as(usize, 48), deps.pending_total);
        try t.expect(deps.partitionConserved());
    }
    var deps = try v.Dependencies.init(544, 1000, null);
    for (0..256) |_| try deps.reserveClass(.shared);
    try t.expectError(error.DependencyCapacity, deps.reserveClass(.shared));
    try t.expectEqual(@as(usize, 256), deps.pending_total);
    try t.expect(deps.partitionConserved());
}
test "partition ledger exact544 and terminal returns" {
    if (!v.partition_compiled) return error.SkipZigTest;
    const cuts = try t.allocator.create(v.JobCuts);
    defer t.allocator.destroy(cuts);
    try cuts.initInto(256);
    var deps = try v.Dependencies.init(544, 100_000_000, null);
    for (classes) |class| for (0..48) |_| try deps.reserveClass(class);
    for (0..256) |_| try deps.reserveClass(.shared);
    for ([_]v.format.Role{ .control, .worker }) |role| {
        for (0..48) |slot| try cuts.acquire(&deps, @intCast(slot), 0, .free, read(role, 1, @intCast(slot)));
    }
    try t.expectEqual(@as(usize, 544), deps.pending_total);
    try t.expect(deps.partitionConserved());
    try cuts.finish(&deps);
    try t.expectEqual(@as(usize, 448), deps.pending_total);
    for (classes) |class| for (0..48) |_| deps.releaseClass(class);
    for (0..256) |_| deps.releaseClass(.shared);
    try t.expect(deps.partitionConserved());
    try deps.finish();
}
test "partition missing lower never borrows another slot role baseline" {
    if (!v.partition_compiled) return error.SkipZigTest;
    const cuts = try t.allocator.create(v.JobCuts);
    defer t.allocator.destroy(cuts);
    try cuts.initInto(256);
    var deps = try v.Dependencies.init(544, 100_000_000, null);
    try cuts.acquire(&deps, 0, 1, .queued, read(.worker, 1, 0));
    for (0..256) |_| try deps.reserveClass(.shared);
    try t.expectError(error.DependencyCapacity, cuts.acquire(&deps, 0, 1, .queued, read(.worker, 2, 0)));
    try t.expectEqual(@as(usize, 257), deps.pending_total);
    try t.expect(deps.partitionConserved());
}
test "partition compression and actual upper conserve tokens" {
    if (!v.partition_compiled) return error.SkipZigTest;
    const cuts = try t.allocator.create(v.JobCuts);
    defer t.allocator.destroy(cuts);
    try cuts.initInto(256);
    var deps = try v.Dependencies.init(544, 100_000_000, null);
    try cuts.acquire(&deps, 0, 1, .queued, read(.worker, 2, 0));
    try cuts.acquire(&deps, 0, 1, .queued, read(.worker, 3, 0));
    try t.expectEqual(@as(usize, 2), deps.pending_total);
    try cuts.publish(&deps, 0, 1, .queued, store(1, .queued));
    try cuts.acquire(&deps, 0, 1, .queued, read(.worker, 4, 0));
    try t.expectEqual(@as(usize, 2), deps.pending_total);
    try t.expect(deps.partitionConserved());
    try cuts.publish(&deps, 0, 1, .running, store(4, .running));
    try t.expectEqual(@as(usize, 1), deps.pending_total);
    try t.expect(deps.partitionConserved());
}

const PartitionLog = struct {
    values: [32]v.Dependency = undefined,
    count: usize = 0,
    limit: usize = 32,
    fn emit(raw: *anyopaque, value: v.Dependency) error{DependencyCapacity}!void {
        const self: *@This() = @ptrCast(@alignCast(raw));
        if (self.count == self.limit) return error.DependencyCapacity;
        self.values[self.count] = value;
        self.count += 1;
    }
    fn sink(self: *PartitionLog) v.DependencySink {
        return .{ .context = self, .emit = emit };
    }
};
fn expectAccounting(deps: *const v.Dependencies, shared: usize, baseline: usize, total: usize) !void {
    try t.expectEqual(total, deps.pending_total);
    try t.expect(deps.partitionConserved());
    if (comptime v.partition_compiled) {
        try t.expectEqual(shared, deps.partition.counts[@intFromEnum(v.PendingClass.shared)]);
        try t.expectEqual(baseline, deps.partition.job_read_count);
    }
}
fn stagePoint(index: u16, job: u64, stage: v.JobStage, operation: u64) v.Point {
    return .{ .role = if (stage == .queued or stage == .free) .control else .worker, .operation = operation, .site = switch (stage) {
        .queued => .job_queued,
        .running => .worker_running,
        .completed => .worker_completed,
        .free => .job_free,
    }, .index = index, .generation = job, .occurrence = 1, .edge = .after };
}
fn finishQueuedJob(cuts: *v.JobCuts, deps: *v.Dependencies, index: u16, job: u64, operation: u64) !void {
    try cuts.publish(deps, index, job, .running, stagePoint(index, job, .running, operation));
    try cuts.publish(deps, index, job, .completed, stagePoint(index, job, .completed, operation + 1));
    try cuts.publish(deps, index, job, .free, stagePoint(index, job, .free, operation + 2));
}

test "partition shared-first merge transfers a later physical baseline token exactly once" {
    if (comptime !v.partition_compiled) return error.SkipZigTest;
    const cuts = try t.allocator.create(v.JobCuts);
    defer t.allocator.destroy(cuts);
    try cuts.initInto(256);
    var log: PartitionLog = .{};
    var deps = try v.Dependencies.init(544, 100_000_000, log.sink());
    // An unrelated free read owns slot zero in the read array. The target's
    // first read then owns its baseline token in physical slot one.
    try cuts.acquire(&deps, 1, 0, .free, read(.worker, 1, 1));
    try cuts.acquire(&deps, 0, 1, .queued, read(.worker, 2, 0));
    try cuts.acquire(&deps, 0, 1, .queued, read(.worker, 3, 0));
    try t.expect(cuts.reads[1].?.credit and !cuts.reads[2].?.credit);
    try cuts.publish(&deps, 1, 1, .queued, stagePoint(1, 1, .queued, 1));
    try t.expect(cuts.reads[0] == null);
    try cuts.acquire(&deps, 0, 1, .queued, read(.worker, 4, 0));
    try t.expect(!cuts.reads[0].?.credit and cuts.reads[1].?.credit);
    try cuts.publish(&deps, 0, 1, .queued, stagePoint(0, 1, .queued, 1));
    try expectAccounting(&deps, 4, 1, 5);
    const before = log.count;
    const latest = read(.worker, 5, 0);
    try cuts.acquire(&deps, 0, 1, .queued, latest);
    try t.expectEqual(before + 1, log.count);
    try t.expectEqualDeep(@as(v.Dependency, .{ .before = stagePoint(0, 1, .queued, 1), .after = latest }), log.values[before]);
    // The retained physical slot started shared. Finding the baseline later
    // must release that shared credit and transfer, rather than clear, its bit.
    try t.expectEqualDeep(latest, cuts.reads[0].?.at);
    try t.expect(cuts.reads[0].?.credit);
    try t.expect(cuts.reads[1] == null and cuts.reads[2] == null);
    try t.expect(deps.partition.job_reads[1][0] and !deps.partition.job_reads[1][1]);
    try expectAccounting(&deps, 2, 1, 3);
    try finishQueuedJob(cuts, &deps, 0, 1, 6);
    try finishQueuedJob(cuts, &deps, 1, 1, 9);
    try cuts.finish(&deps);
    try expectAccounting(&deps, 0, 0, 0);
    try deps.finish();
}

test "partition baseline vacancy leaves old shared rows charged and admits only one new baseline" {
    if (comptime !v.partition_compiled) return error.SkipZigTest;
    const cuts = try t.allocator.create(v.JobCuts);
    defer t.allocator.destroy(cuts);
    try cuts.initInto(256);
    var deps = try v.Dependencies.init(544, 100_000_000, null);
    try cuts.acquire(&deps, 0, 0, .free, read(.control, 1, 0));
    try cuts.acquire(&deps, 0, 1, .queued, read(.control, 3, 0));
    try cuts.publish(&deps, 0, 1, .queued, stagePoint(0, 1, .queued, 2));
    try t.expect(cuts.reads[0] == null and !cuts.reads[1].?.credit);
    try t.expect(!deps.partition.job_reads[0][0]);
    try expectAccounting(&deps, 2, 0, 2);
    // Reuse does not silently migrate an existing shared hold into the empty
    // baseline. A separate unresolved state read may explicitly take that bit.
    try cuts.acquire(&deps, 0, 1, .queued, read(.control, 4, 0));
    try t.expect(!cuts.reads[1].?.credit);
    try expectAccounting(&deps, 2, 0, 2);
    try cuts.acquire(&deps, 0, 1, .completed, read(.control, 5, 0));
    try t.expect(cuts.reads[0].?.credit and !cuts.reads[1].?.credit);
    try expectAccounting(&deps, 2, 1, 3);
    try finishQueuedJob(cuts, &deps, 0, 1, 6);
    try cuts.finish(&deps);
    try expectAccounting(&deps, 0, 0, 0);
    try deps.finish();
}

test "partition delayed lower sink failure retains baseline and shared read credits" {
    if (comptime !v.partition_compiled) return error.SkipZigTest;
    const cuts = try t.allocator.create(v.JobCuts);
    defer t.allocator.destroy(cuts);
    try cuts.initInto(256);
    var log: PartitionLog = .{ .limit = 1 };
    var deps = try v.Dependencies.init(544, 100_000_000, log.sink());
    try cuts.acquire(&deps, 0, 1, .queued, read(.worker, 2, 0));
    try cuts.acquire(&deps, 0, 1, .queued, read(.worker, 3, 0));
    try expectAccounting(&deps, 1, 1, 2);
    try t.expectError(error.DependencyCapacity, cuts.publish(&deps, 0, 1, .queued, stagePoint(0, 1, .queued, 1)));
    // JobCuts' caller owns permanent validation failure. This model checks
    // the exact credit state at the failure boundary and does not retry it.
    try t.expectEqual(@as(usize, 1), log.count);
    try t.expect(cuts.reads[0].?.lower and !cuts.reads[1].?.lower);
    try t.expect(cuts.reads[0].?.credit and !cuts.reads[1].?.credit);
    try t.expectEqualDeep(read(.worker, 2, 0), cuts.reads[0].?.at);
    try t.expectEqualDeep(read(.worker, 3, 0), cuts.reads[1].?.at);
    try expectAccounting(&deps, 2, 1, 3);
}

test "partition upper sink failure after coalescing preserves the retained baseline" {
    if (comptime !v.partition_compiled) return error.SkipZigTest;
    const cuts = try t.allocator.create(v.JobCuts);
    defer t.allocator.destroy(cuts);
    try cuts.initInto(256);
    var log: PartitionLog = .{};
    var deps = try v.Dependencies.init(544, 100_000_000, log.sink());
    try cuts.publish(&deps, 0, 1, .queued, stagePoint(0, 1, .queued, 1));
    try cuts.acquire(&deps, 0, 1, .queued, read(.worker, 2, 0));
    const latest = read(.worker, 3, 0);
    try cuts.acquire(&deps, 0, 1, .queued, latest);
    try expectAccounting(&deps, 1, 1, 2);
    log.limit = log.count;
    try t.expectError(error.DependencyCapacity, cuts.publish(&deps, 0, 1, .running, stagePoint(0, 1, .running, 4)));
    try t.expectEqual(@as(usize, 2), log.count);
    try t.expectEqualDeep(latest, cuts.reads[0].?.at);
    try t.expect(cuts.reads[0].?.credit and cuts.reads[0].?.lower and !cuts.reads[0].?.upper);
    try t.expect(deps.partition.job_reads[1][0]);
    try expectAccounting(&deps, 1, 1, 2);
}

test "partition default metadata preserves prior Dependencies and JobRead layouts" {
    if (comptime v.partition_compiled) return error.SkipZigTest;
    const D = v.Dependencies;
    const LegacyDependencies = struct {
        capacity: @FieldType(D, "capacity"),
        work_limit: @FieldType(D, "work_limit"),
        work: @FieldType(D, "work"),
        sink: @FieldType(D, "sink"),
        relations: @FieldType(D, "relations"),
        pending: @FieldType(D, "pending"),
        read_mode: @FieldType(D, "read_mode"),
        ordered_watermarks: @FieldType(D, "ordered_watermarks"),
        retired: @FieldType(D, "retired"),
        live: @FieldType(D, "live"),
        pending_reads: @FieldType(D, "pending_reads"),
        pending_total: @FieldType(D, "pending_total"),
        high_water: @FieldType(D, "high_water"),
        emitted: @FieldType(D, "emitted"),
        matched: @FieldType(D, "matched"),
        failed: @FieldType(D, "failed"),
    };
    const Read = @typeInfo(@typeInfo(@FieldType(v.JobCuts, "reads")).array.child).optional.child;
    const LegacyJobRead = struct {
        seen_sites: @FieldType(Read, "seen_sites"),
        order: @FieldType(Read, "order"),
        index: @FieldType(Read, "index"),
        job: @FieldType(Read, "job"),
        state: @FieldType(Read, "state"),
        at: @FieldType(Read, "at"),
        lower: @FieldType(Read, "lower"),
        upper: @FieldType(Read, "upper"),
        owner_position: @FieldType(Read, "owner_position"),
    };
    try t.expectEqual(@as(usize, 0), @sizeOf(@FieldType(D, "partition")));
    try t.expectEqual(@as(usize, 0), @sizeOf(@FieldType(Read, "credit")));
    try t.expectEqual(@sizeOf(LegacyDependencies), @sizeOf(D));
    try t.expectEqual(@alignOf(LegacyDependencies), @alignOf(D));
    inline for (std.meta.fields(LegacyDependencies)) |field| try t.expectEqual(@offsetOf(LegacyDependencies, field.name), @offsetOf(D, field.name));
    try t.expectEqual(@sizeOf(LegacyJobRead), @sizeOf(Read));
    try t.expectEqual(@alignOf(LegacyJobRead), @alignOf(Read));
    inline for (std.meta.fields(LegacyJobRead)) |field| try t.expectEqual(@offsetOf(LegacyJobRead, field.name), @offsetOf(Read, field.name));
    try t.expectEqual(@sizeOf([v.max_pending]?LegacyJobRead), @sizeOf(@FieldType(v.JobCuts, "reads")));
}

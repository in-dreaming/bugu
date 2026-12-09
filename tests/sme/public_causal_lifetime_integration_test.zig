//! Narrow GroupPins closure tests; the ordinary public Validator additionally
//! binds the actual queue enqueue/consume dependency and operation chronology.
const std = @import("std");
const v = @import("music").CausalRecordingV1.Validation;
const t = std.testing;
const handle: v.Lifetimes.Handle = .{ .index = 2, .generation = 7 };
fn point(role: v.format.Role, operation: u64, site: v.Site, edge: v.Edge) v.Point {
    return .{ .role = role, .operation = operation, .site = site, .edge = edge, .index = 2, .generation = 7, .occurrence = 1 };
}
fn prepare(groups: *v.GroupPins, deps: *v.Dependencies) !void {
    try groups.lease(deps, .{ .kind = .initial_stream_retain, .handle = handle, .stream = .{ .index = 0, .generation = 4 }, .ordinal = 0, .returned = true });
    try groups.instance(deps, .{ .kind = .instance_prepare, .handle = handle, .instance = .{ .index = 10, .generation = 1 }, .reservation = 100, .ordinal = 0, .returned = true });
    try groups.prepare(deps, .{ .kind = .group_prepare, .handle = handle, .bank_generation = 1, .voice_count = 1, .returned = true });
}
fn pop() v.format.readiness.Reconciliation {
    return .{ .kind = .completion_pop, .instance = .{ .index = 10, .generation = 1 }, .reservation = 100, .start_order = 11, .desired_start_order = 11, .read_position = 0, .write_position = 1, .cursor_after = 1, .instance_state = (@as(u32, 1) << 31) | 1, .instance_current = true, .desired_active = true, .instance_matches = true, .release_attempted = true, .present = true, .returned = true };
}
fn beginZero(groups: *v.GroupPins, deps: *v.Dependencies) !void {
    try groups.beginRelease(deps, .{ .kind = .group_release, .handle = handle, .bank_generation = 1, .pin_mask = 0 }, 3, 17);
}
fn resource(kind: v.format.render.ResourceKind) v.format.render.ResourceEvent {
    return .{ .kind = kind, .group_index = 2, .group_generation = 7, .bank_generation = 1, .context = 1, .start_order = 11 };
}
fn renderTail(groups: *v.GroupPins, deps: *v.Dependencies, queue: u64) !void {
    var publication = resource(.group_pin_publish);
    publication.mask_after = 1;
    try groups.resource(deps, publication, point(.render, 1, .group_pin_publish, .after));
    var completion = resource(.completion_enqueue);
    completion.instance_index = 10;
    completion.instance_generation = 1;
    completion.reservation = 100;
    completion.queue_write = queue;
    completion.queue_after = queue + 1;
    try groups.resource(deps, completion, null);
    completion.kind = .group_pin_return;
    completion.mask_before = 1;
    try groups.resource(deps, completion, point(.render, 2, .group_pin_return, .after));
}
fn desiredAndRefs(groups: *v.GroupPins, deps: *v.Dependencies) !void {
    try groups.releaseRefs(deps, .{ .kind = .group_release, .handle = handle, .parent_attempt = 17, .references = 0 }, 3);
    try groups.desiredInactive(deps, .{ .kind = .group_desired, .handle = handle, .parent_attempt = 17, .instance = .{ .index = 10, .generation = 1 }, .reservation = 100, .ordinal = 0, .start_scheduled = true, .desired_active = false }, 3);
}
test "causal group returned zero is authorized by prior exact Control pop even with late Render" {
    const groups = try t.allocator.create(v.GroupPins);
    defer t.allocator.destroy(groups);
    var deps = try v.Dependencies.init(16, 100_000, null);
    try groups.initInto(16);
    try prepare(groups, &deps);
    try groups.consumeCompletion(&deps, pop());
    try beginZero(groups, &deps);
    try t.expect(try groups.acquireReturnedZero(&deps, handle, point(.control, 3, .group_pin_read, .before)));
    try desiredAndRefs(groups, &deps);
    try groups.lease(&deps, .{ .kind = .initial_stream_return, .handle = handle, .bank_generation = 1, .stream = .{ .index = 0, .generation = 4 }, .ordinal = 0, .returned = true });
    try groups.validateReturn(&deps, .{ .kind = .group_release, .handle = handle, .bank_generation = 1, .parent_attempt = 17, .returned = true }, 3);
    try groups.returnGroup(&deps, handle, 3);
    try t.expect(deps.pending_total != 0);
    try renderTail(groups, &deps, 0);
    try groups.finish();
    try deps.finish();
}
test "causal group later Control completion cannot authorize earlier zero" {
    const groups = try t.allocator.create(v.GroupPins);
    defer t.allocator.destroy(groups);
    var deps = try v.Dependencies.init(16, 100_000, null);
    try groups.initInto(16);
    try prepare(groups, &deps);
    try beginZero(groups, &deps);
    try t.expect(!try groups.acquireReturnedZero(&deps, handle, point(.control, 3, .group_pin_read, .before)));
    try groups.consumeCompletion(&deps, pop());
    try t.expect(!try groups.acquireReturnedZero(&deps, handle, point(.control, 3, .group_pin_read, .before)));
}
test "causal group pop provenance requires the exact later queue identity" {
    const groups = try t.allocator.create(v.GroupPins);
    defer t.allocator.destroy(groups);
    var deps = try v.Dependencies.init(16, 100_000, null);
    try groups.initInto(16);
    try prepare(groups, &deps);
    try groups.consumeCompletion(&deps, pop());
    try t.expectError(error.StaleIdentity, renderTail(groups, &deps, 1));
}
test "causal group actual stream lease return cannot be replaced by zero pins" {
    const groups = try t.allocator.create(v.GroupPins);
    defer t.allocator.destroy(groups);
    var deps = try v.Dependencies.init(16, 100_000, null);
    try groups.initInto(16);
    try prepare(groups, &deps);
    try groups.consumeCompletion(&deps, pop());
    try beginZero(groups, &deps);
    try t.expect(try groups.acquireReturnedZero(&deps, handle, point(.control, 3, .group_pin_read, .before)));
    try desiredAndRefs(groups, &deps);
    try renderTail(groups, &deps, 0);
    try t.expectError(error.MissingAcquisition, groups.returnGroup(&deps, handle, 3));
}
test "causal group unmatched completion provenance shares aggregate cap" {
    const groups = try t.allocator.create(v.GroupPins);
    defer t.allocator.destroy(groups);
    var deps = try v.Dependencies.init(2, 100_000, null);
    try groups.initInto(2);
    try prepare(groups, &deps);
    try t.expectEqual(@as(usize, 2), deps.pending_total);
    try t.expectError(error.DependencyCapacity, groups.consumeCompletion(&deps, pop()));
}

const ScanEdges = struct {
    values: [8]v.Dependency = undefined,
    count: usize = 0,
    fn emit(raw: *anyopaque, edge: v.Dependency) error{DependencyCapacity}!void {
        const self: *@This() = @ptrCast(@alignCast(raw));
        if (self.count == self.values.len) return error.DependencyCapacity;
        self.values[self.count] = edge;
        self.count += 1;
    }
};
fn scanValidator(validator: *v.Validator) !void {
    var header = @import("causal_recording_format_test.zig").header();
    header.bindings.readiness_manifest.capture_acquisitions = true;
    header.bindings.readiness_manifest.capture_reconciliation = true;
    header.bindings.render_manifest.capture_reconciliation = true;
    try validator.initInto(header, header.limits);
}
fn scanPoint(operation: u64, site: v.Site, edge: v.Edge) v.Point {
    return .{ .role = .render, .operation = operation, .site = site, .edge = edge, .index = 2, .generation = if (site == .scheduler_scan) 0 else 7, .occurrence = 1 };
}
test "Render acquired scan uses prior Render published identity and both actual interval edges" {
    const validator = try t.allocator.create(v.Validator);
    defer t.allocator.destroy(validator);
    const state = v.Lifetimes.scheduler.State;
    for ([_]bool{ false, true }) |facts_late| {
        try scanValidator(validator);
        var log: ScanEdges = .{};
        try validator.setDependencySink(.{ .context = &log, .emit = ScanEdges.emit });
        try validator.bindRenderPublishedScan(handle);
        const prefix = &validator.progress_tracks[0].?.prefix;
        const acquired = scanPoint(1, .scheduler_acquired, .after);
        const read = scanPoint(2, .scheduler_scan, .before);
        const terminal = scanPoint(3, .scheduler_terminal, .after);
        if (!facts_late) try prefix.publish(&validator.dependencies, @intFromEnum(state.acquired), acquired);
        try validator.acquireRenderScan(2, read);
        if (facts_late) try prefix.publish(&validator.dependencies, @intFromEnum(state.acquired), acquired);
        try t.expectEqual(@as(usize, 2), validator.dependencies.pending_total); // row plus upper wait
        try prefix.publish(&validator.dependencies, @intFromEnum(state.terminal), terminal);
        try t.expectEqual(@as(usize, 1), validator.dependencies.pending_total); // original row only
        try t.expectEqual(@as(usize, 2), log.count);
        try t.expectEqualDeep(v.Dependency{ .before = acquired, .after = read }, log.values[0]);
        var read_after = read;
        read_after.edge = .after;
        var terminal_before = terminal;
        terminal_before.edge = .before;
        try t.expectEqualDeep(v.Dependency{ .before = read_after, .after = terminal_before }, log.values[1]);
    }
}
test "Render scan cannot borrow absent future or duplicate generation identity" {
    const validator = try t.allocator.create(v.Validator);
    defer t.allocator.destroy(validator);
    try scanValidator(validator);
    try t.expectError(error.MissingPublication, validator.acquireRenderScan(2, scanPoint(2, .scheduler_scan, .before)));
    try validator.bindRenderPublishedScan(handle);
    try t.expectError(error.DuplicateAcquisition, validator.bindRenderPublishedScan(handle));
    try t.expectError(error.StaleReference, validator.bindRenderPublishedScan(.{ .index = 2, .generation = 6 }));
    try t.expectError(error.MissingAcquisition, validator.bindRenderPublishedScan(.{ .index = 2, .generation = 8 }));
    // The owner ledger supplies this actual retirement; selection alone cannot.
    validator.progress_tracks[0].?.retired = true;
    try validator.bindRenderPublishedScan(.{ .index = 2, .generation = 8 });
    try t.expect(!validator.progress_tracks[0].?.render_scan_selected);
    try t.expect(validator.progress_tracks[1].?.render_scan_selected);
    try t.expectEqual(@as(usize, 2), validator.dependencies.pending_total);
}
test "Render acquired interval rejects missing duplicate and future transitions" {
    const validator = try t.allocator.create(v.Validator);
    defer t.allocator.destroy(validator);
    const state = v.Lifetimes.scheduler.State;
    for (0..5) |bad| {
        try scanValidator(validator);
        try validator.bindRenderPublishedScan(handle);
        const prefix = &validator.progress_tracks[0].?.prefix;
        try validator.acquireRenderScan(2, scanPoint(2, .scheduler_scan, .before));
        switch (bad) {
            0 => try t.expectError(error.MissingPublication, prefix.publish(&validator.dependencies, @intFromEnum(state.terminal), scanPoint(3, .scheduler_terminal, .after))),
            1 => {
                try prefix.publish(&validator.dependencies, @intFromEnum(state.acquired), scanPoint(1, .scheduler_acquired, .after));
                try t.expectError(error.InvalidEvidence, prefix.close(&validator.dependencies, @intFromEnum(state.terminal)));
            },
            2 => try t.expectError(error.FutureReference, prefix.publish(&validator.dependencies, @intFromEnum(state.acquired), scanPoint(3, .scheduler_acquired, .after))),
            3 => {
                try prefix.publish(&validator.dependencies, @intFromEnum(state.acquired), scanPoint(1, .scheduler_acquired, .after));
                try t.expectError(error.FutureReference, prefix.publish(&validator.dependencies, @intFromEnum(state.terminal), scanPoint(1, .scheduler_terminal, .after)));
            },
            4 => {
                try prefix.publish(&validator.dependencies, @intFromEnum(state.acquired), scanPoint(1, .scheduler_acquired, .after));
                try t.expectError(error.DuplicatePublication, prefix.publish(&validator.dependencies, @intFromEnum(state.acquired), scanPoint(1, .scheduler_acquired, .after)));
            },
            else => unreachable,
        }
    }
}


test "causal group prior nonzero Control pin read proves returned zero with late Render" {
    const groups = try t.allocator.create(v.GroupPins);
    defer t.allocator.destroy(groups);
    var deps = try v.Dependencies.init(16, 100_000, null);
    try groups.initInto(16);
    try prepare(groups, &deps);
    try groups.acquireNonzero(&deps, 1, 1, point(.control, 2, .group_pin_read, .before));
    try beginZero(groups, &deps);
    try t.expect(try groups.acquireReturnedZero(&deps, handle, point(.control, 3, .group_pin_read, .before)));
    // Completion is later: needed for final ownership retirement, but it did
    // not supply this zero read's already frozen nonzero-origin proof.
    try groups.consumeCompletion(&deps, pop());
    try desiredAndRefs(groups, &deps);
    try groups.lease(&deps, .{ .kind = .initial_stream_return, .handle = handle, .bank_generation = 1, .stream = .{ .index = 0, .generation = 4 }, .ordinal = 0, .returned = true });
    try groups.validateReturn(&deps, .{ .kind = .group_release, .handle = handle, .bank_generation = 1, .parent_attempt = 17, .returned = true }, 3);
    try groups.returnGroup(&deps, handle, 3);
    try renderTail(groups, &deps, 0);
    try groups.finish();
    try deps.finish();
}
test "causal group later nonzero Control read cannot authorize earlier zero" {
    const groups = try t.allocator.create(v.GroupPins);
    defer t.allocator.destroy(groups);
    var deps = try v.Dependencies.init(16, 100_000, null);
    try groups.initInto(16);
    try prepare(groups, &deps);
    try beginZero(groups, &deps);
    try t.expect(!try groups.acquireReturnedZero(&deps, handle, point(.control, 3, .group_pin_read, .before)));
    try groups.acquireNonzero(&deps, 1, 1, point(.control, 4, .group_pin_read, .before));
    try t.expect(!try groups.acquireReturnedZero(&deps, handle, point(.control, 3, .group_pin_read, .before)));
}
test "causal group nonzero prefix cannot cross group identity" {
    const groups = try t.allocator.create(v.GroupPins);
    defer t.allocator.destroy(groups);
    var deps = try v.Dependencies.init(16, 100_000, null);
    try groups.initInto(16);
    try prepare(groups, &deps);
    const other: v.Lifetimes.Handle = .{ .index = 3, .generation = 7 };
    try groups.instance(&deps, .{ .kind = .instance_prepare, .handle = other, .instance = .{ .index = 11, .generation = 1 }, .reservation = 101, .ordinal = 0, .returned = true });
    try groups.prepare(&deps, .{ .kind = .group_prepare, .handle = other, .bank_generation = 1, .voice_count = 1, .returned = true });
    var other_read = point(.control, 2, .group_pin_read, .before);
    other_read.index = other.index;
    try groups.acquireNonzero(&deps, 1, 1, other_read);
    try beginZero(groups, &deps);
    try t.expect(!try groups.acquireReturnedZero(&deps, handle, point(.control, 3, .group_pin_read, .before)));
}
test "causal group nonzero acquire rejects a different generation" {
    const groups = try t.allocator.create(v.GroupPins);
    defer t.allocator.destroy(groups);
    var deps = try v.Dependencies.init(16, 100_000, null);
    try groups.initInto(16);
    try prepare(groups, &deps);
    var wrong = point(.control, 2, .group_pin_read, .before);
    wrong.generation += 1;
    try t.expectError(error.UnrepresentedCut, groups.acquireNonzero(&deps, 1, 1, wrong));
}
test "causal group merged Render publication and returns are not a Control prefix" {
    const groups = try t.allocator.create(v.GroupPins);
    defer t.allocator.destroy(groups);
    var deps = try v.Dependencies.init(16, 100_000, null);
    try groups.initInto(16);
    try prepare(groups, &deps);
    try renderTail(groups, &deps, 0);
    try beginZero(groups, &deps);
    try t.expect(!try groups.acquireReturnedZero(&deps, handle, point(.control, 3, .group_pin_read, .before)));
}

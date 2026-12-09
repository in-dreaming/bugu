//! Actual MusicVoiceGroup terminal publication with caller-owned cells. These
//! tests own the group, cell, collector producer and consumer on one thread;
//! they do not simulate a Runtime lease release or claim engine quiescence.
const std = @import("std");
const audio = @import("bugu_audio");
const groups = audio.mixer.music_group;
const rt = audio.runtime;
const channels = @import("sme-channels");
const order = @import("sme-capture-order");
const t = std.testing;
const samples = [_]f32{ 0.25, 0.5 };
const group_handle: groups.Handle = .{ .index = 7, .generation = 19 };
const render_handle: groups.Handle = .{ .index = 2, .generation = 31 };

fn prepare() !groups.Prepared {
    return groups.Prepared.prepare(.{
        .segment = 11,
        .generation = 5,
        .layout = channels.mono,
        .layers = &.{.{ .samples = &samples, .layout = channels.mono, .generation = 5 }},
    }, channels.mono, 48_000);
}

fn bind(lane: *order.RoleCollector, handle: groups.Handle) order.Binding {
    return .{ .collector = lane, .index = handle.index, .generation = handle.generation };
}

fn natural(cell: *groups.TerminalCell, output: *[3]f32) !groups.Terminal {
    const prepared = try prepare();
    var group = groups.MusicVoiceGroup.start(render_handle, &prepared, 41);
    group.terminal.cell = cell;
    for (0..output.len) |i| {
        output[i] = 0;
        group.addFrame(output[i .. i + 1], 1);
    }
    try t.expectEqual(groups.State.finished, group.state);
    try t.expectEqual(@as(u64, 2), group.rendered_frames);
    try t.expectEqual(@as(u64, 2), group.cursor);
    try t.expect(group.terminal.published);
    return cell.read() orelse error.MissingTerminal;
}

fn expectPublication(lane: *order.RoleCollector, handle: groups.Handle) !void {
    const first = lane.pop() orelse return error.MissingBegin;
    try t.expectEqual(order.Kind.begin, first.kind);
    try t.expectEqual(order.Role.render, first.role);
    try t.expectEqual(@as(u64, 1), first.operation);
    try t.expectEqual(@as(u64, 1), first.point_ordinal);
    for ([_]order.Edge{ .before, .after }, 0..) |edge, i| {
        const point = lane.pop() orelse return error.MissingPoint;
        try t.expectEqual(order.Kind.point, point.kind);
        try t.expectEqual(order.Role.render, point.role);
        try t.expectEqual(@as(u64, 1), point.operation);
        try t.expectEqual(first.sequence + i + 1, point.sequence);
        try t.expectEqual(@as(u64, @intCast(i + 2)), point.point_ordinal);
        try t.expectEqual(order.Site.group_terminal_publish, point.site.?);
        try t.expectEqual(edge, point.edge);
        try t.expectEqual(@as(u64, handle.index), point.index);
        try t.expectEqual(handle.generation, point.generation);
        // Both edges carry the intended/actually stored true value. The old
        // offline hook's before=false is not a prerequisite acquire result.
        try t.expectEqual(@as(?u64, 1), point.value);
    }
    const end = lane.pop() orelse return error.MissingEnd;
    try t.expectEqual(order.Kind.end, end.kind);
    try t.expectEqual(order.Role.render, end.role);
    try t.expectEqual(@as(u64, 4), end.point_count);
    try t.expectEqual(end.point_count, end.point_ordinal);
    try t.expectEqual(first.sequence + 3, end.sequence);
    try t.expectEqual(@as(u32, 0), end.result_code);
    try t.expect(lane.pop() == null);
    try t.expect(!lane.incomplete());
}

test "group terminal prerequisite records actual retained identity and true release value" {
    if (!order.supported_target) return error.SkipZigTest;
    var storage: order.Storage(8) = .{};
    try storage.initInPlace(.render);
    var cell: groups.TerminalCell = .{ .group = group_handle, .prerequisite_order = bind(&storage.collector, group_handle) };
    var output: [3]f32 = undefined;
    storage.collector.begin(1);
    const terminal = try natural(&cell, &output);
    storage.collector.end(0);
    try t.expectEqualDeep([_]f32{ 0.25, 0.5, 0 }, output);
    try t.expectEqualDeep(groups.Terminal{
        .group = group_handle,
        .bank_generation = 5,
        .reason = .natural,
        .boundary_frame = 43,
        .last_sample_frame = 42,
    }, terminal);
    try t.expect(!terminal.group.eql(render_handle));
    try expectPublication(&storage.collector, group_handle);
}

const Reuse = struct {
    cell: *groups.TerminalCell,
    replacement: *order.RoleCollector,
    fresh: groups.Handle = .{ .index = group_handle.index, .generation = group_handle.generation + 1 },
    events: [3]enum { before, sink, after } = undefined,
    event_count: usize = 0,
    before: ?groups.TerminalReplayPoint = null,
    after: ?groups.TerminalReplayPoint = null,
    terminal: ?groups.Terminal = null,
    sink_saw_published: bool = false,
    after_saw_reused_empty_cell: bool = false,

    fn emit(context: *anyopaque, result: groups.Terminal) void {
        const self: *Reuse = @ptrCast(@alignCast(context));
        self.events[self.event_count] = .sink;
        self.event_count += 1;
        self.terminal = result;
        self.sink_saw_published = self.cell.published.load(.acquire);
        // This is a direct owned-cell fixture, with no Runtime resource leases
        // or concurrent producers. The old group is already finished. Reuse at
        // this exact after-release callback forces every subsequent observer
        // to rely on its saved identity, callback and publication value.
        self.cell.* = .{ .group = self.fresh, .prerequisite_order = bind(self.replacement, self.fresh) };
    }
    fn checkpoint(context: *anyopaque, point: groups.TerminalReplayPoint) void {
        const self: *Reuse = @ptrCast(@alignCast(context));
        switch (point.edge) {
            .before => {
                self.events[self.event_count] = .before;
                self.before = point;
            },
            .after => {
                self.events[self.event_count] = .after;
                self.after = point;
                self.after_saw_reused_empty_cell = self.cell.group.eql(self.fresh) and !self.cell.published.load(.acquire);
            },
        }
        self.event_count += 1;
    }
};

test "group terminal after release keeps saved binding identity and callbacks across owned cell reuse" {
    if (!order.supported_target) return error.SkipZigTest;
    var old: order.Storage(8) = .{};
    var fresh: order.Storage(8) = .{};
    try old.initInPlace(.render);
    try fresh.initInPlace(.render);
    var cell: groups.TerminalCell = .{ .group = group_handle, .prerequisite_order = bind(&old.collector, group_handle) };
    var reuse: Reuse = .{ .cell = &cell, .replacement = &fresh.collector };
    cell.causal_publication_sink = .{ .context = &reuse, .emit = Reuse.emit };
    cell.offline_causal_replay = .{ .context = &reuse, .checkpoint = Reuse.checkpoint };
    const prepared = try prepare();
    var group = groups.MusicVoiceGroup.start(render_handle, &prepared, 41);
    group.terminal.cell = &cell;
    old.collector.begin(1);
    group.stopAt(0, 41, .stopped);
    old.collector.end(0);
    try t.expectEqual(groups.State.finished, group.state);
    try t.expectEqual(@as(usize, 3), reuse.event_count);
    try t.expectEqual(.before, reuse.events[0]);
    try t.expectEqual(.sink, reuse.events[1]);
    try t.expectEqual(.after, reuse.events[2]);
    try t.expect(reuse.sink_saw_published);
    try t.expect(reuse.after_saw_reused_empty_cell);
    try t.expectEqualDeep(group_handle, reuse.before.?.group);
    try t.expect(!reuse.before.?.published);
    try t.expectEqualDeep(group_handle, reuse.after.?.group);
    try t.expect(reuse.after.?.published);
    try t.expectEqualDeep(groups.Terminal{
        .group = group_handle,
        .bank_generation = 5,
        .reason = .stopped,
        .boundary_frame = 41,
        .last_sample_frame = null,
    }, reuse.terminal.?);
    try t.expect(cell.read() == null);
    try t.expectEqualDeep(reuse.fresh, cell.group);
    try expectPublication(&old.collector, group_handle);
    try t.expect(fresh.collector.pop() == null);
    try t.expect(!fresh.collector.incomplete());
}

test "group terminal default observer remains absent and overflow preserves actual PCM and terminal" {
    if (!order.supported_target) return error.SkipZigTest;
    var baseline: groups.TerminalCell = .{ .group = group_handle };
    try t.expect(baseline.prerequisite_order == null);
    var expected_output: [3]f32 = undefined;
    const expected = try natural(&baseline, &expected_output);
    var storage: order.Storage(2) = .{};
    try storage.initInPlace(.render);
    var observed: groups.TerminalCell = .{ .group = group_handle, .prerequisite_order = bind(&storage.collector, group_handle) };
    var output: [3]f32 = undefined;
    storage.collector.begin(1);
    const terminal = try natural(&observed, &output);
    storage.collector.end(0);
    try t.expectEqualDeep(expected_output, output);
    try t.expectEqualDeep(expected, terminal);
    try t.expectEqual(order.Failure.queue_full, storage.collector.failureValue());
    try t.expectEqual(order.Kind.begin, storage.collector.pop().?.kind);
    const before = storage.collector.pop().?;
    try t.expectEqual(order.Site.group_terminal_publish, before.site.?);
    try t.expectEqual(order.Edge.before, before.edge);
    try t.expectEqual(@as(?u64, 1), before.value);
    try t.expect(storage.collector.pop() == null);
    // Draining cannot repair lost evidence, and does not retract publication.
    try t.expect(storage.collector.incomplete());
    try t.expectEqualDeep(terminal, observed.read().?);
}

test "group terminal prerequisite rejects a Control lane without changing terminal outcome" {
    if (!order.supported_target) return error.SkipZigTest;
    var storage: order.Storage(8) = .{};
    try storage.initInPlace(.control);
    var cell: groups.TerminalCell = .{ .group = group_handle, .prerequisite_order = bind(&storage.collector, group_handle) };
    var output: [3]f32 = undefined;
    storage.collector.begin(1);
    const terminal = try natural(&cell, &output);
    storage.collector.end(0);
    try t.expectEqualDeep([_]f32{ 0.25, 0.5, 0 }, output);
    try t.expectEqualDeep(group_handle, terminal.group);
    try t.expectEqual(groups.TerminalReason.natural, terminal.reason);
    try t.expectEqual(@as(u64, 43), terminal.boundary_frame);
    try t.expectEqual(order.Failure.role_mismatch, storage.collector.failureValue());
    try t.expectEqual(order.Kind.begin, storage.collector.pop().?.kind);
    try t.expect(storage.collector.pop() == null);
}

test "group terminal mismatched observer identity fails closed without changing publication" {
    if (!order.supported_target) return error.SkipZigTest;
    const mismatches = [_]groups.Handle{
        .{ .index = group_handle.index + 1, .generation = group_handle.generation },
        .{ .index = group_handle.index, .generation = group_handle.generation + 1 },
    };
    for (mismatches) |mismatch| {
        var storage: order.Storage(8) = .{};
        try storage.initInPlace(.render);
        var cell: groups.TerminalCell = .{ .group = group_handle, .prerequisite_order = bind(&storage.collector, mismatch) };
        var output: [3]f32 = undefined;
        storage.collector.begin(1);
        const terminal = try natural(&cell, &output);
        storage.collector.end(0);
        try t.expectEqualDeep([_]f32{ 0.25, 0.5, 0 }, output);
        try t.expectEqualDeep(group_handle, terminal.group);
        try t.expectEqual(groups.TerminalReason.natural, terminal.reason);
        try t.expectEqual(@as(u64, 43), terminal.boundary_frame);
        try t.expectEqual(order.Failure.binding_identity_mismatch, storage.collector.failureValue());
        try t.expectEqual(order.Kind.begin, storage.collector.pop().?.kind);
        try t.expect(storage.collector.pop() == null);
        try t.expect(storage.collector.incomplete());
    }
}

test "Runtime prepared slot reset reinstalls terminal binding from explicit Render owner" {
    if (!order.supported_target) return error.SkipZigTest;
    const control = try rt.ControlRuntime.create(t.allocator);
    defer t.allocator.destroy(control);
    var owner = try rt.SampleOwner.init(&samples);
    var lane: order.Storage(8) = .{};
    try lane.initInPlace(.render);
    try t.expect(control.prerequisite_order == null);
    try t.expect(control.prerequisite_terminal_order == null);
    // The fixture owns Control, the collector and every cell with no renderer
    // or consumer running. This borrows a Render lane without changing the
    // distinct Control-only prerequisite_order field or impersonating Render.
    control.prerequisite_terminal_order = &lane.collector;
    const desc: rt.MusicGroupDesc = .{ .segment = 11, .generation = 5, .layout = channels.mono, .layers = &.{.{ .owner = &owner, .layout = channels.mono, .generation = 5 }} };
    const first = try control.prepareMusicGroup(desc, channels.mono, 48_000);
    const initial = control.prepared_groups[first.index].terminal.prerequisite_order.?;
    try t.expect(initial.collector == &lane.collector);
    try t.expectEqual(@as(u64, first.index), initial.index);
    try t.expectEqual(first.generation, initial.generation);
    try control.releaseMusicGroup(first);
    try t.expect(control.prepared_groups[first.index].terminal.prerequisite_order == null);
    const next = try control.prepareMusicGroup(desc, channels.mono, 48_000);
    try t.expectEqual(first.index, next.index);
    try t.expect(first.generation != next.generation);
    const rebound = control.prepared_groups[next.index].terminal.prerequisite_order.?;
    try t.expect(rebound.collector == &lane.collector);
    try t.expectEqual(@as(u64, next.index), rebound.index);
    try t.expectEqual(next.generation, rebound.generation);
    try t.expectEqualDeep(next, control.prepared_groups[next.index].terminal.group);
    try t.expect((try control.musicGroupTerminal(next)) == null);
    try t.expect(control.prerequisite_order == null);
    try t.expect(lane.collector.pop() == null);
    try t.expect(!lane.collector.incomplete());
    try control.releaseMusicGroup(next);
    control.prerequisite_terminal_order = null;
    for (&control.prepared_groups) |*slot| try t.expect(slot.terminal.prerequisite_order == null);
    try control.destroy();
    owner.retire();
    try t.expect(owner.canDestroy());
}

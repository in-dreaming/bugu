const std = @import("std");
const audio = @import("bugu_audio");
const rt = audio.runtime;
const br = @import("sme-bus-runtime");
const life = @import("sme-duck-lifetime");
const ch = @import("sme-channels");
const t = std.testing;
const a = t.allocator;
fn identity(graph_handle: br.Handle, id: u32) life.Identity {
    return .{ .request_id = id, .accepted = .{ .accepted_control_frame = 0, .control_tick = 1, .input_order = 0 }, .context = 1, .bank_context = 1, .bank_index = 0, .bank_handle_generation = 1, .asset_generation = 1, .transport_epoch = 1, .device_epoch = 1, .external_id = id, .graph = .{ .context = graph_handle.context, .index = graph_handle.index, .generation = graph_handle.generation }, .bus = 1, .dsp_id = id };
}
fn command(plan: u64, frame: u64, payload: rt.ScheduledPayload) rt.ScheduledCommand {
    return .{ .identity = .{ .command_id = plan, .token = .{ .context = @enumFromInt(1), .transport_epoch = @enumFromInt(1), .plan_id = @enumFromInt(plan), .plan_epoch = @enumFromInt(1), .phase_id = @enumFromInt(1), .asset_generation = @enumFromInt(1) }, .phase_order = 0, .execute_frame = frame, .group_id = plan }, .payload = payload };
}
fn graph(control: *rt.ControlRuntime) !br.Handle {
    return control.prepareBusGraph(a, .{ .buses = &.{.{ .id = 1, .layout = ch.mono }}, .output_bus = 1 }, .{}, .{ .music_bus = 1 });
}
fn prepare(control: *rt.ControlRuntime, plan: u64, frame: u64, payload: rt.ScheduledPayload) !rt.scheduler.Handle {
    return control.prepareSchedule(frame, frame + 1, &.{command(plan, frame, payload)});
}
fn submit(control: *rt.ControlRuntime, plan: u64, frame: u64, payload: rt.ScheduledPayload) !rt.scheduler.Handle {
    const block = try prepare(control, plan, frame, payload);
    try control.submitSchedule(block);
    _ = try control.controlTick(rt.max_control_drain);
    return block;
}
fn render(renderer: *rt.RuntimeRenderer, frames: usize) void {
    var samples: [1]f32 = undefined;
    for (0..frames) |_| renderer.render(&samples, 1, 1);
}
fn retire(control: *rt.ControlRuntime, renderer: *rt.RuntimeRenderer, handle: br.Handle) !void {
    const at = try control.earliestPlanFrame();
    const block = try submit(control, 10000, at, .{ .graph_retire = .{ .graph = handle } });
    render(renderer, @intCast(at + 1 - renderer.renderFrame()));
    try control.releaseSchedule(block);
    try control.releaseBusGraph(handle);
    try control.destroy();
}
fn makeRenderer(control: *rt.ControlRuntime) !*rt.RuntimeRenderer {
    const renderer = try a.create(rt.RuntimeRenderer);
    errdefer a.destroy(renderer);
    renderer.* = try rt.RuntimeRenderer.initWithLayout(control, 48000, ch.mono);
    return renderer;
}
test "TASK015 real Render expiry survives trace overflow and pins graph plus begin fence" {
    const control = try rt.ControlRuntime.create(a);
    defer a.destroy(control);
    const g = try graph(control);
    const renderer = try makeRenderer(control);
    defer a.destroy(renderer);
    const trace = try a.create(rt.MusicGroupTrace);
    defer a.destroy(trace);
    trace.* = .{};
    renderer.music_trace = trace;
    const install = try submit(control, 1, 0, .{ .graph_install = .{ .graph = g } });
    render(renderer, 1);
    try control.releaseSchedule(install);
    const event = trace.pop().?;
    for (0..8192) |_| _ = trace.push(event);
    try t.expect(trace.lost.load(.acquire) != 0);
    const lease = try control.prepareTrackedDuck(g, identity(g, 1), .{ .id = 1, .reduction_db = 6, .attack_frames = 0, .hold_frames = 1, .release_frames = 2 });
    const at = try control.earliestPlanFrame();
    const begin = try submit(control, 2, at, .{ .graph_targets = .{ .batch = lease.begin_batch } });
    render(renderer, @intCast(at + 1 - renderer.renderFrame()));
    try t.expectError(error.DuckDrainPending, control.releaseSchedule(begin));
    try t.expectEqual(@as(usize, 1), control.bus_manager.?.ducks.stopCredits());
    render(renderer, 2);
    const terminal = (try control.consumeDuckTerminal(lease.handle)).?;
    try t.expectEqual(life.Reason.expired, terminal.reason);
    try t.expectEqual(at + 2, terminal.frame);
    try t.expectEqual(at + 3, terminal.release_frontier);
    try t.expectError(error.DuckDrainPending, control.releaseTrackedDuck(lease.handle));
    try control.releaseSchedule(begin);
    try t.expectError(error.GraphBusy, control.releaseBusGraph(g));
    try control.releaseTrackedDuck(lease.handle);
    renderer.music_trace = null;
    try retire(control, renderer, g);
}
test "TASK015 early end uses one reserved block and actual zero-release removal" {
    const control = try rt.ControlRuntime.create(a);
    defer a.destroy(control);
    const g = try graph(control);
    const renderer = try makeRenderer(control);
    defer a.destroy(renderer);
    const install = try submit(control, 1, 0, .{ .graph_install = .{ .graph = g } });
    const lease = try control.prepareTrackedDuck(g, identity(g, 1), .{ .id = 1, .reduction_db = 6, .attack_frames = 0, .hold_frames = 480000, .release_frames = 0 });
    const begin = try submit(control, 2, 0, .{ .graph_targets = .{ .batch = lease.begin_batch } });
    render(renderer, 1);
    try control.releaseSchedule(install);
    const at = try control.earliestPlanFrame();
    const end = try prepare(control, 3, at, .{ .graph_targets = .{ .batch = lease.end_batch } });
    try t.expectEqual(@as(usize, 0), control.bus_manager.?.ducks.stopCredits());
    try t.expectError(error.DuckBusy, prepare(control, 4, at, .{ .graph_targets = .{ .batch = lease.end_batch } }));
    try control.submitSchedule(end);
    _ = try control.controlTick(rt.max_control_drain);
    render(renderer, @intCast(at + 1 - renderer.renderFrame()));
    const terminal = (try control.consumeDuckTerminal(lease.handle)).?;
    try t.expectEqual(life.Reason.ended, terminal.reason);
    try t.expectEqual(at, terminal.release_frontier);
    try control.releaseSchedule(end);
    try control.releaseSchedule(begin);
    try control.releaseTrackedDuck(lease.handle);
    try retire(control, renderer, g);
}
test "TASK015 expired late end rejects and cannot address a later incarnation" {
    const control = try rt.ControlRuntime.create(a);
    defer a.destroy(control);
    const g = try graph(control);
    const renderer = try makeRenderer(control);
    defer a.destroy(renderer);
    const install = try submit(control, 1, 0, .{ .graph_install = .{ .graph = g } });
    const old = try control.prepareTrackedDuck(g, identity(g, 1), .{ .id = 1, .reduction_db = 6, .attack_frames = 0, .hold_frames = 0, .release_frames = 0 });
    const begin = try submit(control, 2, 0, .{ .graph_targets = .{ .batch = old.begin_batch } });
    render(renderer, 1);
    try control.releaseSchedule(install);
    const at = try control.earliestPlanFrame();
    const end = try submit(control, 3, at, .{ .graph_targets = .{ .batch = old.end_batch } });
    render(renderer, @intCast(at + 1 - renderer.renderFrame()));
    try t.expect((try control.scheduleResult(end)).?.receipts[0].result != .success);
    try t.expectEqual(life.Reason.expired, (try control.consumeDuckTerminal(old.handle)).?.reason);
    try control.releaseSchedule(end);
    try control.releaseSchedule(begin);
    try control.releaseTrackedDuck(old.handle);
    const fresh = try control.prepareTrackedDuck(g, identity(g, 1), .{ .id = 1, .reduction_db = 6 });
    try t.expect(fresh.handle.generation != old.handle.generation);
    try t.expectError(error.StaleBatch, prepare(control, 4, 2, .{ .graph_targets = .{ .batch = old.end_batch } }));
    try t.expectError(error.DuckBusy, control.prepareBusTargetBatch(g, &.{.{ .end_duck = .{ .bus = 1, .id = 1 } }}));
    try control.releaseTrackedDuck(fresh.handle);
    try retire(control, renderer, g);
}
test "TASK015 unpublished rollback and cancelled acquired begin have one never-started disposition" {
    for ([_]enum { prepared_cancel, acquired_cancel, phase_reject }{ .prepared_cancel, .acquired_cancel, .phase_reject }) |stage| {
        const control = try rt.ControlRuntime.create(a);
        defer a.destroy(control);
        const g = try graph(control);
        const renderer = try makeRenderer(control);
        defer a.destroy(renderer);
        const rollback = try control.prepareTrackedDuck(g, identity(g, 1), .{ .id = 1, .reduction_db = 6 });
        try control.releaseTrackedDuck(rollback.handle);
        try t.expectEqual(@as(usize, 0), control.bus_manager.?.ducks.stopCredits());
        const lease = try control.prepareTrackedDuck(g, identity(g, 1), .{ .id = 1, .reduction_db = 6 });
        const block = try prepare(control, 2, 10, .{ .graph_targets = .{ .batch = lease.begin_batch } });
        if (stage != .prepared_cancel) {
            try control.submitSchedule(block);
            _ = try control.controlTick(rt.max_control_drain);
            render(renderer, 1);
        }
        if (stage == .phase_reject) {
            render(renderer, @intCast(11 - renderer.renderFrame()));
            try t.expect((try control.scheduleResult(block)).?.receipts[0].result != .success);
        } else {
            const cancel = try control.cancelSchedule(.{ .target = block, .requested_frame = renderer.renderFrame() });
            if (cancel) |intent| {
                _ = try control.controlTick(rt.max_control_drain);
                render(renderer, 1);
                _ = (try control.cancellationResult(intent)).?;
            }
        }
        _ = try control.controlTick(rt.max_control_drain);
        const terminal = (try control.consumeDuckTerminal(lease.handle)).?;
        try t.expectEqual(life.Reason.begin_rejected, terminal.reason);
        try t.expectEqual(@as(usize, 0), (try control.bus_manager.?.get(g)).graph.buses[0].automation.count());
        try control.releaseSchedule(block);
        try control.releaseTrackedDuck(lease.handle);
        try t.expectError(error.StaleDuck, control.releaseTrackedDuck(lease.handle));
        try control.releaseBusGraph(g);
        try control.destroy();
    }
}
test "TASK015 normal ingress saturation cannot consume the tracked cleanup lane" {
    const control = try rt.ControlRuntime.create(a);
    defer a.destroy(control);
    const g = try graph(control);
    const renderer = try makeRenderer(control);
    defer a.destroy(renderer);
    const install = try submit(control, 1, 0, .{ .graph_install = .{ .graph = g } });
    const lease = try control.prepareTrackedDuck(g, identity(g, 1), .{ .id = 1, .reduction_db = 6, .attack_frames = 0, .hold_frames = 480000, .release_frames = 0 });
    const begin = try submit(control, 2, 0, .{ .graph_targets = .{ .batch = lease.begin_batch } });
    render(renderer, 1);
    try control.releaseSchedule(install);
    for (0..rt.normal_command_capacity) |_| try control.submitBus(.{ .bus = .master, .gain = 1, .ramp_frames = 0 });
    try t.expectError(error.CommandQueueFull, control.submitBus(.{ .bus = .master, .gain = 1, .ramp_frames = 0 }));
    const end = try prepare(control, 3, 10000, .{ .graph_targets = .{ .batch = lease.end_batch } });
    try control.submitSchedule(end);
    try t.expectEqual(@as(usize, 1), control.layer_stop_ingress.occupied.load(.acquire));
    for (0..10000) |_| {
        _ = try control.controlTick(rt.max_control_drain);
        render(renderer, 1);
    }
    try t.expectEqual(life.Reason.ended, (try control.consumeDuckTerminal(lease.handle)).?.reason);
    try control.releaseSchedule(end);
    try control.releaseSchedule(begin);
    try control.releaseTrackedDuck(lease.handle);
    try retire(control, renderer, g);
}
test "TASK015 real common admission counts injected 24 gain plus 16 graph reservations only once" {
    // White-box credit fixture, not a claim that synthetic descriptors execute.
    // The exercised admission is the actual ControlRuntime path and real blocks.
    const control = try rt.ControlRuntime.create(a);
    defer a.destroy(control);
    const g = try graph(control);
    const gains = try a.create(rt.layer_runtime.Manager);
    defer a.destroy(gains);
    gains.* = .{ .allocator = a };
    const graphs = try a.create(rt.graph_clock_runtime.Manager);
    defer a.destroy(graphs);
    graphs.* = .{ .allocator = a };
    for (&gains.slots) |*slot| {
        slot.stop_credit = true;
        slot.state.store(.prepared, .release);
    }
    for (&graphs.slots) |*slot| {
        slot.stop_credit = true;
        slot.state.store(.prepared, .release);
    }
    control.layer_manager = gains;
    control.graph_clock_manager = graphs;
    var leases: [23]br.Manager.DuckLease = undefined;
    for (&leases, 0..) |*lease, i| lease.* = try control.prepareTrackedDuck(g, identity(g, @intCast(i + 1)), .{ .id = @intCast(i + 1), .reduction_db = 6 });
    const begin = try prepare(control, 1, 10, .{ .graph_targets = .{ .batch = leases[0].begin_batch } });
    const before = try control.busResourceUsage();
    try t.expectError(error.LayerProgramBudgetExceeded, control.prepareTrackedDuck(g, identity(g, 24), .{ .id = 24, .reduction_db = 6 }));
    try t.expectEqualDeep(before, try control.busResourceUsage());
    const end = try prepare(control, 2, 11, .{ .graph_targets = .{ .batch = leases[0].end_batch } });
    try t.expectEqual(@as(usize, 22), control.bus_manager.?.ducks.stopCredits());
    try t.expectError(error.LayerProgramBudgetExceeded, prepare(control, 3, 12, .{ .graph_install = .{ .graph = g } }));
    _ = try control.cancelSchedule(.{ .target = end, .requested_frame = 0 });
    try control.releaseSchedule(end);
    try t.expectEqual(@as(usize, 23), control.bus_manager.?.ducks.stopCredits());
    _ = try control.cancelSchedule(.{ .target = begin, .requested_frame = 0 });
    try control.releaseSchedule(begin);
    _ = (try control.consumeDuckTerminal(leases[0].handle)).?;
    for (leases) |lease| try control.releaseTrackedDuck(lease.handle);
    control.layer_manager = null;
    control.graph_clock_manager = null;
    try control.releaseBusGraph(g);
    try control.destroy();
}
test "TASK015 source-owned bus rejects tracked duck without retained allocation or graph seal" {
    const manager = try br.Manager.create(a);
    defer manager.deinit() catch unreachable;
    const g = try manager.prepareGraph(.{
        .buses = &.{ .{ .id = 1, .layout = ch.mono }, .{ .id = 2, .layout = ch.mono } },
        .audio_edges = &.{.{ .id = 1, .source = 1, .destination = 2 }},
        .output_bus = 2,
    }, .{}, .{ .music_bus = 2 });
    _ = try manager.prepareLayerLane(g, .{ .group_index = 0, .group_generation = 1, .layer = 0 }, ch.mono, 1, &.{.{ .channel_gain = .{ .bus = 1, .channel = 0 } }});
    const before = manager.usage();
    const sealed = (try manager.get(g)).routes_sealed;
    try t.expectError(error.LayerLaneConflict, manager.prepareTrackedDuck(g, identity(g, 1), .{ .id = 1, .reduction_db = 6 }));
    try t.expectEqualDeep(before, manager.usage());
    try t.expectEqual(sealed, (try manager.get(g)).routes_sealed);
    try t.expect(manager.ducks.empty());
}
test "TASK015 graph retirement publishes real per-request terminal before graph reclamation" {
    const control = try rt.ControlRuntime.create(a);
    defer a.destroy(control);
    const g = try graph(control);
    const renderer = try makeRenderer(control);
    defer a.destroy(renderer);
    const install = try submit(control, 1, 0, .{ .graph_install = .{ .graph = g } });
    const lease = try control.prepareTrackedDuck(g, identity(g, 1), .{ .id = 1, .reduction_db = 6 });
    const begin = try submit(control, 2, 0, .{ .graph_targets = .{ .batch = lease.begin_batch } });
    render(renderer, 1);
    try control.releaseSchedule(install);
    const at = try control.earliestPlanFrame();
    const detached = try submit(control, 3, at, .{ .graph_retire = .{ .graph = g } });
    render(renderer, @intCast(at + 1 - renderer.renderFrame()));
    try control.releaseSchedule(detached);
    const terminal = (try control.consumeDuckTerminal(lease.handle)).?;
    try t.expectEqual(life.Reason.graph_retired, terminal.reason);
    try t.expectEqual(at, terminal.release_frontier);
    try control.releaseSchedule(begin);
    try t.expectError(error.GraphBusy, control.releaseBusGraph(g));
    try control.releaseTrackedDuck(lease.handle);
    try control.releaseBusGraph(g);
    try control.destroy();
}
test "TASK015 rejected begin publication restores local cancellation without a DSP terminal" {
    const control = try rt.ControlRuntime.create(a);
    defer a.destroy(control);
    const g = try graph(control);
    const renderer = try makeRenderer(control);
    defer a.destroy(renderer);
    const lease = try control.prepareTrackedDuck(g, identity(g, 1), .{ .id = 1, .reduction_db = 6 });
    const begin = try prepare(control, 1, 10000, .{ .graph_targets = .{ .batch = lease.begin_batch } });
    for (0..rt.normal_command_capacity) |_| try control.submitBus(.{ .bus = .master, .gain = 1, .ramp_frames = 0 });
    try t.expectError(error.CommandQueueFull, control.submitSchedule(begin));
    try t.expectEqual(rt.scheduler.State.prepared, control.scheduled.slots[begin.index].state.load(.acquire));
    try t.expect((try control.consumeDuckTerminal(lease.handle)) == null);
    try t.expectEqual(@as(?rt.scheduler.Handle, null), try control.cancelSchedule(.{ .target = begin, .requested_frame = 0 }));
    try control.releaseSchedule(begin);
    try t.expectEqual(life.Reason.begin_rejected, (try control.consumeDuckTerminal(lease.handle)).?.reason);
    try control.releaseTrackedDuck(lease.handle);
    for (0..16) |_| {
        _ = try control.controlTick(rt.max_control_drain);
        render(renderer, 1);
    }
    try t.expectEqual(@as(usize, 0), control.normal.occupied.load(.acquire));
    try control.releaseBusGraph(g);
    try control.destroy();
}
fn allocationLifecycle(allocator: std.mem.Allocator) !void {
    const manager = try br.Manager.create(allocator);
    defer manager.deinit() catch unreachable;
    const g = try manager.prepareGraph(.{ .buses = &.{.{ .id = 1, .layout = ch.mono }}, .output_bus = 1 }, .{}, .{ .music_bus = 1 });
    const lease = manager.prepareTrackedDuck(g, identity(g, 1), .{ .id = 1, .reduction_db = 6 }) catch |err| {
        try t.expect(manager.ducks.empty());
        try t.expectEqual(@as(u16, 0), (try manager.get(g)).references);
        try t.expect(!(try manager.get(g)).routes_sealed);
        try t.expectEqual(@as(usize, 0), manager.usage().batches);
        return err;
    };
    try manager.releaseTrackedDuck(lease.handle, 0);
}
test "TASK015 every Control allocation failure rolls back both batches graph pin and slot" {
    try t.checkAllAllocationFailures(a, allocationLifecycle, .{});
}

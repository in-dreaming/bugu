const std = @import("std");
const audio = @import("bugu_audio");
const rt = audio.runtime;
const br = @import("sme-bus-runtime");
const ch = @import("sme-channels");
const scheduler = @import("sme-scheduler");
const a = std.testing.allocator;
fn command(phase: u32, frame: u64, payload: rt.ScheduledPayload) rt.ScheduledCommand {
    return .{ .identity = .{ .command_id = phase + 1, .token = .{ .context = @enumFromInt(1), .transport_epoch = @enumFromInt(1), .plan_id = @enumFromInt(1), .plan_epoch = @enumFromInt(1), .phase_id = @enumFromInt(@as(u64, phase) + 1), .asset_generation = @enumFromInt(1) }, .phase_order = phase, .execute_frame = frame, .group_id = phase + 1 }, .payload = payload };
}
fn submit(control: *rt.ControlRuntime, commands: []const rt.ScheduledCommand, end: u64) !scheduler.Handle {
    const handle = try control.prepareSchedule(0, end, commands);
    try control.submitSchedule(handle);
    _ = try control.controlTick(rt.max_control_drain);
    return handle;
}
fn prepareGraph(control: *rt.ControlRuntime, layout: ch.ChannelLayout, profile: br.bg.Profile) !br.Handle {
    return control.prepareBusGraph(a, .{ .buses = &.{ .{ .id = 1, .layout = layout, .meter_window_frames = 4 }, .{ .id = 2, .layout = layout, .meter_window_frames = 4 } }, .audio_edges = &.{.{ .id = 10, .source = 1, .destination = 2 }}, .output_bus = 2 }, profile, .{ .music_bus = 1 });
}
test "TASK013 real RuntimeOfflineBackend executes graph targets and once-captured layer route at exact frames" {
    for (ch.canonical_layouts) |layout| {
        const control = try rt.ControlRuntime.create(a);
        defer a.destroy(control);
        const graph = try prepareGraph(control, layout, .{});
        const batch = try control.prepareBusTargetBatch(graph, &.{.{ .target = .{ .target = .{ .bus_gain = 1 }, .value = 0.5 } }});
        const route = try control.prepareBusRoutes(graph, layout, &.{.{ .bus = 2 }});
        var samples: [16 * 8]f32 = @splat(0.125);
        var owner = try rt.SampleOwner.init(samples[0 .. 16 * layout.count]);
        const group = try control.prepareMusicGroup(.{ .segment = 1, .generation = 1, .layout = layout, .loop = .{ .start = 0, .end = 16 }, .layers = &.{.{ .owner = &owner, .layout = layout, .generation = 1 }} }, layout, 48000);
        owner.retire();
        const block = try submit(control, &.{ command(0, 0, .{ .graph_install = .{ .graph = graph } }), command(1, 0, .{ .group_start = .{ .group = group } }), command(2, 4, .{ .graph_targets = .{ .batch = batch } }), command(3, 8, .{ .group_bus_route = .{ .group = group, .layer = 0, .route = route } }), command(4, 16, .{ .group_stop = .{ .group = group, .release_frames = 0 } }), command(5, 24, .{ .graph_retire = .{ .graph = graph } }) }, 32);
        const renderer = try a.create(rt.RuntimeRenderer);
        defer a.destroy(renderer);
        renderer.* = try rt.RuntimeRenderer.initWithLayout(control, 48000, layout);
        var trace: rt.MusicGroupTrace = .{};
        renderer.music_trace = &trace;
        var backend = try audio.RuntimeOfflineBackend.init(renderer, 1, layout.count);
        const output = try backend.renderFrames(a, 32);
        defer a.free(output);
        for (0..32) |frame| for (0..layout.count) |channel| try std.testing.expectApproxEqAbs(if (frame >= 16) @as(f32, 0) else if (frame >= 4 and frame < 8) @as(f32, 0.0625) else @as(f32, 0.125), output[frame * layout.count + channel], 0.000001);
        const observed = try control.musicVoiceObservation(group);
        try std.testing.expectEqual(@as(u64, 16), observed.layers[0].sample_reads);
        try std.testing.expectEqual(@as(u64, 1), observed.loop_epoch);
        const result = (try control.scheduleResult(block)).?;
        for (result.receipts[0..result.count]) |receipt| try std.testing.expectEqual(scheduler.trace.Reason.none, receipt.reason);
        var bus_events: usize = 0;
        while (trace.pop()) |entry| {
            try entry.validate();
            if (entry == .bus) {
                bus_events += 1;
                const event = entry.bus;
                try std.testing.expectEqual(scheduler.trace.Result.success, event.result);
                try std.testing.expectEqual(scheduler.trace.Reason.none, event.reason);
                try std.testing.expectEqual(event.planned_frame, event.executed_frame);
                const receipt = result.receipts[@intCast(event.command_id - 1)];
                try std.testing.expectEqual(receipt.reason, event.reason);
            }
        }
        try std.testing.expectEqual(@as(usize, 4), bus_events);
        try trace.requireComplete();
        const meter = try control.busObservation(graph, 2);
        try std.testing.expectEqual(@as(u64, 24), meter.frame);
        try std.testing.expectEqual(@as(u32, 4), meter.completed.window_frames);
        try std.testing.expectError(error.GraphBusy, control.releaseBusGraph(graph));
        try control.releaseSchedule(block);
        _ = try control.controlTick(rt.max_control_drain);
        try control.releaseMusicGroup(group);
        try control.releaseBusGraph(graph);
        try control.destroy();
        try std.testing.expect(owner.canDestroy());
    }
}
test "TASK013 invalid final duck in scheduled graph batch leaves earlier gain and PCM unchanged" {
    const control = try rt.ControlRuntime.create(a);
    defer a.destroy(control);
    const graph = try prepareGraph(control, ch.mono, .{ .duck_requests = 1 });
    const batch = try control.prepareBusTargetBatch(graph, &.{ .{ .target = .{ .target = .{ .bus_gain = 1 }, .value = 0.25 } }, .{ .begin_duck = .{ .bus = 1, .target = .{ .id = 1, .reduction_db = 6 } } }, .{ .begin_duck = .{ .bus = 1, .target = .{ .id = 2, .reduction_db = 6 } } } });
    var owner = try rt.SampleOwner.init(&.{0.125});
    const group = try control.prepareMusicGroup(.{ .segment = 1, .generation = 1, .layout = ch.mono, .loop = .{ .start = 0, .end = 1 }, .layers = &.{.{ .owner = &owner, .layout = ch.mono, .generation = 1 }} }, ch.mono, 48000);
    owner.retire();
    const block = try submit(control, &.{ command(0, 0, .{ .graph_install = .{ .graph = graph } }), command(1, 0, .{ .group_start = .{ .group = group } }), command(2, 4, .{ .graph_targets = .{ .batch = batch } }), command(3, 8, .{ .group_stop = .{ .group = group, .release_frames = 0 } }), command(4, 12, .{ .graph_retire = .{ .graph = graph } }) }, 16);
    const renderer = try a.create(rt.RuntimeRenderer);
    defer a.destroy(renderer);
    renderer.* = try rt.RuntimeRenderer.initWithLayout(control, 48000, ch.mono);
    var trace: rt.MusicGroupTrace = .{};
    renderer.music_trace = &trace;
    var backend = try audio.RuntimeOfflineBackend.init(renderer, 1, 1);
    const output = try backend.renderFrames(a, 16);
    defer a.free(output);
    // Failed phase suppresses its plan suffix. Source keeps playing, never receives the invalid gain.
    for (output) |sample| try std.testing.expectApproxEqAbs(@as(f32, 0.125), sample, 0.000001);
    const result = (try control.scheduleResult(block)).?;
    try std.testing.expectEqual(scheduler.trace.Reason.invalid_state, result.receipts[2].reason);
    var rejected_operations: usize = 0;
    while (trace.pop()) |entry| {
        try entry.validate();
        if (entry == .bus and entry.bus.command_id == 3) {
            rejected_operations += 1;
            try std.testing.expectEqual(scheduler.trace.Result.rejected, entry.bus.result);
            try std.testing.expectEqual(result.receipts[2].reason, entry.bus.reason);
        }
    }
    try std.testing.expectEqual(@as(usize, 3), rejected_operations);
    try trace.requireComplete();
    try control.releaseSchedule(block);
    try control.submitShutdown();
    _ = try control.controlTick(rt.max_control_drain);
    var scratch: [128]f32 = undefined;
    renderer.render(&scratch, 128, 1);
    _ = try control.controlTick(rt.max_control_drain);
    try control.destroy();
}
test "TASK013 host rate mismatch rejects graph installation atomically" {
    const control = try rt.ControlRuntime.create(a);
    defer a.destroy(control);
    const graph = try prepareGraph(control, ch.mono, .{});
    const block = try submit(control, &.{command(0, 0, .{ .graph_install = .{ .graph = graph } })}, 4);
    const renderer = try a.create(rt.RuntimeRenderer);
    defer a.destroy(renderer);
    renderer.* = try rt.RuntimeRenderer.initWithLayout(control, 44100, ch.mono);
    var out: [4]f32 = undefined;
    renderer.render(&out, 4, 1);
    try std.testing.expect(renderer.bus_graph == null);
    try std.testing.expect(!(try control.bus_manager.?.get(graph)).activated);
    try std.testing.expectEqual(scheduler.trace.Reason.invalid_state, (try control.scheduleResult(block)).?.receipts[0].reason);
    try control.releaseSchedule(block);
    try control.releaseBusGraph(graph);
    try control.destroy();
}
test "TASK013 invalid final target batch rejects entire install phase before mutation" {
    const control = try rt.ControlRuntime.create(a);
    defer a.destroy(control);
    const graph = try prepareGraph(control, ch.mono, .{ .duck_requests = 1 });
    const batch = try control.prepareBusTargetBatch(graph, &.{ .{ .target = .{ .target = .{ .bus_gain = 1 }, .value = 0.25 } }, .{ .begin_duck = .{ .bus = 1, .target = .{ .id = 1, .reduction_db = 6 } } }, .{ .begin_duck = .{ .bus = 1, .target = .{ .id = 2, .reduction_db = 6 } } } });
    var invalid = command(0, 0, .{ .graph_targets = .{ .batch = batch } });
    invalid.identity.command_id = 2;
    const block = try submit(control, &.{ command(0, 0, .{ .graph_install = .{ .graph = graph } }), invalid }, 4);
    const renderer = try a.create(rt.RuntimeRenderer);
    defer a.destroy(renderer);
    renderer.* = try rt.RuntimeRenderer.initWithLayout(control, 48000, ch.mono);
    var out: [4]f32 = undefined;
    renderer.render(&out, 4, 1);
    const slot = try control.bus_manager.?.get(graph);
    try std.testing.expect(renderer.bus_graph == null);
    try std.testing.expect(!slot.activated);
    try std.testing.expectEqual(@as(f32, 1), slot.graph.buses[0].gain.current);
    const result = (try control.scheduleResult(block)).?;
    for (result.receipts[0..result.count]) |receipt| try std.testing.expectEqual(scheduler.trace.Reason.invalid_state, receipt.reason);
    try control.releaseSchedule(block);
    try control.releaseBusGraph(graph);
    try control.destroy();
}
test "TASK013 actual Control budget uses unclamped graph route product before ranking" {
    const control = try rt.ControlRuntime.create(a);
    defer a.destroy(control);
    var profile = rt.virtual_voice.releaseProfile();
    profile.audibility_window_frames = 1;
    profile.minimum_hold_frames = 1;
    profile.release_frames = 1;
    try control.admitVoiceCapacity(rt.virtual_voice.releasePlatform(), profile);
    const graph = try control.prepareBusGraph(a, .{ .buses = &.{ .{ .id = 1, .layout = ch.mono }, .{ .id = 2, .layout = ch.mono }, .{ .id = 3, .layout = ch.mono } }, .audio_edges = &.{ .{ .id = 1, .source = 1, .destination = 2 }, .{ .id = 2, .source = 2, .destination = 3 } }, .output_bus = 3 }, .{}, .{ .music_bus = 1 });
    var owner = try rt.SampleOwner.init(&.{0.125});
    const group = try control.prepareMusicGroup(.{ .segment = 1, .generation = 1, .layout = ch.mono, .loop = .{ .start = 0, .end = 1 }, .layers = &.{.{ .owner = &owner, .layout = ch.mono, .generation = 1, .required = false, .gain = 0.000001, .authored = .{ .layer_id = 42 } }} }, ch.mono, 48000);
    owner.retire();
    const block = try submit(control, &.{ command(0, 0, .{ .graph_install = .{ .graph = graph } }), command(1, 0, .{ .group_start = .{ .group = group } }), command(2, 4, .{ .group_stop = .{ .group = group, .release_frames = 0 } }), command(3, 6, .{ .graph_retire = .{ .graph = graph } }) }, 8);
    const renderer = try a.create(rt.RuntimeRenderer);
    defer a.destroy(renderer);
    renderer.* = try rt.RuntimeRenderer.initWithLayout(control, 48000, ch.mono);
    var first: [2]f32 = undefined;
    renderer.render(&first, 2, 1);
    const observed = try control.musicVoiceObservation(group);
    try std.testing.expectEqual(@as(f64, 262144), observed.layers[0].route_bound);
    const plan = try control.planMusicVoiceBudget();
    try std.testing.expectEqual(@as(usize, 1), plan.count);
    try std.testing.expectEqual(rt.virtual_voice.State.real, plan.decisions[0].to);
    const expected: u32 = @intFromFloat(@as(f64, observed.layers[0].gain) * observed.layers[0].route_bound * (1 << 24));
    try std.testing.expectEqual(expected, control.prepared_groups[group.index].audibility[0].value_q24);
    var remaining: [6]f32 = undefined;
    renderer.render(&remaining, 6, 1);
    try control.releaseSchedule(block);
    _ = try control.controlTick(rt.max_control_drain);
    try control.releaseMusicGroup(group);
    try control.releaseBusGraph(graph);
    try control.destroy();
}

const ReservationStage = enum { prepared, queued, published, cancel_requested, cancelled_terminal, cancelled_released, rejected_terminal, active_released };
fn reservationBoundary(stage: ReservationStage) !void {
    const control = try rt.ControlRuntime.create(a);
    defer a.destroy(control);
    const graph = try control.prepareBusGraph(a, .{ .buses = &.{
        .{ .id = 1, .layout = ch.stereo, .effects = &.{.{ .id = 1, .kind = .{ .compressor = .{ .detector_bus = 2 } } }} },
        .{ .id = 2, .layout = ch.stereo },
    }, .output_bus = 1 }, .{}, .{ .music_bus = 1, .sfx_bus = 2, .legacy_music_bus = 1 });
    const block = try control.prepareSchedule(0, 16, &.{command(0, 0, .{ .graph_install = .{ .graph = graph } })});
    const renderer = try a.create(rt.RuntimeRenderer);
    defer a.destroy(renderer);
    renderer.* = try rt.RuntimeRenderer.initWithLayout(control, if (stage == .rejected_terminal) 44100 else 48000, ch.stereo);
    var scratch: [256 * 2]f32 = undefined;
    if (stage != .prepared and stage != .queued) {
        try control.submitSchedule(block);
        _ = try control.controlTick(rt.max_control_drain);
        try std.testing.expectEqual(scheduler.State.published, control.scheduled.slots[block.index].state.load(.acquire));
    }
    if (stage == .cancel_requested or stage == .cancelled_terminal or stage == .cancelled_released) {
        const intent = (try control.cancelSchedule(.{ .target = block, .requested_frame = 0 })).?;
        _ = try control.controlTick(rt.max_control_drain);
        if (stage != .cancel_requested) {
            renderer.render(scratch[0..2], 1, 2);
            try std.testing.expect((try control.cancellationResult(intent)) != null);
            try std.testing.expectEqual(scheduler.State.terminal, control.scheduled.slots[block.index].state.load(.acquire));
            try std.testing.expect(renderer.bus_graph == null);
            if (stage == .cancelled_released) {
                try control.releaseSchedule(block);
                try control.releaseBusGraph(graph);
                // Reusing the slot for an unsubmitted generation must not inherit
                // the prior install reservation or retain the old graph lease.
                const replacement = try prepareGraph(control, ch.stereo, .{});
                try std.testing.expectEqual(graph.index, replacement.index);
                try std.testing.expect(replacement.generation > graph.generation);
                try control.releaseBusGraph(replacement);
            }
        }
    }
    if (stage == .rejected_terminal or stage == .active_released) {
        renderer.render(scratch[0..2], 1, 2);
        const result = (try control.scheduleResult(block)).?;
        try std.testing.expectEqual(if (stage == .rejected_terminal) scheduler.trace.Reason.invalid_state else .none, result.receipts[0].reason);
        if (stage == .active_released) try control.releaseSchedule(block);
    }
    var owner = try rt.SampleOwner.init(&.{0.25});
    const detector = try control.reserveInstance();
    try control.submitPlay(.{ .instance = detector, .owner = &owner, .params = .{ .bus = .sfx, .loop = true, .priority = 0.1 } });
    for (1..rt.max_render_voices) |_| {
        const ordinary = try control.reserveInstance();
        try control.submitPlay(.{ .instance = ordinary, .owner = &owner, .params = .{ .bus = .music, .loop = true, .priority = 0.5 } });
    }
    _ = try control.controlTick(rt.max_control_drain);
    const incoming = try control.reserveInstance();
    try control.submitPlay(.{ .instance = incoming, .owner = &owner, .params = .{ .bus = .music, .loop = true, .priority = 1 } });
    if (stage == .queued) {
        // The pressure request has an earlier ingress sequence than the install
        // ticket. Its victim selection therefore sees submitted state .queued.
        try control.submitSchedule(block);
        try std.testing.expectEqual(scheduler.State.queued, control.scheduled.slots[block.index].state.load(.acquire));
        try std.testing.expectEqual(@as(usize, 1), try control.controlTick(1));
        try std.testing.expectEqual(scheduler.State.queued, control.scheduled.slots[block.index].state.load(.acquire));
    } else _ = try control.controlTick(rt.max_control_drain);
    var stolen_detector = false;
    var stolen_count: usize = 0;
    while (control.pollCompletion()) |completion| {
        if (completion.reason == .stolen) {
            stolen_count += 1;
            if (completion.instance.eql(detector)) stolen_detector = true;
        }
    }
    owner.retire();
    try control.submitShutdown();
    _ = try control.controlTick(rt.max_control_drain);
    renderer.render(&scratch, 256, 2);
    _ = try control.controlTick(rt.max_control_drain);
    try control.destroy();
    try std.testing.expect(owner.canDestroy());
    try std.testing.expectEqual(@as(usize, 1), stolen_count);
    const protects = switch (stage) {
        .queued, .published, .cancel_requested, .active_released => true,
        .prepared, .cancelled_terminal, .cancelled_released, .rejected_terminal => false,
    };
    try std.testing.expectEqual(!protects, stolen_detector);
}

test "TASK013 unused prepared install does not reserve ordinary detector capacity" {
    try reservationBoundary(.prepared);
}
test "TASK013 submitted queued install reserves before its Control publication ticket" {
    try reservationBoundary(.queued);
}
test "TASK013 published install reserves before the first Render frame" {
    try reservationBoundary(.published);
}
test "TASK013 cancellation request keeps detector reservation until Render resolves it" {
    try reservationBoundary(.cancel_requested);
}
test "TASK013 terminal cancelled install releases reservation before acknowledgement" {
    try reservationBoundary(.cancelled_terminal);
}
test "TASK013 cancelled receipt and graph release leave no reservation on slot reuse" {
    try reservationBoundary(.cancelled_released);
}
test "TASK013 rejected install releases detector reservation" {
    try reservationBoundary(.rejected_terminal);
}
test "TASK013 actual active graph protection survives install receipt release" {
    try reservationBoundary(.active_released);
}

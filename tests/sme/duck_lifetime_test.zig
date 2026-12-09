const std = @import("std");
const life = @import("sme-duck-lifetime");
const dr = @import("sme-duck-runtime");
const sc = @import("sme-sidechain");
const t = std.testing;
fn identity(id: u32) life.Identity {
    return .{ .request_id = id, .accepted = .{ .accepted_control_frame = 0, .control_tick = 1, .input_order = 0 }, .context = 1, .bank_context = 1, .bank_index = 0, .bank_handle_generation = 1, .asset_generation = 7, .transport_epoch = 2, .device_epoch = 3, .external_id = id, .graph = .{ .context = 4, .index = 0, .generation = 9 }, .bus = 1, .dsp_id = id };
}
const anchor: life.Anchor = .{ .command_id = 1, .plan_id = 2, .plan_epoch = 3, .phase_id = 4, .phase_order = 0, .execute_frame = 10 };
fn bind(manager: *dr.Manager, handle: life.Handle) void {
    manager.bind(.{ .handle = handle, .kind = .begin }, anchor);
}
fn start(manager: *dr.Manager, automation: *sc.Automation, target: sc.DuckAutomationTarget) !life.Handle {
    const handle = try manager.prepare(identity(target.id));
    bind(manager, handle);
    const slot = try manager.get(handle);
    try automation.beginTracked(target, &slot.cell);
    slot.cell.state.store(.active, .release);
    return handle;
}
test "TASK015 64 lifetime slots are a resource limit rather than scheduler credits" {
    var manager: dr.Manager = .{};
    var handles: [life.capacity]life.Handle = undefined;
    for (&handles, 0..) |*handle, i| handle.* = try manager.prepare(identity(@intCast(i + 1)));
    try t.expectEqual(@as(usize, 64), manager.stopCredits());
    try t.expectError(error.DuckCapacity, manager.prepare(identity(65)));
    for (handles) |handle| _ = try manager.release(handle, 0);
    try t.expect(manager.empty());
}
test "TASK015 overlapping external names and DSP keys reject atomically" {
    var manager: dr.Manager = .{};
    _ = try manager.prepare(identity(1));
    var other = identity(2);
    other.external_id = 1;
    try t.expectError(error.DuckBusy, manager.prepare(other));
    other = identity(2);
    other.dsp_id = 1;
    try t.expectError(error.DuckBusy, manager.prepare(other));
    try t.expectEqual(@as(usize, 1), manager.stopCredits());
    other = identity(2);
    other.bank_context = 9;
    try t.expectError(error.InvalidDuckIdentity, manager.prepare(other));
}
test "TASK015 actual automatic DSP removal retains exact identity and exclusive frontier" {
    var manager: dr.Manager = .{};
    var automation: sc.Automation = .{};
    const handle = try start(&manager, &automation, .{ .id = 1, .reduction_db = 8, .attack_frames = 0, .hold_frames = 1, .release_frames = 2 });
    try t.expectEqual(@as(f32, 8), automation.processAt(10));
    try t.expectEqual(@as(f32, 4), automation.processAt(11));
    try t.expect((try manager.consume(handle, 12)) == null);
    try t.expectEqual(@as(f32, 0), automation.processAt(12));
    try t.expect((try manager.consume(handle, 12)) == null);
    const terminal = (try manager.consume(handle, 13)).?;
    try t.expectEqual(life.Reason.expired, terminal.reason);
    try t.expectEqual(@as(u64, 12), terminal.frame);
    try t.expectEqual(@as(u64, 13), terminal.release_frontier);
    try t.expectEqualDeep(identity(1), terminal.identity);
    try t.expectEqualDeep(anchor, terminal.begin);
    try t.expectError(error.DuckDrainPending, manager.release(handle, 13));
    manager.releaseCommand(.{ .handle = handle, .kind = .begin }, true, 10);
    _ = try manager.release(handle, 13);
    var edge_manager: dr.Manager = .{};
    var edge_dsp: sc.Automation = .{};
    const edge = try start(&edge_manager, &edge_dsp, .{ .id = 1, .reduction_db = 8, .attack_frames = 0, .hold_frames = 0, .release_frames = 0 });
    const limit = std.math.maxInt(u64);
    _ = edge_dsp.processAt(limit - 1);
    try t.expect((try edge_manager.consume(edge, limit - 1)) == null);
    try t.expectEqual(limit, (try edge_manager.consume(edge, limit)).?.release_frontier);
}
test "TASK015 end zero removes at actual gate without another process call" {
    var manager: dr.Manager = .{};
    var automation: sc.Automation = .{};
    const handle = try start(&manager, &automation, .{ .id = 1, .reduction_db = 8, .attack_frames = 0, .hold_frames = 100, .release_frames = 0 });
    _ = automation.processAt(10);
    try automation.endAt(1, 11);
    const terminal = (try manager.consume(handle, 11)).?;
    try t.expectEqual(life.Reason.ended, terminal.reason);
    try t.expectEqual(@as(u64, 11), terminal.release_frontier);
    try t.expectEqual(@as(usize, 0), automation.count());
}
test "TASK015 preflight copy cannot publish zero-release terminal" {
    var manager: dr.Manager = .{};
    var automation: sc.Automation = .{};
    const handle = try start(&manager, &automation, .{ .id = 1, .reduction_db = 8, .attack_frames = 0, .hold_frames = 100, .release_frames = 0 });
    var trial = automation;
    try trial.end(1);
    try t.expectEqual(@as(usize, 0), trial.count());
    try t.expectEqual(@as(usize, 1), automation.count());
    try t.expect((try manager.consume(handle, 1000)) == null);
}
test "TASK015 reserved cleanup transfers once and failed end restores one credit" {
    var manager: dr.Manager = .{};
    const handle = try manager.prepare(identity(1));
    bind(&manager, handle);
    try t.expectEqual(@as(usize, 1), manager.stopCredits());
    manager.bind(.{ .handle = handle, .kind = .end }, anchor);
    try t.expectEqual(@as(usize, 0), manager.stopCredits());
    try t.expectError(error.DuckBusy, manager.validateBind(.{ .handle = handle, .kind = .end }));
    manager.releaseCommand(.{ .handle = handle, .kind = .end }, false, 10);
    try t.expectEqual(@as(usize, 1), manager.stopCredits());
    manager.releaseCommand(.{ .handle = handle, .kind = .begin }, false, 10);
    try t.expectEqual(@as(usize, 1), manager.stopCredits());
    try t.expectEqual(life.Reason.begin_rejected, (try manager.consume(handle, 10)).?.reason);
    try t.expectEqual(@as(usize, 0), manager.stopCredits());
    _ = try manager.release(handle, 10);
}
test "TASK015 host observation loss cannot overwrite a terminal cell" {
    var manager: dr.Manager = .{};
    var automation: sc.Automation = .{};
    const handle = try start(&manager, &automation, .{ .id = 1, .reduction_db = 8, .attack_frames = 0, .hold_frames = 0, .release_frames = 0 });
    _ = automation.processAt(10);
    // No consumer poll while unrelated observations would overflow a queue.
    for (11..10000) |frame| _ = automation.processAt(frame);
    const first = (try manager.consume(handle, 10000)).?;
    const again = (try manager.consume(handle, 10000)).?;
    try t.expectEqualDeep(first, again);
    try t.expectEqual(@as(u64, 10), first.frame);
}
test "TASK015 graph detachment supplies real terminal and preserves expired result" {
    var manager: dr.Manager = .{};
    var automation: sc.Automation = .{};
    const one = try start(&manager, &automation, .{ .id = 1, .reduction_db = 8, .attack_frames = 0, .hold_frames = 100, .release_frames = 2 });
    const two = try start(&manager, &automation, .{ .id = 2, .reduction_db = 4, .attack_frames = 0, .hold_frames = 0, .release_frames = 0 });
    _ = automation.processAt(10);
    automation.detachTracked(11);
    try t.expectEqual(life.Reason.graph_retired, (try manager.consume(one, 11)).?.reason);
    try t.expectEqual(life.Reason.expired, (try manager.consume(two, 11)).?.reason);
    try t.expectEqual(@as(usize, 0), automation.count());
}
test "TASK015 incarnation reuse waits for consumed terminal frontier and all references" {
    var manager: dr.Manager = .{};
    var automation: sc.Automation = .{};
    const old = try start(&manager, &automation, .{ .id = 1, .reduction_db = 8, .attack_frames = 0, .hold_frames = 0, .release_frames = 0 });
    _ = automation.processAt(10);
    try t.expectError(error.DuckBusy, manager.prepare(identity(1)));
    manager.releaseCommand(.{ .handle = old, .kind = .begin }, true, 10);
    try t.expectError(error.DuckDrainPending, manager.release(old, 11));
    _ = try manager.consume(old, 11);
    _ = try manager.release(old, 11);
    const fresh = try manager.prepare(identity(1));
    try t.expectEqual(old.index, fresh.index);
    try t.expect(old.generation != fresh.generation);
    try t.expectError(error.StaleDuck, manager.get(old));
    try t.expectError(error.StaleDuck, manager.validateBind(.{ .handle = old, .kind = .end }));
    manager.next_generation = std.math.maxInt(u64);
    try t.expectError(error.DuckGenerationExhausted, manager.prepare(identity(2)));
}
test "TASK015 tracked and historical DSP values match across early end and frame partitions" {
    for ([_]sc.CombineMode{ .strongest, .additive, .priority }) |mode| {
        var manager: dr.Manager = .{};
        var tracked: sc.Automation = .{ .mode = mode };
        var plain: sc.Automation = .{ .mode = mode };
        const target: sc.DuckAutomationTarget = .{ .id = 1, .reduction_db = 8, .attack_frames = 3, .hold_frames = 7, .release_frames = 4 };
        const handle = try start(&manager, &tracked, target);
        try plain.begin(target);
        var frame: u64 = 10;
        for ([_]usize{ 1, 7, 257 }) |count| for (0..count) |_| {
            if (frame == 14) {
                try tracked.endAt(1, frame);
                try plain.end(1);
            }
            try t.expectEqual(@as(u32, @bitCast(plain.process())), @as(u32, @bitCast(tracked.processAt(frame))));
            frame += 1;
        };
        const terminal = (try manager.consume(handle, frame)).?;
        try t.expectEqual(life.Reason.ended, terminal.reason);
        try t.expectEqual(@as(u64, 17), terminal.frame);
    }
}

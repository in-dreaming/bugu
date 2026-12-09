//! Ordered resident capture/install checks through the production renderer.
const std = @import("std");
const audio = @import("bugu_audio");
const rt = audio.runtime;
const tx = rt.resident_transaction;
const ch = @import("sme-channels");
const t = std.testing;
const a = t.allocator;

const Rig = struct {
    control: *rt.ControlRuntime,
    renderer: *rt.RuntimeRenderer,
    owner: rt.SampleOwner,
    other: rt.SampleOwner,
    sfx: rt.SampleOwner,
    samples: [256]f32 = @splat(0.25),
    other_samples: [256]f32 = @splat(0.5),
    sfx_samples: [256]f32 = @splat(0.125),
    next_plan: u64 = 1,
    fn create() !*Rig {
        const self = try a.create(Rig);
        errdefer a.destroy(self);
        const control = try rt.ControlRuntime.create(a);
        errdefer a.destroy(control);
        const renderer = try a.create(rt.RuntimeRenderer);
        errdefer a.destroy(renderer);
        self.* = .{ .control = control, .renderer = renderer, .owner = undefined, .other = undefined, .sfx = undefined };
        self.owner = try rt.SampleOwner.init(&self.samples);
        self.other = try rt.SampleOwner.init(&self.other_samples);
        self.sfx = try rt.SampleOwner.init(&self.sfx_samples);
        renderer.* = try rt.RuntimeRenderer.initWithLayout(control, 48000, ch.mono);
        return self;
    }
    fn group(self: *Rig, other: bool, cursor: u64, loop_epoch: u64) !rt.GroupHandle {
        return self.control.prepareMusicGroup(.{ .segment = if (other) 22 else 11, .generation = 1, .layout = ch.mono, .segment_frames = 256, .start_cursor = cursor, .start_loop_epoch = loop_epoch, .loop = .{ .start = 0, .end = 256 }, .layers = &.{.{ .owner = if (other) &self.other else &self.owner, .layout = ch.mono, .generation = 1 }} }, ch.mono, 48000);
    }
    fn plan(self: *Rig) u64 {
        defer self.next_plan += 1;
        return self.next_plan;
    }
    fn command(_: *Rig, plan_id: u64, phase: u32, ordinal: u64, at: u64, epoch: u64, payload: rt.ScheduledPayload) rt.ScheduledCommand {
        return .{ .identity = .{ .command_id = plan_id * 100 + ordinal + 1, .token = .{ .context = @enumFromInt(1), .transport_epoch = @enumFromInt(epoch), .plan_id = @enumFromInt(plan_id), .plan_epoch = @enumFromInt(1), .phase_id = @enumFromInt(phase + 1), .asset_generation = @enumFromInt(1) }, .phase_order = phase, .execute_frame = at, .group_id = plan_id * 100 + phase + 1 }, .payload = payload };
    }
    fn block(self: *Rig, commands: []const rt.ScheduledCommand) !rt.scheduler.Handle {
        return self.control.prepareSchedule(commands[0].identity.execute_frame, commands[commands.len - 1].identity.execute_frame + 1, commands);
    }
    fn submit(self: *Rig, block_handle: rt.scheduler.Handle) !void {
        try self.control.submitSchedule(block_handle);
    }
    fn tick(self: *Rig) !void {
        _ = try self.control.controlTick(rt.max_control_drain);
    }
    fn render(self: *Rig, pcm: []f32) void {
        self.renderer.render(pcm, @intCast(pcm.len), 1);
    }
    fn to(self: *Rig, frame: u64) void {
        var pcm: [64]f32 = undefined;
        while (self.renderer.renderFrame() < frame) self.render(pcm[0..@min(pcm.len, frame - self.renderer.renderFrame())]);
    }
    fn close(self: *Rig) !void {
        try self.control.submitShutdown();
        try self.tick();
        self.to(self.renderer.renderFrame() + 128);
        try self.tick();
        try self.control.destroy();
        self.owner.retire();
        self.other.retire();
        self.sfx.retire();
        try t.expect(self.owner.canDestroy());
        try t.expect(self.other.canDestroy());
        try t.expect(self.sfx.canDestroy());
        a.destroy(self.renderer);
        a.destroy(self.control);
        a.destroy(self);
    }
};
fn groups(handles: []const rt.GroupHandle) tx.GroupSet {
    var result: tx.GroupSet = .{ .count = @intCast(handles.len) };
    @memcpy(result.items[0..handles.len], handles);
    return result;
}

fn sameFrame(before: bool) !void {
    const rig = try Rig.create();
    const source = try rig.group(false, 0, 0);
    const target = try rig.group(true, 0, 0);
    const plan = rig.plan();
    const block = try rig.block(&.{ rig.command(plan, 0, 0, 128, 1, .{ .group_start = .{ .group = source } }), rig.command(plan, 1, 1, 256, 1, .{ .group_stop = .{ .group = source, .release_frames = 0 } }), rig.command(plan, 1, 2, 256, 1, .{ .group_start = .{ .group = target } }) });
    const ledger = try rig.control.schedulePlan(block);
    const ticket = try rig.control.prepareResidentCapture(.{ .bank_generation = 1, .transport_epoch = 1, .groups = groups(&.{ source, target }), .plan = ledger });
    try t.expectError(error.ResidentTransactionBusy, rig.control.prepareResidentCapture(.{ .bank_generation = 1, .transport_epoch = 1 }));
    const capture = try rig.block(&.{rig.command(rig.plan(), 0, 0, 256, 1, .{ .resident_capture = .{ .transaction = ticket } })});
    if (before) {
        try rig.submit(capture);
        try rig.submit(block);
    } else {
        try rig.submit(block);
        try rig.submit(capture);
    }
    try rig.tick();
    rig.to(600); // Collect after both same-frame phases and much later PCM.
    try rig.control.releaseSchedule(block); // The exact plan is still leased.
    const result = (try rig.control.pollResidentTransaction(ticket)).?;
    try t.expectEqual(rt.scheduler.Outcome.executed, result.outcome);
    try t.expectEqual(@as(u64, 256), result.frame);
    try t.expectEqual(@as(u16, if (before) 1 else 2), result.executed_prefix_count);
    try t.expect(result.physical.?.group.eql(if (before) source else target));
    try t.expectEqual(@as(u64, if (before) 128 else 0), result.physical.?.cursor);
    try t.expect(result.execution_ordinal > result.executed_ordinals[result.executed_prefix_count - 1]);
    try rig.control.acknowledgeResidentTransaction(ticket);
    try t.expectError(error.StaleResidentTransaction, rig.control.pollResidentTransaction(ticket));
    try t.expectError(error.InvalidState, rig.control.scheduled.getPlan(ledger));
    try rig.control.releaseSchedule(capture);
    try rig.close();
}
test "resident gate same-frame capture before target survives late collection and plan retirement" {
    try sameFrame(true);
}
test "resident gate same-frame target before capture includes true execution prefix" {
    try sameFrame(false);
}

test "resident restore phase zero installs real cursor and PCM with SFX and survives early transaction ack" {
    const rig = try Rig.create();
    const source = try rig.group(false, 0, 0);
    const cancelled_target = try rig.group(false, 0, 0);
    const initial = rig.plan();
    const old = try rig.block(&.{ rig.command(initial, 0, 0, 128, 1, .{ .group_start = .{ .group = source } }), rig.command(initial, 1, 1, 640, 1, .{ .group_stop = .{ .group = source, .release_frames = 0 } }), rig.command(initial, 1, 2, 640, 1, .{ .group_start = .{ .group = cancelled_target } }) });
    const old_plan = try rig.control.schedulePlan(old);
    try rig.submit(old);
    const sfx_instance = try rig.control.reserveInstance();
    try rig.control.submitPlay(.{ .instance = sfx_instance, .owner = &rig.sfx, .params = .{ .loop = true } });
    try rig.tick();
    rig.to(192);
    const replacement = try rig.group(true, 5, 3);
    const suffix_target = try rig.group(false, 0, 0);
    const ticket = try rig.control.prepareResidentRestore(.{ .bank_generation = 1, .expected_transport_epoch = 1, .new_transport_epoch = 2, .install_frame = 384, .old_groups = groups(&.{ source, cancelled_target }), .old_plan = old_plan, .replacement = replacement });
    const restored_plan = rig.plan();
    const block = try rig.block(&.{ rig.command(restored_plan, 0, 0, 384, 2, .{ .resident_restore = .{ .transaction = ticket } }), rig.command(restored_plan, 1, 1, 576, 2, .{ .group_stop = .{ .group = replacement, .release_frames = 0 } }), rig.command(restored_plan, 1, 2, 576, 2, .{ .group_start = .{ .group = suffix_target } }) });
    try rig.submit(block);
    try rig.tick();
    rig.to(384);
    var pcm: [1]f32 = undefined;
    rig.render(&pcm);
    try t.expectApproxEqAbs(@as(f32, 0.625), pcm[0], 0.0001);
    const result = (try rig.control.pollResidentTransaction(ticket)).?;
    try t.expectEqual(.executed, result.outcome);
    try t.expectEqual(@as(u64, 384), result.frame);
    try t.expectEqual(@as(u64, 5), result.physical.?.cursor);
    try t.expectEqual(@as(u64, 3), result.physical.?.loop_epoch);
    try t.expectEqual(@as(u64, 2), result.transport_epoch);
    try t.expectEqual(@as(u16, 1), result.executed_prefix_count);
    try rig.control.acknowledgeResidentTransaction(ticket);
    // Recycle the slot while the immutable restored suffix still owns its block.
    const fresh = try rig.control.prepareResidentCapture(.{ .bank_generation = 1, .transport_epoch = 2, .groups = groups(&.{ replacement, suffix_target }) });
    _ = try rig.control.cancelResidentTransaction(fresh);
    try rig.control.acknowledgeResidentTransaction(fresh);
    rig.to(700);
    try rig.tick();
    try rig.control.releaseSchedule(old);
    try rig.control.releaseSchedule(block);
    try t.expect(rig.renderer.renderFrame() >= 700);
    try rig.close();
}

test "resident capture cancellation settles through real scheduler gate and stale tickets reject" {
    const rig = try Rig.create();
    const ticket = try rig.control.prepareResidentCapture(.{ .bank_generation = 1, .transport_epoch = 1 });
    const block = try rig.block(&.{rig.command(rig.plan(), 0, 0, 256, 1, .{ .resident_capture = .{ .transaction = ticket } })});
    try rig.submit(block);
    try rig.tick();
    rig.to(64);
    const intent = (try rig.control.cancelResidentTransaction(ticket)).?;
    try rig.tick();
    rig.to(128);
    try t.expect((try rig.control.cancellationResult(intent)) != null);
    try t.expectEqual(.cancelled, (try rig.control.pollResidentTransaction(ticket)).?.outcome);
    try rig.control.acknowledgeResidentTransaction(ticket);
    try t.expectError(error.StaleResidentTransaction, rig.control.acknowledgeResidentTransaction(ticket));
    try rig.control.releaseSchedule(block);
    try rig.close();
}

test "resident restore owner pin preflight failure preserves old music and epoch" {
    const rig = try Rig.create();
    const source = try rig.group(false, 0, 0);
    const start = try rig.block(&.{rig.command(rig.plan(), 0, 0, 128, 1, .{ .group_start = .{ .group = source } })});
    try rig.submit(start);
    try rig.tick();
    rig.to(192);
    try rig.control.releaseSchedule(start);
    const replacement = try rig.group(true, 7, 2);
    const ticket = try rig.control.prepareResidentRestore(.{ .bank_generation = 1, .expected_transport_epoch = 1, .new_transport_epoch = 2, .install_frame = 384, .old_groups = groups(&.{source}), .replacement = replacement });
    const block = try rig.block(&.{rig.command(rig.plan(), 0, 0, 384, 2, .{ .resident_restore = .{ .transaction = ticket } })});
    try rig.submit(block);
    try rig.tick();
    // Exhaust the actual reference counter, then restore its exact previous value.
    const references = rig.other.references.swap(std.math.maxInt(u32), .acq_rel);
    rig.to(385);
    rig.other.references.store(references, .release);
    const result = (try rig.control.pollResidentTransaction(ticket)).?;
    try t.expectEqual(.rejected, result.outcome);
    try t.expectEqual(.target_not_resident, result.reason);
    try t.expectEqual(@as(u64, 1), rig.control.scheduled.transport_epoch);
    var pcm: [1]f32 = undefined;
    rig.render(&pcm);
    try t.expectApproxEqAbs(@as(f32, 0.25), pcm[0], 0.0001);
    try rig.control.acknowledgeResidentTransaction(ticket);
    try rig.control.releaseSchedule(block);
    try rig.close();
}

test "resident restore rejects unrelated scheduled SFX before retaining resources" {
    const rig = try Rig.create();
    const sfx_instance = try rig.control.reserveInstance();
    const block = try rig.block(&.{rig.command(rig.plan(), 0, 0, 256, 1, .{ .play = .{ .instance = sfx_instance, .owner = &rig.sfx, .params = .{ .loop = true } } })});
    try t.expectError(error.UnsupportedOperation, rig.control.prepareResidentRestore(.{ .bank_generation = 1, .expected_transport_epoch = 1, .new_transport_epoch = 2, .install_frame = 256 }));
    try t.expectEqual(tx.State.free, rig.control.resident_transaction_slot.state.load(.acquire));
    _ = try rig.control.cancelSchedule(.{ .target = block, .requested_frame = 0 });
    try rig.control.releaseSchedule(block);
    try rig.close();
}

test "resident capture late admission has a durable rejected result" {
    const rig = try Rig.create();
    const ticket = try rig.control.prepareResidentCapture(.{ .bank_generation = 1, .transport_epoch = 1 });
    const block = try rig.block(&.{rig.command(rig.plan(), 0, 0, 128, 1, .{ .resident_capture = .{ .transaction = ticket } })});
    rig.to(256);
    try rig.submit(block);
    try rig.tick();
    rig.to(257);
    const result = (try rig.control.pollResidentTransaction(ticket)).?;
    try t.expectEqual(.rejected, result.outcome);
    try t.expectEqual(.late, result.reason);
    try rig.control.acknowledgeResidentTransaction(ticket);
    try rig.control.releaseSchedule(block);
    try rig.close();
}

test "resident never-started capture and silent restore cannot manufacture sounding audio" {
    const rig = try Rig.create();
    const prepared = try rig.group(false, 19, 7);
    const ticket = try rig.control.prepareResidentCapture(.{ .bank_generation = 1, .transport_epoch = 1, .groups = groups(&.{prepared}) });
    const capture = try rig.block(&.{rig.command(rig.plan(), 0, 0, 128, 1, .{ .resident_capture = .{ .transaction = ticket } })});
    try rig.submit(capture);
    try rig.tick();
    rig.to(129);
    const captured = (try rig.control.pollResidentTransaction(ticket)).?;
    try t.expectEqual(.executed, captured.outcome);
    try t.expect(captured.physical == null);
    try rig.control.acknowledgeResidentTransaction(ticket);
    try rig.control.releaseSchedule(capture);
    const restored = try rig.control.prepareResidentRestore(.{ .bank_generation = 1, .expected_transport_epoch = 1, .new_transport_epoch = 2, .install_frame = 320, .old_groups = groups(&.{prepared}) });
    const restore = try rig.block(&.{rig.command(rig.plan(), 0, 0, 320, 2, .{ .resident_restore = .{ .transaction = restored } })});
    try rig.submit(restore);
    try rig.tick();
    rig.to(321);
    const result = (try rig.control.pollResidentTransaction(restored)).?;
    try t.expectEqual(.executed, result.outcome);
    try t.expect(result.physical == null);
    try t.expectEqual(@as(usize, 0), rig.renderer.activeVoiceCount());
    try rig.control.acknowledgeResidentTransaction(restored);
    try rig.control.releaseSchedule(restore);
    try rig.close();
}

test "resident paused restore freezes saved coordinate and ordinary resume advances it" {
    const rig = try Rig.create();
    const replacement = try rig.group(true, 17, 9);
    const ticket = try rig.control.prepareResidentRestore(.{ .bank_generation = 1, .expected_transport_epoch = 1, .new_transport_epoch = 2, .install_frame = 128, .replacement = replacement, .paused = true });
    const block = try rig.block(&.{rig.command(rig.plan(), 0, 0, 128, 2, .{ .resident_restore = .{ .transaction = ticket } })});
    try rig.submit(block);
    try rig.tick();
    rig.to(192);
    const result = (try rig.control.pollResidentTransaction(ticket)).?;
    try t.expectEqual(.executed, result.outcome);
    try t.expect(result.physical.?.paused);
    try t.expectEqual(@as(u64, 17), result.physical.?.cursor);
    try t.expectEqual(@as(u64, 9), result.physical.?.loop_epoch);
    const observed = try rig.control.musicVoiceObservation(replacement);
    try t.expectEqual(@as(u64, 17), observed.cursor);
    var pcm: [32]f32 = undefined;
    rig.render(&pcm);
    for (pcm) |sample| try t.expectEqual(@as(f32, 0), sample);
    try rig.control.acknowledgeResidentTransaction(ticket);
    try rig.control.releaseSchedule(block);
    const resumed = try rig.block(&.{rig.command(rig.plan(), 0, 0, 384, 2, .{ .group_pause = .{ .group = replacement, .paused = false } })});
    try rig.submit(resumed);
    try rig.tick();
    rig.to(385);
    try t.expectEqual(@as(u64, 18), (try rig.control.musicVoiceObservation(replacement)).cursor);
    try rig.control.releaseSchedule(resumed);
    try rig.close();
}

test "resident scheduler capacity failure leaves prepared transaction cancellable without resource leaks" {
    const rig = try Rig.create();
    var blocks: [rt.scheduler.block_capacity]rt.scheduler.Handle = undefined;
    for (&blocks) |*block| block.* = try rig.block(&.{rig.command(rig.plan(), 0, 0, 128, 1, .{ .bus = .{ .bus = .sfx, .gain = 1, .ramp_frames = 0 } })});
    const ticket = try rig.control.prepareResidentCapture(.{ .bank_generation = 1, .transport_epoch = 1 });
    try t.expectError(error.CommandQueueFull, rig.block(&.{rig.command(rig.plan(), 0, 0, 128, 1, .{ .resident_capture = .{ .transaction = ticket } })}));
    try t.expectEqual(tx.State.prepared, rig.control.resident_transaction_slot.state.load(.acquire));
    _ = try rig.control.cancelResidentTransaction(ticket);
    try rig.control.acknowledgeResidentTransaction(ticket);
    for (blocks) |block| {
        _ = try rig.control.cancelSchedule(.{ .target = block, .requested_frame = 0 });
        try rig.control.releaseSchedule(block);
    }
    try rig.close();
}

test "resident late restore rejects before cancelling old music" {
    const rig = try Rig.create();
    const source = try rig.group(false, 0, 0);
    const initial = try rig.block(&.{rig.command(rig.plan(), 0, 0, 128, 1, .{ .group_start = .{ .group = source } })});
    try rig.submit(initial);
    try rig.tick();
    rig.to(192);
    try rig.control.releaseSchedule(initial);
    const replacement = try rig.group(true, 5, 0);
    const ticket = try rig.control.prepareResidentRestore(.{ .bank_generation = 1, .expected_transport_epoch = 1, .new_transport_epoch = 2, .install_frame = 384, .old_groups = groups(&.{source}), .replacement = replacement });
    const block = try rig.block(&.{rig.command(rig.plan(), 0, 0, 384, 2, .{ .resident_restore = .{ .transaction = ticket } })});
    rig.to(448);
    try rig.submit(block);
    try rig.tick();
    rig.to(449);
    const result = (try rig.control.pollResidentTransaction(ticket)).?;
    try t.expectEqual(.rejected, result.outcome);
    try t.expectEqual(.late, result.reason);
    try t.expectEqual(@as(u64, 1), rig.control.scheduled.transport_epoch);
    var pcm: [1]f32 = undefined;
    rig.render(&pcm);
    try t.expectApproxEqAbs(@as(f32, 0.25), pcm[0], 0.0001);
    try rig.control.acknowledgeResidentTransaction(ticket);
    try rig.control.releaseSchedule(block);
    try rig.close();
}

test "resident restore rejects wrong replacement rate before touching old PCM" {
    const rig = try Rig.create();
    const source = try rig.group(false, 0, 0);
    const initial = try rig.block(&.{rig.command(rig.plan(), 0, 0, 128, 1, .{ .group_start = .{ .group = source } })});
    try rig.submit(initial);
    try rig.tick();
    rig.to(192);
    try rig.control.releaseSchedule(initial);
    const replacement = try rig.control.prepareMusicGroup(.{ .segment = 22, .generation = 1, .layout = ch.mono, .loop = .{ .start = 0, .end = 256 }, .layers = &.{.{ .owner = &rig.other, .layout = ch.mono, .sample_rate = 44100, .generation = 1 }} }, ch.mono, 44100);
    const ticket = try rig.control.prepareResidentRestore(.{ .bank_generation = 1, .expected_transport_epoch = 1, .new_transport_epoch = 2, .install_frame = 384, .old_groups = groups(&.{source}), .replacement = replacement });
    const block = try rig.block(&.{rig.command(rig.plan(), 0, 0, 384, 2, .{ .resident_restore = .{ .transaction = ticket } })});
    try rig.submit(block);
    try rig.tick();
    rig.to(385);
    const result = (try rig.control.pollResidentTransaction(ticket)).?;
    try t.expectEqual(.rejected, result.outcome);
    try t.expectEqual(.invalid_state, result.reason);
    try t.expectEqual(@as(u64, 1), rig.control.scheduled.transport_epoch);
    var pcm: [1]f32 = undefined;
    rig.render(&pcm);
    try t.expectApproxEqAbs(@as(f32, 0.25), pcm[0], 0.0001);
    try rig.control.acknowledgeResidentTransaction(ticket);
    try rig.control.releaseSchedule(block);
    try rig.close();
}

test "resident restore rejects independent SFX ledger between immutable blocks" {
    const rig = try Rig.create();
    const sfx_instance = try rig.control.reserveInstance();
    const plan_id = rig.plan();
    const first = rig.command(plan_id, 0, 0, 128, 1, .{ .play = .{ .instance = sfx_instance, .owner = &rig.sfx, .params = .{ .loop = true } } });
    const first_block = try rig.control.prepareSchedulePart(128, 129, &.{first}, 2);
    const ledger = try rig.control.schedulePlan(first_block);
    try rig.submit(first_block);
    try rig.tick();
    rig.to(192);
    try rig.control.releaseSchedule(first_block);
    try t.expectEqual(@as(u16, 0), (try rig.control.scheduled.getPlan(ledger)).block_refs);
    try t.expectError(error.UnsupportedOperation, rig.control.prepareResidentRestore(.{ .bank_generation = 1, .expected_transport_epoch = 1, .new_transport_epoch = 2, .install_frame = 384 }));
    try t.expectEqual(tx.State.free, rig.control.resident_transaction_slot.state.load(.acquire));
    const last = rig.command(plan_id, 1, 1, 384, 1, .{ .stop = .{ .instance = sfx_instance, .fade_frames = 0 } });
    const last_block = try rig.control.prepareSchedulePart(384, 385, &.{last}, 2);
    try rig.submit(last_block);
    try rig.tick();
    rig.to(385);
    try t.expectEqual(.success, (try rig.control.scheduleResult(last_block)).?.receipts[0].result);
    try rig.control.releaseSchedule(last_block);
    try rig.close();
}

test "resident transactions cannot advance retained old-plan fence before preflight" {
    const rig = try Rig.create();
    const source = try rig.group(false, 0, 0);
    const target = try rig.group(true, 0, 0);
    const old_id = rig.plan();
    const old = try rig.block(&.{ rig.command(old_id, 0, 0, 128, 1, .{ .group_start = .{ .group = source } }), rig.command(old_id, 1, 1, 640, 1, .{ .group_stop = .{ .group = source, .release_frames = 0 } }), rig.command(old_id, 1, 2, 640, 1, .{ .group_start = .{ .group = target } }) });
    const old_plan = try rig.control.schedulePlan(old);
    try rig.submit(old);
    try rig.tick();
    rig.to(192);
    const capture = try rig.control.prepareResidentCapture(.{ .bank_generation = 1, .transport_epoch = 1, .groups = groups(&.{ source, target }), .plan = old_plan });
    var alias = rig.command(old_id, 0, 3, 384, 1, .{ .resident_capture = .{ .transaction = capture } });
    alias.identity.token.plan_epoch = @enumFromInt(2);
    try t.expectError(error.InvalidState, rig.block(&.{alias}));
    _ = try rig.control.cancelResidentTransaction(capture);
    try rig.control.acknowledgeResidentTransaction(capture);
    const replacement = try rig.group(true, 7, 3);
    const restore = try rig.control.prepareResidentRestore(.{ .bank_generation = 1, .expected_transport_epoch = 1, .new_transport_epoch = 2, .install_frame = 384, .old_groups = groups(&.{ source, target }), .old_plan = old_plan, .replacement = replacement });
    alias = rig.command(old_id, 0, 4, 384, 2, .{ .resident_restore = .{ .transaction = restore } });
    alias.identity.token.plan_epoch = @enumFromInt(2);
    try t.expectError(error.InvalidState, rig.block(&.{alias}));
    // A separately fresh plan can publish, but genuine pin failure still must
    // leave the old future target phase executable under its unchanged fence.
    const fresh = try rig.block(&.{rig.command(rig.plan(), 0, 0, 384, 2, .{ .resident_restore = .{ .transaction = restore } })});
    try rig.submit(fresh);
    try rig.tick();
    const refs = rig.other.references.swap(std.math.maxInt(u32), .acq_rel);
    rig.to(385);
    rig.other.references.store(refs, .release);
    try t.expectEqual(.target_not_resident, (try rig.control.pollResidentTransaction(restore)).?.reason);
    try rig.control.acknowledgeResidentTransaction(restore);
    try rig.control.releaseSchedule(fresh);
    rig.to(641);
    const old_result = (try rig.control.scheduleResult(old)).?;
    for (old_result.receipts[0..old_result.count]) |receipt| try t.expectEqual(.success, receipt.result);
    try t.expectEqual(@as(u16, 2), (try rig.control.scheduled.getPlan(old_plan)).executed_count.load(.acquire));
    var pcm: [1]f32 = undefined;
    rig.render(&pcm);
    try t.expectApproxEqAbs(@as(f32, 0.5), pcm[0], 0.0001);
    try rig.control.releaseSchedule(old);
    try rig.close();
}

test "resident capture observes pending initial entry before first musical phase" {
    const rig = try Rig.create();
    const source = try rig.group(false, 0, 0);
    const initial = try rig.block(&.{rig.command(rig.plan(), 0, 0, 128, 1, .{ .group_start = .{ .group = source } })});
    const plan = try rig.control.schedulePlan(initial);
    try rig.submit(initial);
    try rig.tick();
    rig.to(32);
    const ticket = try rig.control.prepareResidentCapture(.{ .bank_generation = 1, .transport_epoch = 1, .groups = groups(&.{source}), .plan = plan });
    const frontier = try rig.control.residentCaptureFrame();
    try t.expectEqual(@as(u64, 32), frontier);
    const capture = try rig.block(&.{rig.command(rig.plan(), 0, 0, frontier, 1, .{ .resident_capture = .{ .transaction = ticket } })});
    try rig.submit(capture);
    try rig.tick();
    rig.to(192);
    const result = (try rig.control.pollResidentTransaction(ticket)).?;
    try t.expectEqual(.executed, result.outcome);
    try t.expectEqual(@as(u64, 32), result.frame);
    try t.expectEqual(@as(u16, 0), result.executed_prefix_count);
    try t.expect(result.physical == null);
    // Initial target executes afterward; late collection cannot leak it into capture.
    try t.expectEqual(.success, (try rig.control.scheduleResult(initial)).?.receipts[0].result);
    try rig.control.acknowledgeResidentTransaction(ticket);
    try rig.control.releaseSchedule(capture);
    try rig.control.releaseSchedule(initial);
    try rig.close();
}

test "resident restore replacement cannot be started again by its immutable suffix" {
    const rig = try Rig.create();
    const replacement = try rig.group(true, 3, 4);
    const ticket = try rig.control.prepareResidentRestore(.{ .bank_generation = 1, .expected_transport_epoch = 1, .new_transport_epoch = 2, .install_frame = 128, .replacement = replacement });
    const plan = rig.plan();
    const invalid = [_]rt.ScheduledCommand{ rig.command(plan, 0, 0, 128, 2, .{ .resident_restore = .{ .transaction = ticket } }), rig.command(plan, 1, 1, 256, 2, .{ .group_start = .{ .group = replacement } }) };
    try t.expectError(error.DuplicateInstance, rig.block(&invalid));
    try t.expectEqual(tx.State.prepared, rig.control.resident_transaction_slot.state.load(.acquire));
    try t.expectEqual(@as(u64, 1), rig.control.scheduled.transport_epoch);
    const valid = try rig.block(invalid[0..1]);
    try rig.submit(valid);
    try rig.tick();
    rig.to(129);
    try t.expectEqual(.executed, (try rig.control.pollResidentTransaction(ticket)).?.outcome);
    try rig.control.acknowledgeResidentTransaction(ticket);
    try rig.control.releaseSchedule(valid);
    try rig.close();
}

test "resident capture maximum frame rejects without overflow or leaked descriptor" {
    const rig = try Rig.create();
    const ticket = try rig.control.prepareResidentCapture(.{ .bank_generation = 1, .transport_epoch = 1 });
    const command = rig.command(rig.plan(), 0, 0, std.math.maxInt(u64), 1, .{ .resident_capture = .{ .transaction = ticket } });
    try t.expectError(error.UnsafeFrameRange, rig.control.prepareSchedule(std.math.maxInt(u64), 0, &.{command}));
    try t.expectEqual(tx.State.prepared, rig.control.resident_transaction_slot.state.load(.acquire));
    _ = try rig.control.cancelResidentTransaction(ticket);
    try rig.control.acknowledgeResidentTransaction(ticket);
    try rig.close();
}

const Mutation = enum { authored, group_gain, layer_gain, loop };
fn captureGainProfile(mutation: Mutation) !void {
    const rig = try Rig.create();
    const source = try rig.control.prepareMusicGroup(.{ .segment = 11, .generation = 1, .layout = ch.mono, .gain = 0.75, .ramp_frames = 16, .loop = .{ .start = 0, .end = 256 }, .layers = &.{.{ .owner = &rig.owner, .layout = ch.mono, .generation = 1, .gain = 0.5 }} }, ch.mono, 48000);
    const initial = try rig.block(&.{rig.command(rig.plan(), 0, 0, 128, 1, .{ .group_start = .{ .group = source } })});
    try rig.submit(initial);
    try rig.tick();
    rig.to(192);
    try rig.control.releaseSchedule(initial);
    if (mutation != .authored) {
        const payload: rt.ScheduledPayload = switch (mutation) {
            .authored => unreachable,
            .group_gain => .{ .group_gain = .{ .group = source, .gain = 0.5, .ramp_frames = 16 } },
            .layer_gain => .{ .group_layer_gain = .{ .group = source, .layer = 0, .gain = 0.25, .ramp_frames = 16 } },
            .loop => .{ .group_loop = .{ .group = source, .loop = .{ .start = 0, .end = 128 } } },
        };
        const change = try rig.block(&.{rig.command(rig.plan(), 0, 0, 384, 1, payload)});
        try rig.submit(change);
        try rig.tick();
        rig.to(416);
        try t.expectEqual(.success, (try rig.control.scheduleResult(change)).?.receipts[0].result);
        try rig.control.releaseSchedule(change);
    }
    var before: [1]f32 = undefined;
    rig.render(&before);
    const ticket = try rig.control.prepareResidentCapture(.{ .bank_generation = 1, .transport_epoch = 1, .groups = groups(&.{source}) });
    const frame = try rig.control.residentCaptureFrame();
    const capture = try rig.block(&.{rig.command(rig.plan(), 0, 0, frame, 1, .{ .resident_capture = .{ .transaction = ticket } })});
    try rig.submit(capture);
    try rig.tick();
    var after: [1]f32 = undefined;
    rig.render(&after);
    const result = (try rig.control.pollResidentTransaction(ticket)).?;
    if (mutation == .authored) {
        try t.expectEqual(.executed, result.outcome);
        try t.expectApproxEqAbs(@as(f32, 0.09375), after[0], 0.0001);
    } else {
        try t.expectEqual(.rejected, result.outcome);
        try t.expectEqual(.unsupported_operation, result.reason);
    }
    try t.expectEqual(before[0], after[0]);
    try t.expectEqual(@as(u64, 1), rig.control.scheduled.transport_epoch);
    try rig.control.acknowledgeResidentTransaction(ticket);
    try rig.control.releaseSchedule(capture);
    try rig.close();
}
test "resident capture accepts exact completed authored nondefault gains" {
    try captureGainProfile(.authored);
}
test "resident capture rejects completed raw group gain without touching PCM" {
    try captureGainProfile(.group_gain);
}
test "resident capture rejects completed raw layer gain without touching PCM" {
    try captureGainProfile(.layer_gain);
}
test "resident capture rejects raw loop bounds without touching PCM" {
    try captureGainProfile(.loop);
}

test "resident restore rejects replacement entry envelope outside steady snapshot profile" {
    const rig = try Rig.create();
    const replacement = try rig.control.prepareMusicGroup(.{ .segment = 22, .generation = 1, .layout = ch.mono, .gain = 0.75, .ramp_frames = 16, .loop = .{ .start = 0, .end = 256 }, .layers = &.{.{ .owner = &rig.other, .layout = ch.mono, .generation = 1, .gain = 0.5 }} }, ch.mono, 48000);
    try t.expectError(error.UnsupportedOperation, rig.control.prepareResidentRestore(.{ .bank_generation = 1, .expected_transport_epoch = 1, .new_transport_epoch = 2, .install_frame = 128, .replacement = replacement }));
    try t.expectEqual(tx.State.free, rig.control.resident_transaction_slot.state.load(.acquire));
    try rig.close();
}

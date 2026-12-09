//! Lower resident reload gate only: generation/transport swap, authenticated
//! replacement and unchanged old PCM/plan on rejection. No device or full bank
//! migration/rollback acceptance is implied by these production-renderer tests.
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
    source_owner: rt.SampleOwner,
    old_target_owner: rt.SampleOwner,
    replacement_owner: rt.SampleOwner,
    sfx_owner: rt.SampleOwner,
    source_samples: [256]f32 = @splat(0.25),
    old_target_samples: [256]f32 = @splat(0.375),
    replacement_samples: [256]f32 = @splat(0.5),
    sfx_samples: [256]f32 = @splat(0.125),
    next_plan: u64 = 1,
    const Pending = struct { source: rt.GroupHandle, target: rt.GroupHandle, block: rt.scheduler.Handle, plan: rt.scheduler.Handle, plan_id: u64 };

    fn create() !*Rig {
        const self = try a.create(Rig);
        errdefer a.destroy(self);
        const control = try rt.ControlRuntime.create(a);
        errdefer a.destroy(control);
        const renderer = try a.create(rt.RuntimeRenderer);
        errdefer a.destroy(renderer);
        self.* = .{ .control = control, .renderer = renderer, .source_owner = undefined, .old_target_owner = undefined, .replacement_owner = undefined, .sfx_owner = undefined };
        self.source_owner = try rt.SampleOwner.init(&self.source_samples);
        self.old_target_owner = try rt.SampleOwner.init(&self.old_target_samples);
        self.replacement_owner = try rt.SampleOwner.init(&self.replacement_samples);
        self.sfx_owner = try rt.SampleOwner.init(&self.sfx_samples);
        renderer.* = try rt.RuntimeRenderer.initWithLayout(control, 48000, ch.mono);
        return self;
    }
    fn group(self: *Rig, owner: *rt.SampleOwner, generation: u64, cursor: u64, sample_rate: u32) !rt.GroupHandle {
        return self.control.prepareMusicGroup(.{ .segment = generation * 10 + 1, .generation = generation, .layout = ch.mono, .segment_frames = 256, .start_cursor = cursor, .start_loop_epoch = 3, .loop = .{ .start = 0, .end = 256 }, .layers = &.{.{ .owner = owner, .layout = ch.mono, .sample_rate = sample_rate, .generation = generation }} }, ch.mono, sample_rate);
    }
    fn planId(self: *Rig) u64 {
        defer self.next_plan += 1;
        return self.next_plan;
    }
    fn command(_: *Rig, plan_id: u64, phase: u32, ordinal: u64, at: u64, generation: u64, epoch: u64, payload: rt.ScheduledPayload) rt.ScheduledCommand {
        return .{ .identity = .{ .command_id = plan_id * 100 + ordinal + 1, .token = .{ .context = @enumFromInt(1), .transport_epoch = @enumFromInt(epoch), .plan_id = @enumFromInt(plan_id), .plan_epoch = @enumFromInt(1), .phase_id = @enumFromInt(phase + 1), .asset_generation = @enumFromInt(generation) }, .phase_order = phase, .execute_frame = at, .group_id = plan_id * 100 + phase + 1 }, .payload = payload };
    }
    fn block(self: *Rig, commands: []const rt.ScheduledCommand) !rt.scheduler.Handle {
        return self.control.prepareSchedule(commands[0].identity.execute_frame, commands[commands.len - 1].identity.execute_frame + 1, commands);
    }
    fn tick(self: *Rig) !void {
        _ = try self.control.controlTick(rt.max_control_drain);
    }
    fn submit(self: *Rig, block_handle: rt.scheduler.Handle) !void {
        try self.control.submitSchedule(block_handle);
        try self.tick();
    }
    fn render(self: *Rig, pcm: []f32) void {
        self.renderer.render(pcm, @intCast(pcm.len), 1);
    }
    fn to(self: *Rig, frame: u64) void {
        var pcm: [64]f32 = undefined;
        while (self.renderer.renderFrame() < frame) self.render(pcm[0..@min(pcm.len, frame - self.renderer.renderFrame())]);
    }
    fn pending(self: *Rig) !Pending {
        const source = try self.group(&self.source_owner, 1, 0, 48000);
        const target = try self.group(&self.old_target_owner, 1, 0, 48000);
        const plan_id = self.planId();
        const block_handle = try self.block(&.{ self.command(plan_id, 0, 0, 128, 1, 1, .{ .group_start = .{ .group = source } }), self.command(plan_id, 1, 1, 640, 1, 1, .{ .group_stop = .{ .group = source, .release_frames = 0 } }), self.command(plan_id, 1, 2, 640, 1, 1, .{ .group_start = .{ .group = target } }) });
        const ledger = try self.control.schedulePlan(block_handle);
        try self.submit(block_handle);
        self.to(192);
        return .{ .source = source, .target = target, .block = block_handle, .plan = ledger, .plan_id = plan_id };
    }
    fn close(self: *Rig) !void {
        try self.control.submitShutdown();
        try self.tick();
        self.to(self.renderer.renderFrame() + 128);
        try self.tick();
        try self.control.destroy();
        for ([_]*rt.SampleOwner{ &self.source_owner, &self.old_target_owner, &self.replacement_owner, &self.sfx_owner }) |owner| {
            owner.retire();
            try t.expect(owner.canDestroy());
        }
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
fn descriptor(old: Rig.Pending, replacement: rt.GroupHandle, target: u64) tx.RestoreDesc {
    return .{ .bank_generation = target, .expected_bank_generation = 1, .expected_transport_epoch = 1, .new_transport_epoch = 2, .install_frame = 384, .old_groups = groups(&.{ old.source, old.target }), .old_plan = old.plan, .replacement = replacement };
}

test "resident reload swaps both identities at exact PCM gate and old receipts keep original identity" {
    const rig = try Rig.create();
    const old = try rig.pending();
    const sfx = try rig.control.reserveInstance();
    try rig.control.submitPlay(.{ .instance = sfx, .owner = &rig.sfx_owner, .params = .{ .loop = true } });
    try rig.tick();
    const replacement = try rig.group(&rig.replacement_owner, 2, 7, 48000);
    const suffix = try rig.group(&rig.source_owner, 2, 0, 48000);
    const ticket = try rig.control.prepareResidentRestore(descriptor(old, replacement, 2));
    const new_id = rig.planId();
    const reload = try rig.block(&.{ rig.command(new_id, 0, 0, 384, 2, 2, .{ .resident_restore = .{ .transaction = ticket } }), rig.command(new_id, 1, 1, 576, 2, 2, .{ .group_stop = .{ .group = replacement, .release_frames = 0 } }), rig.command(new_id, 1, 2, 576, 2, 2, .{ .group_start = .{ .group = suffix } }) });
    try rig.submit(reload);
    rig.to(383);
    var pcm: [1]f32 = undefined;
    rig.render(&pcm);
    try t.expectApproxEqAbs(@as(f32, 0.375), pcm[0], 0.0001);
    try t.expectEqual(@as(u64, 1), rig.control.scheduled.asset_generation);
    try t.expectEqual(@as(u64, 1), rig.control.scheduled.transport_epoch);
    try t.expect((try rig.control.pollResidentTransaction(ticket)) == null);
    rig.render(&pcm);
    try t.expectApproxEqAbs(@as(f32, 0.625), pcm[0], 0.0001);
    const result = (try rig.control.pollResidentTransaction(ticket)).?;
    try t.expectEqual(.executed, result.outcome);
    try t.expectEqual(@as(u64, 384), result.frame);
    try t.expectEqual(@as(u64, 1), result.previous_bank_generation);
    try t.expectEqual(@as(u64, 1), result.previous_transport_epoch);
    try t.expectEqual(@as(u64, 2), result.bank_generation);
    try t.expectEqual(@as(u64, 2), result.transport_epoch);
    try t.expectEqual(@as(u64, 2), rig.control.scheduled.asset_generation);
    try t.expectEqual(@as(u64, 2), rig.control.scheduled.transport_epoch);
    try t.expect(result.physical.?.group.eql(replacement));
    try t.expectEqual(@as(u64, 7), result.physical.?.cursor);
    try t.expectEqual(@as(u64, 3), result.physical.?.loop_epoch);
    try t.expectEqual(@as(u16, 1), result.executed_prefix_count);
    try t.expectEqual(@as(u64, 128), result.executed_frames[0]);
    const old_result = (try rig.control.scheduleResult(old.block)).?;
    try t.expectEqual(@as(u16, 3), old_result.count);
    for (old_result.receipts[0..old_result.count], 0..) |receipt, i| {
        try t.expectEqual(old.plan_id, receipt.plan_id);
        try t.expectEqual(@as(u64, 1), receipt.asset_generation);
        try t.expectEqual(@as(u64, 1), receipt.transport_epoch);
        try t.expectEqual(@as(@TypeOf(receipt.result), if (i == 0) .success else .cancelled), receipt.result);
    }
    try rig.control.acknowledgeResidentTransaction(ticket);
    rig.to(700);
    const new_result = (try rig.control.scheduleResult(reload)).?;
    for (new_result.receipts[0..new_result.count]) |receipt| {
        try t.expectEqual(.success, receipt.result);
        try t.expectEqual(@as(u64, 2), receipt.asset_generation);
        try t.expectEqual(@as(u64, 2), receipt.transport_epoch);
    }
    rig.render(&pcm);
    try t.expectApproxEqAbs(@as(f32, 0.375), pcm[0], 0.0001);
    try rig.control.releaseSchedule(old.block);
    try rig.control.releaseSchedule(reload);
    try rig.close();
}

test "resident reload extension preserves omitted same-generation restore" {
    const rig = try Rig.create();
    const old = try rig.pending();
    const replacement = try rig.group(&rig.replacement_owner, 1, 9, 48000);
    var desc = descriptor(old, replacement, 1);
    desc.expected_bank_generation = null;
    const ticket = try rig.control.prepareResidentRestore(desc);
    const reload = try rig.block(&.{rig.command(rig.planId(), 0, 0, 384, 1, 2, .{ .resident_restore = .{ .transaction = ticket } })});
    try rig.submit(reload);
    rig.to(385);
    const result = (try rig.control.pollResidentTransaction(ticket)).?;
    try t.expectEqual(.executed, result.outcome);
    try t.expectEqual(@as(u64, 1), result.previous_bank_generation);
    try t.expectEqual(@as(u64, 1), result.bank_generation);
    try t.expectEqual(@as(u64, 1), result.previous_transport_epoch);
    try t.expectEqual(@as(u64, 2), result.transport_epoch);
    try t.expectEqual(@as(u64, 9), result.physical.?.cursor);
    var pcm: [1]f32 = undefined;
    rig.render(&pcm);
    try t.expectApproxEqAbs(@as(f32, 0.5), pcm[0], 0.0001);
    try rig.control.acknowledgeResidentTransaction(ticket);
    try rig.control.releaseSchedule(old.block);
    try rig.control.releaseSchedule(reload);
    try rig.close();
}

const Failure = enum { descriptor_source, descriptor_target, command_hash, token_asset, token_epoch, prepared_asset, source_asset, source_generation_changed, source_epoch_changed, owner_pin, cursor, sample_rate };
fn rejectedReplacement(failure: Failure) !void {
    const rig = try Rig.create();
    const old = try rig.pending();
    const replacement = try rig.group(&rig.replacement_owner, 2, 7, if (failure == .sample_rate) 44100 else 48000);
    const ticket = try rig.control.prepareResidentRestore(descriptor(old, replacement, 2));
    const reload = try rig.block(&.{rig.command(rig.planId(), 0, 0, 384, 2, 2, .{ .resident_restore = .{ .transaction = ticket } })});
    try rig.submit(reload);
    rig.to(384);
    const command = &(try rig.control.scheduled.get(reload)).block.commands[0];
    const desc = &rig.control.resident_transaction_slot.desc.restore;
    const saved_desc = desc.*;
    const references = rig.replacement_owner.references.load(.acquire);
    // Deliberately corrupt immutable gate inputs, or advance source authority,
    // at a stopped single-threaded test seam. Restore mutations before cleanup.
    switch (failure) {
        .descriptor_source => desc.expected_bank_generation = 3,
        .descriptor_target => desc.bank_generation = 3,
        .command_hash => command.payload.resident_restore.content_hash[0] ^= 1,
        .token_asset => command.identity.token.asset_generation = @enumFromInt(3),
        .token_epoch => command.identity.token.transport_epoch = @enumFromInt(3),
        .prepared_asset => rig.control.prepared_groups[replacement.index].prepared.generation = 3,
        .source_asset => rig.control.prepared_groups[old.source.index].prepared.generation = 3,
        .source_generation_changed => rig.control.scheduled.asset_generation = 9,
        .source_epoch_changed => rig.control.scheduled.transport_epoch = 9,
        .owner_pin => rig.replacement_owner.references.store(std.math.maxInt(u32), .release),
        .cursor => rig.control.prepared_groups[replacement.index].prepared.start_cursor = 256,
        .sample_rate => {},
    }
    const expected_generation = rig.control.scheduled.asset_generation;
    const expected_epoch = rig.control.scheduled.transport_epoch;
    const old_physical = rig.renderer.musicGroup(old.source).?.*;
    var pcm: [1]f32 = undefined;
    rig.render(&pcm);
    if (failure == .owner_pin) rig.replacement_owner.references.store(references, .release);
    try t.expectApproxEqAbs(@as(f32, 0.25), pcm[0], 0.0001);
    const result = (try rig.control.pollResidentTransaction(ticket)).?;
    try t.expectEqual(.rejected, result.outcome);
    try t.expectEqual(switch (failure) {
        .token_asset, .prepared_asset, .source_asset, .source_generation_changed => rt.scheduler.trace.Reason.stale_asset_generation,
        .source_epoch_changed => .stale_epoch,
        .owner_pin => .target_not_resident,
        else => .invalid_state,
    }, result.reason);
    try t.expectEqual(expected_generation, rig.control.scheduled.asset_generation);
    try t.expectEqual(expected_epoch, rig.control.scheduled.transport_epoch);
    const surviving = rig.renderer.musicGroup(old.source).?;
    try t.expectEqual(old_physical.state, surviving.state);
    try t.expectEqual(old_physical.cursor + 1, surviving.cursor);
    try t.expectEqual(old_physical.loop_epoch, surviving.loop_epoch);
    try t.expectEqual(old_physical.paused, surviving.paused);
    try t.expectEqual(old_physical.mutation_epoch, surviving.mutation_epoch);
    try t.expectEqual(old_physical.source_incarnation, surviving.source_incarnation);
    const old_ledger = try rig.control.scheduled.getPlan(old.plan);
    try t.expect(!old_ledger.cancelled.load(.acquire));
    try t.expectEqual(@as(u16, 1), old_ledger.executed_count.load(.acquire));
    // The gate leaves the source cursor/pause/PCM untouched, not merely its
    // metadata. Its previously acquired future phase must remain executable.
    desc.* = saved_desc;
    rig.control.prepared_groups[replacement.index].prepared.generation = 2;
    rig.control.prepared_groups[replacement.index].prepared.start_cursor = 7;
    rig.control.prepared_groups[old.source.index].prepared.generation = 1;
    rig.control.scheduled.asset_generation = 1;
    rig.control.scheduled.transport_epoch = 1;
    try rig.control.acknowledgeResidentTransaction(ticket);
    try rig.control.releaseSchedule(reload);
    rig.to(641);
    const old_result = (try rig.control.scheduleResult(old.block)).?;
    for (old_result.receipts[0..old_result.count]) |receipt| try t.expectEqual(.success, receipt.result);
    rig.render(&pcm);
    try t.expectApproxEqAbs(@as(f32, 0.375), pcm[0], 0.0001);
    try rig.control.releaseSchedule(old.block);
    try rig.close();
}

test "resident reload authenticates forged source descriptor before old cancellation" {
    try rejectedReplacement(.descriptor_source);
}
test "resident reload authenticates forged target descriptor before old cancellation" {
    try rejectedReplacement(.descriptor_target);
}
test "resident reload rejects forged command descriptor hash" {
    try rejectedReplacement(.command_hash);
}
test "resident reload rejects forged target asset token before old cancellation" {
    try rejectedReplacement(.token_asset);
}
test "resident reload rejects forged target transport token before old cancellation" {
    try rejectedReplacement(.token_epoch);
}
test "resident reload rejects wrong prepared replacement generation atomically" {
    try rejectedReplacement(.prepared_asset);
}
test "resident reload rechecks old group generation at actual render gate" {
    try rejectedReplacement(.source_asset);
}
test "resident reload rechecks source generation at actual render gate" {
    try rejectedReplacement(.source_generation_changed);
}
test "resident reload rechecks source transport at actual render gate" {
    try rejectedReplacement(.source_epoch_changed);
}
test "resident reload owner pin failure leaves old PCM and future plan executable" {
    try rejectedReplacement(.owner_pin);
}
test "resident reload invalid replacement cursor leaves old PCM and plan untouched" {
    try rejectedReplacement(.cursor);
}
test "resident reload invalid replacement sample rate leaves old PCM and plan untouched" {
    try rejectedReplacement(.sample_rate);
}

test "resident reload optional expected generation is authenticated exactly" {
    const rig = try Rig.create();
    var desc: tx.RestoreDesc = .{ .bank_generation = 1, .expected_transport_epoch = 1, .new_transport_epoch = 2, .install_frame = 128 };
    const omitted = try rig.control.prepareResidentRestore(desc);
    const omitted_hash = try rig.control.residentTransactionHash(omitted);
    _ = try rig.control.cancelResidentTransaction(omitted);
    try rig.control.acknowledgeResidentTransaction(omitted);
    desc.expected_bank_generation = 1;
    const explicit = try rig.control.prepareResidentRestore(desc);
    const explicit_hash = try rig.control.residentTransactionHash(explicit);
    try t.expect(!std.mem.eql(u8, &omitted_hash, &explicit_hash));
    _ = try rig.control.cancelResidentTransaction(explicit);
    try rig.control.acknowledgeResidentTransaction(explicit);
    try rig.close();
}

test "resident reload preparation checks source and target generation separately" {
    const rig = try Rig.create();
    const old = try rig.pending();
    const replacement = try rig.group(&rig.replacement_owner, 2, 7, 48000);
    var desc = descriptor(old, replacement, 2);
    desc.expected_bank_generation = null;
    try t.expectError(error.InvalidState, rig.control.prepareResidentRestore(desc));
    desc = descriptor(old, old.target, 2);
    try t.expectError(error.StaleAssetGeneration, rig.control.prepareResidentRestore(desc));
    try t.expectEqual(tx.State.free, rig.control.resident_transaction_slot.state.load(.acquire));
    rig.to(700);
    try rig.control.releaseSchedule(old.block);
    try rig.close();
}

const SourceMutation = enum { group_gain, layer_gain, loop, paused, seek };
fn sourceProfile(mutation: SourceMutation, cross_generation: bool) !void {
    const rig = try Rig.create();
    const old = try rig.pending();
    const payload: rt.ScheduledPayload = switch (mutation) {
        .group_gain => .{ .group_gain = .{ .group = old.source, .gain = 0.5, .ramp_frames = 16 } },
        .layer_gain => .{ .group_layer_gain = .{ .group = old.source, .layer = 0, .gain = 0.5, .ramp_frames = 16 } },
        .loop => .{ .group_loop = .{ .group = old.source, .loop = .{ .start = 0, .end = 128 } } },
        .paused => .{ .group_pause = .{ .group = old.source, .paused = true } },
        .seek => .{ .group_seek = .{ .group = old.source, .cursor = 31 } },
    };
    const change = try rig.block(&.{rig.command(rig.planId(), 0, 0, 384, 1, 1, payload)});
    try rig.submit(change);
    rig.to(416);
    try t.expectEqual(.success, (try rig.control.scheduleResult(change)).?.receipts[0].result);
    try rig.control.releaseSchedule(change);
    const generation: u64 = if (cross_generation) 2 else 1;
    const replacement = try rig.group(&rig.replacement_owner, generation, 7, 48000);
    var desc = descriptor(old, replacement, generation);
    if (!cross_generation) desc.expected_bank_generation = null;
    desc.install_frame = 576;
    const ticket = try rig.control.prepareResidentRestore(desc);
    const reload = try rig.block(&.{rig.command(rig.planId(), 0, 0, 576, generation, 2, .{ .resident_restore = .{ .transaction = ticket } })});
    try rig.submit(reload);
    rig.to(575);
    var before: [1]f32 = undefined;
    rig.render(&before);
    const original = rig.renderer.musicGroup(old.source).?.*;
    var after: [1]f32 = undefined;
    rig.render(&after);
    const result = (try rig.control.pollResidentTransaction(ticket)).?;
    if (cross_generation) {
        try t.expectEqual(.rejected, result.outcome);
        try t.expectEqual(.unsupported_operation, result.reason);
        try t.expectEqual(before[0], after[0]);
        try t.expectApproxEqAbs(@as(f32, switch (mutation) {
            .group_gain, .layer_gain => 0.125,
            .loop, .seek => 0.25,
            .paused => 0,
        }), after[0], 0.0001);
        try t.expectEqual(@as(u64, 1), rig.control.scheduled.asset_generation);
        try t.expectEqual(@as(u64, 1), rig.control.scheduled.transport_epoch);
        const surviving = rig.renderer.musicGroup(old.source).?;
        try t.expectEqual(original.state, surviving.state);
        try t.expectEqual(original.cursor + @as(u64, if (original.paused) 0 else 1), surviving.cursor);
        try t.expectEqual(original.loop_epoch, surviving.loop_epoch);
        try t.expectEqual(original.paused, surviving.paused);
        try t.expectEqual(original.gain_current, surviving.gain_current);
        try t.expectEqual(original.layers[0].gain_current, surviving.layers[0].gain_current);
        try t.expectEqual(original.mutation_epoch, surviving.mutation_epoch);
        try t.expectEqual(original.source_incarnation, surviving.source_incarnation);
        try t.expect(std.meta.eql(original.loop, surviving.loop));
        const ledger = try rig.control.scheduled.getPlan(old.plan);
        try t.expect(!ledger.cancelled.load(.acquire));
        try t.expectEqual(@as(u16, 1), ledger.executed_count.load(.acquire));
    } else {
        try t.expectEqual(.executed, result.outcome);
        try t.expectEqual(@as(u64, 1), result.previous_bank_generation);
        try t.expectEqual(@as(u64, 1), result.bank_generation);
        try t.expectEqual(@as(u64, 2), result.transport_epoch);
        try t.expectApproxEqAbs(@as(f32, 0.5), after[0], 0.0001);
    }
    try rig.control.acknowledgeResidentTransaction(ticket);
    try rig.control.releaseSchedule(reload);
    rig.to(641);
    if (cross_generation) {
        const old_result = (try rig.control.scheduleResult(old.block)).?;
        for (old_result.receipts[0..old_result.count]) |receipt| try t.expectEqual(.success, receipt.result);
        rig.render(&after);
        try t.expectApproxEqAbs(@as(f32, 0.375), after[0], 0.0001);
    }
    try rig.control.releaseSchedule(old.block);
    try rig.close();
}

test "resident reload rejects completed raw source group gain preserving PCM and old plan" {
    try sourceProfile(.group_gain, true);
}
test "resident reload rejects completed raw source layer gain preserving PCM and old plan" {
    try sourceProfile(.layer_gain, true);
}
test "resident reload rejects raw source loop preserving physical state and old plan" {
    try sourceProfile(.loop, true);
}
test "resident reload rejects paused source preserving its frozen cursor and old plan" {
    try sourceProfile(.paused, true);
}
test "resident reload rejects completed raw source seek without rewinding actual playback" {
    try sourceProfile(.seek, true);
}
test "resident reload steady source restriction leaves legacy same-generation restore unchanged" {
    for (std.enums.values(SourceMutation)) |mutation| try sourceProfile(mutation, false);
}

test "resident reload requires one live source at the actual replacement gate" {
    const rig = try Rig.create();
    const replacement = try rig.group(&rig.replacement_owner, 2, 7, 48000);
    const ticket = try rig.control.prepareResidentRestore(.{ .bank_generation = 2, .expected_bank_generation = 1, .expected_transport_epoch = 1, .new_transport_epoch = 2, .install_frame = 128, .replacement = replacement });
    const reload = try rig.block(&.{rig.command(rig.planId(), 0, 0, 128, 2, 2, .{ .resident_restore = .{ .transaction = ticket } })});
    try rig.submit(reload);
    rig.to(128);
    var pcm: [1]f32 = undefined;
    rig.render(&pcm);
    try t.expectEqual(@as(f32, 0), pcm[0]);
    const result = (try rig.control.pollResidentTransaction(ticket)).?;
    try t.expectEqual(.rejected, result.outcome);
    try t.expectEqual(.unsupported_operation, result.reason);
    try t.expectEqual(@as(u64, 1), rig.control.scheduled.asset_generation);
    try t.expectEqual(@as(u64, 1), rig.control.scheduled.transport_epoch);
    try t.expect(rig.renderer.musicGroup(replacement) == null);
    try rig.control.acknowledgeResidentTransaction(ticket);
    try rig.control.releaseSchedule(reload);
    try rig.close();
}

fn scheduleExclusion(cross_generation: bool) !void {
    const rig = try Rig.create();
    const old = try rig.pending();
    const generation: u64 = if (cross_generation) 2 else 1;
    const replacement = try rig.group(&rig.replacement_owner, generation, 7, 48000);
    const target = try rig.group(&rig.old_target_owner, generation, 0, 48000);
    var desc = descriptor(old, replacement, generation);
    if (!cross_generation) desc.expected_bank_generation = null;
    const ticket = try rig.control.prepareResidentRestore(desc);
    const new_id = rig.planId();
    const install = rig.command(new_id, 0, 0, 384, generation, 2, .{ .resident_restore = .{ .transaction = ticket } });
    const reload = try rig.control.prepareSchedulePart(384, 385, &.{install}, 2);
    const suffix = [_]rt.ScheduledCommand{ rig.command(new_id, 1, 1, 576, generation, 2, .{ .group_stop = .{ .group = replacement, .release_frames = 0 } }), rig.command(new_id, 1, 2, 576, generation, 2, .{ .group_start = .{ .group = target } }) };
    var suffix_block: ?rt.scheduler.Handle = null;
    if (cross_generation) {
        const refs = rig.control.prepared_groups[target.index].references;
        const latest_id = rig.control.scheduled.latest_plan_id;
        // Even the exact candidate token cannot authorize another immutable
        // block while its cross-generation descriptor remains unacknowledged.
        try t.expectError(error.ResidentTransactionBusy, rig.control.prepareSchedulePart(576, 577, &suffix, 2));
        const foreign = rig.command(rig.planId(), 0, 0, 576, generation, 2, .{ .group_start = .{ .group = target } });
        try t.expectError(error.ResidentTransactionBusy, rig.block(&.{foreign}));
        const mutate_source = rig.command(new_id, 1, 1, 576, generation, 2, .{ .group_gain = .{ .group = old.source, .gain = 0.125, .ramp_frames = 0 } });
        try t.expectError(error.ResidentTransactionBusy, rig.control.prepareSchedulePart(576, 577, &.{mutate_source}, 2));
        try t.expectEqual(refs, rig.control.prepared_groups[target.index].references);
        try t.expect(!rig.control.prepared_groups[target.index].start_scheduled);
        try t.expectEqual(latest_id, rig.control.scheduled.latest_plan_id);
        try t.expect(!((try rig.control.scheduled.getPlan(old.plan)).cancelled.load(.acquire)));
    } else {
        suffix_block = try rig.control.prepareSchedulePart(576, 577, &suffix, 2);
    }
    try rig.submit(reload);
    if (suffix_block) |block| try rig.submit(block);
    rig.to(383);
    var pcm: [1]f32 = undefined;
    rig.render(&pcm);
    try t.expectApproxEqAbs(@as(f32, 0.25), pcm[0], 0.0001);
    rig.render(&pcm);
    try t.expectApproxEqAbs(@as(f32, 0.5), pcm[0], 0.0001);
    if (cross_generation) {
        try t.expectEqual(tx.State.terminal, rig.control.resident_transaction_slot.state.load(.acquire));
        try t.expectError(error.ResidentTransactionBusy, rig.control.prepareSchedulePart(576, 577, &suffix, 2));
    }
    try t.expectEqual(.executed, (try rig.control.pollResidentTransaction(ticket)).?.outcome);
    if (cross_generation) {
        // Polling clears the transaction's block reference, but is not an
        // acknowledgement of Control's completed generation commit.
        try t.expect(rig.control.resident_transaction_slot.block == null);
        try t.expectError(error.ResidentTransactionBusy, rig.control.prepareSchedulePart(576, 577, &suffix, 2));
    }
    try rig.control.acknowledgeResidentTransaction(ticket);
    if (cross_generation) {
        suffix_block = try rig.control.prepareSchedulePart(576, 577, &suffix, 2);
        try rig.submit(suffix_block.?);
    }
    rig.to(641);
    const result = (try rig.control.scheduleResult(suffix_block.?)).?;
    for (result.receipts[0..result.count]) |receipt| try t.expectEqual(.success, receipt.result);
    rig.render(&pcm);
    try t.expectApproxEqAbs(@as(f32, 0.375), pcm[0], 0.0001);
    try rig.control.releaseSchedule(old.block);
    try rig.control.releaseSchedule(reload);
    try rig.control.releaseSchedule(suffix_block.?);
    try rig.close();
}

test "resident reload rejects foreign matching-token blocks through gate until acknowledgement" {
    try scheduleExclusion(true);
}
test "resident reload schedule exclusion preserves legacy same-generation multi-block suffix" {
    try scheduleExclusion(false);
}

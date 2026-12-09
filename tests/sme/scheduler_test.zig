const std = @import("std");
const audio = @import("bugu_audio");
const scheduler = @import("sme-scheduler");
const admission_report = @import("sme-admission-fault-report");
// Observed after actual successful cleanup while Control storage still exists.
fn admissionCleanup(control: *runtime.ControlRuntime) admission_report.Cleanup {
    const value = control.telemetry();
    return .{ .live_instances = value.live_instances, .snapshot_pins = value.snapshot_pins, .render_pins = value.render_pins };
}
fn emitAdmissionReport(evidence: admission_report.Evidence) !void {
    const report = admission_report.reduce(evidence);
    try admission_report.requireExpectedCase(report);
    var bytes: [admission_report.max_report_bytes + admission_report.marker.len + 1]u8 = undefined;
    var output = std.Io.Writer.fixed(&bytes);
    try admission_report.writeJson(&output, report);
    // One complete bounded marker per actual successful source-bound case.
    std.debug.print("{s}", .{output.buffered()});
}
test "scheduler capacity profile is frozen and checked" {
    try scheduler.default_profile.validate();
    try std.testing.expectEqual(@as(u32, 64), scheduler.default_profile.max_commit_span_frames);
    _ = audio.runtime.ControlRuntime;
}

test "production scheduled sample executes within a quantum" {
    const control = try runtime.ControlRuntime.create(std.testing.allocator);
    defer std.testing.allocator.destroy(control);
    var owner = try audio.runtime.SampleOwner.init(&.{ 1, 0, 0, 0 });
    const handle = try control.reserveInstance();
    const command: audio.runtime.ScheduledCommand = .{
        .identity = .{ .command_id = 1, .token = .{ .context = @enumFromInt(1), .transport_epoch = @enumFromInt(1), .plan_id = @enumFromInt(1), .plan_epoch = @enumFromInt(1), .phase_id = @enumFromInt(1), .asset_generation = @enumFromInt(1) }, .phase_order = 0, .execute_frame = 127, .group_id = 1 },
        .payload = .{ .play = .{ .instance = handle, .owner = &owner, .params = .{ .bus = .music } } },
    };
    const block = try control.prepareSchedule(0, 256, &.{command});
    try control.submitSchedule(block);
    _ = try control.controlTick(audio.runtime.max_control_drain);
    var renderer = audio.runtime.RuntimeRenderer.init(control, 48_000);
    var backend = try audio.device.RuntimeOfflineBackend.init(&renderer, 256, 2);
    const output = try backend.renderFrames(std.testing.allocator, 256);
    defer std.testing.allocator.free(output);
    for (output[0..254]) |sample| try std.testing.expectEqual(@as(f32, 0), sample);
    try std.testing.expect(output[254] > 0);
    const result = (try control.scheduleResult(block)).?;
    try std.testing.expectEqual(@as(u64, 127), result.receipts[0].executed_frame);
    try result.receipts[0].validate();
    try control.releaseSchedule(block);
    _ = try control.controlTick(audio.runtime.max_control_drain);
    owner.retire();
    try control.destroy();
    try std.testing.expect(owner.canDestroy());
}

const runtime = audio.runtime;
const music = @import("music");
fn identity(plan: u64, phase: u32, id: u64, frame: u64, group: u64) scheduler.CommandIdentity {
    return .{ .command_id = id, .token = .{ .context = @enumFromInt(1), .transport_epoch = @enumFromInt(1), .plan_id = @enumFromInt(plan), .plan_epoch = @enumFromInt(1), .phase_id = @enumFromInt(@as(u64, phase) + 1), .asset_generation = @enumFromInt(1) }, .phase_order = phase, .execute_frame = frame, .group_id = group };
}
fn tick(control: *runtime.ControlRuntime) !void {
    _ = try control.controlTick(runtime.max_control_drain);
}
fn drain(control: *runtime.ControlRuntime, renderer: *runtime.RuntimeRenderer) !void {
    try control.submitShutdown();
    try tick(control);
    var output: [512]f32 = undefined;
    renderer.render(&output, 256, 2);
    try tick(control);
    try control.destroy();
}
fn busCommand(plan: u64, phase: u32, id: u64, frame: u64, group: u64, gain: f32) runtime.ScheduledCommand {
    return .{ .identity = identity(plan, phase, id, frame, group), .payload = .{ .bus = .{ .bus = .music, .gain = gain, .ramp_frames = 1 } } };
}

test "production frame0 midpoint tail crossquantum exact pulses" {
    for ([_]u64{ 0, 1, 127, 255, 256, 511, 513 }) |frame| {
        const control = try runtime.ControlRuntime.create(std.testing.allocator);
        defer std.testing.allocator.destroy(control);
        var owner = try runtime.SampleOwner.init(&.{1});
        const instance = try control.reserveInstance();
        const command: runtime.ScheduledCommand = .{ .identity = identity(1, 0, 1, frame, 1), .payload = .{ .play = .{ .instance = instance, .owner = &owner, .params = .{ .bus = .music } } } };
        const block = try control.prepareSchedule(0, 768, &.{command});
        try control.submitSchedule(block);
        try tick(control);
        var renderer = runtime.RuntimeRenderer.init(control, 48_000);
        var backend = try audio.device.RuntimeOfflineBackend.init(&renderer, 256, 2);
        const output = try backend.renderFrames(std.testing.allocator, 768);
        defer std.testing.allocator.free(output);
        for (output[0..@intCast(frame * 2)]) |sample| try std.testing.expectEqual(@as(f32, 0), sample);
        try std.testing.expect(output[@intCast(frame * 2)] > 0);
        const result = (try control.scheduleResult(block)).?;
        try std.testing.expectEqual(frame, result.receipts[0].executed_frame);
        try std.testing.expectEqual(@as(u64, 0), result.admission.?.frame);
        try control.releaseSchedule(block);
        try tick(control);
        owner.retire();
        try control.destroy();
        try std.testing.expect(owner.canDestroy());
    }
}

test "SFX music and immediate buses share one sequence ordered mixer including ticket wrap" {
    for ([_]u64{ 1, std.math.maxInt(u64) - 1 }) |sequence| {
        const control = try runtime.ControlRuntime.create(std.testing.allocator);
        defer std.testing.allocator.destroy(control);
        control.next_sequence.store(sequence, .release);
        control.next_control_sequence = sequence;
        var owner = try runtime.SampleOwner.init(&([_]f32{1} ** 512));
        const instance = try control.reserveInstance();
        try control.submitPlay(.{ .instance = instance, .owner = &owner, .params = .{ .bus = .music, .loop = true } });
        try control.submitBus(.{ .bus = .music, .gain = 0.2, .ramp_frames = 1 });
        const block = try control.prepareSchedule(0, 256, &.{busCommand(1, 0, 1, 0, 1, 0.4)});
        try control.submitSchedule(block);
        try control.submitBus(.{ .bus = .music, .gain = 0.8, .ramp_frames = 1 });
        try tick(control);
        var renderer = runtime.RuntimeRenderer.init(control, 48_000);
        var output: [512]f32 = undefined;
        renderer.render(&output, 256, 2);
        try std.testing.expectEqual(@as(f32, 0.8), renderer.mixer.music_gain);
        try std.testing.expectEqual(@as(usize, 1), renderer.activeVoiceCount());
        try std.testing.expectEqual(sequence +% 2, (try control.scheduleResult(block)).?.receipts[0].sequence);
        try control.releaseSchedule(block);
        try drain(control, &renderer);
        owner.retire();
        try std.testing.expect(owner.canDestroy());
    }
}

test "atomic group preflight rolls back payload owner pin and voice budget failures" {
    const control = try runtime.ControlRuntime.create(std.testing.allocator);
    defer std.testing.allocator.destroy(control);
    var first = try runtime.SampleOwner.init(&.{1});
    var second = try runtime.SampleOwner.init(&.{1});
    const a = try control.reserveInstance();
    const b = try control.reserveInstance();
    var commands = [_]runtime.ScheduledCommand{
        .{ .identity = identity(1, 0, 1, 16, 1), .payload = .{ .play = .{ .instance = a, .owner = &first, .params = .{} } } },
        .{ .identity = identity(1, 0, 2, 16, 1), .payload = .{ .play = .{ .instance = b, .owner = &second, .params = .{} } } },
    };
    commands[1].payload.play.params.gain = std.math.nan(f32);
    try std.testing.expectError(error.InvalidArgument, control.prepareSchedule(0, 128, &commands));
    try std.testing.expectEqual(@as(u32, 1), first.referenceCount());
    commands[1].payload.play.params.gain = 1;
    second.references.store(std.math.maxInt(u32), .release);
    try std.testing.expectError(error.InvalidState, control.prepareSchedule(0, 128, &commands));
    try std.testing.expectEqual(@as(u32, 1), first.referenceCount());
    try std.testing.expectEqual(@as(usize, 0), control.active_count);
    second.references.store(1, .release);
    const block = try control.prepareSchedule(0, 128, &commands);
    try control.submitSchedule(block);
    try tick(control);
    const second_refs = second.referenceCount();
    second.references.store(std.math.maxInt(u32), .release);
    var renderer = runtime.RuntimeRenderer.init(control, 48_000);
    var output: [256]f32 = undefined;
    renderer.render(&output, 128, 2);
    for (output) |sample| try std.testing.expectEqual(@as(f32, 0), sample);
    try std.testing.expectEqual(@as(usize, 0), renderer.activeVoiceCount());
    const result = (try control.scheduleResult(block)).?;
    try std.testing.expectEqual(@as(u16, 2), result.count);
    for (result.receipts[0..result.count]) |receipt| try std.testing.expectEqual(scheduler.trace.Reason.target_not_resident, receipt.reason);
    second.references.store(second_refs, .release);
    try control.releaseSchedule(block);
    try drain(control, &renderer);
    first.retire();
    second.retire();
    try std.testing.expect(first.canDestroy());
    try std.testing.expect(second.canDestroy());
}

const CancelContext = struct {
    control: *runtime.ControlRuntime,
    block: scheduler.Handle,
    stage: scheduler.GateStage,
    after_groups: usize = 0,
    group_count: usize = 0,
    intent: ?scheduler.Handle = null,
    fired: bool = false,
    failed: bool = false,
    requested: u64 = 0,
    next_transport_epoch: u64 = 0,
    next_asset_generation: u64 = 0,
    emergency_stop_music: bool = false,
    fn hook(raw: *anyopaque, stage: scheduler.GateStage) void {
        const self: *@This() = @ptrCast(@alignCast(raw));
        if (stage == .after_group) self.group_count += 1;
        if (self.fired or stage != self.stage or self.group_count < self.after_groups) return;
        self.fired = true;
        self.intent = self.control.cancelSchedule(.{ .target = self.block, .requested_frame = self.requested, .next_transport_epoch = self.next_transport_epoch, .next_asset_generation = self.next_asset_generation, .emergency_stop_music = self.emergency_stop_music }) catch {
            self.failed = true;
            return;
        };
        _ = self.control.controlTick(runtime.max_control_drain) catch {
            self.failed = true;
        };
    }
};

fn threePhase(control: *runtime.ControlRuntime, owner: *runtime.SampleOwner, count_per_phase: usize) !scheduler.Handle {
    var commands: [6]runtime.ScheduledCommand = undefined;
    var n: usize = 0;
    for (0..3) |phase| for (0..count_per_phase) |_| {
        const instance = try control.reserveInstance();
        commands[n] = .{ .identity = identity(1, @intCast(phase), n + 1, 16 + phase * 80, phase + 1), .payload = .{ .play = .{ .instance = instance, .owner = owner, .params = .{ .bus = .music, .gain = 0.25 } } } };
        n += 1;
    };
    return control.prepareSchedule(0, 256, commands[0..n]);
}

test "prepared published acquired before claim after phase1 phase2 complete cancellation PCM matrix" {
    // mode0 stop, mode1 pause/transport reset, mode2 reload/generation reset.
    for (0..3) |mode| for (0..7) |point| {
        const control = try runtime.ControlRuntime.create(std.testing.allocator);
        defer std.testing.allocator.destroy(control);
        var owner = try runtime.SampleOwner.init(&.{1});
        const block = try threePhase(control, &owner, 2);
        var renderer = runtime.RuntimeRenderer.init(control, 48_000);
        var context: CancelContext = .{ .control = control, .block = block, .stage = .before_group, .emergency_stop_music = mode == 0, .next_transport_epoch = if (mode == 1) 2 else 0, .next_asset_generation = if (mode == 2) 2 else 0 };
        var intent: ?scheduler.Handle = null;
        if (point == 0) {
            intent = try control.cancelSchedule(.{ .target = block, .requested_frame = 0 });
        } else {
            try control.submitSchedule(block);
            try tick(control);
            if (point == 1) {
                intent = try control.cancelSchedule(.{ .target = block, .requested_frame = 0 });
                try tick(control);
            } else if (point < 6) {
                context.stage = if (point == 2) .acquired else if (point == 3) .before_group else .after_group;
                context.after_groups = if (point < 4) 0 else point - 3;
                control.scheduled.test_hook = .{ .context = &context, .call = CancelContext.hook };
            }
        }
        var output: [512]f32 = undefined;
        renderer.render(&output, 256, 2);
        control.scheduled.test_hook = null;
        if (point == 6) {
            intent = try control.cancelSchedule(.{ .target = block, .requested_frame = 256 });
            try tick(control);
            var tail: [128]f32 = undefined;
            renderer.render(&tail, 64, 2);
        }
        try std.testing.expect(!context.failed);
        if (context.intent) |i| intent = i;
        const result = (try control.scheduleResult(block)).?;
        const executed: usize = if (point < 4) 0 else if (point == 4) 1 else if (point == 5) 2 else 3;
        for (0..3) |phase| {
            const frame = 16 + phase * 80;
            if (phase < executed) try std.testing.expect(output[frame * 2] > 0) else try std.testing.expectEqual(@as(f32, 0), output[frame * 2]);
        }
        var success: usize = 0;
        for (result.receipts[0..result.count]) |receipt| {
            try receipt.validate();
            success += @intFromBool(receipt.result == .success);
        }
        try std.testing.expectEqual(executed * 2, success);
        if (point != 6) {
            const cancellation = result.cancellation.?;
            try cancellation.validate();
            try std.testing.expectEqual(@as(u32, @intCast(executed)), cancellation.executed_prefix_count);
            try std.testing.expectEqual(@as(u32, @intCast(3 - executed)), cancellation.cancelled_suffix_count);
            try std.testing.expectEqual(if (executed == 0) music.PlanExecutionState.cancelled else music.PlanExecutionState.superseded_after_partial, result.disposition);
        }
        if (intent) |i| {
            // A terminal plan cannot be recycled until this pending intent's
            // lossless receipt is actually consumed by Control.
            try std.testing.expectError(error.InvalidState, control.releaseSchedule(block));
            const cancellation = (try control.cancellationResult(i)).?;
            try cancellation.receipt.validate();
            if (point == 6) try std.testing.expectEqual(scheduler.trace.Result.too_late, cancellation.receipt.result);
        }
        try control.releaseSchedule(block);
        try tick(control);
        owner.retire();
        try control.destroy();
        try std.testing.expect(owner.canDestroy());
    };
}

test "maximum commit span bounds emergency latency without erasing mixed SFX pending PCM" {
    const control = try runtime.ControlRuntime.create(std.testing.allocator);
    defer std.testing.allocator.destroy(control);
    var owner = try runtime.SampleOwner.init(&([_]f32{1} ** 1024));
    const sfx = try control.reserveInstance();
    const music_voice = try control.reserveInstance();
    try control.submitPlay(.{ .instance = sfx, .owner = &owner, .params = .{ .loop = true, .gain = 0.2, .bus = .sfx } });
    const commands = [_]runtime.ScheduledCommand{
        .{ .identity = identity(1, 0, 1, 0, 1), .payload = .{ .play = .{ .instance = music_voice, .owner = &owner, .params = .{ .loop = true, .gain = 0.2, .bus = .music } } } },
        busCommand(1, 1, 2, 2048, 2, 1),
    };
    const block = try control.prepareSchedule(0, 4096, &commands);
    try control.submitSchedule(block);
    try tick(control);
    var context: CancelContext = .{ .control = control, .block = block, .stage = .before_span, .emergency_stop_music = true };
    control.scheduled.test_hook = .{ .context = &context, .call = CancelContext.hook };
    var renderer = runtime.RuntimeRenderer.init(control, 48_000);
    var backend = try audio.device.RuntimeOfflineBackend.init(&renderer, 256, 2);
    const head = try backend.renderFrames(std.testing.allocator, 1);
    defer std.testing.allocator.free(head);
    control.scheduled.test_hook = null;
    try std.testing.expect(!context.failed);
    const cancelled = (try control.cancellationResult(context.intent.?)).?;
    try std.testing.expectEqual(@as(u64, 64), cancelled.receipt.effective_frame);
    try std.testing.expectEqual(@as(u64, 256), renderer.renderFrame());
    try std.testing.expectEqual(@as(u64, 255), backend.adapter.accounting().pending_frames);
    const tail = try backend.renderFrames(std.testing.allocator, 127);
    defer std.testing.allocator.free(tail);
    for (tail) |sample| try std.testing.expect(sample > 0); // mixed SFX survives
    try std.testing.expectEqual(@as(u64, 0), backend.adapter.accounting().flushed_frames);
    try control.releaseSchedule(block);
    try drain(control, &renderer);
    owner.retire();
    try std.testing.expect(owner.canDestroy());
}

test "variable callback accounting 1 127 256 300 513 conserves generated submitted pending flushed" {
    const control = try runtime.ControlRuntime.create(std.testing.allocator);
    defer std.testing.allocator.destroy(control);
    var owner = try runtime.SampleOwner.init(&([_]f32{1} ** 4096));
    const instance = try control.reserveInstance();
    try control.submitPlay(.{ .instance = instance, .owner = &owner, .params = .{ .loop = true } });
    try tick(control);
    var renderer = runtime.RuntimeRenderer.init(control, 48_000);
    var backend = try audio.device.RuntimeOfflineBackend.init(&renderer, 256, 2);
    for ([_]u32{ 1, 127, 256, 300, 513 }) |frames| {
        const output = try backend.renderFrames(std.testing.allocator, frames);
        defer std.testing.allocator.free(output);
        const a = backend.adapter.accounting();
        try std.testing.expectEqual(a.generated_frames, a.submitted_frames + a.pending_frames + a.flushed_frames);
        try std.testing.expectEqual(a.pending_frames, a.pending_end_frame - a.pending_start_frame);
        try std.testing.expectEqual(music.DeliveredFrames.unavailable, a.delivery);
    }
    const before = backend.adapter.accounting();
    const record = try backend.adapter.changeEpoch(2);
    try record.validate();
    try std.testing.expectEqual(before.pending_start_frame, record.discarded.start);
    try std.testing.expectEqual(before.pending_end_frame, record.discarded.end);
    try std.testing.expectEqual(before.pending_frames, backend.adapter.accounting().flushed_frames);
    try std.testing.expectError(error.InvalidState, backend.adapter.observeDelivery(1, .{ .exact = 1 }));
    try std.testing.expectError(error.InvalidState, backend.adapter.observeDelivery(2, .{ .exact = 1 }));
    try control.submitBus(.{ .bus = .sfx, .gain = 0, .ramp_frames = 1 });
    try tick(control);
    const reopened = try backend.renderFrames(std.testing.allocator, 1);
    defer std.testing.allocator.free(reopened);
    for (reopened) |sample| try std.testing.expectEqual(@as(f32, 0), sample); // no old-epoch nonzero PCM
    try backend.adapter.observeDelivery(2, .{ .estimated = .{ .frames = 1, .max_error_frames = 1 } });
    const after = backend.adapter.accounting();
    try std.testing.expectEqual(after.generated_frames, after.submitted_frames + after.pending_frames + after.flushed_frames);
    try drain(control, &renderer);
    owner.retire();
    try std.testing.expect(owner.canDestroy());
}

test "fixed command block and terminal receipt saturation are lossless and bounded" {
    const control = try runtime.ControlRuntime.create(std.testing.allocator);
    defer std.testing.allocator.destroy(control);
    var facts: admission_report.Capacity = .{ .prepared = 0, .submitted = 0, .refused = 0, .validated_receipts = 0, .released = 0 };
    var handles: [scheduler.block_capacity]scheduler.Handle = undefined;
    var commands: [scheduler.commands_per_block]runtime.ScheduledCommand = undefined;
    for (&handles, 0..) |*handle, block_index| {
        for (&commands, 0..) |*command, i| command.* = busCommand(block_index + 1, @intCast(i / 8), block_index * 32 + i + 1, 16 + (i / 8) * 16, i / 8 + 1, 1);
        handle.* = try control.prepareSchedule(0, 128, &commands);
        facts.prepared.? += 1;
        try control.submitSchedule(handle.*);
        facts.submitted.? += 1;
    }
    var rejected = busCommand(65, 0, 4096, 16, 1, 1);
    try std.testing.expectError(error.CommandQueueFull, control.prepareSchedule(0, 128, &.{rejected}));
    facts.refused.? += 1;
    try tick(control);
    var renderer = runtime.RuntimeRenderer.init(control, 48_000);
    var output: [256]f32 = undefined;
    renderer.render(&output, 128, 2);
    rejected.identity.execute_frame = 256;
    try std.testing.expectError(error.CommandQueueFull, control.prepareSchedule(256, 384, &.{rejected}));
    facts.refused.? += 1;
    for (handles) |handle| {
        const result = (try control.scheduleResult(handle)).?;
        try std.testing.expectEqual(@as(u16, 32), result.count);
        for (result.receipts[0..result.count]) |receipt| {
            try receipt.validate();
            try std.testing.expectEqual(scheduler.trace.Result.success, receipt.result);
            facts.validated_receipts.? += 1;
        }
        try control.releaseSchedule(handle);
        facts.released.? += 1;
    }
    const counters = control.scheduled.telemetry();
    try std.testing.expectEqual(@as(u32, 64), counters.blocks_high_water);
    try std.testing.expectEqual(@as(u32, 2048), counters.command_high_water);
    try std.testing.expectEqual(@as(u64, 2), counters.overflow);
    try std.testing.expectEqual(@as(u64, 2), counters.receipt_backpressure);
    try control.destroy();
    facts.legacy_overflow = counters.overflow;
    facts.legacy_receipt_backpressure = counters.receipt_backpressure;
    facts.legacy_blocks_high_water = counters.blocks_high_water;
    facts.legacy_commands_high_water = counters.command_high_water;
    facts.cleanup = admissionCleanup(control);
    try emitAdmissionReport(.{ .retained_receipt_capacity = facts });
    std.debug.print("scheduler static bytes: profile={} scheduler={} runtime={} renderer={} slot={} commands={} receipts={} emergency={}\n", .{ @sizeOf(scheduler.SchedulerCapacityProfile), @sizeOf(runtime.Scheduler), @sizeOf(runtime.ControlRuntime), @sizeOf(runtime.RuntimeRenderer), @sizeOf(runtime.Scheduler.Slot), scheduler.default_profile.command_capacity, scheduler.default_profile.receipt_capacity, scheduler.default_profile.emergency_capacity });
}

test "bounded emergency lane remains usable under full normal ingress" {
    const control = try runtime.ControlRuntime.create(std.testing.allocator);
    defer std.testing.allocator.destroy(control);
    var facts: admission_report.Emergency = .{ .normal_accepted = 0, .normal_refused = 0, .emergency_refused = 0, .accepted_intents = 0, .cancelled = 0, .too_late = 0, .released = 0 };
    const block = try control.prepareSchedule(0, 8192, &.{busCommand(1, 0, 1, 4096, 1, 0)});
    try control.submitSchedule(block);
    try tick(control);
    for (0..runtime.normal_command_capacity) |_| {
        try control.submitBus(.{ .bus = .sfx, .gain = 1, .ramp_frames = 1 });
        facts.normal_accepted.? += 1;
    }
    try std.testing.expectError(error.CommandQueueFull, control.submitBus(.{ .bus = .sfx, .gain = 0, .ramp_frames = 1 }));
    facts.normal_refused.? += 1;
    var intents: [scheduler.emergency_capacity]scheduler.Handle = undefined;
    for (&intents) |*intent| {
        intent.* = (try control.cancelSchedule(.{ .target = block, .requested_frame = 0 })).?;
        facts.accepted_intents.? += 1;
    }
    try std.testing.expectError(error.CommandQueueFull, control.cancelSchedule(.{ .target = block, .requested_frame = 0 }));
    facts.emergency_refused.? += 1;
    for (0..9) |_| try tick(control);
    var renderer = runtime.RuntimeRenderer.init(control, 48_000);
    var output: [128]f32 = undefined;
    renderer.render(&output, 64, 2);
    try std.testing.expectEqual(@as(u32, 32), control.scheduled.telemetry().emergency_high_water);
    for (intents, 0..) |intent, i| {
        const result = (try control.cancellationResult(intent)).?;
        try std.testing.expectEqual(if (i == 0) scheduler.trace.Result.cancelled else scheduler.trace.Result.too_late, result.receipt.result);
        switch (result.receipt.result) {
            .cancelled => facts.cancelled.? += 1,
            .too_late => facts.too_late.? += 1,
            else => return error.UnexpectedCancellationResult,
        }
    }
    try control.releaseSchedule(block);
    facts.released.? += 1;
    try drain(control, &renderer);
    facts.cleanup = admissionCleanup(control);
    try emitAdmissionReport(.{ .normal_and_emergency_admission = facts });
}

test "late publication differs from acceptance and near wrap duration rejects" {
    const control = try runtime.ControlRuntime.create(std.testing.allocator);
    defer std.testing.allocator.destroy(control);
    const block = try control.prepareSchedule(0, 256, &.{busCommand(1, 0, 1, 16, 1, 0)});
    try control.submitSchedule(block); // accepted, deliberately not published
    var renderer = runtime.RuntimeRenderer.init(control, 48_000);
    var output: [128]f32 = undefined;
    renderer.render(&output, 64, 2);
    try std.testing.expect((try control.scheduleAdmission(block)) == null);
    try tick(control);
    renderer.render(&output, 64, 2);
    const result = (try control.scheduleResult(block)).?;
    try std.testing.expectEqual(scheduler.trace.AdmissionDisposition.late, result.admission.?.disposition);
    try std.testing.expectEqual(@as(u64, 64), result.admission.?.frame);
    try std.testing.expectEqual(scheduler.trace.Reason.late, result.receipts[0].reason);
    try std.testing.expectEqual(@as(f32, 1), renderer.mixer.music_gain);
    try control.releaseSchedule(block);
    const earliest = try control.earliestPlanFrame();
    try std.testing.expectEqual(@as(u64, 256), earliest);
    try std.testing.expectError(error.LateCommand, control.prepareSchedule(255, 300, &.{busCommand(2, 0, 2, 256, 1, 0)}));
    try std.testing.expectError(error.UnsafeFrameRange, control.prepareSchedule(std.math.maxInt(u64) - 2, std.math.maxInt(u64), &.{busCommand(2, 0, 2, std.math.maxInt(u64) - 1, 1, 0)}));
    try control.destroy();
}

test "new plan epoch invalidates old acquired suffix at each claim gate" {
    const control = try runtime.ControlRuntime.create(std.testing.allocator);
    defer std.testing.allocator.destroy(control);
    const old = try control.prepareSchedule(0, 512, &.{ busCommand(1, 0, 1, 16, 1, 0.1), busCommand(1, 1, 2, 300, 2, 0.2) });
    try control.submitSchedule(old);
    try tick(control);
    var renderer = runtime.RuntimeRenderer.init(control, 48_000);
    var first: [128]f32 = undefined;
    renderer.render(&first, 64, 2);
    var cursor: u16 = 0;
    const receipt = (try control.pollExecutionReceipt(old, &cursor)).?;
    try std.testing.expectEqual(@as(u64, 16), receipt.executed_frame);
    try std.testing.expect((try control.pollExecutionReceipt(old, &cursor)) == null);
    var replacement = busCommand(1, 0, 3, 256, 1, 0.9);
    replacement.identity.token.plan_epoch = @enumFromInt(2);
    const fresh = try control.prepareSchedule(192, 512, &.{replacement});
    try control.submitSchedule(fresh);
    try tick(control);
    var remaining: [896]f32 = undefined;
    renderer.render(&remaining, 448, 2);
    try std.testing.expectEqual(@as(f32, 0.9), renderer.mixer.music_gain);
    const result = (try control.scheduleResult(old)).?;
    try std.testing.expectEqual(scheduler.trace.Result.success, result.receipts[0].result);
    try std.testing.expectEqual(scheduler.trace.Reason.stale_epoch, result.receipts[1].reason);
    try control.releaseSchedule(old);
    try control.releaseSchedule(fresh);
    try control.destroy();
}

test "shutdown reclaims abandoned prepared and published leases through actual terminal receipts" {
    for ([_]bool{ false, true }) |publish| {
        const control = try runtime.ControlRuntime.create(std.testing.allocator);
        defer std.testing.allocator.destroy(control);
        var owner = try runtime.SampleOwner.init(&.{1});
        const instance = try control.reserveInstance();
        const command: runtime.ScheduledCommand = .{ .identity = identity(1, 0, 1, 1024, 1), .payload = .{ .play = .{ .instance = instance, .owner = &owner, .params = .{} } } };
        const block = try control.prepareSchedule(0, 2048, &.{command});
        if (publish) try control.submitSchedule(block);
        try control.submitShutdown();
        try tick(control);
        var renderer = runtime.RuntimeRenderer.init(control, 48_000);
        var output: [128]f32 = undefined;
        renderer.render(&output, 64, 2);
        try tick(control);
        const result = (try control.scheduleResult(block)).?;
        try std.testing.expectEqual(music.PlanExecutionState.cancelled, result.disposition);
        for (output) |sample| try std.testing.expectEqual(@as(f32, 0), sample);
        owner.retire();
        try control.destroy();
        try std.testing.expect(owner.canDestroy());
    }
}

test "group voice reservations reject all or none and zero callback is harmless" {
    const control = try runtime.ControlRuntime.create(std.testing.allocator);
    defer std.testing.allocator.destroy(control);
    var owner = try runtime.SampleOwner.init(&.{1});
    for (0..64) |_| {
        const instance = try control.reserveInstance();
        try control.submitPlay(.{ .instance = instance, .owner = &owner, .params = .{ .loop = true } });
    }
    try tick(control);
    const extra = try control.reserveInstance();
    const command: runtime.ScheduledCommand = .{ .identity = identity(1, 0, 1, 0, 1), .payload = .{ .play = .{ .instance = extra, .owner = &owner, .params = .{} } } };
    const refs = owner.referenceCount();
    try std.testing.expectError(error.VoiceBudgetExceeded, control.prepareSchedule(0, 256, &.{command}));
    try std.testing.expectEqual(refs, owner.referenceCount());
    var renderer = runtime.RuntimeRenderer.init(control, 48_000);
    renderer.render(&.{}, 0, 2);
    try std.testing.expectEqual(@as(u64, 0), renderer.renderFrame());
    try drain(control, &renderer);
    owner.retire();
    try std.testing.expect(owner.canDestroy());
}

const trace_module = @import("sme-trace");
const replay = trace_module.replay;
fn replayHeader() trace_module.Header {
    return .{ .compiler_version = 1, .algorithm_version = 1, .bank_content_hash = @splat(1), .profile = 1, .seed = 7, .initial_state_hash = @splat(2), .sample_rate = 48000, .quantum_frames = 64, .bank_major = 1, .bank_minor = 0, .bank_build_id = 1, .generation = 1, .capacity_profile_hash = @splat(3) };
}
const RuntimeReplayConsumer = struct {
    control: *runtime.ControlRuntime,
    renderer: *runtime.RuntimeRenderer,
    block: scheduler.Handle,
    intent: ?scheduler.Handle = null,
    cancellation: ?runtime.CancellationResult = null,
    intent_value: scheduler.Invalidation = undefined,
    bytes: [4096]u8 = undefined,
    pcm: [512]f32 = @splat(0),
    frame_hint: u64 = 0,
    seen_command: bool = false,
    seen_intent: bool = false,
    pub fn preparePcm(_: *@This(), _: scheduler.trace.Worker) !replay.PreparedPcm {
        return error.ResourceNotPrepared;
    }
    pub fn inject(self: *@This(), input: scheduler.trace.Input) !void {
        if (input.payload != .request or input.payload.request.payload != .stop_boundary) return error.InvalidEvent;
        self.intent_value = .{ .target = self.block, .requested_frame = input.position.accepted_control_frame };
        self.intent = (try self.control.cancelSchedule(self.intent_value)).?;
    }
    fn renderTo(self: *@This(), end: u64) void {
        while (self.renderer.renderFrame() < end) {
            const start: usize = @intCast(self.renderer.renderFrame());
            const frames: u32 = @intCast(@min(end - start, 64));
            self.renderer.render(self.pcm[start * 2 ..][0 .. frames * 2], frames, 2);
        }
    }
    pub fn computedBatch(self: *@This(), batch_id: u64, kind: scheduler.trace.BatchKind) !replay.ComputedBatch {
        // Only the externally recorded visibility time is supplied. Actual
        // Control queues assign tickets and prepare their canonical batch bytes.
        self.renderTo(self.frame_hint);
        try tick(self.control);
        const bytes = if (kind == .commands) try runtime.encodeScheduledBlock(&(try self.control.scheduled.get(self.block)).block, &self.bytes) else try runtime.encodeInvalidationBatch(&self.control.scheduled.intents[self.intent.?.index], &self.bytes);
        return .{ .batch_id = batch_id, .kind = kind, .content_hash = replay.hashPcm(bytes), .canonical_bytes = bytes };
    }
    pub fn releaseBatch(self: *@This(), release: replay.GateRelease) !replay.GateObservation {
        if (release.frame == self.renderer.renderFrame()) self.renderTo(release.frame + 64);
        const actual = if (release.kind == .commands) blk: {
            self.seen_command = true;
            break :blk (try self.control.scheduleAdmission(self.block)) orelse return error.MissingAdmission;
        } else blk: {
            self.seen_intent = true;
            self.cancellation = (try self.control.cancellationResult(self.intent.?)) orelse return error.MissingAdmission;
            break :blk self.cancellation.?.admission;
        };
        if (actual.batch_id != release.batch_id or actual.gate != release.gate or actual.frame != release.frame or actual.gate_order != release.gate_order) return error.AdmissionMismatch;
        return .{ .commit_horizon = actual.commit_horizon, .disposition = actual.disposition };
    }
    pub fn verifyReplayComplete(self: *@This()) !void {
        if (!self.seen_command or (self.intent != null and !self.seen_intent)) return error.MissingAdmission;
    }
};
const RaceRecording = struct { inputs: [3]scheduler.trace.Input = undefined, count: usize, pcm: [512]f32, result: runtime.ScheduleResult };
fn admissionInput(value: scheduler.trace.Admission, control_tick: u64, order: u64) scheduler.trace.Input {
    return .{ .position = .{ .accepted_control_frame = value.frame, .control_tick = control_tick, .input_order = order }, .payload = .{ .admission = value } };
}
fn cancellationInput(frame: u64, control_tick: u64, order: u64) scheduler.trace.Input {
    return .{ .position = .{ .accepted_control_frame = frame, .control_tick = control_tick, .input_order = order }, .payload = .{ .request = .{ .request_id = 1, .producer = 1, .producer_order = 0, .context = 1, .payload = .stop_boundary } } };
}
fn recordRace(mode: u8) !RaceRecording {
    const control = try runtime.ControlRuntime.create(std.testing.allocator);
    defer std.testing.allocator.destroy(control);
    var owner = try runtime.SampleOwner.init(&.{1});
    const block = try threePhase(control, &owner, 1);
    try control.submitSchedule(block);
    var renderer = runtime.RuntimeRenderer.init(control, 48_000);
    var consumer: RuntimeReplayConsumer = .{ .control = control, .renderer = &renderer, .block = block };
    var recording: RaceRecording = undefined;
    if (mode == 0) { // cancellation publishes before first phase claim
        try consumer.inject(cancellationInput(0, 1, 0));
        try tick(control);
        consumer.renderTo(256);
        const cancellation = (try control.cancellationResult(consumer.intent.?)).?;
        recording.inputs = .{ cancellationInput(0, 1, 0), admissionInput(cancellation.admission, 1, 1), admissionInput((try control.scheduleAdmission(block)).?, 1, 2) };
        recording.count = 3;
    } else if (mode == 1) { // cancellation publishes only after the first fill
        try tick(control);
        consumer.renderTo(64);
        const admitted = (try control.scheduleAdmission(block)).?;
        try consumer.inject(cancellationInput(64, 2, 0));
        try tick(control);
        consumer.renderTo(256);
        const cancellation = (try control.cancellationResult(consumer.intent.?)).?;
        recording.inputs = .{ admissionInput(admitted, 1, 0), cancellationInput(64, 2, 0), admissionInput(cancellation.admission, 2, 1) };
        recording.count = 3;
    } else { // acceptance at0; publication intentionally held until64, too late
        consumer.renderTo(64);
        try tick(control);
        consumer.renderTo(256);
        recording.inputs[0] = admissionInput((try control.scheduleAdmission(block)).?, 1, 0);
        recording.count = 1;
    }
    recording.result = (try control.scheduleResult(block)).?;
    recording.pcm = consumer.pcm;
    try control.releaseSchedule(block);
    try tick(control);
    owner.retire();
    try control.destroy();
    try std.testing.expect(owner.canDestroy());
    return recording;
}

test "Replay Driver releases actual production batches at recorded gates preserving cancel winners and late publication" {
    for (0..3) |mode| {
        const recorded = try recordRace(@intCast(mode));
        const control = try runtime.ControlRuntime.create(std.testing.allocator);
        defer std.testing.allocator.destroy(control);
        var owner = try runtime.SampleOwner.init(&.{1});
        const block = try threePhase(control, &owner, 1);
        try control.submitSchedule(block);
        var renderer = runtime.RuntimeRenderer.init(control, 48_000);
        var consumer: RuntimeReplayConsumer = .{ .control = control, .renderer = &renderer, .block = block };
        var driver = try replay.Driver.init(replayHeader(), replayHeader(), recorded.inputs[0..recorded.count]);
        var control_tick: u64 = 1;
        while (driver.cursor < driver.inputs.len) : (control_tick += 1) {
            for (driver.inputs[driver.cursor..]) |input| {
                if (input.position.control_tick != control_tick) break;
                if (input.payload == .admission) {
                    consumer.frame_hint = input.payload.admission.frame;
                    break;
                }
            }
            _ = try driver.injectTick(control_tick, &consumer);
        }
        try driver.finish(&consumer);
        consumer.renderTo(256);
        const actual = (try control.scheduleResult(block)).?;
        try std.testing.expectEqualSlices(f32, &recorded.pcm, &consumer.pcm);
        try std.testing.expectEqual(recorded.result.disposition, actual.disposition);
        try std.testing.expectEqual(recorded.result.count, actual.count);
        for (actual.receipts[0..actual.count], recorded.result.receipts[0..recorded.result.count]) |got, want| try std.testing.expectEqualDeep(want, got);
        try control.releaseSchedule(block);
        try tick(control);
        owner.retire();
        try control.destroy();
        try std.testing.expect(owner.canDestroy());
    }
}

test "production replay refuses missing visibility gate and verifies recomputed canonical bytes" {
    const control = try runtime.ControlRuntime.create(std.testing.allocator);
    defer std.testing.allocator.destroy(control);
    var owner = try runtime.SampleOwner.init(&.{1});
    const block = try threePhase(control, &owner, 1);
    try control.submitSchedule(block);
    var renderer = runtime.RuntimeRenderer.init(control, 48_000);
    var consumer: RuntimeReplayConsumer = .{ .control = control, .renderer = &renderer, .block = block };
    var driver = try replay.Driver.init(replayHeader(), replayHeader(), &.{});
    try std.testing.expectError(error.MissingAdmission, driver.finish(&consumer));
    try tick(control);
    var buffer: [4096]u8 = undefined;
    const slot = try control.scheduled.get(block);
    const bytes = try runtime.encodeScheduledBlock(&slot.block, &buffer);
    try std.testing.expectEqualSlices(u8, &slot.block.content_hash, &replay.hashPcm(bytes));
    var altered = slot.block;
    altered.commands[0].payload.play.params.gain = 0.125;
    const changed = try runtime.encodeScheduledBlock(&altered, &buffer);
    try std.testing.expect(!std.mem.eql(u8, &slot.block.content_hash, &replay.hashPcm(changed)));
    try drain(control, &renderer);
    owner.retire();
    try std.testing.expect(owner.canDestroy());
}

fn callbackPcm(sizes: []const u32) ![2394]f32 {
    const control = try runtime.ControlRuntime.create(std.testing.allocator);
    defer std.testing.allocator.destroy(control);
    var owner = try runtime.SampleOwner.init(&.{1});
    var commands: [7]runtime.ScheduledCommand = undefined;
    for (&commands, [_]u64{ 0, 1, 127, 255, 256, 511, 1025 }, 0..) |*command, frame, i| {
        const instance = try control.reserveInstance();
        command.* = .{ .identity = identity(1, @intCast(i), i + 1, frame, i + 1), .payload = .{ .play = .{ .instance = instance, .owner = &owner, .params = .{ .bus = .music } } } };
    }
    const block = try control.prepareSchedule(0, 1280, &commands);
    try control.submitSchedule(block);
    try tick(control);
    var renderer = runtime.RuntimeRenderer.init(control, 48_000);
    var backend = try audio.device.RuntimeOfflineBackend.init(&renderer, 256, 2);
    var pcm: [2394]f32 = undefined;
    var offset: usize = 0;
    for (sizes) |frames| {
        const output = try backend.renderFrames(std.testing.allocator, frames);
        defer std.testing.allocator.free(output);
        @memcpy(pcm[offset..][0..output.len], output);
        offset += output.len;
    }
    try std.testing.expectEqual(pcm.len, offset);
    const result = (try control.scheduleResult(block)).?;
    for (result.receipts[0..result.count]) |receipt| try std.testing.expectEqual(receipt.planned_frame, receipt.executed_frame);
    try control.releaseSchedule(block);
    try tick(control);
    owner.retire();
    try control.destroy();
    try std.testing.expect(owner.canDestroy());
    return pcm;
}

test "scheduled PCM is bit identical across fixed and 1 127 256 300 513 callbacks" {
    const irregular = try callbackPcm(&.{ 1, 127, 256, 300, 513 });
    const regular = try callbackPcm(&.{ 256, 256, 256, 256, 173 });
    try std.testing.expectEqualSlices(f32, &regular, &irregular);
}

const PausedInvalidation = struct {
    renderer: *runtime.RuntimeRenderer,
    paused: std.atomic.Value(bool) = .init(false),
    proceed: std.atomic.Value(bool) = .init(false),
    fn hook(raw: *anyopaque, stage: scheduler.GateStage) void {
        if (stage != .invalidation_target) return;
        const self: *@This() = @ptrCast(@alignCast(raw));
        self.paused.store(true, .release);
        while (!self.proceed.load(.acquire)) std.atomic.spinLoopHint(); // test harness only
    }
    fn run(self: *@This()) void {
        var pcm: [128]f32 = undefined;
        self.renderer.render(&pcm, 64, 2);
    }
};

test "two real owners cannot recycle a terminal slot while Render holds invalidation target" {
    const control = try runtime.ControlRuntime.create(std.testing.allocator);
    defer std.testing.allocator.destroy(control);
    const block = try control.prepareSchedule(0, 128, &.{busCommand(1, 0, 1, 0, 1, 1)});
    try control.submitSchedule(block);
    try tick(control);
    var renderer = runtime.RuntimeRenderer.init(control, 48_000);
    var output: [128]f32 = undefined;
    renderer.render(&output, 64, 2);
    const intent = (try control.cancelSchedule(.{ .target = block, .requested_frame = 64 })).?;
    try tick(control);
    var context: PausedInvalidation = .{ .renderer = &renderer };
    control.scheduled.test_hook = .{ .context = &context, .call = PausedInvalidation.hook };
    const thread = try std.Thread.spawn(.{}, PausedInvalidation.run, .{&context});
    while (!context.paused.load(.acquire)) std.atomic.spinLoopHint();
    // Source-reviewed race candidate; this test proves the final ownership
    // invariant, and does not claim an executed pre-fix race reproduction.
    const blocked = control.releaseSchedule(block);
    const replacement = control.prepareSchedule(256, 384, &.{busCommand(2, 0, 2, 256, 1, 0.5)});
    context.proceed.store(true, .release);
    thread.join();
    control.scheduled.test_hook = null;
    try std.testing.expectError(error.InvalidState, blocked);
    const second = try replacement;
    try std.testing.expect(second.index != block.index);
    const cancellation = (try control.cancellationResult(intent)).?;
    try std.testing.expectEqual(scheduler.trace.Result.too_late, cancellation.receipt.result);
    try control.releaseSchedule(block);
    _ = try control.cancelSchedule(.{ .target = second, .requested_frame = 128 });
    try control.releaseSchedule(second);
    const third = try control.prepareSchedule(256, 384, &.{busCommand(3, 0, 3, 256, 1, 1)});
    try std.testing.expectEqual(block.index, third.index);
    try std.testing.expect(third.generation > block.generation);
    try std.testing.expectError(error.InvalidState, control.scheduleResult(block));
    _ = try control.cancelSchedule(.{ .target = third, .requested_frame = 128 });
    try control.releaseSchedule(third);
    try control.destroy();
}

const SmallStackContext = struct {
    success: std.atomic.Value(bool) = .init(false),
    failure: ?anyerror = null,
    fn run(self: *@This()) void {
        self.exercise() catch |err| {
            self.failure = err;
            return;
        };
        self.success.store(true, .release);
    }
    fn exercise(_: *@This()) !void {
        const control = try runtime.ControlRuntime.create(std.heap.page_allocator);
        defer std.heap.page_allocator.destroy(control);
        // Immediate starts ramp from zero. Keep nonzero input beyond the first
        // frame so this short one-shot actually exercises positive PCM.
        var owner = try runtime.SampleOwner.init(&.{ 1, 1, 1 });
        const instance = try control.reserveInstance();
        try control.submitPlay(.{ .instance = instance, .owner = &owner, .params = .{} });
        try tick(control);
        var renderer: runtime.RuntimeRenderer = undefined;
        renderer.initInPlace(control, 48_000);
        var output: [128]f32 = undefined;
        renderer.render(&output, 64, 2);
        for (output) |sample| if (!std.math.isFinite(sample)) return error.NonFinitePlayback;
        if (output[0] != 0 or output[2] <= 0 or renderer.renderFrame() != 64) return error.PlaybackFailed;
        try tick(control);
        owner.retire();
        try control.destroy();
        if (!owner.canDestroy()) return error.LeakedOwner;
    }
};

test "production heap init and real playback fit a 512KiB thread stack" {
    var context: SmallStackContext = .{};
    const thread = try std.Thread.spawn(.{ .stack_size = 512 * 1024 }, SmallStackContext.run, .{&context});
    thread.join();
    if (context.failure) |err| {
        std.debug.print("small stack failure: {s}\n", .{@errorName(err)});
        return err;
    }
    try std.testing.expect(context.success.load(.acquire));
}

const PausedRendererAdmission = struct {
    control: *runtime.ControlRuntime,
    entered: std.atomic.Value(bool) = .init(false),
    proceed: std.atomic.Value(bool) = .init(false),
    failure: ?runtime.RuntimeError = null,
    fn hook(raw: *anyopaque, stage: runtime.VoiceBindingStage) void {
        if (stage != .admission_claimed) return;
        const self: *@This() = @ptrCast(@alignCast(raw));
        self.entered.store(true, .release);
        while (!self.proceed.load(.acquire)) std.Thread.yield() catch {};
    }
    fn run(self: *@This()) void {
        self.control.admitVoiceCapacityForContext(7, runtime.virtual_voice.releasePlatform(), runtime.virtual_voice.releaseProfile()) catch |err| {
            self.failure = err;
        };
    }
};

test "in-place renderer construction preserves output on invalid arguments contention and rebinding" {
    const control = try runtime.ControlRuntime.create(std.testing.allocator);
    defer std.testing.allocator.destroy(control);
    defer control.destroy() catch unreachable;
    const renderer = try std.testing.allocator.create(runtime.RuntimeRenderer);
    defer std.testing.allocator.destroy(renderer);
    @memset(std.mem.asBytes(renderer), 0xa5);
    const before = try std.testing.allocator.dupe(u8, std.mem.asBytes(renderer));
    defer std.testing.allocator.free(before);
    try std.testing.expectError(error.InvalidArgument, renderer.initWithLayoutInPlace(control, 0, runtime.channel_layout.stereo));
    try std.testing.expectEqualSlices(u8, before, std.mem.asBytes(renderer));
    try std.testing.expectEqual(@as(?u32, null), control.rendererSampleRate());
    var invalid_layout = runtime.channel_layout.stereo;
    invalid_layout.count = 0;
    try std.testing.expectError(error.UnsupportedChannelLayout, renderer.initWithLayoutInPlace(control, 48_000, invalid_layout));
    try std.testing.expectEqualSlices(u8, before, std.mem.asBytes(renderer));
    var race: PausedRendererAdmission = .{ .control = control };
    control.voice_binding_test_hook = .{ .context = &race, .call = PausedRendererAdmission.hook };
    const thread = try std.Thread.spawn(.{}, PausedRendererAdmission.run, .{&race});
    while (!race.entered.load(.acquire)) std.Thread.yield() catch {};
    const attempt = renderer.initWithLayoutInPlace(control, 48_000, runtime.channel_layout.stereo);
    const untouched = std.mem.eql(u8, before, std.mem.asBytes(renderer));
    race.proceed.store(true, .release);
    thread.join();
    control.voice_binding_test_hook = null;
    try std.testing.expectError(error.ConcurrentControl, attempt);
    try std.testing.expect(untouched);
    if (race.failure) |err| return err;
    const admission_hash = control.voice_admission.?.hash;
    try std.testing.expectError(error.InvalidArgument, renderer.initWithLayoutInPlace(control, 44_100, runtime.channel_layout.stereo));
    try std.testing.expectEqualSlices(u8, before, std.mem.asBytes(renderer));
    try std.testing.expectEqualSlices(u8, &admission_hash, &control.voice_admission.?.hash);
    try std.testing.expectEqual(@as(?u32, null), control.rendererSampleRate());
    try std.testing.expect(!control.voice_binding_active.load(.acquire));
    try renderer.initWithLayoutInPlace(control, 48_000, runtime.channel_layout.stereo);
    try std.testing.expect(renderer.runtime == control);
    try std.testing.expect(renderer.mixer == &control.render_mixer);
    try std.testing.expectEqual(@as(?u32, 48_000), control.rendererSampleRate());
    renderer.mixer.music_gain = 0.25;
    @memcpy(before, std.mem.asBytes(renderer));
    try std.testing.expectError(error.InvalidState, renderer.initWithLayoutInPlace(control, 48_000, runtime.channel_layout.stereo));
    try std.testing.expectEqualSlices(u8, before, std.mem.asBytes(renderer));
    try std.testing.expectEqual(@as(f32, 0.25), renderer.mixer.music_gain);
}

test "future stop cannot target a reused 16bit public handle incarnation" {
    const control = try runtime.ControlRuntime.create(std.testing.allocator);
    defer std.testing.allocator.destroy(control);
    var owner = try runtime.SampleOwner.init(&.{ 1, 1, 1, 1 });
    const old = try control.reserveInstance();
    try control.submitPlay(.{ .instance = old, .owner = &owner, .params = .{} });
    try tick(control);
    const command: runtime.ScheduledCommand = .{ .identity = identity(1, 0, 1, 300, 1), .payload = .{ .stop = .{ .instance = old, .fade_frames = 1 } } };
    const block = try control.prepareSchedule(0, 512, &.{command});
    try control.submitSchedule(block);
    try tick(control);
    var renderer = runtime.RuntimeRenderer.init(control, 48_000);
    var output: [128]f32 = undefined;
    renderer.render(&output, 64, 2);
    try tick(control);
    control.instances.slots[old.index].store(std.math.maxInt(u16), .release);
    const fresh = try control.reserveInstance();
    try std.testing.expect(fresh.eql(old));
    try control.submitPlay(.{ .instance = fresh, .owner = &owner, .params = .{ .loop = true } });
    try tick(control);
    var tail: [896]f32 = undefined;
    renderer.render(&tail, 448, 2);
    try std.testing.expectEqual(@as(usize, 1), renderer.activeVoiceCount());
    try std.testing.expectEqual(scheduler.trace.Reason.invalid_handle, (try control.scheduleResult(block)).?.receipts[0].reason);
    try control.releaseSchedule(block);
    try drain(control, &renderer);
    owner.retire();
    try std.testing.expect(owner.canDestroy());
}

test "atomic group validates the whole target state sequence before touching buses or voices" {
    const control = try runtime.ControlRuntime.create(std.testing.allocator);
    defer std.testing.allocator.destroy(control);
    var owner = try runtime.SampleOwner.init(&.{1});
    const instance = try control.reserveInstance();
    const commands = [_]runtime.ScheduledCommand{
        busCommand(1, 0, 1, 0, 1, 0.25),
        .{ .identity = identity(1, 0, 2, 0, 1), .payload = .{ .play = .{ .instance = instance, .owner = &owner, .params = .{ .gain = 0 } } } },
        .{ .identity = identity(1, 0, 3, 0, 1), .payload = .{ .stop = .{ .instance = instance, .fade_frames = 1 } } },
        .{ .identity = identity(1, 0, 4, 0, 1), .payload = .{ .update = .{ .instance = instance, .params = .{ .gain = 1 }, .ramp_frames = 1 } } },
    };
    const block = try control.prepareSchedule(0, 128, &commands);
    try control.submitSchedule(block);
    try tick(control);
    var renderer = runtime.RuntimeRenderer.init(control, 48_000);
    var output: [128]f32 = undefined;
    renderer.render(&output, 64, 2);
    try std.testing.expectEqual(@as(f32, 1), renderer.mixer.music_gain);
    try std.testing.expectEqual(@as(usize, 0), renderer.activeVoiceCount());
    const result = (try control.scheduleResult(block)).?;
    for (result.receipts[0..result.count]) |receipt| try std.testing.expectEqual(scheduler.trace.Reason.invalid_state, receipt.reason);
    try control.releaseSchedule(block);
    try drain(control, &renderer);
    owner.retire();
    try std.testing.expect(owner.canDestroy());
}

test "durable bounded plan fence survives newer completion while old work is only prepared" {
    const control = try runtime.ControlRuntime.create(std.testing.allocator);
    defer std.testing.allocator.destroy(control);
    const old = try control.prepareSchedule(0, 512, &.{busCommand(1, 0, 1, 256, 1, 0.1)});
    var replacement = busCommand(1, 0, 2, 0, 1, 0.9);
    replacement.identity.token.plan_epoch = @enumFromInt(2);
    const fresh = try control.prepareSchedule(0, 512, &.{replacement});
    try control.submitSchedule(fresh);
    try tick(control);
    var renderer = runtime.RuntimeRenderer.init(control, 48_000);
    var first: [128]f32 = undefined;
    renderer.render(&first, 64, 2);
    try control.releaseSchedule(fresh);
    try control.submitSchedule(old);
    try tick(control);
    var rest: [896]f32 = undefined;
    renderer.render(&rest, 448, 2);
    try std.testing.expectEqual(scheduler.trace.Reason.stale_epoch, (try control.scheduleResult(old)).?.receipts[0].reason);
    try std.testing.expectEqual(@as(f32, 0.9), renderer.mixer.music_gain);
    try control.releaseSchedule(old);
    try std.testing.expectError(error.InvalidState, control.prepareSchedule(640, 768, &.{busCommand(1, 0, 3, 640, 1, 0)}));
    var wrong_context = busCommand(2, 0, 4, 640, 1, 0);
    wrong_context.identity.token.context = @enumFromInt(2);
    try std.testing.expectError(error.InvalidState, control.prepareSchedule(640, 768, &.{wrong_context}));
    for (control.scheduled.fences) |fence| try std.testing.expectEqual(@as(u16, 0), fence.references);
    try control.destroy();
}

test "fence exhaustion and context mismatch roll back every owner pin and reservation" {
    const control = try runtime.ControlRuntime.create(std.testing.allocator);
    defer std.testing.allocator.destroy(control);
    var blocks: [scheduler.default_profile.epoch_fence_capacity]scheduler.Handle = undefined;
    for (&blocks, 0..) |*handle, i| handle.* = try control.prepareSchedule(0, 256, &.{busCommand(i + 1, 0, i + 1, 16, 1, 1)});
    var owner = try runtime.SampleOwner.init(&.{1});
    const instance = try control.reserveInstance();
    var command: runtime.ScheduledCommand = .{ .identity = identity(65, 0, 4096, 16, 1), .payload = .{ .play = .{ .instance = instance, .owner = &owner, .params = .{} } } };
    try std.testing.expectError(error.CommandQueueFull, control.prepareSchedule(0, 256, &.{command}));
    try std.testing.expectEqual(@as(u32, 1), owner.referenceCount());
    try std.testing.expectEqual(@as(usize, 0), control.active_count);
    try std.testing.expectEqual(@as(u64, 1), control.scheduled.telemetry().fence_overflow);
    command.identity.token.context = @enumFromInt(2);
    try std.testing.expectError(error.InvalidState, control.prepareSchedule(0, 256, &.{command}));
    try std.testing.expectEqual(@as(u32, 1), owner.referenceCount());
    for (blocks) |handle| {
        _ = try control.cancelSchedule(.{ .target = handle, .requested_frame = 0 });
        try control.releaseSchedule(handle);
    }
    var renderer = runtime.RuntimeRenderer.init(control, 48_000);
    try drain(control, &renderer);
    owner.retire();
    try std.testing.expect(owner.canDestroy());
}

test "all scheduling Control API mutators and result reads reject reentrant ownership" {
    const control = try runtime.ControlRuntime.create(std.testing.allocator);
    defer std.testing.allocator.destroy(control);
    const block = try control.prepareSchedule(0, 128, &.{busCommand(1, 0, 1, 0, 1, 1)});
    control.control_active.store(true, .release);
    try std.testing.expectError(error.ConcurrentControl, control.submitSchedule(block));
    try std.testing.expectError(error.ConcurrentControl, control.cancelSchedule(.{ .target = block, .requested_frame = 0 }));
    try std.testing.expectError(error.ConcurrentControl, control.releaseSchedule(block));
    try std.testing.expectError(error.ConcurrentControl, control.scheduleAdmission(block));
    try std.testing.expectError(error.ConcurrentControl, control.scheduleResult(block));
    var cursor: u16 = 0;
    try std.testing.expectError(error.ConcurrentControl, control.pollExecutionReceipt(block, &cursor));
    try std.testing.expectError(error.ConcurrentControl, control.cancellationResult(block));
    control.control_active.store(false, .release);
    _ = try control.cancelSchedule(.{ .target = block, .requested_frame = 0 });
    try control.releaseSchedule(block);
    try control.destroy();
}

test "64 phase plan with8 real commands per phase spans16 immutable blocks" {
    const control = try runtime.ControlRuntime.create(std.testing.allocator);
    defer std.testing.allocator.destroy(control);
    var owner = try runtime.SampleOwner.init(&.{1});
    var blocks: [16]scheduler.Handle = undefined;
    for (&blocks, 0..) |*handle, part| {
        var commands: [32]runtime.ScheduledCommand = undefined;
        for (0..4) |local| {
            const phase = part * 4 + local;
            for (0..7) |j| commands[local * 8 + j] = busCommand(1, @intCast(phase), phase * 8 + j + 1, 16 + phase * 16, phase + 1, 1);
            const instance = try control.reserveInstance();
            commands[local * 8 + 7] = .{ .identity = identity(1, @intCast(phase), phase * 8 + 8, 16 + phase * 16, phase + 1), .payload = .{ .play = .{ .instance = instance, .owner = &owner, .params = .{ .bus = .music } } } };
        }
        handle.* = try control.prepareSchedulePart(0, 1280, &commands, 64);
        try control.submitSchedule(handle.*);
    }
    const plan = try control.schedulePlan(blocks[0]);
    try tick(control);
    var renderer = runtime.RuntimeRenderer.init(control, 48_000);
    var backend = try audio.device.RuntimeOfflineBackend.init(&renderer, 256, 2);
    const pcm = try backend.renderFrames(std.testing.allocator, 1280);
    defer std.testing.allocator.free(pcm);
    for (0..64) |phase| try std.testing.expect(pcm[(16 + phase * 16) * 2] > 0);
    var cursor: u16 = 0;
    for (0..64) |phase| {
        const receipt = (try control.pollPlanPhase(plan, &cursor)).?;
        try std.testing.expectEqual(@as(u64, 16 + phase * 16), receipt.effective_frame);
    }
    try std.testing.expect((try control.pollPlanPhase(plan, &cursor)) == null);
    for (blocks) |handle| {
        const result = (try control.scheduleResult(handle)).?;
        try std.testing.expectEqual(@as(u16, 32), result.count);
        for (result.receipts[0..result.count]) |receipt| {
            try receipt.validate();
            try std.testing.expectEqual(receipt.planned_frame, receipt.executed_frame);
        }
        try control.releaseSchedule(handle);
    }
    try tick(control);
    owner.retire();
    try control.destroy();
    try std.testing.expect(owner.canDestroy());
}

test "multi block cancellation retains released phase history and cancels published queued prepared suffixes" {
    for (0..3) |suffix_state| {
        const control = try runtime.ControlRuntime.create(std.testing.allocator);
        defer std.testing.allocator.destroy(control);
        var owner = try runtime.SampleOwner.init(&.{1});
        var commands: [3]runtime.ScheduledCommand = undefined;
        for (&commands, 0..) |*command, phase| {
            const instance = try control.reserveInstance();
            command.* = .{ .identity = identity(1, @intCast(phase), phase + 1, if (phase == 0) 16 else 512 + phase * 64, phase + 1), .payload = .{ .play = .{ .instance = instance, .owner = &owner, .params = .{ .bus = .music } } } };
        }
        const first = try control.prepareSchedulePart(0, 128, commands[0..1], 3);
        const second = try control.prepareSchedulePart(512, 768, commands[1..2], 3);
        const third = try control.prepareSchedulePart(512, 768, commands[2..3], 3);
        const plan = try control.schedulePlan(first);
        try control.submitSchedule(first);
        if (suffix_state == 0) {
            try control.submitSchedule(second);
            try control.submitSchedule(third);
        }
        try tick(control);
        var renderer = runtime.RuntimeRenderer.init(control, 48_000);
        var head: [128]f32 = undefined;
        renderer.render(&head, 64, 2);
        try std.testing.expect(head[32] > 0);
        try control.releaseSchedule(first); // retained facts now live only in plan ledger
        if (suffix_state == 1) {
            try control.submitSchedule(second);
            try control.submitSchedule(third);
        }
        const intent = (try control.cancelSchedule(.{ .plan_target = plan, .requested_frame = 64 })).?;
        try tick(control);
        var tail: [1408]f32 = undefined;
        renderer.render(&tail, 704, 2);
        for (tail) |sample| try std.testing.expectEqual(@as(f32, 0), sample);
        const cancellation = (try control.cancellationResult(intent)).?;
        try cancellation.receipt.validate();
        try std.testing.expectEqual(@as(u32, 1), cancellation.receipt.executed_prefix_count);
        try std.testing.expectEqual(@as(u32, 2), cancellation.receipt.cancelled_suffix_count);
        var cursor: u16 = 0;
        try std.testing.expectEqual(@as(u64, 16), (try control.pollPlanPhase(plan, &cursor)).?.effective_frame);
        try tick(control);
        for ([_]scheduler.Handle{ second, third }) |handle| {
            const result = (try control.scheduleResult(handle)).?;
            try std.testing.expectEqual(scheduler.trace.Result.cancelled, result.receipts[0].result);
            try control.releaseSchedule(handle);
        }
        try tick(control);
        owner.retire();
        try control.destroy();
        try std.testing.expect(owner.canDestroy());
    }
}

test "open plan survives a between block gap and supports later append or cancellation" {
    for ([_]bool{ false, true }) |cancel_gap| {
        const control = try runtime.ControlRuntime.create(std.testing.allocator);
        defer std.testing.allocator.destroy(control);
        const first = try control.prepareSchedulePart(0, 128, &.{busCommand(1, 0, 1, 16, 1, 0.25)}, 2);
        const plan = try control.schedulePlan(first);
        try control.submitSchedule(first);
        try tick(control);
        var renderer = runtime.RuntimeRenderer.init(control, 48_000);
        var head: [128]f32 = undefined;
        renderer.render(&head, 64, 2);
        try control.releaseSchedule(first);
        if (cancel_gap) {
            const intent = (try control.cancelSchedule(.{ .plan_target = plan, .requested_frame = 64 })).?;
            try tick(control);
            renderer.render(&head, 64, 2);
            const cancelled = (try control.cancellationResult(intent)).?;
            try std.testing.expectEqual(@as(u32, 1), cancelled.receipt.executed_prefix_count);
            try std.testing.expectEqual(@as(u32, 1), cancelled.receipt.cancelled_suffix_count);
        } else {
            const second = try control.prepareSchedulePart(192, 384, &.{busCommand(1, 1, 2, 256, 2, 0.75)}, 2);
            try control.submitSchedule(second);
            try tick(control);
            var rest: [640]f32 = undefined;
            renderer.render(&rest, 320, 2);
            try std.testing.expectEqual(@as(f32, 0.75), renderer.mixer.music_gain);
            var cursor: u16 = 0;
            _ = (try control.pollPlanPhase(plan, &cursor)).?;
            try std.testing.expectEqual(@as(u64, 256), (try control.pollPlanPhase(plan, &cursor)).?.effective_frame);
            try control.releaseSchedule(second);
        }
        try control.destroy();
    }
}

test "multipart admission rejects phase group and command collisions and out of order publication" {
    const control = try runtime.ControlRuntime.create(std.testing.allocator);
    defer std.testing.allocator.destroy(control);
    const first = try control.prepareSchedulePart(0, 512, &.{busCommand(1, 0, 1, 16, 1, 1)}, 3);
    try std.testing.expectError(error.InvalidState, control.prepareSchedulePart(0, 512, &.{busCommand(1, 0, 2, 128, 2, 1)}, 3));
    try std.testing.expectError(error.InvalidArgument, control.prepareSchedulePart(0, 512, &.{busCommand(1, 1, 1, 128, 2, 1)}, 3));
    try std.testing.expectError(error.InvalidArgument, control.prepareSchedulePart(0, 512, &.{busCommand(1, 1, 2, 128, 1, 1)}, 3));
    var bad_phase = busCommand(1, 1, 2, 128, 2, 1);
    bad_phase.identity.token.phase_id = @enumFromInt(1);
    try std.testing.expectError(error.InvalidArgument, control.prepareSchedulePart(0, 512, &.{bad_phase}, 3));
    const second = try control.prepareSchedulePart(0, 512, &.{busCommand(1, 1, 2, 128, 2, 1)}, 3);
    try std.testing.expectError(error.InvalidState, control.submitSchedule(second));
    _ = try control.cancelSchedule(.{ .target = second, .requested_frame = 0 });
    try control.releaseSchedule(first);
    try control.releaseSchedule(second);
    try control.destroy();
}

const AccountingRace = struct {
    adapter: *audio.device.RuntimeFixedQuantumAdapter,
    done: std.atomic.Value(bool) = .init(false),
    fn run(self: *@This()) void {
        var buffer: [1026]f32 = undefined;
        for (0..50) |_| for ([_]u32{ 1, 127, 256, 300, 513 }) |frames| self.adapter.render(buffer[0 .. frames * 2], frames);
        self.done.store(true, .release);
    }
};

test "live device accounting is coherent atomically with bounded contention failure" {
    const control = try runtime.ControlRuntime.create(std.testing.allocator);
    defer std.testing.allocator.destroy(control);
    var renderer = runtime.RuntimeRenderer.init(control, 48_000);
    var adapter = try audio.device.RuntimeFixedQuantumAdapter.init(&renderer, 256, 2);
    try std.testing.expectError(error.InvalidArgument, audio.device.RuntimeFixedQuantumAdapter.init(&renderer, 0, 2));
    var context: AccountingRace = .{ .adapter = &adapter };
    const worker = try std.Thread.spawn(.{}, AccountingRace.run, .{&context});
    var observed: usize = 0;
    var coherent = true;
    while (!context.done.load(.acquire)) {
        if (adapter.tryAccounting()) |a| {
            coherent = coherent and a.generated_frames == a.submitted_frames + a.pending_frames + a.flushed_frames and a.pending_end_frame - a.pending_start_frame == a.pending_frames and a.observation_sequence & 1 == 0;
            observed += 1;
        }
        std.Thread.yield() catch {};
    }
    worker.join();
    try std.testing.expect(coherent and observed != 0);
    const before = adapter.tryAccounting().?;
    _ = try adapter.changeEpoch(2);
    const after = adapter.tryAccounting().?;
    try std.testing.expectEqual(before.pending_frames, after.flushed_frames);
    try std.testing.expectEqual(after.generated_frames, after.submitted_frames + after.pending_frames + after.flushed_frames);
    adapter.publication.sequence.store(after.observation_sequence + 1, .release);
    try std.testing.expect(adapter.tryAccounting() == null);
    adapter.publication.sequence.store(after.observation_sequence, .release);
    try control.destroy();
}

test "malformed phase and profile arithmetic fails without overflow or leaked state" {
    const control = try runtime.ControlRuntime.create(std.testing.allocator);
    defer std.testing.allocator.destroy(control);
    var command = busCommand(1, 0, 1, 0, 1, 1);
    command.identity.phase_order = std.math.maxInt(u32);
    try std.testing.expectError(error.InvalidArgument, control.prepareSchedule(0, 128, &.{command}));
    var profile = scheduler.default_profile;
    profile.phases_per_plan = std.math.maxInt(u32);
    profile.commands_per_group = std.math.maxInt(u32);
    try std.testing.expectError(error.InvalidArgument, profile.validate());
    const block = try control.prepareSchedule(0, 128, &.{busCommand(1, 0, 1, 16, 1, 1)});
    try control.submitSchedule(block);
    try tick(control);
    try std.testing.expectError(error.InvalidArgument, control.cancelSchedule(.{ .target = block, .requested_frame = 64 }));
    const intent = (try control.cancelSchedule(.{ .target = block, .requested_frame = 0 })).?;
    try tick(control);
    var renderer = runtime.RuntimeRenderer.init(control, 48_000);
    var output: [128]f32 = undefined;
    renderer.render(&output, 64, 2);
    try (try control.cancellationResult(intent)).?.receipt.validate();
    try control.releaseSchedule(block);
    try control.destroy();
}

test "unbound prepared target cannot rebind after public handle wrap" {
    const control = try runtime.ControlRuntime.create(std.testing.allocator);
    defer std.testing.allocator.destroy(control);
    var owner = try runtime.SampleOwner.init(&.{ 1, 1, 1, 1 });
    const old = try control.reserveInstance();
    try control.submitPlay(.{ .instance = old, .owner = &owner, .params = .{} });
    const command: runtime.ScheduledCommand = .{ .identity = identity(1, 0, 1, 300, 1), .payload = .{ .stop = .{ .instance = old, .fade_frames = 1 } } };
    // No start_order exists until the accepted immediate play reaches Control.
    const block = try control.prepareSchedule(0, 512, &.{command});
    try tick(control);
    var renderer = runtime.RuntimeRenderer.init(control, 48_000);
    var first: [128]f32 = undefined;
    renderer.render(&first, 64, 2);
    try tick(control);
    control.instances.slots[old.index].store(std.math.maxInt(u16), .release);
    const fresh = try control.reserveInstance();
    try std.testing.expect(fresh.eql(old));
    try control.submitPlay(.{ .instance = fresh, .owner = &owner, .params = .{ .loop = true } });
    try tick(control);
    try control.submitSchedule(block);
    try tick(control);
    var rest: [896]f32 = undefined;
    renderer.render(&rest, 448, 2);
    const result = (try control.scheduleResult(block)).?;
    try std.testing.expectEqual(scheduler.trace.Reason.invalid_handle, result.receipts[0].reason);
    try std.testing.expectEqual(@as(usize, 1), renderer.activeVoiceCount());
    try control.releaseSchedule(block);
    owner.retire();
    try drain(control, &renderer);
    try std.testing.expect(owner.canDestroy());
}

test "stopped future play cannot revive after ordinary instance index reuse" {
    const control = try runtime.ControlRuntime.create(std.testing.allocator);
    defer std.testing.allocator.destroy(control);
    var owner = try runtime.SampleOwner.init(&.{ 1, 1, 1, 1 });
    const old = try control.reserveInstance();
    const command: runtime.ScheduledCommand = .{ .identity = identity(1, 0, 1, 300, 1), .payload = .{ .play = .{ .instance = old, .owner = &owner, .params = .{} } } };
    const block = try control.prepareSchedule(0, 512, &.{command});
    try control.submitSchedule(block);
    try tick(control);
    try control.submitStop(.{ .instance = old, .fade_frames = 1 });
    try tick(control);
    var renderer = runtime.RuntimeRenderer.init(control, 48_000);
    var first: [128]f32 = undefined;
    renderer.render(&first, 64, 2);
    try tick(control);
    const fresh = try control.reserveInstance();
    try std.testing.expectEqual(old.index, fresh.index);
    try control.submitPlay(.{ .instance = fresh, .owner = &owner, .params = .{} });
    try tick(control);
    renderer.render(&first, 64, 2);
    try tick(control);
    var rest: [768]f32 = undefined;
    renderer.render(&rest, 384, 2);
    const result = (try control.scheduleResult(block)).?;
    try std.testing.expectEqual(scheduler.trace.Reason.invalid_handle, result.receipts[0].reason);
    for (rest) |sample| try std.testing.expectEqual(@as(f32, 0), sample);
    try control.releaseSchedule(block);
    try tick(control);
    owner.retire();
    try control.destroy();
    try std.testing.expect(owner.canDestroy());
}

test "later phase update cannot revive a voice already stopping" {
    const control = try runtime.ControlRuntime.create(std.testing.allocator);
    defer std.testing.allocator.destroy(control);
    var owner = try runtime.SampleOwner.init(&.{1});
    const instance = try control.reserveInstance();
    const commands = [_]runtime.ScheduledCommand{
        .{ .identity = identity(1, 0, 1, 0, 1), .payload = .{ .play = .{ .instance = instance, .owner = &owner, .params = .{ .loop = true } } } },
        .{ .identity = identity(1, 1, 2, 16, 2), .payload = .{ .stop = .{ .instance = instance, .fade_frames = 64 } } },
        .{ .identity = identity(1, 2, 3, 32, 3), .payload = .{ .update = .{ .instance = instance, .params = .{ .gain = 1 }, .ramp_frames = 1 } } },
    };
    const block = try control.prepareSchedule(0, 256, &commands);
    try control.submitSchedule(block);
    try tick(control);
    var renderer = runtime.RuntimeRenderer.init(control, 48_000);
    var pcm: [512]f32 = undefined;
    renderer.render(&pcm, 256, 2);
    const result = (try control.scheduleResult(block)).?;
    try std.testing.expectEqual(scheduler.trace.Reason.invalid_state, result.receipts[2].reason);
    try std.testing.expectEqual(@as(usize, 0), renderer.activeVoiceCount());
    for (pcm[160..]) |sample| try std.testing.expectEqual(@as(f32, 0), sample);
    try control.releaseSchedule(block);
    try tick(control);
    owner.retire();
    try control.destroy();
    try std.testing.expect(owner.canDestroy());
}

const PausedAcquire = struct {
    renderer: *runtime.RuntimeRenderer,
    index: usize,
    paused: std.atomic.Value(bool) = .init(false),
    proceed: std.atomic.Value(bool) = .init(false),
    fn hook(raw: *anyopaque, stage: scheduler.GateStage) void {
        const self: *@This() = @ptrCast(@alignCast(raw));
        if (stage != .acquire_scan or self.renderer.runtime.scheduled.test_scan_index != self.index) return;
        self.paused.store(true, .release);
        while (!self.proceed.load(.acquire)) std.atomic.spinLoopHint(); // test harness only
    }
    fn run(self: *@This()) void {
        var pcm: [128]f32 = undefined;
        self.renderer.render(&pcm, 64, 2);
    }
};

test "partial publication visibility rejects a phase without its prefix and records actual admissions" {
    const control = try runtime.ControlRuntime.create(std.testing.allocator);
    defer std.testing.allocator.destroy(control);
    const first = try control.prepareSchedulePart(0, 128, &.{busCommand(1, 0, 1, 0, 1, 0.1)}, 2);
    const second = try control.prepareSchedulePart(0, 128, &.{busCommand(1, 1, 2, 0, 2, 0.2)}, 2);
    try control.submitSchedule(first);
    try control.submitSchedule(second);
    var renderer = runtime.RuntimeRenderer.init(control, 48_000);
    var context: PausedAcquire = .{ .renderer = &renderer, .index = second.index };
    control.scheduled.test_hook = .{ .context = &context, .call = PausedAcquire.hook };
    const worker = try std.Thread.spawn(.{}, PausedAcquire.run, .{&context});
    while (!context.paused.load(.acquire)) std.atomic.spinLoopHint();
    // Render has missed the earlier queued slot; Control publishes both parts.
    const publication = tick(control);
    context.proceed.store(true, .release);
    worker.join();
    control.scheduled.test_hook = null;
    try publication;
    const later = (try control.scheduleResult(second)).?;
    const earlier = (try control.scheduleResult(first)).?;
    try std.testing.expectEqual(scheduler.trace.Reason.invalid_state, later.receipts[0].reason);
    try std.testing.expectEqual(scheduler.trace.AdmissionDisposition.admitted, later.admission.?.disposition);
    try std.testing.expectEqual(@as(u64, 0), later.admission.?.frame);
    try std.testing.expectEqual(scheduler.trace.AdmissionDisposition.rejected, earlier.admission.?.disposition);
    try std.testing.expectEqual(@as(u64, 0), earlier.admission.?.frame);
    try std.testing.expect(later.admission.?.gate_order < earlier.admission.?.gate_order);
    try std.testing.expectEqual(@as(f32, 1), renderer.mixer.music_gain);
    try control.releaseSchedule(first);
    try control.releaseSchedule(second);
    try control.destroy();
}

test "published plan intent excludes local cancellation while Render accesses a prepared target" {
    const control = try runtime.ControlRuntime.create(std.testing.allocator);
    defer std.testing.allocator.destroy(control);
    const block = try control.prepareSchedule(0, 128, &.{busCommand(1, 0, 1, 0, 1, 0.1)});
    const plan = try control.schedulePlan(block);
    const first = (try control.cancelSchedule(.{ .plan_target = plan, .requested_frame = 0 })).?;
    try tick(control);
    var renderer = runtime.RuntimeRenderer.init(control, 48_000);
    var context: PausedInvalidation = .{ .renderer = &renderer };
    control.scheduled.test_hook = .{ .context = &context, .call = PausedInvalidation.hook };
    const worker = try std.Thread.spawn(.{}, PausedInvalidation.run, .{&context});
    while (!context.paused.load(.acquire)) std.atomic.spinLoopHint();
    const second_result = control.cancelSchedule(.{ .target = block, .requested_frame = 0 });
    const publication = tick(control);
    context.proceed.store(true, .release);
    worker.join();
    control.scheduled.test_hook = null;
    const second = (try second_result).?; // must enter Render lane, never local write
    try publication;
    const effective = (try control.cancellationResult(first)).?;
    try std.testing.expectEqual(scheduler.trace.ExecutionState.prepared, effective.receipt.state_before);
    try effective.receipt.validate();
    try std.testing.expectEqual(scheduler.trace.Result.too_late, (try control.cancellationResult(second)).?.receipt.result);
    try tick(control);
    try control.releaseSchedule(block);
    try control.destroy();
}

test "closed plan epoch guard resets when a larger plan id starts" {
    const control = try runtime.ControlRuntime.create(std.testing.allocator);
    defer std.testing.allocator.destroy(control);
    var renderer = runtime.RuntimeRenderer.init(control, 48_000);
    var pcm: [512]f32 = undefined;
    for ([_]struct { id: u64, epoch: u64 }{ .{ .id = 1, .epoch = 99 }, .{ .id = 2, .epoch = 1 }, .{ .id = 2, .epoch = 2 } }, 0..) |version, i| {
        const frame: u64 = @intCast(i * 256 + (if (i == 0) @as(usize, 0) else 128));
        var command = busCommand(version.id, 0, i + 1, frame, 1, 0.5);
        command.identity.token.plan_epoch = @enumFromInt(version.epoch);
        const block = try control.prepareSchedule(frame, frame + 128, &.{command});
        try control.submitSchedule(block);
        try tick(control);
        renderer.render(&pcm, 256, 2);
        try std.testing.expectEqual(scheduler.trace.Result.success, (try control.scheduleResult(block)).?.receipts[0].result);
        try control.releaseSchedule(block);
    }
    try control.destroy();
}

test "staged shutdown keeps Render alive for future blocks intents and between-part gaps" {
    for (0..3) |scenario| {
        const control = try runtime.ControlRuntime.create(std.testing.allocator);
        defer std.testing.allocator.destroy(control);
        var renderer = runtime.RuntimeRenderer.init(control, 48_000);
        const block = try control.prepareSchedulePart(0, 2048, &.{busCommand(1, 0, 1, if (scenario == 0) 1024 else 0, 1, 0.5)}, if (scenario == 2) 2 else 1);
        if (scenario != 1) {
            try control.submitSchedule(block);
            try tick(control);
        } else {
            _ = try control.cancelSchedule(.{ .plan_target = try control.schedulePlan(block), .requested_frame = 0 });
            try tick(control);
        }
        var pcm: [128]f32 = undefined;
        if (scenario == 2) {
            renderer.render(&pcm, 64, 2);
            try control.releaseSchedule(block); // only durable open plan remains
        }
        try control.submitShutdown();
        try tick(control);
        try std.testing.expectError(error.DrainPending, control.drainStatus());
        renderer.render(&pcm, 64, 2);
        try tick(control);
        try control.drainStatus(); // terminal receipts do not require another callback
        try control.destroy();
    }
}

test "stop before a prepared play is published permanently suppresses that reservation" {
    const control = try runtime.ControlRuntime.create(std.testing.allocator);
    defer std.testing.allocator.destroy(control);
    var owner = try runtime.SampleOwner.init(&.{1});
    const instance = try control.reserveInstance();
    const command: runtime.ScheduledCommand = .{ .identity = identity(1, 0, 1, 300, 1), .payload = .{ .play = .{ .instance = instance, .owner = &owner, .params = .{} } } };
    const block = try control.prepareSchedule(0, 512, &.{command});
    try control.submitStop(.{ .instance = instance, .fade_frames = 1 });
    try tick(control);
    // Publishing assigns a different start_order; the earlier stop must remain
    // authoritative for the reservation even before its completion is consumed.
    try control.submitSchedule(block);
    try tick(control);
    var renderer = runtime.RuntimeRenderer.init(control, 48_000);
    var pcm: [1024]f32 = undefined;
    renderer.render(&pcm, 512, 2);
    const result = (try control.scheduleResult(block)).?;
    try std.testing.expectEqual(scheduler.trace.Reason.invalid_handle, result.receipts[0].reason);
    for (pcm) |sample| try std.testing.expectEqual(@as(f32, 0), sample);
    try control.releaseSchedule(block);
    try tick(control);
    owner.retire();
    try control.destroy();
    try std.testing.expect(owner.canDestroy());
}

test "64 phases of8 sample starts stream512 commands through bounded voice reservations" {
    const control = try runtime.ControlRuntime.create(std.testing.allocator);
    defer std.testing.allocator.destroy(control);
    var owner = try runtime.SampleOwner.init(&.{1});
    var renderer = runtime.RuntimeRenderer.init(control, 48_000);
    var plan: ?scheduler.Handle = null;
    var phase_cursor: u16 = 0;
    var pcm: [1024]f32 = undefined;
    for (0..8) |chunk| {
        var blocks: [2]scheduler.Handle = undefined;
        const start = renderer.renderFrame();
        for (&blocks, 0..) |*block, part| {
            var commands: [32]runtime.ScheduledCommand = undefined;
            for (&commands, 0..) |*command, local| {
                const phase = chunk * 8 + part * 4 + local / 8;
                const instance = try control.reserveInstance();
                command.* = .{ .identity = identity(1, @intCast(phase), phase * 8 + local % 8 + 1, start + 256 + (part * 4 + local / 8) * 16, phase + 1), .payload = .{ .play = .{ .instance = instance, .owner = &owner, .params = .{ .bus = .music, .gain = 0.1, .lowpass_hz = 24_000 } } } };
            }
            block.* = try control.prepareSchedulePart(start + 256, start + 512, &commands, 64);
            try control.submitSchedule(block.*);
        }
        if (plan == null) plan = try control.schedulePlan(blocks[0]);
        try tick(control);
        renderer.render(&pcm, 512, 2);
        for (0..8) |local| {
            const frame = 256 + local * 16;
            try std.testing.expectApproxEqAbs(@as(f32, 0.8 / @sqrt(2.0)), pcm[frame * 2], 0.000001); // all eight real stems contributed
            const receipt = (try control.pollPlanPhase(plan.?, &phase_cursor)).?;
            try std.testing.expectEqual(start + frame, receipt.effective_frame);
        }
        for (blocks) |block| {
            const result = (try control.scheduleResult(block)).?;
            for (result.receipts[0..result.count]) |receipt| try std.testing.expectEqual(scheduler.trace.Result.success, receipt.result);
            try control.releaseSchedule(block);
        }
        try tick(control); // returns all 64 completed reservation and owner leases
        try std.testing.expectEqual(@as(u32, 0), control.telemetry().live_instances);
    }
    try std.testing.expectEqual(@as(u16, 64), phase_cursor);
    owner.retire();
    try control.destroy();
    try std.testing.expect(owner.canDestroy());
}

test "full immediate journal retains accepted play ticket and owner through bounded shutdown drain" {
    const control = try runtime.ControlRuntime.create(std.testing.allocator);
    defer std.testing.allocator.destroy(control);
    for (0..runtime.normal_command_capacity) |_| try control.submitBus(.{ .bus = .sfx, .gain = 0.5, .ramp_frames = 1 });
    for (0..8) |_| try tick(control);
    for (0..128) |_| try control.submitBus(.{ .bus = .music, .gain = 0.25, .ramp_frames = 1 });
    try tick(control); // fixed journal pressure leaves the exact next ticket queued
    var facts: admission_report.Journal = .{ .accepted_plays = 0, .drain_pending_errors = 0, .validated_completions = 0 };
    var owner = try runtime.SampleOwner.init(&.{1});
    const instance = try control.reserveInstance();
    try control.submitPlay(.{ .instance = instance, .owner = &owner, .params = .{ .loop = true } });
    facts.accepted_plays.? += 1;
    try control.submitShutdown();
    owner.retire();
    const retained_ticket = control.next_control_sequence;
    facts.retained_sequence_before = retained_ticket;
    const blocked_drained = try control.controlTick(runtime.max_control_drain);
    try std.testing.expectEqual(@as(usize, 0), blocked_drained);
    facts.blocked_drained = blocked_drained;
    facts.retained_sequence_after = control.next_control_sequence;
    try std.testing.expectEqual(retained_ticket, control.next_control_sequence);
    try std.testing.expect(!owner.canDestroy());
    facts.retained_owner_references = owner.referenceCount();
    try std.testing.expectError(error.DrainPending, control.drainStatus());
    facts.drain_pending_errors.? += 1;
    var renderer = runtime.RuntimeRenderer.init(control, 48_000);
    var pcm: [128]f32 = undefined;
    renderer.render(&pcm, 64, 2);
    try tick(control); // accepted play and shutdown are consumed in exact ticket order
    renderer.render(&pcm, 64, 2);
    for (pcm) |sample| try std.testing.expectEqual(@as(f32, 0), sample);
    try tick(control);
    const receipt = control.pollCompletion().?;
    try std.testing.expect(receipt.instance.eql(instance));
    facts.validated_completions.? += 1;
    try std.testing.expect(control.pollCompletion() == null);
    try control.drainStatus();
    try control.destroy();
    try std.testing.expect(owner.canDestroy());
    facts.final_owner_references = owner.referenceCount();
    facts.cleanup = admissionCleanup(control);
    try emitAdmissionReport(.{ .accepted_journal_retention = facts });
}

const ResumeOwnerPin = struct {
    owner: *runtime.SampleOwner,
    references: u32,
    resumed: bool = false,
    fn hook(raw: *anyopaque, stage: scheduler.GateStage) void {
        const self: *@This() = @ptrCast(@alignCast(raw));
        if (stage != .before_span or self.resumed) return;
        self.resumed = true;
        self.owner.references.store(self.references, .release);
    }
};

test "retained immediate deltas compare frame before ticket against future scheduled work" {
    const control = try runtime.ControlRuntime.create(std.testing.allocator);
    defer std.testing.allocator.destroy(control);
    const block = try control.prepareSchedule(0, 128, &.{busCommand(1, 0, 1, 64, 1, 0.9)});
    try control.submitSchedule(block); // earlier ticket, later execution frame
    try tick(control);
    var owner = try runtime.SampleOwner.init(&.{1});
    const instance = try control.reserveInstance();
    try control.submitPlay(.{ .instance = instance, .owner = &owner, .params = .{} });
    try control.submitBus(.{ .bus = .music, .gain = 0.2, .ramp_frames = 1 });
    try tick(control);
    var context: ResumeOwnerPin = .{ .owner = &owner, .references = owner.references.load(.acquire) };
    owner.references.store(std.math.maxInt(u32), .release);
    control.scheduled.test_hook = .{ .context = &context, .call = ResumeOwnerPin.hook };
    var renderer = runtime.RuntimeRenderer.init(control, 48_000);
    var pcm: [256]f32 = undefined;
    renderer.render(&pcm, 128, 2);
    control.scheduled.test_hook = null;
    try std.testing.expectEqual(@as(u64, 1), control.telemetry().pin_misses);
    try std.testing.expectEqual(@as(f32, 0.9), renderer.mixer.music_gain);
    try std.testing.expectEqual(@as(u64, 64), (try control.scheduleResult(block)).?.receipts[0].executed_frame);
    try control.releaseSchedule(block);
    try tick(control);
    owner.retire();
    try control.destroy();
    try std.testing.expect(owner.canDestroy());
}

const PausedPreparedSpan = struct {
    renderer: *runtime.RuntimeRenderer,
    paused: std.atomic.Value(bool) = .init(false),
    proceed: std.atomic.Value(bool) = .init(false),
    fn hook(raw: *anyopaque, stage: scheduler.GateStage) void {
        if (stage != .before_span) return;
        const self: *@This() = @ptrCast(@alignCast(raw));
        self.paused.store(true, .release);
        while (!self.proceed.load(.acquire)) std.atomic.spinLoopHint(); // test harness only
    }
    fn run(self: *@This()) void {
        var pcm: [128]f32 = undefined;
        self.renderer.render(&pcm, 64, 2);
    }
};

test "prepared cancellation records observed frontier independently of historical request" {
    const control = try runtime.ControlRuntime.create(std.testing.allocator);
    defer std.testing.allocator.destroy(control);
    var renderer = runtime.RuntimeRenderer.init(control, 48_000);
    var pcm: [128]f32 = undefined;
    renderer.render(&pcm, 64, 2);
    const block = try control.prepareSchedule(192, 384, &.{busCommand(1, 0, 1, 256, 1, 0.5)});
    try std.testing.expect((try control.cancelSchedule(.{ .target = block, .requested_frame = 16 })) == null);
    const result = (try control.scheduleResult(block)).?;
    const cancellation = result.cancellation.?;
    try std.testing.expectEqual(@as(u64, 16), cancellation.cancel_requested_frame);
    try std.testing.expectEqual(@as(u64, 64), cancellation.effective_frame);
    try std.testing.expectEqual(@as(u64, 64), cancellation.commit_horizon);
    try std.testing.expectEqual(scheduler.trace.ExecutionState.prepared, cancellation.state_before);
    try cancellation.validate();
    try std.testing.expectEqual(@as(f32, 1), renderer.mixer.music_gain);
    try control.releaseSchedule(block);

    // Shutdown uses the same generated-frontier convention even when Render
    // has already committed a later span but has not generated it yet.
    const abandoned = try control.prepareSchedule(192, 384, &.{busCommand(2, 0, 2, 256, 1, 0.5)});
    var context: PausedPreparedSpan = .{ .renderer = &renderer };
    control.scheduled.test_hook = .{ .context = &context, .call = PausedPreparedSpan.hook };
    const worker = try std.Thread.spawn(.{}, PausedPreparedSpan.run, .{&context});
    while (!context.paused.load(.acquire)) std.atomic.spinLoopHint();
    const shutdown = control.submitShutdown();
    const applied = tick(control);
    context.proceed.store(true, .release);
    worker.join();
    control.scheduled.test_hook = null;
    try shutdown;
    try applied;
    const stopped = (try control.scheduleResult(abandoned)).?.cancellation.?;
    try std.testing.expectEqual(@as(u64, 64), stopped.cancel_requested_frame);
    try std.testing.expectEqual(@as(u64, 64), stopped.effective_frame);
    try std.testing.expectEqual(@as(u64, 128), stopped.commit_horizon);
    try stopped.validate();
    try control.releaseSchedule(abandoned);
    try control.destroy();
}

const PrepareHorizonProbe = struct {
    points: [2]scheduler.OfflineCheckpoint = undefined,
    count: usize = 0,
    observed: ?u64 = null,
    fn checkpoint(raw: *anyopaque, value: scheduler.OfflineCheckpoint) void {
        const self: *PrepareHorizonProbe = @ptrCast(@alignCast(raw));
        if (value.site != .scheduler_prepare_horizon) return;
        std.debug.assert(self.count < self.points.len);
        self.points[self.count] = value;
        self.count += 1;
    }
    fn observation(raw: *anyopaque, value: scheduler.ControlObservation) void {
        const self: *PrepareHorizonProbe = @ptrCast(@alignCast(raw));
        if (value == .prepare_horizon) self.observed = value.prepare_horizon.horizon;
    }
};

test "actual prepare horizon acquire has its own offline checkpoint pair" {
    const control = try runtime.ControlRuntime.create(std.testing.allocator);
    defer std.testing.allocator.destroy(control);
    var probe: PrepareHorizonProbe = .{};
    control.scheduled.control_sink = .{ .context = &probe, .emit = PrepareHorizonProbe.observation };
    control.scheduled.offline_causal_replay = .{ .context = &probe, .checkpoint = PrepareHorizonProbe.checkpoint };
    control.scheduled.commit_horizon.store(32, .release);
    _ = try control.prepareSchedule(4096, 4160, &.{busCommand(1, 0, 1, 4096, 1, 1)});
    try std.testing.expectEqual(@as(usize, 2), probe.count);
    try std.testing.expectEqual(.before, probe.points[0].edge);
    try std.testing.expectEqual(.after, probe.points[1].edge);
    try std.testing.expectEqual(@as(u64, 32), probe.points[1].value);
    try std.testing.expectEqual(probe.observed.?, probe.points[1].value);
    try std.testing.expectEqual(@as(u64, 0), probe.points[1].index);
    try std.testing.expectEqual(@as(u64, 0), probe.points[1].generation);
    control.scheduled.offline_causal_replay = null;
    control.scheduled.control_sink = null;
    var renderer = runtime.RuntimeRenderer.init(control, 48_000);
    try drain(control, &renderer);
}

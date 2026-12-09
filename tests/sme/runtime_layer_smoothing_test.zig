//! Actual observed-Control Director smoothing -> retained M2 -> public PCM.
const std = @import("std");
const f = @import("sme-runtime-layer-gain-fixture");
const music = f.music;
const rt = f.runtime.audio.runtime;
const t = std.testing;
const a = t.allocator;
const Ticket = music.MusicRequestTicketV1;
const Terminal = @FieldType(@FieldType(music.MusicRuntimeReceiptV1, "event"), "terminal");
fn take(run: *f.runtime.Run, ticket: Ticket) !?Terminal {
    var result: ?Terminal = null;
    while (try run.owner.pollReceiptV1()) |receipt| if (std.meta.eql(receipt.ticket, ticket) and receipt.event == .terminal) {
        if (result != null) return error.DuplicateTerminal;
        result = receipt.event.terminal;
    };
    return result;
}
fn create(bytes: []const u8, bindings: []const music.MusicLayerGainBindingV1) !*f.runtime.Run {
    const run = try f.runtime.Run.create(.{ .control_driver = .integrated, .quantum_frames = 64, .layer_gain = .{ .bindings = bindings, .parameter_sampling = .observed_control_v1 } });
    errdefer f.finish(run);
    try f.load(run, bytes);
    return run;
}
fn parameter(run: *f.runtime.Run, value: f32) !Ticket {
    const ticket = try run.owner.submitV1(run.bank.?, .{ .set_parameter = .{ .parameter = f.parameter, .value = value } });
    try run.pump();
    return ticket;
}
fn compareTail(source: []const f32, actual: []const f32, gain: f32) !void {
    const ratio = gain / std.math.pow(f32, 10, @as(f32, -6.0 / 20.0));
    var nonzero: usize = 0;
    for (source[source.len - 128 ..], actual[actual.len - 128 ..]) |reference, value| {
        try t.expectApproxEqAbs(reference * ratio, value, 0.00001);
        nonzero += @intFromBool(@abs(reference) > 0.001);
    }
    try t.expect(nonzero > 8);
}

test "observed Control smoothing uses real Q16 values and separate M2 phases with exact PCM" {
    const bytes = try f.build(512);
    defer a.free(bytes);
    const list = f.bindings(0);
    const baseline = try create(bytes, &list);
    defer f.finish(baseline);
    const run = try create(bytes, &list);
    defer f.finish(run);
    try f.start(baseline);
    try f.start(run);
    const ticket = try parameter(run, 0);
    const generation = run.owner.generation.?;
    const current = (try generation.layer_owner.?.get(run.owner.active_group.?)).?;
    const accepted = current.driver.accepted.?;
    try t.expectEqual(@as(u64, 256), accepted.accepted_control_frame);
    try t.expect(try take(run, ticket) == null);
    try t.expectEqual(@as(u64, 1), current.controller.last_input_order);
    try t.expect(current.controller.last_input_order != ticket.request_id);
    for ([_]f32{ 0.25, 0.125, 0 }) |target| {
        const left = try baseline.render(256);
        defer a.free(left);
        const right = try run.render(256);
        defer a.free(right);
        try compareTail(left, right, target);
        try baseline.pump();
        try run.pump();
        try t.expectEqualDeep(accepted, generation.director.?.last_position.?);
        try t.expectEqual(@as(u64, 256), generation.director.?.parameters[0].start_frame);
        try t.expectEqual(@as(u32, 512), generation.director.?.parameters[0].duration);
        if (target == 0.25) {
            const actual = (try take(run, ticket)).?;
            try t.expect(actual == .executed);
            try t.expectEqual(@as(u64, 384), actual.executed.effective_frame);
            try t.expectEqual(@as(i32, 32768), generation.director.?.values[0]);
        } else try t.expect(try take(run, ticket) == null);
    }
    try t.expectEqual(@as(i32, 0), generation.director.?.values[0]);
    try t.expectEqual(@as(u64, 3), current.controller.last_input_order);
    try t.expectEqualDeep(accepted, current.driver.accepted.?);
    try t.expect(current.driver.pending == null);
}

test "a newly armed smoothing trajectory owns an actual first phase even for an equal initial target" {
    const bytes = try f.build(512);
    defer a.free(bytes);
    const list = f.bindings(0);
    const run = try create(bytes, &list);
    defer f.finish(run);
    try f.start(run);
    // The new profile still preflights real admission before Director mutation.
    const original_parameters = run.owner.generation.?.director.?.parameters;
    const original_position = run.owner.generation.?.director.?.last_position;
    const old_plan = run.owner.next_plan_id;
    run.owner.next_plan_id = std.math.maxInt(u64);
    const failed = try run.owner.submitV1(run.bank.?, .{ .set_parameter = .{ .parameter = f.parameter, .value = 0.5 } });
    const failed_pump = run.pump();
    run.owner.next_plan_id = old_plan;
    try t.expectError(error.Overflow, failed_pump);
    const failed_result = (try take(run, failed)).?;
    try t.expect(failed_result == .rejected and failed_result.rejected == .resource_limit);
    try t.expectEqualDeep(original_parameters, run.owner.generation.?.director.?.parameters);
    try t.expectEqualDeep(original_position, run.owner.generation.?.director.?.last_position);
    const first = try parameter(run, 0.5);
    for (0..4) |_| {
        try f.advance(run, 256);
        try run.pump();
    }
    try t.expect((try take(run, first)).? == .executed);
    const generation = run.owner.generation.?;
    const current = (try generation.layer_owner.?.get(run.owner.active_group.?)).?;
    const before = current.controller.last_input_order;
    const frame = try run.control.earliestPlanFrame();
    const next = try parameter(run, 0.25);
    try t.expectEqual(@as(i32, 32768), generation.director.?.values[0]);
    try t.expectEqual(@as(f32, 0.125), current.controller.states[0].desired.gain);
    try t.expectEqual(before + 1, current.controller.last_input_order);
    try t.expect(current.pending_request != null and current.driver.pending != null);
    try t.expect(try take(run, next) == null);
    try f.advance(run, 256);
    try run.pump();
    const actual = (try take(run, next)).?;
    try t.expect(actual == .executed);
    try t.expectEqual(frame, actual.executed.effective_frame);
    try t.expectEqualDeep(next, current.driver.ticket.?);
}

const Mutation = struct {
    run: *f.runtime.Run,
    block: ?rt.scheduler.Handle = null,
    plan: ?rt.scheduler.Handle = null,
    error_value: ?anyerror = null,
    fn hook(raw: *anyopaque, stage: music.MusicRuntime.TickStage) void {
        const self: *Mutation = @ptrCast(@alignCast(raw));
        if (stage != .after_prepare or self.block != null or self.error_value != null) return;
        self.prepare() catch |err| {
            self.error_value = err;
        };
    }
    fn prepare(self: *Mutation) !void {
        const owner = self.run.owner;
        const scope = owner.tick_scope.?;
        try scope.requirePhase(.prepare);
        // Consume the actual existing plan owner only while both guards are held.
        const id = owner.next_plan_id;
        owner.next_plan_id = try std.math.add(u64, id, 1);
        const frame = try scope.earliestPlanFrame();
        const identity: rt.scheduler.CommandIdentity = .{ .command_id = 1, .group_id = id, .execute_frame = frame, .phase_order = 0, .token = .{ .context = @enumFromInt(owner.config.context), .asset_generation = owner.bankGeneration(), .transport_epoch = @enumFromInt(owner.generation.?.transport.transport_epoch), .plan_id = @enumFromInt(id), .plan_epoch = @enumFromInt(1), .phase_id = @enumFromInt(1) } };
        self.block = try scope.prepareSchedule(frame, frame + 1, &.{.{ .identity = identity, .payload = .{ .group_seek = .{ .group = owner.active_group.?, .cursor = 37 } } }});
        self.plan = try scope.schedulePlan(self.block.?);
        try scope.submitSchedule(self.block.?);
    }
    fn cleanup(self: *Mutation) void {
        self.run.owner.test_tick_hook = null;
        if (self.block) |block| {
            if ((self.run.control.scheduleResult(block) catch null) == null) {
                _ = self.run.control.cancelSchedule(.{ .target = block, .requested_frame = self.run.control.scheduled.render_frame.load(.acquire) }) catch null;
                f.advance(self.run, 256) catch {};
                self.run.pump() catch {};
            }
            self.run.control.releaseSchedule(block) catch |err| std.debug.print("smoothing mutation cleanup: {s}\n", .{@errorName(err)});
            self.block = null;
        }
    }
};
test "actual earlier Render mutation rejects the initial binding once and leaves no ghost driver" {
    const bytes = try f.build(512);
    defer a.free(bytes);
    const list = f.bindings(0);
    const run = try create(bytes, &list);
    defer f.finish(run);
    try f.start(run);
    var mutation: Mutation = .{ .run = run };
    defer mutation.cleanup();
    run.owner.test_tick_hook = .{ .context = &mutation, .call = Mutation.hook };
    try run.pump();
    run.owner.test_tick_hook = null;
    if (mutation.error_value) |err| return err;
    const ticket = try parameter(run, 0);
    const current = (try run.owner.generation.?.layer_owner.?.get(run.owner.active_group.?)).?;
    const order = current.controller.last_input_order;
    const accepted = current.driver.accepted.?;
    try f.advance(run, 256);
    try run.pump();
    var cursor: u16 = 0;
    const mutation_phase = (try run.control.pollPlanPhase(mutation.plan.?, &cursor)).?;
    try t.expect(mutation_phase.outcome == .executed);
    const actual = (try take(run, ticket)).?;
    try t.expect(actual == .rejected);
    try t.expectEqual(actual.rejected, current.driver.failure.?);
    try t.expect(!current.driver.enabled and current.driver.pending == null and current.pending_request == null);
    for (0..4) |_| {
        try f.advance(run, 256);
        try run.pump();
    }
    try t.expectEqual(order, current.controller.last_input_order);
    try t.expectEqualDeep(accepted, current.driver.accepted.?);
    try t.expect(try take(run, ticket) == null);
    try t.expectEqual(@as(usize, 0), (try run.control.layerProgramUsage()).programs);
}

test "real pending M2 pressure coalesces observed values without restarting the Director clock" {
    const bytes = try f.build(512);
    defer a.free(bytes);
    const list = f.bindings(1000);
    const run = try create(bytes, &list);
    defer f.finish(run);
    try f.start(run);
    const ticket = try parameter(run, 0);
    const generation = run.owner.generation.?;
    const current = (try generation.layer_owner.?.get(run.owner.active_group.?)).?;
    const accepted = current.driver.accepted.?;
    try f.advance(run, 64);
    try run.pump();
    try t.expectEqual(@as(u64, 1), current.controller.last_input_order);
    try t.expectEqual(@as(i32, 57344), generation.director.?.values[0]);
    try t.expectEqual(@as(i32, 65536), current.driver.values[0]);
    try t.expect(try take(run, ticket) == null);
    try f.advance(run, 64);
    try run.pump();
    try t.expectEqual(@as(u64, 1), current.controller.last_input_order);
    try f.advance(run, 512);
    try run.pump();
    const done = (try take(run, ticket)).?;
    try t.expect(done == .executed);
    try t.expectEqual(@as(u64, 384), done.executed.effective_frame);
    try t.expectEqual(@as(u64, 2), current.controller.last_input_order);
    try t.expectEqual(@as(i32, 0), current.driver.values[0]);
    try t.expectEqual(@as(u64, 256), generation.director.?.parameters[0].start_frame);
    try t.expectEqualDeep(accepted, current.driver.accepted.?);
    try t.expect((try run.control.layerProgramUsage()).programs <= 2);
    try f.advance(run, 256);
    try run.pump();
    try t.expectEqual(@as(u64, 2), current.controller.last_input_order);
}

test "paused source gain holds while observed parameter advances and real resume reconciles without SFX pause" {
    const bytes = try f.build(2000);
    defer a.free(bytes);
    const list = f.bindings(32);
    const run = try create(bytes, &list);
    defer f.finish(run);
    try f.start(run);
    const sound = try run.owner.acquireSoundV1(run.bank.?, run.owner.generation.?.loaded.tables.sounds[0].key.id);
    defer sound.release();
    const sfx = try run.control.reserveInstance();
    try run.control.submitPlay(.{ .instance = sfx, .owner = sound.owner, .params = .{ .loop = true } });
    const ticket = try parameter(run, 0);
    try f.advance(run, 256);
    try run.pump();
    try t.expect((try take(run, ticket)).? == .executed);
    const paused = try run.owner.submitV1(run.bank.?, .pause);
    try run.pump();
    try f.advance(run, 256);
    try run.pump();
    try t.expect((try take(run, paused)).? == .executed);
    const group = run.owner.active_group.?;
    const held = try run.control.musicVoiceObservation(group);
    const pcm = try run.render(2048);
    defer a.free(pcm);
    try t.expect(f.runtime.peak(pcm) > 0.001);
    try run.pump();
    const still = try run.control.musicVoiceObservation(group);
    try t.expectEqual(held.cursor, still.cursor);
    for (held.layers[0..4], still.layers[0..4]) |before, after| try t.expectEqual(before.gain, after.gain);
    try t.expectEqual(@as(i32, 0), run.owner.generation.?.director.?.values[0]);
    const resumed = try run.owner.submitV1(run.bank.?, .@"resume");
    try run.pump();
    try f.advance(run, 256);
    try run.pump();
    try t.expect((try take(run, resumed)).? == .executed);
    try f.advance(run, 256);
    try run.pump();
    const reconciled = try run.control.musicVoiceObservation(group);
    for (reconciled.layers[0..4]) |layer| try t.expectEqual(@as(f32, 0), layer.gain);
    const current = (try run.owner.generation.?.layer_owner.?.get(group)).?;
    try t.expectEqual(@as(u64, 256), run.owner.generation.?.director.?.parameters[0].start_frame);
    const stopped = try run.owner.submitV1(run.bank.?, .{ .stop = .emergency_ramp });
    try run.pump();
    try t.expect(!current.driver.enabled);
    try f.advance(run, 256);
    try run.pump();
    try t.expect((try take(run, stopped)).? == .executed);
    try run.pump();
    try t.expectEqual(@as(u32, 0), (try run.owner.drainStatusV1()).layer_controller_lifetimes);
    try t.expectEqual(@as(usize, 0), (try run.control.layerProgramUsage()).programs);
    const snapshot = run.control.acquireSnapshot();
    var found = false;
    for (snapshot.snapshot.voices[0..snapshot.snapshot.voice_count]) |voice| found = found or voice.instance.eql(sfx);
    snapshot.release();
    try t.expect(found);
}

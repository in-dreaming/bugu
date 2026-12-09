const std = @import("std");
const runtime = @import("bugu_audio").runtime;
const scheduler = @import("sme-scheduler");
const channels = @import("sme-channels");
const layers = @import("sme-layers");
const spans = @import("sme-layer-spans");
const compiler = @import("sme-layer-span-compile");
const tempo = @import("sme-tempo");
const s = @import("sme-bank").schema;
const a = std.testing.allocator;
const curve_table = [_]s.Curve{.{ .key = .{ .id = 70 }, .points = .{ .first = 0, .count = 2 } }};
const curve_points = [_]s.CurvePoint{ .{ .position = 0, .value = 0 }, .{ .position = 1, .value = 1 } };
fn binding(i: usize) layers.Binding {
    return .{ .layer = .{ .key = .{ .id = 100 + i }, .gain_curve = 0 }, .ordinal = @intCast(i) };
}
const Fixture = struct {
    control: *runtime.ControlRuntime,
    renderer: runtime.RuntimeRenderer,
    owner: runtime.SampleOwner,
    group: runtime.GroupHandle,
    fn create(count: usize) !*Fixture {
        return createSource(count, &.{ 0.125, 0.125, 0.125, 0.125 }, true);
    }
    fn createSource(count: usize, samples: []const f32, looping: bool) !*Fixture {
        const self = try a.create(Fixture);
        errdefer a.destroy(self);
        self.control = try runtime.ControlRuntime.create(a);
        errdefer a.destroy(self.control);
        self.owner = try runtime.SampleOwner.init(samples);
        var sources: [16]runtime.MusicGroupLayer = undefined;
        for (sources[0..count], 0..) |*source, i| source.* = .{ .owner = &self.owner, .layout = channels.mono, .generation = 1, .authored = .{ .layer_id = 100 + i } };
        self.group = try self.control.prepareMusicGroup(.{ .segment = 1, .generation = 1, .layout = channels.mono, .layers = sources[0..count], .loop = if (looping) .{ .start = 0, .end = samples.len } else null }, channels.mono, 48_000);
        self.renderer = try runtime.RuntimeRenderer.initWithLayout(self.control, 48_000, channels.mono);
        const start = try self.raw(1, 0, .{ .group_start = .{ .group = self.group } });
        self.advance(64);
        try self.control.releaseSchedule(start);
        return self;
    }
    fn request(self: *Fixture, owner_controller: *const layers.LayerController, plan: u64, frame: u64) !layers.PreparedRequest {
        const observed = try self.control.musicVoiceObservation(self.group);
        return .{ .execute_frame = frame, .plan_id = plan, .plan_epoch = 7, .input_order = plan, .bank_generation = observed.generation, .transport_epoch = observed.transport_epoch, .mutation_epoch = observed.mutation_epoch, .expected_previous = owner_controller.preparedProgram() };
    }
    fn controller(self: *Fixture, bindings: []const layers.Binding) !layers.LayerController {
        return layers.LayerController.initPrepared(a, .{ .group = self.group, .bank_generation = 1 }, bindings, &curve_table, &curve_points, .{}, .{}, .{});
    }
    fn raw(self: *Fixture, plan: u64, frame: u64, payload: runtime.ScheduledPayload) !scheduler.Handle {
        const observed_epoch: u64 = if (plan == 1) 1 else (try self.control.musicVoiceObservation(self.group)).transport_epoch;
        const handle = try self.control.prepareSchedule(frame, frame + 1, &.{.{ .identity = .{ .command_id = 1, .token = .{ .context = @enumFromInt(1), .transport_epoch = @enumFromInt(observed_epoch), .plan_id = @enumFromInt(plan), .plan_epoch = @enumFromInt(1), .phase_id = @enumFromInt(1), .asset_generation = @enumFromInt(1) }, .phase_order = 0, .execute_frame = frame, .group_id = 1 }, .payload = payload }});
        try self.control.submitSchedule(handle);
        try self.tick();
        return handle;
    }
    fn tick(self: *Fixture) !void {
        _ = try self.control.controlTick(runtime.max_control_drain);
    }
    fn advance(self: *Fixture, end: u64) void {
        var buffer: [257]f32 = undefined;
        while (self.renderer.renderFrame() < end) {
            const n: u32 = @intCast(@min(buffer.len, end - self.renderer.renderFrame()));
            self.renderer.render(buffer[0..n], n, 1);
        }
    }
    fn sample(self: *Fixture) f32 {
        var output: [1]f32 = undefined;
        self.renderer.render(&output, 1, 1);
        return output[0];
    }
    fn close(self: *Fixture) !void {
        try self.control.submitShutdown();
        try self.tick();
        self.advance(self.renderer.renderFrame() + 128);
        try self.tick();
        try self.control.destroy();
        self.owner.retire();
        try std.testing.expect(self.owner.canDestroy());
        a.destroy(self.control);
        a.destroy(self);
    }
};

test "TASK012 prepared controller sixteen gains use one retained command and suppress queued duplicates" {
    const f = try Fixture.create(16);
    defer f.close() catch unreachable;
    var bindings: [16]layers.Binding = undefined;
    for (&bindings, 0..) |*value, i| {
        value.* = binding(i);
        value.ramps.release = .{ .frames = 8 };
    }
    var controller = try f.controller(&bindings);
    defer controller.deinit() catch unreachable;
    const frame = try f.control.earliestPlanFrame();
    const request = try f.request(&controller, 100, frame);
    const submitted = try controller.submitPreparedInput(f.control, 0, request);
    try std.testing.expectEqual(@as(u16, 1), submitted.scheduled.commands);
    try std.testing.expectEqual(@as(u16, 16), submitted.scheduled.tracks);
    for (0..100) |_| try std.testing.expect((try controller.submitPreparedInput(f.control, 0, request)) == .unchanged);
    try std.testing.expectEqual(@as(f32, 0), (try controller.state(100)).desired.gain);
    try std.testing.expectEqual(@as(f32, 1), (try controller.state(100)).effective.gain);
    bindings[0].layer.key.id = 999; // Controller owns bindings independently.
    try f.tick();
    f.advance(frame + 1);
    const installed = try controller.pollPrepared(f.control);
    try std.testing.expect(installed.install_complete);
    try std.testing.expect(!installed.automation_terminal);
    try std.testing.expectEqual(@as(u64, 7), (try f.control.scheduleResult(submitted.scheduled.handle)).?.receipts[0].plan_epoch);
    try std.testing.expectError(error.DrainPending, f.control.releaseSchedule(submitted.scheduled.handle));
    try std.testing.expectError(error.PendingAutomation, controller.deinit());
    f.advance(frame + 9);
    const terminal = try controller.pollPrepared(f.control);
    try std.testing.expect(terminal.automation_terminal);
    try std.testing.expectEqual(@as(u16, 16), terminal.terminal.?.track_count);
    try std.testing.expectEqual(spans.TerminalReason.completed, terminal.terminal.?.tracks[0].reason);
    try std.testing.expectEqual(@as(f32, 0), f.sample());
    try std.testing.expectEqual(@as(u64, 1), controller.submitted_commands);
}

test "TASK012 prepared partial future replacement owns whole mask and starts at actual Render gain" {
    const f = try Fixture.create(2);
    defer f.close() catch unreachable;
    var b = binding(0);
    b.ramps = .{ .attack = .{ .frames = 11 }, .release = .{ .frames = 1001 } };
    var controller = try f.controller(&.{ b, binding(1) });
    defer controller.deinit() catch unreachable;
    const first = try f.control.earliestPlanFrame();
    _ = try controller.submitPreparedTargets(f.control, &.{ .{ .layer_id = 100, .target = .{ .gain = 0 } }, .{ .layer_id = 101, .target = .{ .gain = 0.5 } } }, try f.request(&controller, 100, first));
    try f.tick();
    f.advance(first + 41);
    _ = try controller.pollPrepared(f.control);
    const next = try f.control.earliestPlanFrame();
    const replacement = try controller.submitPreparedTargets(f.control, &.{.{ .layer_id = 100, .target = .{ .gain = 1 } }}, try f.request(&controller, 101, next));
    try std.testing.expectEqual(@as(u16, 2), replacement.scheduled.tracks);
    try f.tick();
    f.advance(next);
    const actual = f.renderer.musicGroup(f.group).?.layers[0].gain_current;
    try std.testing.expectEqual(actual * 0.125 + 0.0625, f.sample());
    const installed = try controller.pollPrepared(f.control);
    try std.testing.expect(installed.install_complete);
    try std.testing.expectEqual(@as(f32, 0.5), (try controller.state(101)).effective.gain);
    f.advance(next + 12);
    try std.testing.expect((try controller.pollPrepared(f.control)).automation_terminal);
    try std.testing.expectEqual(@as(f32, 0.1875), f.sample());
}

test "TASK012 prepared pause terminal retains remaining source suffix and resumes with explicit transport epoch" {
    const f = try Fixture.create(1);
    defer f.close() catch unreachable;
    var b = binding(0);
    b.ramps.release = .{ .frames = 1000 };
    var controller = try f.controller(&.{b});
    defer controller.deinit() catch unreachable;
    const frame = try f.control.earliestPlanFrame();
    _ = try controller.submitPreparedInput(f.control, 0, try f.request(&controller, 100, frame));
    try f.tick();
    f.advance(frame + 1);
    _ = try controller.pollPrepared(f.control);
    const at = try f.control.earliestPlanFrame();
    const pause = try f.raw(101, at, .{ .group_pause = .{ .group = f.group, .paused = true } });
    f.advance(at + 151);
    try f.control.releaseSchedule(pause);
    const stopped = (try controller.pollPrepared(f.control)).terminal.?;
    try std.testing.expectEqual(spans.TerminalReason.paused, stopped.tracks[0].reason);
    const gain: f32 = @bitCast(stopped.tracks[0].gain_bits);
    const cursor = f.renderer.musicGroup(f.group).?.cursor;
    f.advance(at + 300);
    try std.testing.expectEqual(cursor, f.renderer.musicGroup(f.group).?.cursor);
    const resumed_frame = try f.control.earliestPlanFrame();
    const resubmitted = try controller.resumePrepared(f.control, try f.request(&controller, 102, resumed_frame), 2);
    try std.testing.expectEqual(@as(u16, 2), resubmitted.scheduled.commands);
    try f.tick();
    f.advance(resumed_frame);
    try std.testing.expectEqual(gain * 0.125, f.sample());
    _ = try controller.pollPrepared(f.control);
    try std.testing.expectEqual(@as(u64, 2), controller.instance.transport_epoch);
    const endpoint = resumed_frame + 1000 - stopped.tracks[0].elapsed_source_frames;
    f.advance(endpoint + 1);
    const finished = (try controller.pollPrepared(f.control)).terminal.?;
    try std.testing.expectEqual(endpoint, finished.tracks[0].frame);
    try std.testing.expectEqual(@as(f32, 0), f.sample());
}

test "TASK012 prepared active rebase and exact stop preserve old completed install cancellation semantics" {
    const f = try Fixture.create(1);
    defer f.close() catch unreachable;
    var b = binding(0);
    b.ramps.release = .{ .frames = 1000 };
    var controller = try f.controller(&.{b});
    defer controller.deinit() catch unreachable;
    const frame = try f.control.earliestPlanFrame();
    _ = try controller.submitPreparedInput(f.control, 0, try f.request(&controller, 100, frame));
    try f.tick();
    f.advance(frame + 1);
    _ = try controller.pollPrepared(f.control);
    const rebase = try f.control.earliestPlanFrame();
    const installed = try controller.rebasePrepared(f.control, &.{.{ .layer_id = 100, .target = .{ .gain = 0.25 } }}, try f.request(&controller, 101, rebase), .{ .seek = 2, .loop_change = .{ .set = .{ .start = 1, .end = 4 } } });
    try std.testing.expectEqual(@as(u16, 3), installed.scheduled.commands);
    try f.tick();
    f.advance(rebase + 1);
    try std.testing.expect((try controller.pollPrepared(f.control)).install_complete);
    try std.testing.expectEqual(@as(u64, 3), f.renderer.musicGroup(f.group).?.cursor);
    const intent = (try f.control.cancelSchedule(.{ .target = installed.scheduled.handle, .requested_frame = f.renderer.renderFrame() })).?;
    try f.tick();
    f.advance(f.renderer.renderFrame() + 64);
    try std.testing.expectEqual(scheduler.trace.Result.too_late, (try f.control.cancellationResult(intent)).?.receipt.result);
    const stop_at = try f.control.earliestPlanFrame();
    _ = try controller.stopPrepared(f.control, try f.request(&controller, 102, stop_at));
    try f.tick();
    f.advance(stop_at);
    const gain = f.renderer.musicGroup(f.group).?.layers[0].gain_current;
    try std.testing.expectEqual(gain * 0.125, f.sample());
    const stopped = try controller.pollPrepared(f.control);
    try std.testing.expect(stopped.stop_complete and stopped.automation_terminal);
    try std.testing.expectEqual(spans.TerminalReason.stopped, stopped.terminal.?.tracks[0].reason);
    f.advance(stop_at + 100);
    try std.testing.expectEqual(gain * 0.125, f.sample());
}

test "TASK012 prepared real full-ingress failure retains schedule program and compile rollback until retry" {
    const f = try Fixture.create(1);
    defer f.close() catch unreachable;
    var controller = try f.controller(&.{binding(0)});
    defer controller.deinit() catch unreachable;
    for (0..runtime.normal_command_capacity) |_| try f.control.submitBus(.{ .bus = .music, .gain = 1, .ramp_frames = 0 });
    try std.testing.expectError(error.CommandQueueFull, f.control.submitBus(.{ .bus = .music, .gain = 1, .ramp_frames = 0 }));
    const request = try f.request(&controller, 100, try f.control.earliestPlanFrame());
    const references = f.owner.referenceCount();
    controller.test_hook = .{ .context = f.control, .call = struct {
        fn call(ptr: *anyopaque, stage: layers.TestStage) void {
            if (stage == .after_rollback_cancel) {
                const control: *runtime.ControlRuntime = @ptrCast(@alignCast(ptr));
                control.control_active.store(true, .release);
            }
        }
    }.call };
    try std.testing.expectError(error.ConcurrentControl, controller.submitPreparedInput(f.control, 0, request));
    f.control.control_active.store(false, .release);
    controller.test_hook = null;
    try std.testing.expect(controller.prepared.rollback != null);
    try std.testing.expect(controller.prepared.rollback.?.handle != null);
    try std.testing.expect(controller.prepared.rollback.?.program != null);
    try std.testing.expectError(error.RollbackPending, controller.submitPreparedInput(f.control, 0, request));
    try std.testing.expectEqual(@as(f32, 1), (try controller.state(100)).desired.gain);
    try std.testing.expectEqual(@as(u64, 0), controller.submitted_commands);
    try controller.retryPreparedRollback(f.control);
    try std.testing.expect(controller.prepared.rollback == null);
    try std.testing.expectEqual(references, f.owner.referenceCount());
    var drained: usize = 0;
    while (drained < runtime.normal_command_capacity) {
        drained += try f.control.controlTick(runtime.max_control_drain);
        f.advance(f.renderer.renderFrame() + 64);
    }
    const frame = try f.control.earliestPlanFrame();
    _ = try controller.submitPreparedInput(f.control, 0, try f.request(&controller, 101, frame));
    try f.tick();
    f.advance(frame + 1);
    try std.testing.expect((try controller.pollPrepared(f.control)).automation_terminal);
}

test "TASK012 prepared render-ahead after empty receipt drain waits for next reconciliation" {
    const f = try Fixture.create(1);
    defer f.close() catch unreachable;
    var controller = try f.controller(&.{binding(0)});
    defer controller.deinit() catch unreachable;
    _ = try controller.submitPreparedInput(f.control, 0, try f.request(&controller, 100, 256));
    try f.tick();
    controller.test_hook = .{ .context = f, .call = struct {
        fn call(ptr: *anyopaque, stage: layers.TestStage) void {
            if (stage == .after_receipt_drain) {
                const fixture: *Fixture = @ptrCast(@alignCast(ptr));
                fixture.advance(257);
            }
        }
    }.call };
    const first = try controller.pollPrepared(f.control);
    try std.testing.expectEqual(@as(u16, 0), first.receipts);
    try std.testing.expect(!first.install_complete and !first.automation_terminal);
    try std.testing.expect(controller.prepared.pending != null);
    try std.testing.expectEqual(@as(f32, 1), (try controller.state(100)).effective.gain);
    controller.test_hook = null;
    const second = try controller.pollPrepared(f.control);
    try std.testing.expect(second.install_complete and second.automation_terminal);
    try std.testing.expectEqual(@as(u16, 1), second.successful);
}

test "TASK012 prepared cancellation before installation wins without pretending a stop occurred" {
    const f = try Fixture.create(1);
    defer f.close() catch unreachable;
    var b = binding(0);
    b.ramps.release = .{ .frames = 1000 };
    var controller = try f.controller(&.{b});
    defer controller.deinit() catch unreachable;
    const frame = try f.control.earliestPlanFrame();
    _ = try controller.submitPreparedInput(f.control, 0, try f.request(&controller, 100, frame));
    _ = try controller.cancelPrepared(f.control, f.renderer.renderFrame(), try f.request(&controller, 101, frame));
    try f.tick();
    f.advance(frame + 1);
    const polled = try controller.pollPrepared(f.control);
    try std.testing.expectEqual(scheduler.trace.Result.cancelled, polled.cancellation.?.result);
    try std.testing.expect(polled.fallback_stop == null);
    try std.testing.expect(polled.install_complete and polled.automation_terminal);
    try std.testing.expectEqual(spans.TerminalReason.install_rejected, polled.terminal.?.tracks[0].reason);
    try std.testing.expectEqual(@as(f32, 1), (try controller.state(100)).effective.gain);
    try std.testing.expectEqual(@as(f32, 0.125), f.sample());
}

test "TASK012 prepared cancellation losing after install reports too late and schedules exact fallback stop" {
    const f = try Fixture.create(1);
    defer f.close() catch unreachable;
    var b = binding(0);
    b.ramps.release = .{ .frames = 1000 };
    var controller = try f.controller(&.{b});
    defer controller.deinit() catch unreachable;
    const frame = try f.control.earliestPlanFrame();
    _ = try controller.submitPreparedInput(f.control, 0, try f.request(&controller, 100, frame));
    try f.tick();
    f.advance(frame + 1);
    // The caller has not polled the installation receipt yet: the controller
    // must reconcile the genuine winning install before issuing explicit stop.
    _ = try controller.cancelPrepared(f.control, f.renderer.renderFrame(), try f.request(&controller, 101, 0));
    try f.tick();
    f.advance(frame + 65);
    const cancelled = try controller.pollPrepared(f.control);
    try std.testing.expectEqual(scheduler.trace.Result.too_late, cancelled.cancellation.?.result);
    try std.testing.expect(cancelled.fallback_stop != null);
    try std.testing.expect(!cancelled.automation_terminal);
    try f.tick();
    f.advance(frame + 500);
    const stopped = try controller.pollPrepared(f.control);
    try std.testing.expect(stopped.stop_complete and stopped.automation_terminal);
    try std.testing.expectEqual(spans.TerminalReason.stopped, stopped.terminal.?.tracks[0].reason);
    const gain: f32 = @bitCast(stopped.terminal.?.tracks[0].gain_bits);
    try std.testing.expectEqual(gain * 0.125, f.sample());
    try std.testing.expectEqual(@as(u64, 2), controller.submitted_commands);
}

test "TASK012 prepared after-group receipt before observation cannot invent a completed sibling" {
    const f = try Fixture.create(2);
    defer f.close() catch unreachable;
    var b0 = binding(0);
    b0.ramps = .{ .attack = .{ .frames = 11 }, .release = .{ .frames = 1000 } };
    var b1 = binding(1);
    b1.ramps.release = .{ .frames = 1000 };
    var controller = try f.controller(&.{ b0, b1 });
    defer controller.deinit() catch unreachable;
    const first = try f.control.earliestPlanFrame();
    _ = try controller.submitPreparedInput(f.control, 0, try f.request(&controller, 100, first));
    try f.tick();
    f.advance(first);
    const Probe = struct {
        fixture: *Fixture,
        owner_controller: *layers.LayerController,
        at: u64,
        fired: bool = false,
        failure: ?anyerror = null,
        submission: ?layers.PreparedSubmission = null,
        fn call(ptr: *anyopaque, stage: scheduler.GateStage) void {
            const probe: *@This() = @ptrCast(@alignCast(ptr));
            if (stage != .after_group or probe.fired) return;
            probe.fired = true;
            _ = probe.owner_controller.pollPrepared(probe.fixture.control) catch |err| {
                probe.failure = err;
                return;
            };
            const req = probe.fixture.request(probe.owner_controller, 101, probe.at) catch |err| {
                probe.failure = err;
                return;
            };
            probe.submission = probe.owner_controller.submitPreparedTargets(probe.fixture.control, &.{.{ .layer_id = 100, .target = .{ .gain = 1 } }}, req) catch |err| {
                probe.failure = err;
                return;
            };
        }
    };
    var probe: Probe = .{ .fixture = f, .owner_controller = &controller, .at = first + 256 };
    f.control.scheduled.test_hook = .{ .context = &probe, .call = Probe.call };
    _ = f.sample(); // Actual install receipt is visible inside this Render gate.
    f.control.scheduled.test_hook = null;
    const correctly_retried = probe.failure != null and probe.failure.? == error.StaleBinding;
    if (correctly_retried) _ = try controller.submitPreparedTargets(f.control, &.{.{ .layer_id = 100, .target = .{ .gain = 1 } }}, try f.request(&controller, 101, probe.at));
    try f.tick();
    f.advance(probe.at + 1);
    const sibling_gain = f.renderer.musicGroup(f.group).?.layers[1].gain_current;
    _ = try controller.pollPrepared(f.control);
    f.advance(first + 1001);
    _ = try controller.pollPrepared(f.control);
    // Drain first so a regression reports the actual assertion, not a deferred
    // outstanding-lease panic that obscures the publication-order failure.
    try std.testing.expect(probe.fired);
    try std.testing.expect(correctly_retried);
    try std.testing.expect(sibling_gain > 0.5);
}

test "TASK012 prepared poll preserves acquired terminal events across transient cleanup failure" {
    const f = try Fixture.create(1);
    defer f.close() catch unreachable;
    var controller = try f.controller(&.{binding(0)});
    defer controller.deinit() catch unreachable;
    const frame = try f.control.earliestPlanFrame();
    const submitted = try controller.submitPreparedInput(f.control, 0, try f.request(&controller, 100, frame));
    try f.tick();
    f.advance(frame + 1);
    // A real outstanding cancellation-intent reference makes schedule release
    // fail after the controller has already acquired the automation terminal.
    const intent = (try f.control.cancelSchedule(.{ .target = submitted.scheduled.handle, .requested_frame = f.renderer.renderFrame() })).?;
    try std.testing.expectError(error.InvalidState, controller.pollPrepared(f.control));
    try f.tick();
    f.advance(frame + 65);
    _ = (try f.control.cancellationResult(intent)).?;
    const recovered = try controller.pollPrepared(f.control);
    try std.testing.expect(recovered.install_complete and recovered.automation_terminal);
    try std.testing.expectEqual(@as(u16, 1), recovered.successful);
    try std.testing.expectEqual(@as(u16, 1), recovered.terminal_count);
    try std.testing.expectEqual(spans.TerminalReason.completed, recovered.terminal.?.tracks[0].reason);
    const no_duplicate = try controller.pollPrepared(f.control);
    try std.testing.expectEqual(@as(u16, 0), no_duplicate.terminal_count);
}

test "TASK012 prepared future successor pins completed predecessor until acquired installation" {
    const f = try Fixture.create(1);
    defer f.close() catch unreachable;
    var b = binding(0);
    b.ramps = .{ .attack = .{ .frames = 11 }, .release = .{ .frames = 32 } };
    var controller = try f.controller(&.{b});
    defer controller.deinit() catch unreachable;
    const frame = try f.control.earliestPlanFrame();
    const first = try controller.submitPreparedInput(f.control, 0, try f.request(&controller, 100, frame));
    try f.tick();
    f.advance(frame + 1);
    _ = try controller.pollPrepared(f.control);
    const replacement_at = try f.control.earliestPlanFrame();
    _ = try controller.submitPreparedInput(f.control, 1, try f.request(&controller, 101, replacement_at));
    try f.tick();
    f.advance(frame + 33);
    const completed = try controller.pollPrepared(f.control);
    try std.testing.expect(completed.automation_terminal);
    try std.testing.expectEqual(spans.TerminalReason.completed, completed.terminal.?.tracks[0].reason);
    try std.testing.expectEqual(@as(usize, 2), controller.preparedUsage().owned_programs);
    try std.testing.expect((try f.control.layerProgramResult(first.scheduled.program)) != null);
    f.advance(replacement_at);
    try std.testing.expectEqual(@as(f32, 0), f.sample());
    const acquired = try controller.pollPrepared(f.control);
    try std.testing.expect(acquired.install_complete);
    try std.testing.expectEqual(@as(u16, 0), acquired.terminal_count);
    try std.testing.expectError(error.StaleLayerProgram, f.control.layerProgramResult(first.scheduled.program));
    f.advance(replacement_at + 12);
    try std.testing.expect((try controller.pollPrepared(f.control)).automation_terminal);
    try std.testing.expectEqual(@as(usize, 0), controller.preparedUsage().owned_programs);
    try std.testing.expectEqual(@as(f32, 0.125), f.sample());
}

test "TASK012 nonlinear parameter curve drives materialized musical ramp after source tables and compile copies change" {
    var materialized = try tempo.compile(a, .{ .header = .{ .ppq = 24 }, .regions = &.{.{ .start_tick = 0, .end_tick = 96, .start_milli_bpm = 60000, .end_milli_bpm = 120000, .curve = .linear_seconds }} }, .{});
    const map = try materialized.map();
    const samples = try a.alloc(f32, @intCast(map.tempo.total_frames));
    defer a.free(samples);
    @memset(samples, 0.125);
    const f = try Fixture.createSource(1, samples, false);
    defer f.close() catch unreachable;
    var source_curve = [_]s.Curve{.{ .key = .{ .id = 70 }, .points = .{ .first = 0, .count = 3 } }};
    var source_points = [_]s.CurvePoint{ .{ .position = 0, .value = 0 }, .{ .position = 0.5, .value = 0.25 }, .{ .position = 1, .value = 1 } };
    var source_binding = [_]layers.Binding{binding(0)};
    source_binding[0].ramps.release = .{ .quarter_beats = .{ .numerator = 2, .denominator = 1 } };
    var controller = try layers.LayerController.initPrepared(a, .{ .group = f.group, .bank_generation = 1 }, &source_binding, &source_curve, &source_points, .{}, .{}, .{});
    defer controller.deinit() catch unreachable;
    const frame = try f.control.earliestPlanFrame();
    var req = try f.request(&controller, 100, frame);
    req.musical = map;
    const submitted = try controller.submitPreparedInput(f.control, 0.5, req);
    try std.testing.expect(submitted.scheduled.spans > 32);
    try std.testing.expectEqual(@as(f32, 0.25), (try controller.state(100)).desired.gain);
    const owned = &controller.prepared.leases[controller.prepared.pending.?].?.owned;
    const endpoint = frame + owned.desc.tracks[0].source_endpoint;
    // All are caller/Control copies. Runtime must retain independent immutable
    // numeric program data, not any of these buffers or the destroyed map.
    source_points[1].value = 4;
    source_curve[0].points.count = 0;
    source_binding[0].layer.key.id = 999;
    for (@constCast(owned.desc.spans)) |*span| span.target = 4;
    materialized.deinit();
    try f.tick();
    f.advance(frame);
    try std.testing.expectEqual(@as(f32, 0.125), f.sample());
    _ = try controller.pollPrepared(f.control);
    f.advance(endpoint);
    try std.testing.expectEqual(@as(f32, 0.03125), f.sample());
    const terminal = (try controller.pollPrepared(f.control)).terminal.?;
    try std.testing.expectEqual(endpoint, terminal.tracks[0].frame);
    try std.testing.expectEqual(spans.TerminalReason.completed, terminal.tracks[0].reason);
}

test "TASK012 stale install rejection leaves effective target intact and retries from new mutation anchor" {
    const f = try Fixture.create(1);
    defer f.close() catch unreachable;
    var controller = try f.controller(&.{binding(0)});
    defer controller.deinit() catch unreachable;
    const frame = try f.control.earliestPlanFrame();
    const mutation = try f.raw(99, frame, .{ .group_seek = .{ .group = f.group, .cursor = 1 } });
    _ = try controller.submitPreparedInput(f.control, 0, try f.request(&controller, 100, frame));
    try f.tick();
    f.advance(frame + 1);
    try f.control.releaseSchedule(mutation);
    const rejected = try controller.pollPrepared(f.control);
    try std.testing.expectEqual(@as(u16, 1), rejected.rejected);
    try std.testing.expectEqual(spans.TerminalReason.install_rejected, rejected.terminal.?.tracks[0].reason);
    try std.testing.expectEqual(@as(f32, 1), (try controller.state(100)).effective.gain);
    try std.testing.expectEqual(@as(f32, 0), (try controller.state(100)).desired.gain);
    try std.testing.expect((try controller.state(100)).pending == null);
    const retry = try f.control.earliestPlanFrame();
    _ = try controller.submitPreparedInput(f.control, 0, try f.request(&controller, 101, retry));
    try f.tick();
    f.advance(retry + 1);
    try std.testing.expect((try controller.pollPrepared(f.control)).automation_terminal);
    try std.testing.expectEqual(@as(f32, 0), f.sample());
}

test "TASK012 controller owned cap rejects compile and full-mask coexistence before excess allocations" {
    var materialized = try tempo.compile(a, .{ .header = .{ .ppq = 9600 }, .regions = &.{.{ .start_tick = 0, .end_tick = 76800, .start_milli_bpm = 120000, .end_milli_bpm = 240000, .curve = .linear_seconds }} }, .{});
    defer materialized.deinit();
    const map = try materialized.map();
    const samples = try a.alloc(f32, @intCast(map.tempo.total_frames));
    defer a.free(samples);
    @memset(samples, 0.125);
    const f = try Fixture.createSource(2, samples, false);
    defer f.close() catch unreachable;
    var b0 = binding(0);
    b0.ramps.release = .{ .quarter_beats = .{ .numerator = 2, .denominator = 1 } };
    var b1 = binding(1);
    b1.ramps = b0.ramps;
    var sizing = try f.controller(&.{ b0, b1 });
    const fixed = sizing.preparedUsage().fixed_bytes;
    try sizing.deinit();
    const frame = try f.control.earliestPlanFrame();
    const next = frame + 512;
    const old_anchor = try f.control.layerProgramAnchor(f.group, frame, 1, 1, null);
    const next_anchor = try f.control.layerProgramAnchor(f.group, next, 1, 1, null);
    const quarter: @import("sme-layer-contract").Duration = .{ .quarter_beats = .{ .numerator = 2, .denominator = 1 } };
    var first_cost = try compiler.compile(a, old_anchor, &.{ .{ .ordinal = 0, .stable_layer_id = 100, .from = 1, .to = 0, .duration = quarter }, .{ .ordinal = 1, .stable_layer_id = 101, .from = 1, .to = 0, .duration = quarter } }, map, .{});
    const old_heap = first_cost.desc.tracks.len * @sizeOf(spans.TrackDesc) + first_cost.desc.spans.len * @sizeOf(spans.Span);
    var next_cost = try compiler.compile(a, next_anchor, &.{ .{ .ordinal = 0, .stable_layer_id = 100, .from = 1, .to = 0.5, .duration = quarter }, .{ .ordinal = 1, .stable_layer_id = 101, .from = 1, .to = 0, .duration = .{ .frames = 0 } } }, map, .{});
    const compiled_heap = next_cost.desc.tracks.len * @sizeOf(spans.TrackDesc) + next_cost.desc.spans.len * @sizeOf(spans.Span);
    var carried_count: usize = next_cost.desc.spans.len;
    const old_second = first_cost.desc.tracks[1];
    for (first_cost.desc.spans[old_second.spans.first..][0..old_second.spans.count]) |span| if (span.end_offset > 512) {
        carried_count += 1;
    };
    const carried_heap = 2 * @sizeOf(spans.TrackDesc) + carried_count * @sizeOf(spans.Span);
    first_cost.deinit();
    next_cost.deinit();
    const cap = fixed + old_heap + compiled_heap + carried_heap - 1;
    var controller = try layers.LayerController.initPrepared(a, .{ .group = f.group, .bank_generation = 1 }, &.{ b0, b1 }, &curve_table, &curve_points, .{}, .{}, .{ .metadata_bytes = @intCast(cap) });
    defer controller.deinit() catch unreachable;
    var initial = try f.request(&controller, 100, frame);
    initial.musical = map;
    _ = try controller.submitPreparedInput(f.control, 0, initial);
    try f.tick();
    f.advance(frame + 1);
    _ = try controller.pollPrepared(f.control);
    const before = controller.preparedUsage();
    try std.testing.expectEqual(fixed + old_heap, before.total_retained_bytes);
    var replacement = try f.request(&controller, 101, next);
    replacement.musical = map;
    var fail_compile: std.testing.FailingAllocator = .init(a, .{ .fail_index = 0 });
    controller.allocator = fail_compile.allocator();
    const compile_refusal = controller.submitPreparedTargets(f.control, &.{.{ .layer_id = 100, .target = .{ .gain = 0.5, .release = .{ .quarter_beats = .{ .numerator = 13, .denominator = 2 } } } }}, replacement);
    controller.allocator = a;
    try std.testing.expectError(error.LayerProgramBudgetExceeded, compile_refusal);
    try std.testing.expectEqual(@as(usize, 0), fail_compile.alloc_index);
    var fail_carry: std.testing.FailingAllocator = .init(a, .{ .fail_index = 2 });
    controller.allocator = fail_carry.allocator();
    const carry_refusal = controller.submitPreparedTargets(f.control, &.{.{ .layer_id = 100, .target = .{ .gain = 0.5 } }}, replacement);
    controller.allocator = a;
    try std.testing.expectError(error.LayerProgramBudgetExceeded, carry_refusal);
    try std.testing.expectEqual(@as(usize, 2), fail_carry.alloc_index);
    try std.testing.expect(std.meta.eql(before, controller.preparedUsage()));
    try std.testing.expectEqual(@as(f32, 0), (try controller.state(100)).desired.gain);
    try std.testing.expectEqual(@as(usize, 1), (try f.control.layerProgramUsage()).programs);
    const stop_at = try f.control.earliestPlanFrame();
    _ = try controller.stopPrepared(f.control, try f.request(&controller, 102, stop_at));
    try f.tick();
    f.advance(stop_at + 1);
    _ = try controller.pollPrepared(f.control);
    try std.testing.expectEqual(fixed, controller.preparedUsage().total_retained_bytes);
    const retry = try f.control.earliestPlanFrame();
    _ = try controller.submitPreparedTargets(f.control, &.{.{ .layer_id = 100, .target = .{ .gain = 0.5, .release = .{ .frames = 1 } } }}, try f.request(&controller, 103, retry));
    try f.tick();
    f.advance(retry + 2);
    _ = try controller.pollPrepared(f.control);
}

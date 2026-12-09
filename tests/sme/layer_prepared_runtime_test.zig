const std = @import("std");
const runtime = @import("bugu_audio").runtime;
const scheduler = @import("sme-scheduler");
const channels = @import("sme-channels");
const spans = @import("sme-layer-spans");
const compile = @import("sme-layer-span-compile");
const a = std.testing.allocator;
fn identity(plan: u64, frame: u64) scheduler.CommandIdentity {
    return .{ .command_id = 1, .token = .{ .context = @enumFromInt(1), .transport_epoch = @enumFromInt(1), .plan_id = @enumFromInt(plan), .plan_epoch = @enumFromInt(1), .phase_id = @enumFromInt(1), .asset_generation = @enumFromInt(1) }, .phase_order = 0, .execute_frame = frame, .group_id = 1 };
}
fn prepare(control: *runtime.ControlRuntime, plan: u64, frame: u64, payload: runtime.ScheduledPayload) !scheduler.Handle {
    return control.prepareSchedule(frame, frame + 1, &.{.{ .identity = identity(plan, frame), .payload = payload }});
}
fn submit(control: *runtime.ControlRuntime, plan: u64, frame: u64, payload: runtime.ScheduledPayload) !scheduler.Handle {
    const handle = try prepare(control, plan, frame, payload);
    try control.submitSchedule(handle);
    _ = try control.controlTick(runtime.max_control_drain);
    return handle;
}
const Fixture = struct {
    control: *runtime.ControlRuntime,
    renderer: runtime.RuntimeRenderer,
    owner: runtime.SampleOwner,
    group: runtime.GroupHandle,
    fn create(count: usize) !*Fixture {
        return createCustom(count, &.{ 0.125, 0.125, 0.125, 0.125 }, .{ .start = 0, .end = 4 }, true, .real, 1);
    }
    fn createCustom(count: usize, pcm: []const f32, loop: ?runtime.music_group.Loop, required: bool, initial: runtime.virtual_voice.State, gain: f32) !*Fixture {
        const self = try a.create(Fixture);
        errdefer a.destroy(self);
        self.control = try runtime.ControlRuntime.create(a);
        errdefer a.destroy(self.control);
        if (!required or initial == .virtual) try self.control.admitVoiceCapacity(runtime.virtual_voice.releasePlatform(), runtime.virtual_voice.releaseProfile());
        self.owner = try runtime.SampleOwner.init(pcm);
        var sources: [16]runtime.MusicGroupLayer = undefined;
        for (sources[0..count], 0..) |*source, i| source.* = .{ .owner = &self.owner, .layout = channels.mono, .generation = 1, .authored = .{ .layer_id = 100 + i }, .required = required, .initial_state = initial, .gain = gain };
        self.group = try self.control.prepareMusicGroup(.{ .segment = 1, .generation = 1, .layout = channels.mono, .layers = sources[0..count], .loop = loop }, channels.mono, 48_000);
        self.renderer = try runtime.RuntimeRenderer.initWithLayout(self.control, 48_000, channels.mono);
        const start = try submit(self.control, 1, 0, .{ .group_start = .{ .group = self.group } });
        self.advance(64);
        try self.control.releaseSchedule(start);
        return self;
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
    fn program(self: *Fixture, frame: u64, frames: u64, to: f32, count: usize, previous: ?spans.ProgramHandle) !spans.ProgramHandle {
        const anchor = try self.control.layerProgramAnchor(self.group, frame, 1, 1, previous);
        var requests: [16]compile.TrackRequest = undefined;
        for (requests[0..count], 0..) |*request, i| request.* = .{ .ordinal = @intCast(i), .stable_layer_id = 100 + i, .from = 1, .to = to, .duration = .{ .frames = frames } };
        var owned = try compile.compile(a, anchor, requests[0..count], null, .{});
        defer owned.deinit();
        return self.control.prepareLayerProgram(a, owned.desc);
    }
    fn install(self: *Fixture, plan: u64, frame: u64, program_handle: spans.ProgramHandle, previous: ?spans.ProgramHandle) !scheduler.Handle {
        return submit(self.control, plan, frame, .{ .group_layer_automation = .{ .group = self.group, .program = program_handle, .expected_previous = previous } });
    }
    fn close(self: *Fixture) !void {
        try self.control.submitShutdown();
        _ = try self.control.controlTick(runtime.max_control_drain);
        self.advance(self.renderer.renderFrame() + 128);
        _ = try self.control.controlTick(runtime.max_control_drain);
        try self.control.destroy();
        self.owner.retire();
        try std.testing.expect(self.owner.canDestroy());
        a.destroy(self.control);
        a.destroy(self);
    }
};

test "TASK012 M2 payload tags append without changing existing identities" {
    inline for (.{ "play", "update", "stop", "bus", "group_start", "group_seek", "group_loop", "group_gain", "group_stop", "group_layer", "group_pause", "group_layer_gain", "graph_install", "graph_retire", "graph_targets", "group_bus_route", "group_layer_automation", "group_layer_automation_stop" }, 0..) |name, tag| try std.testing.expectEqual(tag, @intFromEnum(@field(std.meta.Tag(runtime.ScheduledPayload), name)));
}

test "TASK012 M2 real PCM emits old command sample and exact endpoint with independent terminal lease" {
    for ([_]u64{ 0, 1, 17 }) |duration| {
        const f = try Fixture.create(1);
        defer f.close() catch unreachable;
        const frame = try f.control.earliestPlanFrame();
        const program = try f.program(frame, duration, 0, 1, null);
        const block = try f.install(2, frame, program, null);
        f.advance(frame);
        var expected: f32 = 1;
        const step: f32 = if (duration == 0) 0 else -1 / @as(f32, @floatFromInt(duration));
        for (0..duration + 1) |i| {
            if (i == duration) expected = 0;
            try std.testing.expectEqual(expected * 0.125, f.sample());
            if (i == 0 and duration > 0) {
                try std.testing.expect((try f.control.scheduleResult(block)) != null);
                try std.testing.expect((try f.control.layerProgramResult(program)) == null);
                try std.testing.expectError(error.DrainPending, f.control.releaseSchedule(block));
                try std.testing.expectError(error.DrainPending, f.control.releaseLayerProgram(program));
                // Active Render ownership rejects before the independent
                // controller-reference gate; rejection must release nothing.
                const owner_references = f.owner.referenceCount();
                const retained_program = try f.control.layerProgramUsage();
                try std.testing.expect(owner_references > 1);
                try std.testing.expectEqual(@as(usize, 1), retained_program.programs);
                try std.testing.expectEqual(@as(usize, 1), retained_program.retained_tracks);
                try std.testing.expect(retained_program.retained_spans > 0);
                try std.testing.expectError(error.DrainPending, f.control.releaseMusicGroup(f.group));
                // This API revalidates the live prepared-group handle.
                try std.testing.expect((try f.control.musicGroupTerminal(f.group)) == null);
                try std.testing.expect((try f.control.musicVoiceObservation(f.group)).state == .playing);
                try std.testing.expectEqual(owner_references, f.owner.referenceCount());
                try std.testing.expectEqualDeep(retained_program, try f.control.layerProgramUsage());
            }
            expected += step;
        }
        const result = (try f.control.layerProgramResult(program)).?;
        try std.testing.expectEqual(spans.TerminalReason.completed, result.tracks[0].reason);
        try std.testing.expectEqual(frame + duration, result.tracks[0].frame);
        try std.testing.expectEqual(frame + duration + 1, result.release_frontier);
        try std.testing.expectEqual(@as(u32, 0), result.tracks[0].gain_bits);
        try f.control.releaseSchedule(block);
        try f.control.releaseLayerProgram(program);
    }
}

test "TASK012 M2 sixteen tracks install through one command and source loop cursor remains shared" {
    const f = try Fixture.create(16);
    defer f.close() catch unreachable;
    const frame = try f.control.earliestPlanFrame();
    const program = try f.program(frame, 9, 0.5, 16, null);
    const block = try f.install(2, frame, program, null);
    f.advance(frame + 10);
    const result = (try f.control.layerProgramResult(program)).?;
    try std.testing.expectEqual(@as(u16, 16), result.track_count);
    for (result.tracks[0..16]) |track| {
        try std.testing.expectEqual(frame + 9, track.frame);
        try std.testing.expectEqual(@as(u64, 9), track.elapsed_source_frames);
        try std.testing.expectEqual(@as(u32, @bitCast(@as(f32, 0.5))), track.gain_bits);
    }
    try std.testing.expectEqual(@as(u16, 1), (try f.control.scheduleResult(block)).?.count);
    try std.testing.expectEqual(@as(f32, 1), f.sample());
    try f.control.releaseSchedule(block);
    try f.control.releaseLayerProgram(program);
}

test "TASK012 M2 stop uses actual render gain and leaves completed install cancellation too late" {
    const f = try Fixture.create(1);
    defer f.close() catch unreachable;
    const frame = try f.control.earliestPlanFrame();
    const program = try f.program(frame, 1000, 0, 1, null);
    const block = try f.install(2, frame, program, null);
    f.advance(frame + 13);
    const cancel = (try f.control.cancelSchedule(.{ .target = block, .requested_frame = f.renderer.renderFrame() })).?;
    _ = try f.control.controlTick(runtime.max_control_drain);
    _ = f.sample();
    const cancelled = (try f.control.cancellationResult(cancel)).?;
    try std.testing.expectEqual(scheduler.trace.Result.too_late, cancelled.receipt.result);
    try std.testing.expect((try f.control.layerProgramResult(program)) == null);
    const stop_frame = try f.control.earliestPlanFrame();
    const stop = try submit(f.control, 3, stop_frame, .{ .group_layer_automation_stop = .{ .group = f.group, .program = program } });
    f.advance(stop_frame);
    const gain = f.renderer.musicGroup(f.group).?.layers[0].gain_current;
    try std.testing.expectEqual(gain * 0.125, f.sample());
    const result = (try f.control.layerProgramResult(program)).?;
    try std.testing.expectEqual(spans.TerminalReason.stopped, result.tracks[0].reason);
    try std.testing.expectEqual(stop_frame, result.tracks[0].frame);
    try std.testing.expectEqual(gain * 0.125, f.sample());
    try f.control.releaseSchedule(stop);
    const repeated_frame = try f.control.earliestPlanFrame();
    const repeated = try submit(f.control, 4, repeated_frame, .{ .group_layer_automation_stop = .{ .group = f.group, .program = program } });
    f.advance(repeated_frame + 1);
    try std.testing.expectEqual(scheduler.trace.Result.success, (try f.control.scheduleResult(repeated)).?.receipts[0].result);
    try f.control.releaseSchedule(repeated);
    try f.control.releaseSchedule(block);
    try f.control.releaseLayerProgram(program);
    try std.testing.expectError(error.StaleLayerProgram, f.control.releaseLayerProgram(program));
}

test "TASK012 M2 raw gain ownership conflicts in both preparation orders and releases cancelled reservations" {
    const f = try Fixture.create(1);
    defer f.close() catch unreachable;
    const frame = try f.control.earliestPlanFrame();
    const raw = try prepare(f.control, 2, frame, .{ .group_layer_gain = .{ .group = f.group, .layer = 0, .gain = 0.2, .ramp_frames = 5 } });
    try std.testing.expectError(error.LayerProgramBusy, f.program(frame, 100, 0, 1, null));
    try std.testing.expectEqual(@as(?scheduler.Handle, null), try f.control.cancelSchedule(.{ .target = raw, .requested_frame = f.renderer.renderFrame() }));
    try f.control.releaseSchedule(raw);
    const program = try f.program(frame, 100, 0, 1, null);
    try std.testing.expectError(error.LayerProgramBusy, prepare(f.control, 3, frame, .{ .group_layer_gain = .{ .group = f.group, .layer = 0, .gain = 0.2, .ramp_frames = 5 } }));
    try f.control.releaseLayerProgram(program);
    const next = try f.program(frame, 100, 0, 1, null);
    const install = try prepare(f.control, 4, frame, .{ .group_layer_automation = .{ .group = f.group, .program = next } });
    try std.testing.expectEqual(@as(?scheduler.Handle, null), try f.control.cancelSchedule(.{ .target = install, .requested_frame = f.renderer.renderFrame() }));
    try f.control.releaseSchedule(install);
    const result = (try f.control.layerProgramResult(next)).?;
    try std.testing.expectEqual(spans.TerminalReason.install_rejected, result.tracks[0].reason);
    try f.control.releaseLayerProgram(next);
    try std.testing.expectEqual(@as(usize, 0), f.control.layer_manager.?.stopCredits());
    try std.testing.expectEqual(@as(usize, 0), f.control.layer_manager.?.retained_spans);
}

test "TASK012 M2 exact stop remains reachable with all ordinary blocks and normal ingress saturated" {
    const f = try Fixture.create(1);
    defer f.close() catch unreachable;
    const frame = try f.control.earliestPlanFrame();
    const program = try f.program(frame, 100000, 0, 1, null);
    const install = try f.install(2, frame, program, null);
    f.advance(frame + 1);
    const stop_frame = try f.control.earliestPlanFrame();
    var ordinary: [64]scheduler.Handle = undefined;
    var count: usize = 0;
    while (count < ordinary.len) : (count += 1) {
        ordinary[count] = prepare(f.control, 100 + count, stop_frame, .{ .bus = .{ .bus = .sfx, .gain = 1, .ramp_frames = 0 } }) catch |err| {
            try std.testing.expectEqual(error.LayerProgramBudgetExceeded, err);
            break;
        };
    }
    try std.testing.expectEqual(@as(usize, 62), count);
    for (0..runtime.normal_command_capacity) |_| try f.control.submitBus(.{ .bus = .sfx, .gain = 1, .ramp_frames = 1 });
    try std.testing.expectError(error.CommandQueueFull, f.control.submitBus(.{ .bus = .sfx, .gain = 1, .ramp_frames = 1 }));
    const stop = try prepare(f.control, 1000, stop_frame, .{ .group_layer_automation_stop = .{ .group = f.group, .program = program } });
    try f.control.submitSchedule(stop); // Dedicated guaranteed stop ingress.
    for (0..10) |_| _ = try f.control.controlTick(runtime.max_control_drain);
    f.advance(stop_frame + 1);
    try std.testing.expectEqual(spans.TerminalReason.stopped, (try f.control.layerProgramResult(program)).?.tracks[0].reason);
    try f.control.releaseSchedule(stop);
    try f.control.releaseSchedule(install);
    try f.control.releaseLayerProgram(program);
    for (ordinary[0..count]) |block| {
        _ = try f.control.cancelSchedule(.{ .target = block, .requested_frame = f.renderer.renderFrame() });
        try f.control.releaseSchedule(block);
    }
}

test "TASK012 M2 replacement samples actual primitive gain without analytic seed jump" {
    const f = try Fixture.create(1);
    defer f.close() catch unreachable;
    const frame = try f.control.earliestPlanFrame();
    const old = try f.program(frame, 1001, 0, 1, null);
    const old_block = try f.install(2, frame, old, null);
    f.advance(frame + 41);
    const at = try f.control.earliestPlanFrame();
    const next = try f.program(at, 11, 1, 1, old); // Compile prediction deliberately differs.
    const next_block = try f.install(3, at, next, old);
    f.advance(at);
    const actual = f.renderer.musicGroup(f.group).?.layers[0].gain_current;
    try std.testing.expectEqual(actual * 0.125, f.sample());
    try std.testing.expectEqual(spans.TerminalReason.superseded, (try f.control.layerProgramResult(old)).?.tracks[0].reason);
    try f.control.releaseSchedule(old_block);
    // A future successor keeps the exact predecessor metadata leased until
    // Control acquires its winning install receipt, independently of old PCM.
    try std.testing.expectError(error.DrainPending, f.control.releaseLayerProgram(old));
    try std.testing.expectEqual(scheduler.trace.Result.success, (try f.control.scheduleResult(next_block)).?.receipts[0].result);
    try f.control.releaseLayerProgram(old);
    f.advance(at + 11);
    try std.testing.expectEqual(@as(f32, 0.125), f.sample());
    try f.control.releaseSchedule(next_block);
    try f.control.releaseLayerProgram(next);
}

test "TASK012 M2 pause stops source clock program before mutation and no old gain knots resume" {
    const f = try Fixture.create(1);
    defer f.close() catch unreachable;
    const frame = try f.control.earliestPlanFrame();
    const program = try f.program(frame, 1000, 0, 1, null);
    const install = try f.install(2, frame, program, null);
    f.advance(frame + 1);
    const at = try f.control.earliestPlanFrame();
    const pause = try submit(f.control, 3, at, .{ .group_pause = .{ .group = f.group, .paused = true } });
    f.advance(at);
    const gain = f.renderer.musicGroup(f.group).?.layers[0].gain_current;
    const cursor = f.renderer.musicGroup(f.group).?.cursor;
    try std.testing.expectEqual(@as(f32, 0), f.sample());
    f.advance(at + 151);
    try std.testing.expectEqual(cursor, f.renderer.musicGroup(f.group).?.cursor);
    try std.testing.expectEqual(gain, f.renderer.musicGroup(f.group).?.layers[0].gain_current);
    const result = (try f.control.layerProgramResult(program)).?;
    try std.testing.expectEqual(spans.TerminalReason.paused, result.tracks[0].reason);
    try std.testing.expectEqual(at - frame, result.tracks[0].elapsed_source_frames);
    try f.control.releaseSchedule(pause);
    try f.control.releaseSchedule(install);
    try f.control.releaseLayerProgram(program);
}

test "TASK012 M2 higher same-plan epoch revokes at acquire even if later command rejects" {
    const f = try Fixture.create(1);
    defer f.close() catch unreachable;
    const frame = try f.control.earliestPlanFrame();
    const program = try f.program(frame, 1000, 0, 1, null);
    const install = try f.install(2, frame, program, null);
    f.advance(frame + 3);
    const at = try f.control.earliestPlanFrame();
    var id = identity(2, at);
    id.token.plan_epoch = @enumFromInt(2);
    const newer = try f.control.prepareSchedule(at, at + 1, &.{.{ .identity = id, .payload = .{ .group_pause = .{ .group = f.group, .paused = false } } }});
    try f.control.submitSchedule(newer);
    _ = try f.control.controlTick(runtime.max_control_drain);
    const gate = f.renderer.renderFrame();
    const gain = f.renderer.musicGroup(f.group).?.layers[0].gain_current;
    _ = f.sample();
    const result = (try f.control.layerProgramResult(program)).?;
    try std.testing.expectEqual(spans.TerminalReason.plan_epoch_invalidated, result.tracks[0].reason);
    try std.testing.expectEqual(gate, result.tracks[0].frame);
    f.advance(at + 1);
    try std.testing.expectEqual(gain, f.renderer.musicGroup(f.group).?.layers[0].gain_current);
    try std.testing.expectEqual(scheduler.trace.Result.rejected, (try f.control.scheduleResult(newer)).?.receipts[0].result);
    try f.control.releaseSchedule(newer);
    try f.control.releaseSchedule(install);
    try f.control.releaseLayerProgram(program);
}

test "TASK012 M2 atomic resume and suffix install binds post-pause mutation and transport" {
    for ([_]u64{ 0, 2 }) |next_transport| {
        const f = try Fixture.create(1);
        defer f.close() catch unreachable;
        const frame = try f.control.earliestPlanFrame();
        const old = try f.program(frame, 1000, 0, 1, null);
        const old_block = try f.install(2, frame, old, null);
        f.advance(frame + 1);
        const pause_frame = try f.control.earliestPlanFrame();
        const pause = try submit(f.control, 3, pause_frame, .{ .group_pause = .{ .group = f.group, .paused = true } });
        f.advance(pause_frame + 61);
        const ended = (try f.control.layerProgramResult(old)).?;
        const gain: f32 = @bitCast(ended.tracks[0].gain_bits);
        try f.control.releaseSchedule(pause);
        try f.control.releaseSchedule(old_block);
        try f.control.releaseLayerProgram(old);
        const at = try f.control.earliestPlanFrame();
        const rebase: runtime.ControlRuntime.LayerProgramRebase = .{ .resume_group = true, .next_transport_epoch = next_transport };
        const anchor = try f.control.layerProgramRebaseAnchor(f.group, at, 1, 2, rebase);
        var suffix = try compile.compile(a, anchor, &.{.{ .ordinal = 0, .stable_layer_id = 100, .from = gain, .to = 0, .duration = .{ .frames = 19 } }}, null, .{});
        defer suffix.deinit();
        const program = try f.control.prepareLayerProgramRebased(a, suffix.desc, rebase);
        var second = identity(4, at);
        second.command_id = 2;
        const block = try f.control.prepareSchedule(at, at + 1, &.{ .{ .identity = identity(4, at), .payload = .{ .group_pause = .{ .group = f.group, .paused = false, .next_transport_epoch = next_transport } } }, .{ .identity = second, .payload = .{ .group_layer_automation = .{ .group = f.group, .program = program } } } });
        try f.control.submitSchedule(block);
        _ = try f.control.controlTick(runtime.max_control_drain);
        f.advance(at);
        try std.testing.expectEqual(gain * 0.125, f.sample());
        f.advance(at + 20);
        const result = (try f.control.layerProgramResult(program)).?;
        try std.testing.expectEqual(at + 19, result.tracks[0].frame);
        try std.testing.expectEqual(spans.TerminalReason.completed, result.tracks[0].reason);
        try std.testing.expectEqual(if (next_transport == 0) @as(u64, 1) else next_transport, (try f.control.musicVoiceObservation(f.group)).transport_epoch);
        try f.control.releaseSchedule(block);
        try f.control.releaseLayerProgram(program);
    }
}

test "TASK012 M2 final group sample gives endpoint completion precedence over natural end" {
    for ([_]u64{ 3, 4 }) |duration| {
        const f = try Fixture.create(1);
        defer f.close() catch unreachable;
        const at = try f.control.earliestPlanFrame();
        const rebase: runtime.ControlRuntime.LayerProgramRebase = .{ .loop_change = .clear, .seek = 0 };
        const anchor = try f.control.layerProgramRebaseAnchor(f.group, at, 1, 2, rebase);
        var program_data = try compile.compile(a, anchor, &.{.{ .ordinal = 0, .stable_layer_id = 100, .from = 1, .to = 0, .duration = .{ .frames = duration } }}, null, .{});
        defer program_data.deinit();
        const program = try f.control.prepareLayerProgramRebased(a, program_data.desc, rebase);
        var seek_id = identity(2, at);
        seek_id.command_id = 2;
        var install_id = identity(2, at);
        install_id.command_id = 3;
        const block = try f.control.prepareSchedule(at, at + 1, &.{ .{ .identity = identity(2, at), .payload = .{ .group_loop = .{ .group = f.group, .loop = null } } }, .{ .identity = seek_id, .payload = .{ .group_seek = .{ .group = f.group, .cursor = 0 } } }, .{ .identity = install_id, .payload = .{ .group_layer_automation = .{ .group = f.group, .program = program } } } });
        try f.control.submitSchedule(block);
        _ = try f.control.controlTick(runtime.max_control_drain);
        f.advance(at + 10);
        const result = (try f.control.layerProgramResult(program)).?;
        try std.testing.expectEqual(if (duration == 3) spans.TerminalReason.completed else .group_ended, result.tracks[0].reason);
        try std.testing.expectEqual(at + duration, result.tracks[0].frame);
        try f.control.releaseSchedule(block);
        try f.control.releaseLayerProgram(program);
    }
}

const trace = @import("sme-trace");
fn traceHeader() trace.Header {
    return .{ .compiler_version = 1, .algorithm_version = 1, .bank_content_hash = @splat(1), .profile = 1, .seed = 7, .initial_state_hash = @splat(2), .sample_rate = 48000, .quantum_frames = 64, .bank_major = 1, .bank_minor = 0, .bank_build_id = 1, .generation = 1, .capacity_profile_hash = @splat(3) };
}
test "TASK012 M2 appended automation trace roundtrips while overflow preserves durable terminal" {
    const f = try Fixture.create(1);
    defer f.close() catch unreachable;
    const ring = try a.create(runtime.MusicGroupTrace);
    defer a.destroy(ring);
    ring.* = .{};
    f.renderer.music_trace = ring;
    const frame = try f.control.earliestPlanFrame();
    const program = try f.program(frame, 1, 0, 1, null);
    const block = try f.install(2, frame, program, null);
    f.advance(frame + 2);
    var records: [2]trace.LayerAutomationEvent = undefined;
    var count: usize = 0;
    while (ring.pop()) |entry| {
        try entry.validate();
        if (entry == .layer_automation) {
            records[count] = entry.layer_automation;
            count += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, 2), count);
    try std.testing.expectEqual(@as(u16, 6), @intFromEnum(trace.schema.ScheduleEntryTag.layer_automation));
    var buffer: [2048]u8 = undefined;
    const encoded = try trace.encode(trace.LayerAutomationEvent, &buffer, traceHeader(), &records);
    var decoded = try trace.decode(trace.LayerAutomationEvent, a, encoded, 2);
    defer decoded.deinit();
    try std.testing.expectEqualDeep(records[0], decoded.records[0]);
    try std.testing.expectEqualDeep(records[1], decoded.records[1]);
    var invalid = records[1];
    invalid.gain_bits = @bitCast(std.math.nan(f32));
    try std.testing.expectError(error.InvalidEvent, invalid.validate());
    try f.control.releaseSchedule(block);
    try f.control.releaseLayerProgram(program);
    ring.setEnabled(false);
    const at = try f.control.earliestPlanFrame();
    const next = try f.program(at, 2, 1, 1, null);
    const next_block = try f.install(3, at, next, null);
    f.advance(at + 3);
    try std.testing.expectError(error.IncompleteTrace, ring.requireComplete());
    try std.testing.expectEqual(spans.TerminalReason.completed, (try f.control.layerProgramResult(next)).?.tracks[0].reason);
    try f.control.releaseSchedule(next_block);
    try f.control.releaseLayerProgram(next);
    f.renderer.music_trace = null;
}

const tempo = @import("sme-tempo");
const clock_map = @import("sme-clock");
fn fractionalTick(map: clock_map.Map, frame: u64) !f64 {
    const tick = try map.tickAtFrame(frame);
    const at = try map.frameAtTick(tick);
    if (at == frame) return @floatFromInt(tick);
    var next = tick + 1;
    while (try map.frameAtTick(next) == at) next += 1;
    const end = try map.frameAtTick(next);
    return @as(f64, @floatFromInt(tick)) + @as(f64, @floatFromInt(frame - at)) * @as(f64, @floatFromInt(next - tick)) / @as(f64, @floatFromInt(end - at));
}
test "TASK012 M2 actual materialized tempo thousands of spans produce callback invariant PCM" {
    var grid = try tempo.compile(a, .{ .regions = &.{.{ .start_tick = 0, .end_tick = 7680, .start_milli_bpm = 60000, .end_milli_bpm = 120000, .curve = .linear_seconds }} }, .{});
    defer grid.deinit();
    const map = try grid.map();
    const source = try a.alloc(f32, @intCast(map.tempo.total_frames));
    defer a.free(source);
    @memset(source, 0.125);
    var reference: ?[]f32 = null;
    defer if (reference) |r| a.free(r);
    var max_error: f64 = 0;
    var span_count: usize = 0;
    for ([_]u32{ 1, 7, 257 }) |callback| {
        const f = try Fixture.createCustom(1, source, null, true, .real, 1);
        defer f.close() catch unreachable;
        const frame = try f.control.earliestPlanFrame();
        const anchor = try f.control.layerProgramAnchor(f.group, frame, 1, 1, null);
        const tick0 = try fractionalTick(map, anchor.cursor);
        var prepared = try compile.compile(a, anchor, &.{.{ .ordinal = 0, .stable_layer_id = 100, .from = 1, .to = 0, .duration = .{ .quarter_beats = .{ .numerator = 3, .denominator = 1 } } }}, map, .{});
        const duration = prepared.desc.tracks[0].source_endpoint;
        span_count = prepared.desc.spans.len;
        try std.testing.expect(span_count > 2800);
        const program = try f.control.prepareLayerProgram(a, prepared.desc);
        prepared.deinit(); // Render cannot borrow compiler buffers.
        const block = try f.install(2, frame, program, null);
        f.advance(frame);
        const output = try a.alloc(f32, @intCast(duration + 1));
        defer a.free(output);
        var offset: usize = 0;
        var previous_transitions: u64 = 0;
        while (offset < output.len) {
            const n: u32 = @intCast(@min(callback, output.len - offset));
            f.renderer.render(output[offset..][0..n], n, 1);
            if (callback == 1) {
                const transitions = (try f.control.layer_manager.?.get(program)).cursors[0].transitions;
                try std.testing.expect(transitions - previous_transitions <= 1);
                previous_transitions = transitions;
            }
            offset += n;
        }
        for (output, 0..) |sample, i| {
            const progress = ((try fractionalTick(map, anchor.cursor + i)) - tick0) / @as(f64, 2880);
            const expected = if (i == duration) @as(f64, 0) else 0.125 * (1 - std.math.clamp(progress, 0, 1));
            max_error = @max(max_error, @abs(@as(f64, sample) - expected));
            try std.testing.expectApproxEqAbs(expected, @as(f64, sample), 0.000004);
        }
        try std.testing.expectEqual(@as(u32, 0), @as(u32, @bitCast(output[output.len - 1])));
        if (reference) |r| try std.testing.expectEqualSlices(f32, r, output) else reference = try a.dupe(f32, output);
        const result = (try f.control.layerProgramResult(program)).?;
        try std.testing.expectEqual(frame + duration, result.tracks[0].frame);
        try std.testing.expectEqual(@as(u16, 1), (try f.control.scheduleResult(block)).?.count);
        try f.control.releaseSchedule(block);
        try f.control.releaseLayerProgram(program);
    }
    std.debug.print("TASK012 M2 materialized spans={d} max_PCM_abs_error={d} callback_sizes=1,7,257 endpoint_bits=0\n", .{ span_count, max_error });
}

test "TASK012 M2 optional future gain contributes admitted bound and virtual envelope advances without reads" {
    for ([_]runtime.virtual_voice.State{ .real, .virtual }) |state| {
        const f = try Fixture.createCustom(1, &.{ 0.125, 0.125, 0.125, 0.125 }, .{ .start = 0, .end = 4 }, false, state, 0);
        defer f.close() catch unreachable;
        f.advance(4800);
        const frame = try f.control.earliestPlanFrame();
        const anchor = try f.control.layerProgramAnchor(f.group, frame, 1, 1, null);
        var data = try compile.compile(a, anchor, &.{.{ .ordinal = 0, .stable_layer_id = 100, .from = 0, .to = 1, .duration = .{ .frames = 3000 } }}, null, .{});
        defer data.deinit();
        const program = try f.control.prepareLayerProgram(a, data.desc);
        const plan = try f.control.planMusicVoiceBudget();
        try std.testing.expectEqual(runtime.virtual_voice.State.real, plan.decisions[0].to);
        const block = try f.install(2, frame, program, null);
        const before = try f.control.musicVoiceObservation(f.group);
        f.advance(frame + 1500);
        const midway = try f.control.musicVoiceObservation(f.group);
        try std.testing.expectApproxEqAbs(@as(f32, 0.5), midway.layers[0].gain, 0.0001);
        if (state == .virtual) {
            try std.testing.expectEqual(before.layers[0].sample_reads, midway.layers[0].sample_reads);
            try std.testing.expectEqual(@as(f32, 0), f.sample());
            try std.testing.expectEqual(runtime.virtual_voice.State.virtual, midway.layers[0].state);
        }
        f.advance(frame + 3001);
        const result = (try f.control.layerProgramResult(program)).?;
        try std.testing.expectEqual(spans.TerminalReason.completed, result.tracks[0].reason);
        try std.testing.expectEqual(state == .real, result.tracks[0].audible);
        try f.control.releaseSchedule(block);
        try f.control.releaseLayerProgram(program);
    }
}

const streaming = @import("sme-streaming");
const opus = @import("sme-opus");
const indexer = @import("sme-stream-index");
const opus_fixtures = @import("sme-opus-fixtures");
fn streamSupply(control: *runtime.ControlRuntime, service: *streaming.Service, stream: streaming.Handle, count: usize) !void {
    for (0..count) |_| {
        _ = (try service.request(stream)).?;
        _ = (try service.workerOne()).?;
        _ = try control.controlTick(runtime.max_control_drain);
    }
}
fn renderUntil(renderer: *runtime.RuntimeRenderer, end: u64) void {
    var output: [256]f32 = undefined;
    while (renderer.renderFrame() < end) {
        const n: u32 = @intCast(@min(output.len, end - renderer.renderFrame()));
        renderer.render(output[0..n], n, 1);
    }
}
test "TASK012 M2 real file Opus virtual gain program needs actual ready ticket and preserves failed late realization" {
    const fixture = opus_fixtures.cases[0];
    var index = try indexer.build(a, fixture.encoded, .{});
    defer index.deinit();
    var temp = std.testing.tmpDir(.{});
    defer temp.cleanup();
    try temp.dir.writeFile(std.testing.io, .{ .sub_path = "layer-program.opus", .data = fixture.encoded });
    const file = try temp.dir.openFile(std.testing.io, "layer-program.opus", .{});
    defer file.close(std.testing.io);
    var file_source: streaming.FileSource = .{ .file = file, .io = std.testing.io, .length = fixture.encoded.len };
    const service = try streaming.Service.create(a, .{ .max_streams = 4, .job_capacity = 4, .completion_capacity = 4, .ring_frames = 1024, .decode_chunk_frames = 128, .critical_frames = 64, .low_frames = 256, .high_frames = 768, .max_encoded_chunk_bytes = 65536 });
    defer service.destroy() catch unreachable;
    var media = try service.prepareAsset(.{ .sound_index = 0, .sound = .{ .key = .{ .id = 11 }, .storage = .streaming, .layout = index.info.layout, .channels = index.info.channels, .channel_mask = index.info.channel_mask, .frames = index.info.audible_frames, .blob_length = fixture.encoded.len, .audio_hash = index.encoded_hash, .chunks = .{ .count = @intCast(index.chunks.len) }, .seeks = .{ .count = @intCast(index.seeks.len) } }, .codec = index.info.codec(@splat(1)), .chunks = index.chunks, .seeks = index.seeks, .source = file_source.source() });
    const control = try runtime.ControlRuntime.create(a);
    defer a.destroy(control);
    try control.attachStreaming(service, null);
    try control.admitVoiceCapacity(runtime.virtual_voice.releasePlatform(), runtime.virtual_voice.releaseProfile());
    const initial = try service.open(&media, .{ .generation = 1, .transport_epoch = 1, .group = 1, .layer = 100, .loop = .{ .start = 0, .end = index.info.audible_frames } });
    var owner = runtime.SampleOwner.initStreamToken();
    const group = try control.prepareMusicGroup(.{ .segment = 1, .generation = 1, .layout = channels.mono, .loop = .{ .start = 0, .end = index.info.audible_frames }, .layers = &.{.{ .owner = &owner, .layout = channels.mono, .generation = 1, .gain = 0, .stream = try service.renderSource(initial), .required = false, .initial_state = .virtual, .authored = .{ .layer_id = 100 } }} }, channels.mono, 48000);
    owner.retire();
    const renderer = try a.create(runtime.RuntimeRenderer);
    defer a.destroy(renderer);
    renderer.* = try runtime.RuntimeRenderer.initWithLayout(control, 48000, channels.mono);
    const start = try submit(control, 1, 0, .{ .group_start = .{ .group = group } });
    renderUntil(renderer, 4800);
    try control.releaseSchedule(start);
    const frame = try control.earliestPlanFrame();
    const anchor = try control.layerProgramAnchor(group, frame, 1, 1, null);
    var data = try compile.compile(a, anchor, &.{.{ .ordinal = 0, .stable_layer_id = 100, .from = 0, .to = 1, .duration = .{ .frames = 20000 } }}, null, .{});
    const program = try control.prepareLayerProgram(a, data.desc);
    data.deinit();
    const install = try submit(control, 2, frame, .{ .group_layer_automation = .{ .group = group, .program = program } });
    const ranked = try control.planMusicVoiceBudget();
    try std.testing.expectEqual(runtime.virtual_voice.State.real, ranked.decisions[0].to);
    const reads = file_source.read_calls;
    const late = try control.beginMusicRealize(group, 0, &media);
    renderUntil(renderer, late.ticket.realize_frame + 1);
    try std.testing.expectEqual(reads, file_source.read_calls);
    try std.testing.expectEqual(@as(u64, 0), (try control.musicVoiceObservation(group)).layers[0].sample_reads);
    try std.testing.expect((try control.musicVoiceObservation(group)).layers[0].gain > 0);
    try streamSupply(control, service, late.stream, 2);
    try std.testing.expectError(error.InvalidState, control.prepareMusicRealize(late, 1, 1));
    try std.testing.expectEqual(runtime.virtual_voice.State.virtual, (try control.musicVoiceObservation(group)).layers[0].state);
    const fresh = try control.reprepareMusicRealize(late, &media);
    try streamSupply(control, service, fresh.next.stream, 4);
    const edit = try control.prepareMusicRealize(fresh.next, 1, 1);
    const realization = try submit(control, 3, fresh.next.ticket.realize_frame, .{ .group_layer = .{ .group = group, .change = edit } });
    renderUntil(renderer, fresh.next.ticket.realize_frame);
    for (0..64) |i| {
        const expected_gain = renderer.musicGroup(group).?.layers[0].gain_current;
        var sample: [1]f32 = undefined;
        renderer.render(&sample, 1, 1);
        const source_frame = (fresh.next.ticket.cursor + i) % index.info.audible_frames;
        const offset: usize = @intCast(source_frame * 4);
        const expected_pcm: f32 = @bitCast(std.mem.readInt(u32, fixture.oracle[offset..][0..4], .little));
        try std.testing.expectApproxEqAbs(expected_pcm * expected_gain, sample[0], 0.0002);
        const observed = try control.musicVoiceObservation(group);
        const ring = try service.ringFor(fresh.next.stream);
        const coordinate = ring.coordinate(ring.consumed.load(.acquire)).?;
        try std.testing.expectEqual(coordinate.cursor, observed.cursor);
        try std.testing.expectEqual(coordinate.loop_epoch, observed.loop_epoch);
        try std.testing.expectEqual(program.generation, observed.layers[0].automation_generation);
    }
    try std.testing.expectEqual(@as(u64, 64), (try control.musicVoiceObservation(group)).layers[0].sample_reads);
    try control.releaseSchedule(realization);
    const stop_frame = try control.earliestPlanFrame();
    const stop = try submit(control, 4, stop_frame, .{ .group_stop = .{ .group = group, .release_frames = 0 } });
    renderUntil(renderer, stop_frame + 1);
    _ = try control.controlTick(runtime.max_control_drain);
    const result = (try control.layerProgramResult(program)).?;
    try std.testing.expectEqual(spans.TerminalReason.group_stopped, result.tracks[0].reason);
    try control.releaseSchedule(stop);
    try control.releaseSchedule(install);
    try control.releaseLayerProgram(program);
    try control.releaseMusicGroup(group);
    for ([_]streaming.Handle{ initial, late.stream, fresh.next.stream }) |stream| {
        try service.cancel(stream);
    }
    while (try service.workerOne() != null) _ = try control.controlTick(runtime.max_control_drain);
    _ = try control.controlTick(runtime.max_control_drain);
    for ([_]streaming.Handle{ initial, late.stream, fresh.next.stream }) |stream| try service.close(stream);
    try control.destroy();
    try std.testing.expect(owner.canDestroy());
    media.retire();
    try std.testing.expect(media.canDestroy());
}

test "TASK012 M2 failed submit retains exact prepared lease and successful retry installs once" {
    const f = try Fixture.create(1);
    defer f.close() catch unreachable;
    const frame = try f.control.earliestPlanFrame();
    const program = try f.program(frame, 10, 0.5, 1, null);
    const block = try prepare(f.control, 2, frame, .{ .group_layer_automation = .{ .group = f.group, .program = program } });
    for (0..runtime.normal_command_capacity) |_| try f.control.submitBus(.{ .bus = .sfx, .gain = 1, .ramp_frames = 1 });
    try std.testing.expectError(error.CommandQueueFull, f.control.submitSchedule(block));
    try std.testing.expectEqual(@as(usize, 1), f.control.layer_manager.?.stopCredits());
    try std.testing.expectError(error.DrainPending, f.control.releaseLayerProgram(program));
    for (0..9) |_| _ = try f.control.controlTick(runtime.max_control_drain);
    try f.control.submitSchedule(block);
    _ = try f.control.controlTick(runtime.max_control_drain);
    f.advance(frame + 11);
    try std.testing.expectEqual(@as(u16, 1), (try f.control.scheduleResult(block)).?.count);
    try std.testing.expectEqual(spans.TerminalReason.completed, (try f.control.layerProgramResult(program)).?.tracks[0].reason);
    try f.control.releaseSchedule(block);
    try f.control.releaseLayerProgram(program);
}

test "TASK012 M2 rejected atomic anchor leaves pause and gains untouched" {
    const f = try Fixture.create(1);
    defer f.close() catch unreachable;
    const frame = try f.control.earliestPlanFrame();
    const program = try f.program(frame, 17, 0, 1, null);
    var second = identity(2, frame);
    second.command_id = 2;
    // Program expects unmutated transport. Combining pause with installation
    // rejects the whole phase before either the pause or gain write happens.
    const block = try f.control.prepareSchedule(frame, frame + 1, &.{ .{ .identity = identity(2, frame), .payload = .{ .group_pause = .{ .group = f.group, .paused = true } } }, .{ .identity = second, .payload = .{ .group_layer_automation = .{ .group = f.group, .program = program } } } });
    try f.control.submitSchedule(block);
    _ = try f.control.controlTick(runtime.max_control_drain);
    f.advance(frame + 1);
    const observed = try f.control.musicVoiceObservation(f.group);
    try std.testing.expect(!observed.paused);
    try std.testing.expectEqual(@as(u64, 1), observed.mutation_epoch);
    try std.testing.expectEqual(@as(f32, 1), observed.layers[0].gain);
    const result = (try f.control.scheduleResult(block)).?;
    for (result.receipts[0..result.count]) |receipt| try std.testing.expectEqual(scheduler.trace.Result.rejected, receipt.result);
    try f.control.releaseSchedule(block);
    try std.testing.expectEqual(spans.TerminalReason.install_rejected, (try f.control.layerProgramResult(program)).?.tracks[0].reason);
    try f.control.releaseLayerProgram(program);
}

test "TASK012 M2 aggregate retained spans metadata and allocator failure never publish prefix" {
    const f = try Fixture.create(2);
    defer f.close() catch unreachable;
    const frame = try f.control.earliestPlanFrame();
    const anchor = try f.control.layerProgramAnchor(f.group, frame, 1, 1, null);
    var first = try compile.compile(a, anchor, &.{.{ .ordinal = 0, .stable_layer_id = 100, .from = 1, .to = 0, .duration = .{ .frames = 100 } }}, null, .{ .spans = 1 });
    defer first.deinit();
    const program = try f.control.prepareLayerProgram(a, first.desc);
    var second = try compile.compile(a, anchor, &.{.{ .ordinal = 1, .stable_layer_id = 101, .from = 1, .to = 0, .duration = .{ .frames = 100 } }}, null, .{ .spans = 1 });
    defer second.deinit();
    try std.testing.expectError(error.LayerProgramBudgetExceeded, f.control.prepareLayerProgram(a, second.desc));
    try std.testing.expectEqual(@as(usize, 1), f.control.layer_manager.?.retained_spans);
    try std.testing.expectEqual(@as(usize, 1), f.control.layer_manager.?.stopCredits());
    try f.control.releaseLayerProgram(program);
    const retry = try f.control.prepareLayerProgram(a, second.desc);
    try f.control.releaseLayerProgram(retry);
    var altered = first.desc;
    altered.profile.metadata_bytes = @intCast(@sizeOf(spans.ProgramDesc) + @sizeOf(spans.TrackDesc) + @sizeOf(spans.Span));
    altered.content_hash = spans.contentHash(altered);
    try std.testing.expectError(error.LayerProgramBudgetExceeded, f.control.prepareLayerProgram(a, altered));
    try std.testing.expectEqual(@as(usize, 0), f.control.layer_manager.?.retained_spans);
    for (0..3) |fail_at| {
        const isolated = try Fixture.create(1);
        var failing = std.testing.FailingAllocator.init(a, .{ .fail_index = fail_at });
        const at = try isolated.control.earliestPlanFrame();
        const an = try isolated.control.layerProgramAnchor(isolated.group, at, 1, 1, null);
        var data = try compile.compile(a, an, &.{.{ .ordinal = 0, .stable_layer_id = 100, .from = 1, .to = 0, .duration = .{ .frames = 4 } }}, null, .{});
        defer data.deinit();
        try std.testing.expectError(error.OutOfMemory, isolated.control.prepareLayerProgram(failing.allocator(), data.desc));
        if (isolated.control.layer_manager) |manager| try std.testing.expectEqual(@as(usize, 0), manager.retained_spans);
        try isolated.close(); // Allocator context remains alive until destroy.
    }
}

test "TASK012 M2 future successor retains naturally completed predecessor until its exact claim" {
    const f = try Fixture.create(1);
    defer f.close() catch unreachable;
    const frame = try f.control.earliestPlanFrame();
    const old = try f.program(frame, 20, 0, 1, null);
    const old_block = try f.install(2, frame, old, null);
    f.advance(frame + 1);
    const at = try f.control.earliestPlanFrame();
    const next = try f.program(at, 10, 1, 1, old);
    const next_block = try f.install(3, at, next, old);
    f.advance(frame + 21);
    try std.testing.expectEqual(spans.TerminalReason.completed, (try f.control.layerProgramResult(old)).?.tracks[0].reason);
    try f.control.releaseSchedule(old_block);
    try std.testing.expectError(error.DrainPending, f.control.releaseLayerProgram(old));
    f.advance(at + 1);
    try std.testing.expectEqual(scheduler.trace.Result.success, (try f.control.scheduleResult(next_block)).?.receipts[0].result);
    try f.control.releaseLayerProgram(old);
    f.advance(at + 11);
    try std.testing.expectEqual(spans.TerminalReason.completed, (try f.control.layerProgramResult(next)).?.tracks[0].reason);
    try f.control.releaseSchedule(next_block);
    try f.control.releaseLayerProgram(next);
}

test "TASK012 M2 public invalidation and shutdown terminate active gain at acquired gate" {
    const Cause = enum { transport, asset, shutdown };
    for ([_]Cause{ .transport, .asset, .shutdown }) |cause| {
        const f = try Fixture.create(1);
        defer f.close() catch unreachable;
        const frame = try f.control.earliestPlanFrame();
        const program = try f.program(frame, 20_000, 0, 1, null);
        const install = try f.install(2, frame, program, null);
        f.advance(frame + 19);
        const gate = f.renderer.renderFrame();
        const gain = f.renderer.musicGroup(f.group).?.layers[0].gain_current;
        var cancellation: ?scheduler.Handle = null;
        if (cause == .shutdown) {
            try f.control.submitShutdown();
        } else cancellation = try f.control.cancelSchedule(.{ .target = install, .requested_frame = gate, .next_transport_epoch = if (cause == .transport) 2 else 0, .next_asset_generation = if (cause == .asset) 2 else 0 });
        _ = try f.control.controlTick(runtime.max_control_drain);
        _ = f.sample();
        if (cancellation) |intent| try std.testing.expectEqual(scheduler.trace.Result.too_late, (try f.control.cancellationResult(intent)).?.receipt.result);
        const result = (try f.control.layerProgramResult(program)).?;
        try std.testing.expectEqual(switch (cause) {
            .transport => spans.TerminalReason.transport_invalidated,
            .asset => .asset_invalidated,
            .shutdown => .shutdown,
        }, result.tracks[0].reason);
        try std.testing.expectEqual(gate, result.tracks[0].frame);
        try std.testing.expectEqual(gate, result.release_frontier);
        try std.testing.expectEqual(@as(u32, @bitCast(gain)), result.tracks[0].gain_bits);
        try std.testing.expectEqual(@as(u64, 19), result.tracks[0].elapsed_source_frames);
        try f.control.releaseSchedule(install);
        try f.control.releaseLayerProgram(program);
        try std.testing.expectEqual(@as(usize, 0), (try f.control.layerProgramUsage()).programs);
    }
}

test "TASK012 M2 optional stolen track advances silently with surviving shared source and never revives" {
    const f = try Fixture.createCustom(2, &.{ 0.125, 0.125, 0.125, 0.125 }, .{ .start = 0, .end = 4 }, false, .real, 1);
    defer f.close() catch unreachable;
    f.advance(4800);
    const frame = try f.control.earliestPlanFrame();
    const program = try f.program(frame, 1000, 0.5, 2, null);
    const install = try f.install(2, frame, program, null);
    f.advance(frame + 3);
    const at = try f.control.earliestPlanFrame();
    const edit = try f.control.prepareMusicLayerState(f.group, 0, .stolen, at);
    const change = try submit(f.control, 3, at, .{ .group_layer = .{ .group = f.group, .change = edit } });
    f.advance(at + 128);
    try f.control.releaseSchedule(change);
    const dropped = try f.control.musicVoiceObservation(f.group);
    try std.testing.expectEqual(runtime.virtual_voice.State.stolen, dropped.layers[0].state);
    try std.testing.expect(dropped.layers[0].automation_generation != 0);
    try std.testing.expectEqual(runtime.virtual_voice.State.real, dropped.layers[1].state);
    try std.testing.expectError(error.InvalidState, f.control.prepareMusicLayerState(f.group, 0, .real, try f.control.earliestPlanFrame()));
    f.advance(frame + 1001);
    const end = try f.control.musicVoiceObservation(f.group);
    try std.testing.expectEqual(dropped.layers[0].sample_reads, end.layers[0].sample_reads);
    try std.testing.expectEqual(runtime.virtual_voice.State.stolen, end.layers[0].state);
    const result = (try f.control.layerProgramResult(program)).?;
    for (result.tracks[0..2], 0..) |track, i| {
        try std.testing.expectEqual(spans.TerminalReason.completed, track.reason);
        try std.testing.expectEqual(@as(u64, 1000), track.elapsed_source_frames);
        try std.testing.expectEqual(frame + 1000, track.frame);
        try std.testing.expectEqual(i == 1, track.audible);
    }
    try std.testing.expectEqual(@as(f32, 0.0625), f.sample());
    try f.control.releaseSchedule(install);
    try f.control.releaseLayerProgram(program);
}

test "TASK012 M2 appended trace entry preserves existing schedule golden bytes" {
    const header: trace.Header = .{ .compiler_version = 1, .algorithm_version = 1, .bank_content_hash = @splat(0x11), .profile = 1, .seed = 0x1020304050607080, .initial_state_hash = @splat(0x22), .sample_rate = 48000, .quantum_frames = 256, .bank_major = 1, .bank_minor = 0, .bank_build_id = 1, .generation = 1, .capacity_profile_hash = @splat(0x33) };
    const record: trace.ScheduleRecord = .{ .kind = .executed, .command_id = 1, .context = 1, .plan_id = 1, .phase_id = 1, .plan_epoch = 1, .transport_epoch = 1, .asset_generation = 1, .planned_frame = 512, .executed_frame = 512 };
    var bytes: [2048]u8 = undefined;
    const encoded = try trace.encode(trace.ScheduleRecord, &bytes, header, &.{record});
    try std.testing.expectEqualSlices(u8, @embedFile("trace_schedule_v2.golden"), encoded);
    var decoded = try trace.decode(trace.ScheduleRecord, a, encoded, 1);
    defer decoded.deinit();
    try std.testing.expectEqualDeep(record, decoded.records[0]);
}

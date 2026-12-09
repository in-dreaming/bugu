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

fn boundedStep(value: f32, step: f32, start: f32, target: f32) f32 {
    return std.math.clamp(value + step, @min(start, target), @max(start, target));
}

// This is an M2-only primitive oracle. The legacy primitive remains unbounded.
test "TASK012 M2 bounded actual PCM retains command sample endpoint and finite future maximum" {
    const Case = struct { from: f32, to: f32, duration: u64 };
    for ([_]Case{ .{ .from = 0, .to = 4, .duration = 20_000 }, .{ .from = 3, .to = 4, .duration = 100_000 }, .{ .from = 4, .to = 0, .duration = 20_000 }, .{ .from = 1, .to = 0, .duration = 100_000 } }) |case| {
        const f = try Fixture.createCustom(1, &.{ 0.125, 0.125, 0.125, 0.125 }, .{ .start = 0, .end = 4 }, false, .real, case.from);
        defer f.close() catch unreachable;
        const frame = try f.control.earliestPlanFrame();
        const anchor = try f.control.layerProgramAnchor(f.group, frame, 1, 1, null);
        // Deliberately not the actual starting value for nonzero-start cases.
        var data = try compile.compile(a, anchor, &.{.{ .ordinal = 0, .stable_layer_id = 100, .from = 0, .to = case.to, .duration = .{ .frames = case.duration } }}, null, .{});
        defer data.deinit();
        const program = try f.control.prepareLayerProgram(a, data.desc);
        const block = try f.install(2, frame, program, null);
        f.advance(frame);
        const step = (case.to - case.from) / @as(f32, @floatFromInt(case.duration));
        var expected = case.from;
        var peak: f32 = 0;
        for (0..case.duration + 1) |offset| {
            if (offset == case.duration) expected = case.to;
            const pcm = f.sample();
            try std.testing.expectEqual(expected * 0.125, pcm);
            try std.testing.expect(pcm >= 0 and pcm <= 0.5);
            peak = @max(peak, pcm);
            if (offset + 1 == case.duration) _ = try f.control.planMusicVoiceBudget();
            expected = boundedStep(expected, step, case.from, case.to);
        }
        const result = (try f.control.layerProgramResult(program)).?;
        try std.testing.expectEqual(frame + case.duration, result.tracks[0].frame);
        try std.testing.expectEqual(@as(u32, @bitCast(case.to)), result.tracks[0].gain_bits);
        std.debug.print("M2 bounded from={d} to={d} N={d} peak_pcm={d:.10} endpoint_gain_bits=0x{x}\n", .{ case.from, case.to, case.duration, peak, result.tracks[0].gain_bits });
        try f.control.releaseSchedule(block);
        try f.control.releaseLayerProgram(program);
    }
}

test "TASK012 M2 adapter leaves legacy scheduled raw gain recurrence unchanged" {
    const f = try Fixture.createCustom(1, &.{ 0.125, 0.125, 0.125, 0.125 }, .{ .start = 0, .end = 4 }, true, .real, 0);
    defer f.close() catch unreachable;
    const frame = try f.control.earliestPlanFrame();
    const block = try submit(f.control, 2, frame, .{ .group_layer_gain = .{ .group = f.group, .layer = 0, .gain = 4, .ramp_frames = 20_000 } });
    f.advance(frame);
    var expected: f32 = 0;
    const step: f32 = 4.0 / 20_000.0;
    var peak: f32 = 0;
    for (0..20_001) |offset| {
        if (offset == 20_000) expected = 4;
        const pcm = f.sample();
        try std.testing.expectEqual(expected * 0.125, pcm);
        peak = @max(peak, pcm);
        expected += step;
    }
    try std.testing.expect(peak > 0.5);
    std.debug.print("Legacy raw retained pre-endpoint peak_pcm={d:.10}\n", .{peak});
    try f.control.releaseSchedule(block);
}

test "TASK012 M2 rejects an actual legacy excursion or injected NaN atomically without reseeding" {
    for ([_]bool{ false, true }) |inject_nan| {
        const f = try Fixture.createCustom(2, &.{ 0.125, 0.125, 0.125, 0.125 }, .{ .start = 0, .end = 4 }, true, .real, 0);
        defer f.close() catch unreachable;
        const ring = try a.create(runtime.MusicGroupTrace);
        defer a.destroy(ring);
        ring.* = .{};
        f.renderer.music_trace = ring;
        const raw_frame = try f.control.earliestPlanFrame();
        const raw = try submit(f.control, 2, raw_frame, .{ .group_layer_gain = .{ .group = f.group, .layer = 1, .gain = 4, .ramp_frames = 20_000 } });
        f.advance(raw_frame + 1);
        try f.control.releaseSchedule(raw);
        const frame = raw_frame + 19_999;
        const program = try f.program(frame, 100, 1, 2, null);
        var second = identity(3, frame);
        second.command_id = 2;
        const block = try f.control.prepareSchedule(frame, frame + 1, &.{
            .{ .identity = identity(3, frame), .payload = .{ .group_gain = .{ .group = f.group, .gain = 2, .ramp_frames = 0 } } },
            .{ .identity = second, .payload = .{ .group_layer_automation = .{ .group = f.group, .program = program } } },
        });
        try f.control.submitSchedule(block);
        _ = try f.control.controlTick(runtime.max_control_drain);
        f.advance(frame);
        const group = f.renderer.musicGroup(f.group).?;
        try std.testing.expect(group.layers[1].gain_current > 4);
        // Explicit fault injection, not a claim that validated raw commands admit NaN.
        if (inject_nan) group.layers[1].gain_current = std.math.nan(f32);
        const before = group.layers[1].gain_current;
        const pcm = f.sample();
        try std.testing.expectEqual(@as(f32, 1), group.gain_current);
        try std.testing.expectEqual(@as(f32, 0), group.layers[0].gain_current);
        try std.testing.expect(group.layers[0].automation == null and group.layers[1].automation == null);
        if (!inject_nan) try std.testing.expectEqual(before * 0.125, pcm);
        var rejected_events: usize = 0;
        while (ring.pop()) |entry| {
            try entry.validate();
            if (entry == .layer_automation and entry.layer_automation.operation == .rejected_install) {
                rejected_events += 1;
                if (entry.layer_automation.ordinal == 1) try std.testing.expectEqual(@as(u32, @bitCast(before)), entry.layer_automation.gain_bits);
            }
        }
        try std.testing.expectEqual(@as(usize, 2), rejected_events);
        f.renderer.music_trace = null;
        const result = (try f.control.scheduleResult(block)).?;
        for (result.receipts[0..result.count]) |receipt| try std.testing.expectEqual(scheduler.trace.Result.rejected, receipt.result);
        try f.control.releaseSchedule(block);
        const rejected = (try f.control.layerProgramResult(program)).?;
        for (rejected.tracks[0..2]) |track| try std.testing.expectEqual(spans.TerminalReason.install_rejected, track.reason);
        try f.control.releaseLayerProgram(program);
    }
}

test "TASK012 M2 each span and retarget starts at actual capture value and stays bounded" {
    const f = try Fixture.createCustom(1, &.{ 0.125, 0.125, 0.125, 0.125 }, .{ .start = 0, .end = 4 }, true, .real, 3);
    defer f.close() catch unreachable;
    const frame = try f.control.earliestPlanFrame();
    const anchor = try f.control.layerProgramAnchor(f.group, frame, 1, 1, null);
    const track = [_]spans.TrackDesc{.{ .ordinal = 0, .stable_layer_id = 100, .spans = .{ .first = 0, .count = 2 }, .initial_prediction = 0, .final_target = 0, .source_endpoint = 120_000, .duration_numerator = 120_000 }};
    const segments = [_]spans.Span{ .{ .end_offset = 100_000, .target = 4 }, .{ .end_offset = 120_000, .target = 0 } };
    var desc = spans.ProgramDesc{ .anchor = anchor, .tracks = &track, .spans = &segments, .target_mask = 1 };
    desc.content_hash = spans.contentHash(desc);
    const first = try f.control.prepareLayerProgram(a, desc);
    const block = try f.install(2, frame, first, null);
    f.advance(frame);
    var expected: f32 = 3;
    for (0..100_010) |offset| {
        if (offset == 100_000) expected = 4;
        try std.testing.expectEqual(expected * 0.125, f.sample());
        expected = if (offset < 100_000) boundedStep(expected, 1.0 / 100_000.0, 3, 4) else boundedStep(expected, -4.0 / 20_000.0, 4, 0);
    }
    const next_frame = try f.control.earliestPlanFrame();
    const next = try f.program(next_frame, 20_000, 4, 1, first);
    const next_block = try f.install(3, next_frame, next, first);
    f.advance(next_frame);
    const actual = f.renderer.musicGroup(f.group).?.layers[0].gain_current;
    try std.testing.expect(actual > 0 and actual < 4);
    const step = (4 - actual) / 20_000.0;
    expected = actual;
    for (0..20_001) |offset| {
        if (offset == 20_000) expected = 4;
        const pcm = f.sample();
        try std.testing.expectEqual(expected * 0.125, pcm);
        try std.testing.expect(pcm <= 0.5);
        expected = boundedStep(expected, step, actual, 4);
    }
    try std.testing.expectEqual(spans.TerminalReason.superseded, (try f.control.layerProgramResult(first)).?.tracks[0].reason);
    try std.testing.expectEqual(spans.TerminalReason.completed, (try f.control.layerProgramResult(next)).?.tracks[0].reason);
    try f.control.releaseSchedule(block);
    try f.control.releaseSchedule(next_block);
    try f.control.releaseLayerProgram(first);
    try f.control.releaseLayerProgram(next);
}

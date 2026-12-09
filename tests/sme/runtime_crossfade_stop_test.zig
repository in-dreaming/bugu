//! Internal crossfade cleanup permission through actual Control/Render schedules.
//! No shared recording profile is extended by these command-only tests.
const std = @import("std");
const rt = @import("bugu_audio").runtime;
const t = std.testing;
const a = t.allocator;

const Rig = struct {
    control: *rt.ControlRuntime,
    renderer: *rt.RuntimeRenderer,
    owner: rt.SampleOwner,
    samples: [256]f32 = @splat(0.125),
    next_plan: u64 = 1,

    fn create() !*Rig {
        const self = try a.create(Rig);
        errdefer a.destroy(self);
        const control = try rt.ControlRuntime.create(a);
        errdefer a.destroy(control);
        const renderer = try a.create(rt.RuntimeRenderer);
        errdefer a.destroy(renderer);
        self.* = .{ .control = control, .renderer = renderer, .owner = undefined };
        self.owner = try rt.SampleOwner.init(&self.samples);
        renderer.* = try rt.RuntimeRenderer.initWithLayout(control, 48000, rt.channel_layout.mono);
        return self;
    }
    fn close(self: *Rig) !void {
        try self.control.submitShutdown();
        try self.pump();
        self.to(self.renderer.renderFrame() + 128);
        try self.pump();
        try self.control.destroy();
        self.owner.retire();
        try t.expect(self.owner.canDestroy());
        a.destroy(self.renderer);
        a.destroy(self.control);
        a.destroy(self);
    }
    fn pump(self: *Rig) !void {
        _ = try self.control.controlTick(rt.max_control_drain);
    }
    fn group(self: *Rig, frames: u64, loop: bool) !rt.GroupHandle {
        return self.rampedGroup(frames, loop, 0);
    }
    fn rampedGroup(self: *Rig, frames: u64, loop: bool, ramp_frames: u32) !rt.GroupHandle {
        return self.control.prepareMusicGroup(.{
            .segment = 11,
            .segment_frames = frames,
            .generation = 1,
            .layout = rt.channel_layout.mono,
            .ramp_frames = ramp_frames,
            .loop = if (loop) .{ .start = 0, .end = frames } else null,
            .layers = &.{.{ .owner = &self.owner, .layout = rt.channel_layout.mono, .generation = 1 }},
        }, rt.channel_layout.mono, 48000);
    }
    fn commands(self: *Rig, at: u64, payloads: []const rt.ScheduledPayload, out: []rt.ScheduledCommand) []rt.ScheduledCommand {
        const plan = self.next_plan;
        self.next_plan += 1;
        for (payloads, 0..) |payload, i| out[i] = .{
            .identity = .{
                .command_id = plan * 16 + i,
                .token = .{ .context = @enumFromInt(1), .transport_epoch = @enumFromInt(1), .plan_id = @enumFromInt(plan), .plan_epoch = @enumFromInt(1), .phase_id = @enumFromInt(1), .asset_generation = @enumFromInt(1) },
                .phase_order = 0,
                .execute_frame = at,
                .group_id = plan,
            },
            .payload = payload,
        };
        return out[0..payloads.len];
    }
    fn submit(self: *Rig, at: u64, payloads: []const rt.ScheduledPayload) !rt.scheduler.Handle {
        var buffer: [4]rt.ScheduledCommand = undefined;
        const block = try self.control.prepareSchedule(at, at + 1, self.commands(at, payloads, &buffer));
        errdefer self.control.releaseSchedule(block) catch {};
        try self.control.submitSchedule(block);
        try self.pump();
        // Both admission and publication rehash the actual permission bytes.
        const scheduled = &(try self.control.scheduled.get(block)).block;
        var canonical: [2048]u8 = undefined;
        const actual_hash = digest(try rt.encodeScheduledBlock(scheduled, &canonical));
        try t.expectEqualSlices(u8, &scheduled.content_hash, &actual_hash);
        return block;
    }
    fn expectReason(self: *Rig, block: rt.scheduler.Handle, reason: rt.scheduler.trace.Reason, count: usize) !void {
        const result = (try self.control.scheduleResult(block)) orelse return error.MissingReceipt;
        try t.expectEqual(count, result.count);
        for (result.receipts[0..result.count]) |receipt| try t.expectEqual(reason, receipt.reason);
        try self.control.releaseSchedule(block);
        try self.pump();
    }
    fn run(self: *Rig, payloads: []const rt.ScheduledPayload) !u64 {
        const at = try self.control.earliestPlanFrame();
        const block = try self.submit(at, payloads);
        self.to(at + 1);
        try self.expectReason(block, .none, payloads.len);
        return at;
    }
    fn to(self: *Rig, frame: u64) void {
        var pcm: [64]f32 = undefined;
        while (self.renderer.renderFrame() < frame) {
            const count = @min(pcm.len, frame - self.renderer.renderFrame());
            self.renderer.render(pcm[0..count], @intCast(count), 1);
        }
    }
    fn start(self: *Rig, source: rt.GroupHandle, target: rt.GroupHandle) !u64 {
        return self.run(&.{ .{ .group_start = .{ .group = source } }, .{ .group_start = .{ .group = target } } });
    }
    fn release(self: *Rig, source: rt.GroupHandle) !void {
        _ = try self.run(&.{.{ .group_stop = .{ .group = source, .release_frames = 8192 } }});
        try t.expectEqual(.releasing, self.renderer.musicGroup(source).?.state);
    }
};

fn stops(source: rt.GroupHandle, target: rt.GroupHandle) [2]rt.ScheduledPayload {
    return .{
        .{ .group_stop = .{ .group = source, .release_frames = 0, .allow_crossfade_source_stop = true } },
        .{ .group_stop = .{ .group = target, .release_frames = 0 } },
    };
}
fn expectPCM(rig: *Rig, value: f32) !void {
    var output: [16]f32 = undefined;
    rig.renderer.render(&output, output.len, 1);
    for (output) |sample| try t.expectEqual(value, sample);
}

test "crossfade source stop atomically terminates releasing source and playing target" {
    const rig = try Rig.create();
    defer rig.close() catch unreachable;
    const source = try rig.group(256, true);
    const target = try rig.group(256, true);
    _ = try rig.start(source, target);
    try rig.release(source);
    const at = try rig.run(&stops(source, target));
    for ([_]rt.GroupHandle{ source, target }) |group| {
        const terminal = (try rig.control.musicGroupTerminal(group)).?;
        try t.expectEqualDeep(group, terminal.group);
        try t.expectEqual(.stopped, terminal.reason);
        try t.expectEqual(at, terminal.boundary_frame);
        try t.expectEqual(.finished, rig.renderer.musicGroup(group).?.state);
    }
    try expectPCM(rig, 0);
}

test "crossfade emergency cleanup never extends a short outgoing release and keeps target duration" {
    for ([_]u32{ 1, 3, 31, 128 }) |remaining| {
        const rig = try Rig.create();
        defer rig.close() catch unreachable;
        const source = try rig.group(256, true);
        const target = try rig.group(256, true);
        _ = try rig.start(source, target);
        try rig.release(source);
        const original_end = rig.renderer.renderFrame() + rig.renderer.musicGroup(source).?.ramp_remaining;
        const at = original_end - remaining;
        try t.expect(at >= try rig.control.earliestPlanFrame());
        var payloads = stops(source, target);
        payloads[0].group_stop.release_frames = 64;
        payloads[1].group_stop.release_frames = 64;
        const block = try rig.submit(at, &payloads);
        rig.to(at);
        try t.expectEqual(.releasing, rig.renderer.musicGroup(source).?.state);
        try t.expectEqual(remaining, rig.renderer.musicGroup(source).?.ramp_remaining);
        const source_duration = @min(@as(u32, 64), remaining);
        var output: [65]f32 = undefined;
        rig.renderer.render(&output, output.len, 1);
        try rig.expectReason(block, .none, 2);
        const source_terminal = (try rig.control.musicGroupTerminal(source)).?;
        const target_terminal = (try rig.control.musicGroupTerminal(target)).?;
        try t.expectEqual(at + source_duration, source_terminal.boundary_frame);
        try t.expect(source_terminal.boundary_frame <= original_end);
        try t.expectEqual(at + 64, target_terminal.boundary_frame);
        // Every value here is exactly representable: the original source
        // fade is 8192 frames and its shortened step remains a power of two.
        for (output, 0..) |sample, i| {
            const source_gain: f32 = if (i < source_duration)
                @as(f32, @floatFromInt(remaining - @as(u32, @intCast(i)) * (remaining / source_duration))) / 8192
            else
                0;
            const target_gain: f32 = if (i < 64) @as(f32, @floatFromInt(64 - i)) / 64 else 0;
            try t.expectEqual(@as(f32, 0.125) * source_gain + @as(f32, 0.125) * target_gain, sample);
        }
        try expectPCM(rig, 0);
    }
}

test "crossfade natural source terminal is an exact unchanged no-op while target stops" {
    const rig = try Rig.create();
    defer rig.close() catch unreachable;
    const source = try rig.group(8, false);
    const target = try rig.group(256, true);
    const start = try rig.start(source, target);
    rig.to(start + 16);
    const original = (try rig.control.musicGroupTerminal(source)).?;
    try t.expectEqual(.natural, original.reason);
    const at = try rig.run(&stops(source, target));
    try t.expectEqualDeep(original, (try rig.control.musicGroupTerminal(source)).?);
    try t.expectEqual(at, (try rig.control.musicGroupTerminal(target)).?.boundary_frame);
    try expectPCM(rig, 0);
}

test "crossfade terminal source no-op cannot stop a reused Render slot" {
    const rig = try Rig.create();
    defer rig.close() catch unreachable;
    const source = try rig.group(8, false);
    const target = try rig.group(256, true);
    const start = try rig.start(source, target);
    const old_render = rig.renderer.musicGroup(source).?.handle;
    rig.to(start + 16);
    const original = (try rig.control.musicGroupTerminal(source)).?;
    const unrelated = try rig.group(256, true);
    _ = try rig.run(&.{.{ .group_start = .{ .group = unrelated } }});
    const fresh_render = rig.renderer.musicGroup(unrelated).?.handle;
    try t.expectEqual(old_render.index, fresh_render.index);
    try t.expect(old_render.generation != fresh_render.generation);
    try t.expect(rig.renderer.musicGroup(source) == null);
    _ = try rig.run(&stops(source, target));
    try t.expectEqualDeep(original, (try rig.control.musicGroupTerminal(source)).?);
    try t.expectEqual(.playing, rig.renderer.musicGroup(unrelated).?.state);
    try t.expect((try rig.control.musicGroupTerminal(unrelated)) == null);
    try expectPCM(rig, 0.125);
}

test "crossfade stale full Control generation rejects without touching reused source or target" {
    const rig = try Rig.create();
    defer rig.close() catch unreachable;
    const source = try rig.group(8, false);
    const target = try rig.group(256, true);
    const start = try rig.start(source, target);
    rig.to(start + 16);
    try rig.pump();
    try rig.control.releaseMusicGroup(source);
    const replacement = try rig.group(256, true);
    try t.expectEqual(source.index, replacement.index);
    try t.expect(source.generation != replacement.generation);
    _ = try rig.run(&.{.{ .group_start = .{ .group = replacement } }});
    const at = try rig.control.earliestPlanFrame();
    var commands: [2]rt.ScheduledCommand = undefined;
    try t.expectError(error.StaleInstance, rig.control.prepareSchedule(at, at + 1, rig.commands(at, &stops(source, target), &commands)));
    rig.to(at + 1);
    try t.expectEqual(.playing, rig.renderer.musicGroup(replacement).?.state);
    try t.expectEqual(.playing, rig.renderer.musicGroup(target).?.state);
    try expectPCM(rig, 0.25);
}

test "crossfade invalid target rejects both stops before source mutation" {
    const rig = try Rig.create();
    defer rig.close() catch unreachable;
    const source = try rig.group(256, true);
    const playing = try rig.group(256, true);
    const unstarted_target = try rig.group(256, true);
    _ = try rig.start(source, playing);
    try rig.release(source);
    const at = try rig.control.earliestPlanFrame();
    const block = try rig.submit(at, &stops(source, unstarted_target));
    rig.to(at);
    const before = rig.renderer.musicGroup(source).?.ramp_remaining;
    rig.to(at + 1);
    try rig.expectReason(block, .invalid_handle, 2);
    try t.expectEqual(.releasing, rig.renderer.musicGroup(source).?.state);
    try t.expectEqual(before - 1, rig.renderer.musicGroup(source).?.ramp_remaining);
    try t.expect((try rig.control.musicGroupTerminal(source)) == null);
    try t.expect(rig.renderer.musicGroup(unstarted_target) == null);
    try t.expectEqual(.playing, rig.renderer.musicGroup(playing).?.state);
}

test "crossfade unstarted source has no terminal authority and leaves playing target untouched" {
    const rig = try Rig.create();
    defer rig.close() catch unreachable;
    const source = try rig.group(256, true);
    const target = try rig.group(256, true);
    _ = try rig.run(&.{.{ .group_start = .{ .group = target } }});
    const at = try rig.control.earliestPlanFrame();
    var payloads = stops(source, target);
    std.mem.swap(rt.ScheduledPayload, &payloads[0], &payloads[1]);
    // A valid target first in command order must not execute before the
    // later invalid source has passed the same atomic preflight.
    const block = try rig.submit(at, &payloads);
    rig.to(at + 1);
    try rig.expectReason(block, .invalid_handle, 2);
    try t.expectEqual(.playing, rig.renderer.musicGroup(target).?.state);
    try expectPCM(rig, 0.125);
}

test "ordinary source stop remains playing-only even in a two-stop group" {
    for ([_]bool{ false, true }) |terminal| {
        const rig = try Rig.create();
        defer rig.close() catch unreachable;
        const source = try rig.group(if (terminal) 8 else 256, !terminal);
        const target = try rig.group(256, true);
        const start = try rig.start(source, target);
        if (terminal) rig.to(start + 16) else try rig.release(source);
        var payloads = stops(source, target);
        payloads[0].group_stop.allow_crossfade_source_stop = false;
        const at = try rig.control.earliestPlanFrame();
        const block = try rig.submit(at, &payloads);
        rig.to(at + 1);
        try rig.expectReason(block, .invalid_state, 2);
        try t.expectEqual(.playing, rig.renderer.musicGroup(target).?.state);
        try t.expectEqual(@as(rt.music_group.State, if (terminal) .finished else .releasing), rig.renderer.musicGroup(source).?.state);
    }
}

test "crossfade permission never broadens target stop state validation" {
    for ([_]bool{ false, true }) |terminal| {
        const rig = try Rig.create();
        defer rig.close() catch unreachable;
        const source = try rig.group(256, true);
        const target = try rig.group(if (terminal) 8 else 256, !terminal);
        const start = try rig.start(source, target);
        if (terminal) rig.to(start + 16) else try rig.release(target);
        const at = try rig.control.earliestPlanFrame();
        const block = try rig.submit(at, &stops(source, target));
        rig.to(at + 1);
        try rig.expectReason(block, .invalid_state, 2);
        try t.expectEqual(.playing, rig.renderer.musicGroup(source).?.state);
        try t.expect((try rig.control.musicGroupTerminal(source)) == null);
        try t.expectEqual(@as(rt.music_group.State, if (terminal) .finished else .releasing), rig.renderer.musicGroup(target).?.state);
    }
}

test "crossfade permission requires exactly one flag and one distinct ordinary stop in same atomic group" {
    const rig = try Rig.create();
    defer rig.close() catch unreachable;
    const source = try rig.group(256, true);
    const target = try rig.group(256, true);
    for (0..6) |variant| {
        const at = try rig.control.earliestPlanFrame();
        var payloads = [_]rt.ScheduledPayload{ stops(source, target)[0], stops(source, target)[1], .{ .group_stop = .{ .group = target, .release_frames = 0 } } };
        const count: usize = if (variant == 0) 1 else if (variant == 4) 3 else 2;
        if (variant == 1) payloads[1].group_stop.allow_crossfade_source_stop = true;
        if (variant == 2) payloads[1].group_stop.group = source;
        if (variant == 3) payloads[1] = .{ .group_gain = .{ .group = target, .gain = 0, .ramp_frames = 0 } };
        var buffer: [3]rt.ScheduledCommand = undefined;
        const commands = rig.commands(at, payloads[0..count], &buffer);
        if (variant == 5) commands[1].identity.group_id += 1;
        try t.expectError(error.InvalidArgument, rig.control.prepareSchedule(at, at + 1, commands));
    }
    try t.expectEqual(@as(u16, 0), rig.control.prepared_groups[source.index].references);
    try t.expectEqual(@as(u16, 0), rig.control.prepared_groups[target.index].references);
}

test "canceled crossfade stop pair has no effect on either live member" {
    const rig = try Rig.create();
    defer rig.close() catch unreachable;
    const source = try rig.group(256, true);
    const target = try rig.group(256, true);
    _ = try rig.start(source, target);
    try rig.release(source);
    const at = try rig.control.earliestPlanFrame();
    const block = try rig.submit(at, &stops(source, target));
    const intent = (try rig.control.cancelSchedule(.{ .target = block, .requested_frame = rig.renderer.renderFrame() })).?;
    try rig.pump();
    rig.to(at + 1);
    const result = (try rig.control.scheduleResult(block)).?;
    try t.expectEqual(.cancelled, result.disposition);
    for (result.receipts[0..result.count]) |receipt| try t.expect(receipt.result != .success);
    const cancellation = (try rig.control.cancellationResult(intent)).?;
    try cancellation.receipt.validate();
    try rig.control.releaseSchedule(block);
    try t.expectEqual(.releasing, rig.renderer.musicGroup(source).?.state);
    try t.expectEqual(.playing, rig.renderer.musicGroup(target).?.state);
    try t.expect((try rig.control.musicGroupTerminal(source)) == null);
    try t.expect((try rig.control.musicGroupTerminal(target)) == null);
}

fn canonicalBlock() rt.Scheduler.Block {
    var result: rt.Scheduler.Block = .{ .id = 1, .content_hash = @splat(0), .start_frame = 80, .end_frame = 81, .count = 1 };
    result.commands[0] = .{
        .identity = .{ .command_id = 11, .token = .{ .context = @enumFromInt(1), .transport_epoch = @enumFromInt(2), .plan_id = @enumFromInt(3), .plan_epoch = @enumFromInt(4), .phase_id = @enumFromInt(5), .asset_generation = @enumFromInt(6) }, .execute_frame = 80, .group_id = 12, .phase_order = 0 },
        .sequence = 7,
        .ordinal = 8,
        .payload = .{ .group_stop = .{ .group = .{ .index = 9, .generation = 10 }, .release_frames = 13 } },
    };
    return result;
}
fn digest(bytes: []const u8) [32]u8 {
    var result: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &result, .{});
    return result;
}

test "default group stop canonical bytes and hash remain exactly legacy" {
    var block = canonicalBlock();
    var buffer: [512]u8 = undefined;
    const bytes = try rt.encodeScheduledBlock(&block, &buffer);
    const words = [_]u64{ 80, 81, 1, 11, 1, 2, 3, 4, 5, 6, 80, 12, 0, 7, 8, 8, 9, 10, 13 };
    var expected: [words.len * 8]u8 = undefined;
    for (words, 0..) |word, i| std.mem.writeInt(u64, expected[i * 8 ..][0..8], word, .little);
    try t.expectEqualSlices(u8, &expected, bytes);
    var expected_hash: [32]u8 = undefined;
    _ = try std.fmt.hexToBytes(&expected_hash, "b8d04ae8c6f0c52e0f0be85ba56e2c4bd195498665c94f405f1e56e9190dd1a3");
    try t.expectEqualSlices(u8, &expected_hash, &digest(bytes));
    block.commands[0].payload.group_stop.allow_crossfade_source_stop = false;
    try t.expectEqualSlices(u8, &expected, try rt.encodeScheduledBlock(&block, &buffer));
}

test "crossfade source permission canonical trailer is versioned counted indexed and hash-bound" {
    var block = canonicalBlock();
    var buffer: [512]u8 = undefined;
    var legacy_buffer: [512]u8 = undefined;
    const legacy = try rt.encodeScheduledBlock(&block, &legacy_buffer);
    const original = digest(legacy);
    block.commands[0].payload.group_stop.allow_crossfade_source_stop = true;
    const bytes = try rt.encodeScheduledBlock(&block, &buffer);
    try t.expectEqualSlices(u8, legacy, bytes[0..legacy.len]);
    const tag = "CROSSFADE-SOURCE-STOP-V1";
    const trailer = bytes[legacy.len..];
    try t.expectEqual(tag.len + 16, trailer.len);
    try t.expectEqualSlices(u8, tag, trailer[0..tag.len]);
    try t.expectEqual(@as(u64, 1), std.mem.readInt(u64, trailer[tag.len..][0..8], .little));
    try t.expectEqual(@as(u64, 0), std.mem.readInt(u64, trailer[tag.len + 8 ..][0..8], .little));
    try t.expect(!std.mem.eql(u8, &original, &digest(bytes)));
}

test "crossfade source permission marks legacy music recording incomplete" {
    const rig = try Rig.create();
    defer rig.close() catch unreachable;
    const source = try rig.group(256, true);
    const target = try rig.group(256, true);
    _ = try rig.start(source, target);
    const trace = try a.create(rt.MusicGroupTrace);
    defer a.destroy(trace);
    trace.* = .{};
    rig.renderer.music_trace = trace;
    defer rig.renderer.music_trace = null;
    _ = try rig.run(&stops(source, target));
    try t.expect(trace.incomplete.load(.acquire));
}

test "equal-power command validation rejects unknown direction and zero duration before Control mutation" {
    const rig = try Rig.create();
    defer rig.close() catch unreachable;
    const ramped = try rig.rampedGroup(256, true, 8);
    const instant = try rig.group(256, true);
    const invalid = [_]rt.ScheduledPayload{
        .{ .group_start = .{ .group = ramped, .start_curve = .equal_power_out } },
        .{ .group_start = .{ .group = ramped, .start_curve = @enumFromInt(255) } },
        .{ .group_start = .{ .group = instant, .start_curve = .equal_power_in } },
        .{ .group_stop = .{ .group = ramped, .release_frames = 8, .release_curve = .equal_power_in } },
        .{ .group_stop = .{ .group = ramped, .release_frames = 8, .release_curve = @enumFromInt(255) } },
        .{ .group_stop = .{ .group = ramped, .release_frames = 0, .release_curve = .equal_power_out } },
    };
    for (invalid) |payload| {
        const at = try rig.control.earliestPlanFrame();
        var commands: [2]rt.ScheduledCommand = undefined;
        // A valid earlier start must not reserve pins or mutate state before
        // the invalid later command has passed the complete Control check.
        const payloads = [_]rt.ScheduledPayload{ .{ .group_start = .{ .group = ramped } }, payload };
        try t.expectError(error.InvalidArgument, rig.control.prepareSchedule(at, at + 1, rig.commands(at, &payloads, &commands)));
        for ([_]rt.GroupHandle{ ramped, instant }) |group| {
            const slot = &rig.control.prepared_groups[group.index];
            try t.expectEqual(@as(u16, 0), slot.references);
            try t.expect(!slot.start_scheduled);
            try t.expect(!slot.render_pins_started.load(.acquire));
            try t.expectEqual(@as(u16, 0), slot.render_pin_mask.load(.acquire));
            try t.expect(rig.renderer.musicGroup(group) == null);
        }
    }
}

test "equal-power Render preflight rejects invalid starts before an earlier valid start acquires pins" {
    for (0..3) |variant| {
        const rig = try Rig.create();
        defer rig.close() catch unreachable;
        const first = try rig.group(256, true);
        const last = try rig.rampedGroup(256, true, 8);
        const at = try rig.control.earliestPlanFrame();
        const block = try rig.submit(at, &.{ .{ .group_start = .{ .group = first } }, .{ .group_start = .{ .group = last } } });
        // Deliberate post-admission corruption exercises Render's independent
        // fail-closed preflight rather than only Control's input validator.
        const scheduled = &(try rig.control.scheduled.get(block)).block;
        scheduled.commands[1].payload.group_start.start_curve = switch (variant) {
            0 => .equal_power_out,
            1 => @enumFromInt(255),
            else => .equal_power_in,
        };
        if (variant == 2) rig.control.prepared_groups[last.index].prepared.ramp_frames = 0;
        rig.to(at + 1);
        try rig.expectReason(block, .invalid_state, 2);
        for ([_]rt.GroupHandle{ first, last }) |group| {
            try t.expect(rig.renderer.musicGroup(group) == null);
            const slot = &rig.control.prepared_groups[group.index];
            try t.expect(!slot.render_pins_started.load(.acquire));
            try t.expectEqual(@as(u16, 0), slot.render_pin_mask.load(.acquire));
        }
    }
}

test "equal-power Render preflight rejects invalid release before an earlier valid stop mutates" {
    for (0..3) |variant| {
        const rig = try Rig.create();
        defer rig.close() catch unreachable;
        const first = try rig.group(256, true);
        const last = try rig.group(256, true);
        _ = try rig.start(first, last);
        const at = try rig.control.earliestPlanFrame();
        const block = try rig.submit(at, &.{ .{ .group_stop = .{ .group = first, .release_frames = 0 } }, .{ .group_stop = .{ .group = last, .release_frames = 8 } } });
        const scheduled = &(try rig.control.scheduled.get(block)).block;
        scheduled.commands[1].payload.group_stop.release_curve = switch (variant) {
            0 => .equal_power_in,
            1 => @enumFromInt(255),
            else => .equal_power_out,
        };
        if (variant == 2) scheduled.commands[1].payload.group_stop.release_frames = 0;
        rig.to(at + 1);
        try rig.expectReason(block, .invalid_state, 2);
        for ([_]rt.GroupHandle{ first, last }) |group| {
            try t.expectEqual(.playing, rig.renderer.musicGroup(group).?.state);
            try t.expectEqual(@as(u32, 0), rig.renderer.musicGroup(group).?.ramp_remaining);
            try t.expect((try rig.control.musicGroupTerminal(group)) == null);
        }
        try expectPCM(rig, 0.25);
    }
}

test "crossfade emergency pair rejects a nonlinear source or target at both preflights" {
    for (0..2) |curved_index| {
        const rig = try Rig.create();
        defer rig.close() catch unreachable;
        const source = try rig.group(256, true);
        const target = try rig.group(256, true);
        _ = try rig.start(source, target);
        const at = try rig.control.earliestPlanFrame();
        var payloads = stops(source, target);
        payloads[curved_index].group_stop.release_frames = 8;
        payloads[curved_index].group_stop.release_curve = .equal_power_out;
        var commands: [2]rt.ScheduledCommand = undefined;
        try t.expectError(error.InvalidArgument, rig.control.prepareSchedule(at, at + 1, rig.commands(at, &payloads, &commands)));
        payloads[curved_index].group_stop.release_curve = .linear;
        const block = try rig.submit(at, &payloads);
        const scheduled = &(try rig.control.scheduled.get(block)).block;
        scheduled.commands[curved_index].payload.group_stop.release_curve = .equal_power_out;
        rig.to(at + 1);
        try rig.expectReason(block, .invalid_state, 2);
        try t.expectEqual(.playing, rig.renderer.musicGroup(source).?.state);
        try t.expectEqual(.playing, rig.renderer.musicGroup(target).?.state);
        try expectPCM(rig, 0.25);
    }
}

test "scheduled equal-power curves reach Render with original prepared hashes and exact terminal boundary" {
    const rig = try Rig.create();
    defer rig.close() catch unreachable;
    const source = try rig.group(256, true);
    const target = try rig.rampedGroup(256, true, 8);
    const source_hash = rig.control.prepared_groups[source.index].content_hash;
    const target_hash = rig.control.prepared_groups[target.index].content_hash;
    _ = try rig.run(&.{.{ .group_start = .{ .group = source } }});
    const at = try rig.control.earliestPlanFrame();
    const block = try rig.submit(at, &.{
        .{ .group_stop = .{ .group = source, .release_frames = 8, .release_curve = .equal_power_out } },
        .{ .group_start = .{ .group = target, .start_curve = .equal_power_in } },
    });
    rig.to(at);
    var output: [9]f32 = undefined;
    rig.renderer.render(&output, output.len, 1);
    for (output, 0..) |sample, i| {
        const angle = @as(f64, @floatFromInt(i)) * std.math.pi / 16.0;
        const expected: f32 = @floatCast(0.125 * (@cos(angle) + @sin(angle)));
        try t.expectApproxEqAbs(expected, sample, 0.000001);
    }
    try t.expectEqual(at + 8, (try rig.control.musicGroupTerminal(source)).?.boundary_frame);
    try t.expectEqual(.finished, rig.renderer.musicGroup(source).?.state);
    try t.expectEqual(.playing, rig.renderer.musicGroup(target).?.state);
    try t.expectEqualSlices(u8, &source_hash, &rig.control.prepared_groups[source.index].content_hash);
    try t.expectEqualSlices(u8, &target_hash, &rig.control.prepared_groups[target.index].content_hash);
    try rig.expectReason(block, .none, 2);
    try expectPCM(rig, 0.125);
}

test "nonlinear start and release independently mark legacy music recording incomplete" {
    for ([_]bool{ false, true }) |release| {
        const rig = try Rig.create();
        defer rig.close() catch unreachable;
        const group = try rig.rampedGroup(256, true, 8);
        if (release) _ = try rig.run(&.{.{ .group_start = .{ .group = group } }});
        const trace = try a.create(rt.MusicGroupTrace);
        defer a.destroy(trace);
        trace.* = .{};
        rig.renderer.music_trace = trace;
        defer rig.renderer.music_trace = null;
        if (release) {
            _ = try rig.run(&.{.{ .group_stop = .{ .group = group, .release_frames = 8, .release_curve = .equal_power_out } }});
        } else {
            _ = try rig.run(&.{.{ .group_start = .{ .group = group, .start_curve = .equal_power_in } }});
        }
        try t.expect(trace.incomplete.load(.acquire));
    }
}

test "default group start canonical bytes remain exactly legacy" {
    var block = canonicalBlock();
    block.commands[0].payload = .{ .group_start = .{ .group = .{ .index = 9, .generation = 10 } } };
    const words = [_]u64{ 80, 81, 1, 11, 1, 2, 3, 4, 5, 6, 80, 12, 0, 7, 8, 4, 9, 10 };
    var expected: [words.len * 8 + 32]u8 = @splat(0);
    for (words, 0..) |word, i| std.mem.writeInt(u64, expected[i * 8 ..][0..8], word, .little);
    var buffer: [512]u8 = undefined;
    try t.expectEqualSlices(u8, &expected, try rt.encodeScheduledBlock(&block, &buffer));
    block.commands[0].payload.group_start.start_curve = .linear;
    try t.expectEqualSlices(u8, &expected, try rt.encodeScheduledBlock(&block, &buffer));
}

test "curve canonical trailer binds every nonlinear command index and value without changing the legacy prefix" {
    var block = canonicalBlock();
    block.count = 3;
    block.commands[1] = block.commands[0];
    block.commands[1].payload = .{ .group_start = .{ .group = .{ .index = 9, .generation = 10 } } };
    block.commands[2] = block.commands[0];
    var legacy_buffer: [1024]u8 = undefined;
    const legacy = try rt.encodeScheduledBlock(&block, &legacy_buffer);
    const legacy_hash = digest(legacy);
    block.commands[0].payload.group_stop.release_curve = .equal_power_out;
    block.commands[1].payload.group_start.start_curve = .equal_power_in;
    block.commands[2].payload.group_stop.release_curve = .equal_power_out;
    var buffer: [1024]u8 = undefined;
    const bytes = try rt.encodeScheduledBlock(&block, &buffer);
    try t.expectEqualSlices(u8, legacy, bytes[0..legacy.len]);
    const trailer = bytes[legacy.len..];
    const tag = "GROUP-GAIN-CURVES-V1";
    try t.expectEqual(tag.len + 8 + 3 * 16, trailer.len);
    try t.expectEqualSlices(u8, tag, trailer[0..tag.len]);
    const words = [_]u64{ 3, 0, 2, 1, 1, 2, 2 };
    for (words, 0..) |word, i| try t.expectEqual(word, std.mem.readInt(u64, trailer[tag.len + i * 8 ..][0..8], .little));
    const curved_hash = digest(bytes);
    try t.expect(!std.mem.eql(u8, &legacy_hash, &curved_hash));
    block.commands[1].payload.group_start.start_curve = @enumFromInt(255);
    try t.expect(!std.mem.eql(u8, &curved_hash, &digest(try rt.encodeScheduledBlock(&block, &buffer))));
    block.commands[1].payload.group_start.start_curve = .equal_power_in;
    block.commands[0].payload.group_stop.release_curve = .linear;
    const left_hash = digest(try rt.encodeScheduledBlock(&block, &buffer));
    block.commands[0].payload.group_stop.release_curve = .equal_power_out;
    block.commands[2].payload.group_stop.release_curve = .linear;
    try t.expect(!std.mem.eql(u8, &left_hash, &digest(try rt.encodeScheduledBlock(&block, &buffer))));
}

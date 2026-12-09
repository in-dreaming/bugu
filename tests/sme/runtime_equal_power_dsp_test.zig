//! Exercise actual production group DSP through the public runtime module.
const std = @import("std");
const rt = @import("bugu_audio").runtime;

test "equal-power group DSP module and fixed storage are reachable" {
    std.testing.refAllDecls(rt.music_group);
    try std.testing.expect(@sizeOf(rt.music_group.MusicVoiceGroup) > 0);
    std.debug.print("equal-power layout group={d} prepared={d} start_command={d} stop_command={d}\n", .{
        @sizeOf(rt.music_group.MusicVoiceGroup),
        @sizeOf(rt.music_group.Prepared),
        @sizeOf(rt.GroupStartCommand),
        @sizeOf(rt.GroupStopCommand),
    });
}

const mg = rt.music_group;
const max_layers = mg.max_layers;
const Layer = mg.Layer;
const Prepared = mg.Prepared;
const MusicVoiceGroup = mg.MusicVoiceGroup;
const TerminalCell = mg.TerminalCell;
const TerminalReason = mg.TerminalReason;
const State = mg.State;
const GainCurve = mg.GainCurve;
const CapturedGroupFrame = mg.CapturedGroupFrame;
const channels = rt.channel_layout;

fn testRampPrepared(frames: u32, amplitude: f32, count: usize) !Prepared {
    var layers: [max_layers]Layer = undefined;
    for (layers[0..count]) |*layer| layer.* = .{ .samples = &.{0.25}, .layout = channels.mono, .generation = 1 };
    return Prepared.prepare(.{ .segment = 1, .generation = 1, .layout = channels.mono, .layers = layers[0..count], .loop = .{ .start = 0, .end = 1 }, .gain = amplitude, .ramp_frames = frames }, channels.mono, 48_000);
}

test "equal power group envelopes capture before advance and end exactly once" {
    const t = std.testing;
    for ([_]u32{ 1, 2, 3, 7, 640, 960, 6144 }) |duration| {
        for ([_]usize{ 1, 4, 16 }) |count| {
            for ([_]f32{ 0.125, 1, 4 }) |amplitude| {
                const outgoing = try testRampPrepared(0, amplitude, count);
                const incoming = try testRampPrepared(duration, amplitude, count);
                var source = MusicVoiceGroup.start(.{ .index = 0, .generation = 1 }, &outgoing, 100);
                var target = MusicVoiceGroup.start(.{ .index = 1, .generation = 2 }, &incoming, 100);
                var terminal: TerminalCell = .{ .group = source.handle };
                source.terminal.cell = &terminal;
                source.stopAtCurve(.stopped, duration, 100, .equal_power_out);
                target.setStartCurve(.equal_power_in);
                var j: u32 = 0;
                while (j < duration) : (j += 1) {
                    var old: CapturedGroupFrame = .{};
                    var fresh: CapturedGroupFrame = .{};
                    source.captureFrame(&old);
                    target.captureFrame(&fresh);
                    const angle = (std.math.pi / 2.0) * @as(f64, @floatFromInt(j)) / @as(f64, @floatFromInt(duration));
                    try t.expectApproxEqAbs(@as(f64, amplitude) * @cos(angle), @as(f64, old.group_gain), @as(f64, 1.8e-6));
                    try t.expectApproxEqAbs(@as(f64, amplitude) * @sin(angle), @as(f64, fresh.group_gain), @as(f64, 1.8e-6));
                    try t.expectEqual(@as(u16, @intCast(count)), old.layer_count);
                    try t.expectEqual(@as(u16, @intCast(count)), fresh.layer_count);
                    try t.expectEqual(duration - j - 1, source.ramp_remaining);
                    try t.expectEqual(duration - j - 1, target.ramp_remaining);
                    try t.expectEqual(@as(u64, j) + 1, source.rendered_frames);
                    if (j == 0) {
                        try t.expectEqual(amplitude, old.group_gain);
                        try t.expectEqual(@as(f32, 0), fresh.group_gain);
                    }
                    // Re-routing this one captured frame cannot advance either
                    // the shared envelope or its cursor for additional layers.
                    const next_gain = target.gain_current;
                    var output: [1]f32 = .{0};
                    fresh.addLegacy(&incoming.matrix, &output, 1);
                    fresh.addLegacy(&incoming.matrix, &output, 1);
                    try t.expectEqual(next_gain, target.gain_current);
                    if (j + 1 < duration) try t.expect(terminal.read() == null);
                }
                const fact = terminal.read().?;
                try t.expectEqual(@as(u64, 100) + duration, fact.boundary_frame);
                try t.expectEqual(@as(?u64, 99 + @as(u64, duration)), fact.last_sample_frame);
                try t.expectEqual(TerminalReason.stopped, fact.reason);
                try t.expectEqual(State.finished, source.state);
                try t.expectEqual(amplitude, target.gain_current);
                var final_source: CapturedGroupFrame = .{};
                var full_target: CapturedGroupFrame = .{};
                source.captureFrame(&final_source);
                target.captureFrame(&full_target);
                try t.expectEqual(@as(u16, 0), final_source.layer_count);
                try t.expectEqual(amplitude, full_target.group_gain);
                try t.expectEqualDeep(fact, terminal.read().?);
            }
        }
    }
}

test "equal power interruption releases linearly from actual amplitude within original tail" {
    const t = std.testing;
    const duration: u32 = 96;
    for ([_]u32{ 0, 1, 5, 31, 64, 95 }) |elapsed| {
        for ([_]u32{ 1, 3, 31, 128 }) |requested| {
            const outgoing = try testRampPrepared(0, 1, 4);
            const incoming = try testRampPrepared(duration, 1, 4);
            var source = MusicVoiceGroup.start(.{ .index = 0, .generation = 1 }, &outgoing, 100);
            var target = MusicVoiceGroup.start(.{ .index = 1, .generation = 2 }, &incoming, 100);
            var source_terminal: TerminalCell = .{ .group = source.handle };
            var target_terminal: TerminalCell = .{ .group = target.handle };
            source.terminal.cell = &source_terminal;
            target.terminal.cell = &target_terminal;
            source.stopAtCurve(.stopped, duration, 100, .equal_power_out);
            target.setStartCurve(.equal_power_in);
            var scratch: CapturedGroupFrame = .{};
            for (0..elapsed) |_| {
                source.captureFrame(&scratch);
                target.captureFrame(&scratch);
            }
            const old_amplitude = source.gain_current;
            const new_amplitude = target.gain_current;
            // Runtime owns this cap; test that replacing the curved DSP lane
            // with its effective linear release preserves that chosen bound.
            const capped = @min(requested, source.ramp_remaining);
            source.stopAt(capped, 100 + @as(u64, elapsed), .stopped);
            target.stopAt(requested, 100 + @as(u64, elapsed), .stopped);
            try t.expectEqual(GainCurve.linear, source.gain_curve);
            try t.expectEqual(GainCurve.linear, target.gain_curve);
            try t.expectEqual(@as(u32, 0), source.ramp_total);
            try t.expectEqual(@as(f32, 0), source.ramp_amplitude);
            const old_step = -old_amplitude / @as(f32, @floatFromInt(capped));
            const new_step = -new_amplitude / @as(f32, @floatFromInt(requested));
            var old_expected = old_amplitude;
            var new_expected = new_amplitude;
            var j: u32 = 0;
            while (j <= requested) : (j += 1) {
                var old: CapturedGroupFrame = .{};
                var fresh: CapturedGroupFrame = .{};
                source.captureFrame(&old);
                target.captureFrame(&fresh);
                if (j < capped) {
                    try t.expectEqual(old_expected, old.group_gain);
                    if (j == 0) try t.expectEqual(old_amplitude, old.group_gain);
                } else try t.expectEqual(@as(u16, 0), old.layer_count);
                if (j < requested and new_amplitude != 0) {
                    try t.expectEqual(new_expected, fresh.group_gain);
                    if (j == 0) try t.expectEqual(new_amplitude, fresh.group_gain);
                } else try t.expectEqual(@as(u16, 0), fresh.layer_count);
                if (j + 1 < capped) old_expected += old_step;
                if (j + 1 < requested) new_expected += new_step;
            }
            try t.expectEqual(100 + @as(u64, elapsed) + capped, source_terminal.read().?.boundary_frame);
            try t.expect(source_terminal.read().?.boundary_frame <= 100 + duration);
            const target_duration: u32 = if (new_amplitude == 0) 0 else requested;
            try t.expectEqual(100 + @as(u64, elapsed) + target_duration, target_terminal.read().?.boundary_frame);
        }
    }
}

test "equal power ordinary gain override clears phase and retains current first sample" {
    const t = std.testing;
    const prepared = try testRampPrepared(31, 1, 1);
    var group = MusicVoiceGroup.start(.{ .index = 0, .generation = 1 }, &prepared, 100);
    group.setStartCurve(.equal_power_in);
    var captured: CapturedGroupFrame = .{};
    for (0..5) |_| group.captureFrame(&captured);
    const amplitude = group.gain_current;
    group.ramp(0.25, 3);
    try t.expectEqual(GainCurve.linear, group.gain_curve);
    try t.expectEqual(@as(u32, 0), group.ramp_total);
    try t.expectEqual(@as(f32, 0), group.ramp_amplitude);
    group.captureFrame(&captured);
    try t.expectEqual(amplitude, captured.group_gain);
    group.ramp(0.75, 0);
    try t.expectEqual(@as(f32, 0.75), group.gain_current);
    try t.expectEqual(@as(u32, 0), group.ramp_remaining);
}

test "equal power effective zero release preserves immediate paused and silent stop" {
    const t = std.testing;
    const prepared = try testRampPrepared(0, 1, 1);
    var group = MusicVoiceGroup.start(.{ .index = 0, .generation = 1 }, &prepared, 100);
    var terminal: TerminalCell = .{ .group = group.handle };
    group.terminal.cell = &terminal;
    try group.pause(true);
    group.stopAtCurve(.stopped, 0, 100, .equal_power_out);
    try t.expectEqual(State.finished, group.state);
    try t.expect(!group.paused);
    try t.expectEqual(@as(u64, 100), terminal.read().?.boundary_frame);
    try t.expectEqual(@as(?u64, null), terminal.read().?.last_sample_frame);
    try t.expectEqual(GainCurve.linear, group.gain_curve);
    const silent = try testRampPrepared(0, 0, 1);
    var zero = MusicVoiceGroup.start(.{ .index = 1, .generation = 2 }, &silent, 200);
    zero.stopAtCurve(.stopped, 31, 200, .equal_power_out);
    try t.expectEqual(State.finished, zero.state);
    try t.expect(zero.terminal.published);
}

test "equal power defaults preserve exact legacy linear captures" {
    const t = std.testing;
    const prepared = try testRampPrepared(4, 1, 1);
    var group = MusicVoiceGroup.start(.{ .index = 0, .generation = 1 }, &prepared, 100);
    group.setStartCurve(.linear);
    var captured: CapturedGroupFrame = .{};
    for ([_]f32{ 0, 0.25, 0.5, 0.75, 1 }) |expected| {
        group.captureFrame(&captured);
        try t.expectEqual(expected, captured.group_gain);
    }
    group.stopAt(4, 105, .stopped);
    for ([_]f32{ 1, 0.75, 0.5, 0.25 }) |expected| {
        group.captureFrame(&captured);
        try t.expectEqual(expected, captured.group_gain);
    }
    try t.expectEqual(State.finished, group.state);
    group.captureFrame(&captured);
    try t.expectEqual(@as(u16, 0), captured.layer_count);
}

test "equal power gain is independent of capture partition boundaries" {
    const t = std.testing;
    const prepared = try testRampPrepared(31, 1, 1);
    var whole = MusicVoiceGroup.start(.{ .index = 0, .generation = 1 }, &prepared, 100);
    var partitioned = MusicVoiceGroup.start(.{ .index = 1, .generation = 2 }, &prepared, 100);
    whole.setStartCurve(.equal_power_in);
    partitioned.setStartCurve(.equal_power_in);
    var expected: [40]f32 = undefined;
    for (&expected) |*value| {
        var captured: CapturedGroupFrame = .{};
        whole.captureFrame(&captured);
        value.* = captured.group_gain;
    }
    var offset: usize = 0;
    for ([_]usize{ 1, 2, 7, 3, 19, 8 }) |block| {
        for (0..block) |_| {
            var captured: CapturedGroupFrame = .{};
            partitioned.captureFrame(&captured);
            try t.expectEqual(expected[offset], captured.group_gain);
            offset += 1;
        }
    }
    try t.expectEqual(expected.len, offset);
    try t.expectEqual(whole.ramp_remaining, partitioned.ramp_remaining);
    try t.expectEqual(whole.gain_current, partitioned.gain_current);
}

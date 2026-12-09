const std = @import("std");
const channels = @import("sme-channels");
const fixture = @import("sme-channel-fixture");

// Independent numeric oracle authored from the approved routing specification.
// It deliberately does not call Matrix.compile or derive expected bits from it.
fn oracle(input: channels.ChannelLayout, output: channels.ChannelLayout, source: channels.Speaker, destination: channels.Speaker) f32 {
    const q: f32 = @bitCast(@as(u32, 0x3f3504f3));
    if (input.mask == output.mask) return if (source == destination) 1 else 0;
    if (output.kind == .stereo) return switch (source) {
        .fl => if (destination == .fl) 1 else 0,
        .fr => if (destination == .fr) 1 else 0,
        .fc => q,
        .bl, .sl => if (destination == .fl) q else 0,
        .br, .sr => if (destination == .fr) q else 0,
        else => 0,
    };
    if (output.kind == .mono) {
        if (input.kind == .stereo) return q;
        return switch (source) {
            .fl, .fr => q,
            .fc => @bitCast(@as(u32, 0x3f7fffff)),
            .bl, .br, .sl, .sr => @bitCast(@as(u32, 0x3effffff)),
            else => 0,
        };
    }
    if (source == destination) return 1;
    if (output.kind == .surround_5_1 and ((source == .sl and destination == .bl) or (source == .sr and destination == .br))) return q;
    return 0;
}

test "TASK005 every canonical conversion has independent per-speaker float32 impulse oracle" {
    for (channels.canonical_layouts) |input| for (channels.canonical_layouts) |output| {
        const matrix = try channels.Matrix.compile(input, output);
        for (input.order[0..input.count], 0..) |source, i| {
            var impulse: [8]f32 = @splat(0);
            impulse[i] = 1;
            var result: [8]f32 = @splat(0);
            matrix.addFrame(impulse[0..input.count], result[0..output.count], 1);
            for (output.order[0..output.count], 0..) |destination, o| try std.testing.expectEqual(@as(u32, @bitCast(oracle(input, output, source, destination))), @as(u32, @bitCast(result[o])));
        }
    };
}

test "TASK005 routing fixture freezes canonical tags masks order coefficients and matrix identity" {
    try fixture.verify(std.testing.allocator);
    const masks = [_]u32{ 4, 3, 0x3f, 0x63f };
    const counts = [_]u16{ 1, 2, 6, 8 };
    const speakers = [_]channels.Speaker{ .fl, .fr, .fc, .lfe, .bl, .br, .sl, .sr };
    for (channels.canonical_layouts, 0..) |layout, i| {
        try std.testing.expectEqual(@as(u8, @intCast(i)), @intFromEnum(layout.kind));
        try std.testing.expectEqual(counts[i], layout.count);
        try std.testing.expectEqual(masks[i], layout.mask);
    }
    try std.testing.expectEqualSlices(channels.Speaker, &speakers, channels.surround_7_1.order[0..8]);
}

test "TASK005 linear matrix preserves summed headroom before mixer limiting" {
    const matrix = try channels.Matrix.compile(channels.surround_7_1, channels.stereo);
    var output: [2]f32 = @splat(0);
    matrix.addFrame(&.{ 1, 1, 1, 1, 1, 1, 1, 1 }, &output, 1);
    try std.testing.expectApproxEqAbs(@as(f32, 3.1213202), output[0], 0.000001);
    try std.testing.expectEqual(output[0], output[1]);
    var lfe_only: [2]f32 = @splat(0);
    matrix.addFrame(&.{ 0, 0, 0, 100, 0, 0, 0, 0 }, &lfe_only, 1);
    try std.testing.expectEqualSlices(f32, &.{ 0, 0 }, &lfe_only);
}

test "TASK005 every legal explicit mask up to eight WAVE speakers has matching identity" {
    // All262143nonempty masks are checked at Control/test time, never callback.
    var mask: u32 = 1;
    while (mask <= channels.known_mask) : (mask += 1) {
        const count = @popCount(mask);
        if (count > 8) continue;
        const explicit = try channels.ChannelLayout.init(.explicit_mask, count, mask);
        const matrix = try channels.Matrix.compile(explicit, explicit);
        var accumulated: u32 = 0;
        for (explicit.order[0..count], 0..) |speaker, i| {
            const bit = @intFromEnum(speaker);
            try std.testing.expect(accumulated < bit);
            accumulated |= bit;
            for (0..count) |j| try std.testing.expectEqual(if (i == j) @as(f32, 1) else 0, matrix.coefficients[i][j]);
        }
        try std.testing.expectEqual(mask, accumulated);
    }
    const explicit = try channels.ChannelLayout.init(.explicit_mask, 3, 0x10005);
    try std.testing.expectError(error.UnsupportedChannelLayout, channels.Matrix.compile(explicit, channels.stereo));
    try std.testing.expectError(error.UnsupportedChannelLayout, channels.ChannelLayout.init(.explicit_mask, 2, 0x1000001));
    try std.testing.expectError(error.UnsupportedChannelLayout, channels.ChannelLayout.init(.explicit_mask, 0, 0));
    try std.testing.expectError(error.UnsupportedChannelLayout, channels.ChannelLayout.init(.surround_7_1, 8, 0xff));
    try std.testing.expectError(error.UnsupportedChannelLayout, channels.ChannelLayout.init(.explicit_mask, 1, 3));
}

test "TASK005 malformed order duplicate speaker partial frames and overflow fail explicitly" {
    var wrong = channels.surround_5_1;
    std.mem.swap(channels.Speaker, &wrong.order[0], &wrong.order[1]);
    try std.testing.expectError(error.UnsupportedChannelLayout, wrong.validate());
    try std.testing.expectError(error.UnsupportedChannelLayout, channels.Permutation.compile(channels.stereo, &.{ .fl, .fl }));
    try std.testing.expectError(error.UnsupportedChannelLayout, channels.Permutation.compile(channels.stereo, &.{ .fl, .fc }));
    try std.testing.expectError(error.InvalidArgument, channels.InterleavedView.init(&.{1}, channels.stereo));
    try std.testing.expectError(error.ArithmeticOverflow, channels.sampleCount(std.math.maxInt(usize), 8));
    var request: channels.OutputLayoutRequest = .{ .layout = channels.surround_7_1 };
    try std.testing.expect(channels.ChannelLayout.eql(channels.surround_7_1, try request.target()));
    request.conversion_target = channels.stereo;
    try std.testing.expectError(error.InvalidArgument, request.target());
    request.policy = .explicit_conversion;
    try std.testing.expect(channels.ChannelLayout.eql(channels.stereo, try request.target()));
}

test "TASK005 every canonical stem conversion reaches real production PCM without hidden stereo fallback" {
    const audio = @import("bugu_audio");
    const runtime = audio.runtime;
    for (channels.canonical_layouts) |input| for (channels.canonical_layouts) |output_layout| {
        const control = try runtime.ControlRuntime.create(std.testing.allocator);
        defer std.testing.allocator.destroy(control);
        var samples: [8 * 8]f32 = @splat(0);
        for (0..input.count) |i| samples[i * input.count + i] = 0.125;
        var owner = try runtime.SampleOwner.init(samples[0 .. input.count * input.count]);
        const group = try control.prepareMusicGroup(.{ .segment = 1, .generation = 1, .layout = input, .layers = &.{.{ .owner = &owner, .layout = input, .generation = 1 }} }, output_layout, 48_000);
        const command: runtime.ScheduledCommand = .{ .identity = .{ .command_id = 1, .token = .{ .context = @enumFromInt(1), .transport_epoch = @enumFromInt(1), .plan_id = @enumFromInt(1), .plan_epoch = @enumFromInt(1), .phase_id = @enumFromInt(1), .asset_generation = @enumFromInt(1) }, .phase_order = 0, .execute_frame = 0, .group_id = 1 }, .payload = .{ .group_start = .{ .group = group } } };
        const block = try control.prepareSchedule(0, 16, &.{command});
        try control.submitSchedule(block);
        _ = try control.controlTick(runtime.max_control_drain);
        var renderer = try runtime.RuntimeRenderer.initWithLayout(control, 48_000, output_layout);
        var pcm: [8 * 8]f32 = undefined;
        renderer.render(pcm[0 .. input.count * output_layout.count], input.count, output_layout.count);
        for (input.order[0..input.count], 0..) |speaker, frame| for (output_layout.order[0..output_layout.count], 0..) |destination, c| try std.testing.expectEqual(oracle(input, output_layout, speaker, destination) * 0.125, pcm[frame * output_layout.count + c]);
        _ = (try control.scheduleResult(block)).?;
        try control.releaseSchedule(block);
        _ = try control.controlTick(runtime.max_control_drain);
        try control.releaseMusicGroup(group);
        try control.destroy();
        owner.retire();
        try std.testing.expect(owner.canDestroy());
    };
}

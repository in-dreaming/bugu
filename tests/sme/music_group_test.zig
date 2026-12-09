const std = @import("std");
const audio = @import("bugu_audio");
const channels = @import("sme-channels");
const runtime = audio.runtime;
const groups = audio.mixer.music_group;
const scheduler = @import("sme-scheduler");
fn marker(frame: usize, channel: usize, layer: usize, layer_count: usize) f32 {
    return @as(f32, @floatFromInt(((frame + 1) * 17 + layer * 23 + frame * layer * 3 + channel * 13) % 97 + 1)) / @as(f32, @floatFromInt(4096 * layer_count));
}
fn identity(phase: u32, id: u64, frame: u64) scheduler.CommandIdentity {
    return .{ .command_id = id, .token = .{ .context = @enumFromInt(1), .transport_epoch = @enumFromInt(1), .plan_id = @enumFromInt(1), .plan_epoch = @enumFromInt(1), .phase_id = @enumFromInt(@as(u64, phase) + 1), .asset_generation = @enumFromInt(1) }, .phase_order = phase, .execute_frame = frame, .group_id = @as(u64, phase) + 1 };
}
fn tick(control: *runtime.ControlRuntime) !void {
    _ = try control.controlTick(runtime.max_control_drain);
}
fn startCommand(group: runtime.GroupHandle, frame: u64) runtime.ScheduledCommand {
    return .{ .identity = identity(0, 1, frame), .payload = .{ .group_start = .{ .group = group } } };
}
fn finish(control: *runtime.ControlRuntime, block: scheduler.Handle, group: runtime.GroupHandle) !void {
    _ = (try control.scheduleResult(block)).?;
    try control.releaseSchedule(block);
    try tick(control);
    try control.releaseMusicGroup(group);
    try control.destroy();
}
test "TASK005 canonical layout enum retains shared runtime and mixer identity" {
    try std.testing.expectEqual(@as(u8, 4), @intFromEnum(channels.Layout.explicit_mask));
    try std.testing.expect(channels.Layout == runtime.channel_layout.Layout);
    try std.testing.expect(channels.Layout == audio.mixer.channel_layout.Layout);
}

test "TASK005 production 2 4 16 layers start seek loop gain stop atomically at exact frames" {
    for ([_]usize{ 2, 4, 16 }) |layer_count| for (channels.canonical_layouts) |layout| {
        const control = try runtime.ControlRuntime.create(std.testing.allocator);
        defer std.testing.allocator.destroy(control);
        var samples: [16][16 * 8]f32 = undefined;
        var owners: [16]runtime.SampleOwner = undefined;
        var layers: [16]runtime.MusicGroupLayer = undefined;
        for (0..layer_count) |layer| {
            for (0..16) |frame| {
                for (0..layout.count) |channel| samples[layer][frame * layout.count + channel] = marker(frame, channel, layer, layer_count);
            }
            owners[layer] = try runtime.SampleOwner.init(samples[layer][0 .. 16 * layout.count]);
            layers[layer] = .{ .owner = &owners[layer], .layout = layout, .generation = 1 };
        }
        const group = try control.prepareMusicGroup(.{ .segment = 1, .generation = 1, .layout = layout, .layers = layers[0..layer_count], .loop = .{ .start = 2, .end = 10 } }, layout, 48_000);
        const commands = [_]runtime.ScheduledCommand{
            startCommand(group, 1),
            .{ .identity = identity(1, 2, 5), .payload = .{ .group_seek = .{ .group = group, .cursor = 7 } } },
            .{ .identity = identity(2, 3, 9), .payload = .{ .group_loop = .{ .group = group, .loop = .{ .start = 2, .end = 6 } } } },
            .{ .identity = identity(3, 4, 13), .payload = .{ .group_gain = .{ .group = group, .gain = 0.5, .ramp_frames = 0 } } },
            .{ .identity = identity(4, 5, 17), .payload = .{ .group_stop = .{ .group = group, .release_frames = 0 } } },
        };
        const block = try control.prepareSchedule(0, 32, &commands);
        try control.submitSchedule(block);
        try tick(control);
        for (owners[0..layer_count]) |*owner| owner.retire(); // Bank owner may retire; prepared/active leases keep PCM alive.
        var renderer = try runtime.RuntimeRenderer.initWithLayout(control, 48_000, layout);
        var output: [32 * 8]f32 = undefined;
        renderer.render(output[0 .. 32 * layout.count], 32, layout.count);
        var cursor: usize = 0;
        var loop_end: usize = 10;
        var epoch: u64 = 0;
        for (0..32) |frame| {
            if (frame == 5) cursor = 7;
            if (frame == 9) loop_end = 6;
            for (0..layout.count) |channel| {
                var expected: f32 = 0;
                if (frame != 0 and frame < 17) for (0..layer_count) |layer| {
                    expected += marker(cursor, channel, layer, layer_count) * (if (frame >= 13) @as(f32, 0.5) else 1);
                };
                try std.testing.expectApproxEqAbs(expected, output[frame * layout.count + channel], 0.000001);
            }
            if (frame >= 1 and frame < 17) {
                cursor += 1;
                if (cursor == loop_end) {
                    cursor = 2;
                    epoch += 1;
                }
            }
        }
        const snapshot = renderer.musicGroup(group).?.snapshot();
        try std.testing.expectEqual(@as(u64, 1), snapshot.start_render_frame);
        try std.testing.expectEqual(epoch, snapshot.loop_epoch);
        try std.testing.expectEqual(cursor, snapshot.cursor);
        try std.testing.expectEqual(@as(u16, @intCast(layer_count)), snapshot.layer_count);
        try std.testing.expectEqual(groups.State.finished, snapshot.state);
        try std.testing.expectEqual(@as(usize, 0), renderer.activeVoiceCount());
        const result = (try control.scheduleResult(block)).?;
        for (result.receipts[0..result.count], commands) |receipt, command| {
            try std.testing.expectEqual(scheduler.trace.Reason.none, receipt.reason);
            try std.testing.expectEqual(command.identity.execute_frame, receipt.executed_frame);
        }
        try finish(control, block, group);
        for (owners[0..layer_count]) |*owner| try std.testing.expect(owner.canDestroy());
    };
}

test "TASK005 all required reservation failures roll back owners and instances" {
    const control = try runtime.ControlRuntime.create(std.testing.allocator);
    defer std.testing.allocator.destroy(control);
    var first = try runtime.SampleOwner.init(&.{0.1});
    var last = try runtime.SampleOwner.init(&.{0.2});
    last.retire();
    const layers = [_]runtime.MusicGroupLayer{ .{ .owner = &first, .layout = channels.mono, .generation = 1 }, .{ .owner = &last, .layout = channels.mono, .generation = 1 } };
    try std.testing.expectError(error.InvalidState, control.prepareMusicGroup(.{ .segment = 1, .generation = 1, .layout = channels.mono, .layers = &layers }, channels.mono, 48_000));
    try std.testing.expectEqual(@as(usize, 0), control.active_count);
    try std.testing.expectEqual(@as(u32, 0), control.telemetry().live_instances);
    try std.testing.expectEqual(@as(u32, 1), first.referenceCount());
    try control.destroy();
    first.retire();
    try std.testing.expect(first.canDestroy());
}

test "TASK005 16 layers consume sixteen reservations although one scheduler payload" {
    const control = try runtime.ControlRuntime.create(std.testing.allocator);
    defer std.testing.allocator.destroy(control);
    var owner = try runtime.SampleOwner.init(&.{0.1});
    var layers: [16]runtime.MusicGroupLayer = @splat(.{ .owner = &owner, .layout = channels.mono, .generation = 1 });
    var handles: [4]runtime.GroupHandle = undefined;
    for (&handles) |*handle| handle.* = try control.prepareMusicGroup(.{ .segment = 1, .generation = 1, .layout = channels.mono, .layers = &layers }, channels.mono, 48_000);
    try std.testing.expectEqual(@as(usize, 64), control.active_count);
    try std.testing.expectError(error.VoiceBudgetExceeded, control.prepareMusicGroup(.{ .segment = 1, .generation = 1, .layout = channels.mono, .layers = layers[0..2] }, channels.mono, 48_000));
    for (handles) |handle| try control.releaseMusicGroup(handle);
    try std.testing.expectEqual(@as(u32, 1), owner.referenceCount());
    try control.destroy();
    owner.retire();
    try std.testing.expect(owner.canDestroy());
}

test "TASK005 group preparation rejects mismatched lengths layout rate generation and loops" {
    var a = try runtime.SampleOwner.init(&.{ 0.1, 0.2, 0.3, 0.4 });
    var b = try runtime.SampleOwner.init(&.{0.2});
    const control = try runtime.ControlRuntime.create(std.testing.allocator);
    defer std.testing.allocator.destroy(control);
    var layers = [_]runtime.MusicGroupLayer{ .{ .owner = &a, .layout = channels.mono, .generation = 1 }, .{ .owner = &b, .layout = channels.mono, .generation = 1 } };
    var desc: runtime.MusicGroupDesc = .{ .segment = 1, .generation = 1, .layout = channels.mono, .layers = &layers };
    try std.testing.expectError(error.MisalignedStems, control.prepareMusicGroup(desc, channels.mono, 48_000));
    layers[1].owner = &a;
    layers[1].generation = 2;
    try std.testing.expectError(error.StaleAssetGeneration, control.prepareMusicGroup(desc, channels.mono, 48_000));
    layers[1].generation = 1;
    layers[1].layout = channels.stereo;
    try std.testing.expectError(error.MisalignedStems, control.prepareMusicGroup(desc, channels.mono, 48_000));
    layers[1].layout = channels.mono;
    layers[1].sample_rate = 44_100;
    try std.testing.expectError(error.MisalignedStems, control.prepareMusicGroup(desc, channels.mono, 48_000));
    layers[1].sample_rate = 48_000;
    desc.loop = .{ .start = 1, .end = 5 };
    try std.testing.expectError(error.InvalidArgument, control.prepareMusicGroup(desc, channels.mono, 48_000));
    try std.testing.expectEqual(@as(u32, 0), control.telemetry().live_instances);
    try control.destroy();
    a.retire();
    b.retire();
}

test "TASK005 last operation preflight failure cannot leave an orphan group or bus mutation" {
    const control = try runtime.ControlRuntime.create(std.testing.allocator);
    defer std.testing.allocator.destroy(control);
    var owner = try runtime.SampleOwner.init(&([_]f32{0.1} ** 16));
    const layers = [_]runtime.MusicGroupLayer{ .{ .owner = &owner, .layout = channels.mono, .generation = 1 }, .{ .owner = &owner, .layout = channels.mono, .generation = 1 } };
    const group = try control.prepareMusicGroup(.{ .segment = 1, .generation = 1, .layout = channels.mono, .layers = &layers, .loop = .{ .start = 0, .end = 4 } }, channels.mono, 48_000);
    const commands = [_]runtime.ScheduledCommand{
        .{ .identity = identity(0, 1, 0), .payload = .{ .bus = .{ .bus = .music, .gain = 0.2, .ramp_frames = 1 } } },
        .{ .identity = identity(0, 2, 0), .payload = .{ .group_start = .{ .group = group } } },
        .{ .identity = identity(0, 3, 0), .payload = .{ .group_seek = .{ .group = group, .cursor = 7 } } },
    };
    const block = try control.prepareSchedule(0, 16, &commands);
    try control.submitSchedule(block);
    try tick(control);
    var renderer = try runtime.RuntimeRenderer.initWithLayout(control, 48_000, channels.mono);
    var output: [16]f32 = undefined;
    renderer.render(&output, 16, 1);
    try std.testing.expectEqual(@as(f32, 1), renderer.mixer.music_gain);
    try std.testing.expectEqual(@as(usize, 0), renderer.activeVoiceCount());
    for (output) |sample| try std.testing.expectEqual(@as(f32, 0), sample);
    const result = (try control.scheduleResult(block)).?;
    for (result.receipts[0..result.count]) |receipt| try std.testing.expectEqual(scheduler.trace.Reason.invalid_state, receipt.reason);
    try finish(control, block, group);
    owner.retire();
    try std.testing.expect(owner.canDestroy());
}

test "TASK005 ten thousand actual production loops retain zero layer skew" {
    const control = try runtime.ControlRuntime.create(std.testing.allocator);
    defer std.testing.allocator.destroy(control);
    var a = try runtime.SampleOwner.init(&.{0.1});
    var b = try runtime.SampleOwner.init(&.{0.2});
    const layers = [_]runtime.MusicGroupLayer{ .{ .owner = &a, .layout = channels.mono, .generation = 1 }, .{ .owner = &b, .layout = channels.mono, .generation = 1 } };
    const group = try control.prepareMusicGroup(.{ .segment = 1, .generation = 1, .layout = channels.mono, .layers = &layers, .loop = .{ .start = 0, .end = 1 } }, channels.mono, 48_000);
    const commands = [_]runtime.ScheduledCommand{ startCommand(group, 0), .{ .identity = identity(1, 2, 10_000), .payload = .{ .group_stop = .{ .group = group, .release_frames = 0 } } } };
    const block = try control.prepareSchedule(0, 10_001, &commands);
    try control.submitSchedule(block);
    try tick(control);
    var renderer = try runtime.RuntimeRenderer.initWithLayout(control, 48_000, channels.mono);
    var backend = try audio.device.RuntimeOfflineBackend.init(&renderer, 256, 1);
    const output = try backend.renderFrames(std.testing.allocator, 10_001);
    defer std.testing.allocator.free(output);
    for (output[0..10_000]) |sample| try std.testing.expectApproxEqAbs(@as(f32, 0.3), sample, 0.000001);
    try std.testing.expectEqual(@as(f32, 0), output[10_000]);
    const snapshot = renderer.musicGroup(group).?.snapshot();
    try std.testing.expectEqual(@as(u64, 10_000), snapshot.loop_epoch);
    try std.testing.expectEqual(@as(u64, 0), snapshot.cursor);
    try finish(control, block, group);
    a.retire();
    b.retire();
    try std.testing.expect(a.canDestroy() and b.canDestroy());
}

test "TASK005 group fade ramps apply once per shared frame and release every layer" {
    const control = try runtime.ControlRuntime.create(std.testing.allocator);
    defer std.testing.allocator.destroy(control);
    var owner = try runtime.SampleOwner.init(&.{0.25});
    const layers = [_]runtime.MusicGroupLayer{ .{ .owner = &owner, .layout = channels.mono, .generation = 1 }, .{ .owner = &owner, .layout = channels.mono, .generation = 1 } };
    const group = try control.prepareMusicGroup(.{ .segment = 1, .generation = 1, .layout = channels.mono, .layers = &layers, .loop = .{ .start = 0, .end = 1 }, .ramp_frames = 4 }, channels.mono, 48_000);
    const commands = [_]runtime.ScheduledCommand{ startCommand(group, 0), .{ .identity = identity(1, 2, 5), .payload = .{ .group_stop = .{ .group = group, .release_frames = 4 } } } };
    const block = try control.prepareSchedule(0, 12, &commands);
    try control.submitSchedule(block);
    try tick(control);
    var renderer = try runtime.RuntimeRenderer.initWithLayout(control, 48_000, channels.mono);
    var output: [12]f32 = undefined;
    renderer.render(&output, 12, 1);
    try std.testing.expectEqualSlices(f32, &.{ 0, 0.125, 0.25, 0.375, 0.5, 0.5, 0.375, 0.25, 0.125, 0, 0, 0 }, &output);
    try std.testing.expectEqual(@as(usize, 0), renderer.activeVoiceCount());
    try finish(control, block, group);
    owner.retire();
    try std.testing.expect(owner.canDestroy());
}

test "TASK005 final layer render pin failure releases all earlier pins and starts nothing" {
    const control = try runtime.ControlRuntime.create(std.testing.allocator);
    defer std.testing.allocator.destroy(control);
    var owners: [16]runtime.SampleOwner = undefined;
    var layers: [16]runtime.MusicGroupLayer = undefined;
    for (&owners, &layers) |*owner, *layer| {
        owner.* = try runtime.SampleOwner.init(&.{0.01});
        layer.* = .{ .owner = owner, .layout = channels.mono, .generation = 1 };
    }
    const group = try control.prepareMusicGroup(.{ .segment = 1, .generation = 1, .layout = channels.mono, .layers = &layers }, channels.mono, 48_000);
    const block = try control.prepareSchedule(0, 8, &.{startCommand(group, 0)});
    try control.submitSchedule(block);
    try tick(control);
    var refs: [16]u32 = undefined;
    for (&owners, &refs) |*owner, *ref| ref.* = owner.referenceCount();
    owners[15].references.store(std.math.maxInt(u32), .release);
    var renderer = try runtime.RuntimeRenderer.initWithLayout(control, 48_000, channels.mono);
    var output: [8]f32 = undefined;
    renderer.render(&output, 8, 1);
    for (owners[0..15], refs[0..15]) |*owner, ref| try std.testing.expectEqual(ref, owner.referenceCount());
    owners[15].references.store(refs[15], .release);
    try std.testing.expectEqual(@as(usize, 0), renderer.activeVoiceCount());
    try std.testing.expectEqual(@as(usize, 64), renderer.mixer.freeVoiceCount());
    try std.testing.expectEqual(scheduler.trace.Reason.target_not_resident, (try control.scheduleResult(block)).?.receipts[0].reason);
    try finish(control, block, group);
    for (&owners) |*owner| {
        owner.retire();
        try std.testing.expect(owner.canDestroy());
    }
}

test "TASK005 renderer layout or sample-rate mismatch rejects the whole group" {
    for ([_]bool{ false, true }) |rate_mismatch| {
        const control = try runtime.ControlRuntime.create(std.testing.allocator);
        defer std.testing.allocator.destroy(control);
        var owner = try runtime.SampleOwner.init(&.{0.1});
        const group = try control.prepareMusicGroup(.{ .segment = 1, .generation = 1, .layout = channels.mono, .layers = &.{.{ .owner = &owner, .layout = channels.mono, .generation = 1 }} }, channels.mono, 48_000);
        const block = try control.prepareSchedule(0, 8, &.{startCommand(group, 0)});
        try control.submitSchedule(block);
        try tick(control);
        const output_layout = if (rate_mismatch) channels.mono else channels.stereo;
        var renderer = try runtime.RuntimeRenderer.initWithLayout(control, if (rate_mismatch) 44_100 else 48_000, output_layout);
        var output: [16]f32 = undefined;
        renderer.render(output[0 .. 8 * output_layout.count], 8, output_layout.count);
        try std.testing.expectEqual(scheduler.trace.Reason.invalid_state, (try control.scheduleResult(block)).?.receipts[0].reason);
        try std.testing.expectEqual(@as(usize, 0), renderer.activeVoiceCount());
        try finish(control, block, group);
        owner.retire();
        try std.testing.expect(owner.canDestroy());
    }
}

test "TASK005 prepared cancellation releases all sixteen stems and immutable payload storage" {
    const control = try runtime.ControlRuntime.create(std.testing.allocator);
    defer std.testing.allocator.destroy(control);
    var owner = try runtime.SampleOwner.init(&.{0.01});
    const layers: [16]runtime.MusicGroupLayer = @splat(.{ .owner = &owner, .layout = channels.mono, .generation = 1 });
    const group = try control.prepareMusicGroup(.{ .segment = 1, .generation = 1, .layout = channels.mono, .layers = &layers }, channels.mono, 48_000);
    const block = try control.prepareSchedule(0, 8, &.{startCommand(group, 0)});
    try std.testing.expectError(error.InvalidState, control.releaseMusicGroup(group));
    try std.testing.expectEqual(@as(?scheduler.Handle, null), try control.cancelSchedule(.{ .target = block, .requested_frame = 0 }));
    try finish(control, block, group);
    owner.retire();
    try std.testing.expect(owner.canDestroy());
}

test "TASK005 host-quiesced destruction reclaims abandoned prepared and active group storage" {
    for ([_]bool{ false, true }) |start| {
        const control = try runtime.ControlRuntime.create(std.testing.allocator);
        defer std.testing.allocator.destroy(control);
        var owner = try runtime.SampleOwner.init(&.{0.1});
        const group = try control.prepareMusicGroup(.{ .segment = 1, .generation = 1, .layout = channels.mono, .layers = &.{.{ .owner = &owner, .layout = channels.mono, .generation = 1 }}, .loop = .{ .start = 0, .end = 1 } }, channels.mono, 48_000);
        var renderer = try runtime.RuntimeRenderer.initWithLayout(control, 48_000, channels.mono);
        var output: [64]f32 = undefined;
        if (start) {
            const block = try control.prepareSchedule(0, 1, &.{startCommand(group, 0)});
            try control.submitSchedule(block);
            try tick(control);
            renderer.render(&output, 64, 1);
        }
        try control.submitShutdown();
        try tick(control);
        renderer.render(&output, 64, 1);
        try tick(control);
        try control.destroy();
        owner.retire();
        try std.testing.expect(owner.canDestroy());
    }
}

test "TASK005 group command canonical hash binds actual PCM and immutable preparation" {
    var hashes: [2][32]u8 = undefined;
    for (&hashes, 0..) |*hash, i| {
        const control = try runtime.ControlRuntime.create(std.testing.allocator);
        defer std.testing.allocator.destroy(control);
        const samples = [_]f32{if (i == 0) 0.1 else 0.2};
        var owner = try runtime.SampleOwner.init(&samples);
        const group = try control.prepareMusicGroup(.{ .segment = 1, .generation = 1, .layout = channels.mono, .layers = &.{.{ .owner = &owner, .layout = channels.mono, .generation = 1 }} }, channels.mono, 48_000);
        const block = try control.prepareSchedule(0, 8, &.{startCommand(group, 0)});
        hash.* = control.scheduled.slots[block.index].block.content_hash;
        var bytes: [1024]u8 = undefined;
        const canonical = try runtime.encodeScheduledBlock(&control.scheduled.slots[block.index].block, &bytes);
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(canonical, &digest, .{});
        try std.testing.expectEqualSlices(u8, hash, &digest);
        _ = try control.cancelSchedule(.{ .target = block, .requested_frame = 0 });
        try finish(control, block, group);
        owner.retire();
        try std.testing.expect(owner.canDestroy());
    }
    try std.testing.expect(!std.mem.eql(u8, &hashes[0], &hashes[1]));
}

test "TASK005 real execution emits bounded group and per-layer trace with identical cursors" {
    const control = try runtime.ControlRuntime.create(std.testing.allocator);
    defer std.testing.allocator.destroy(control);
    var owner = try runtime.SampleOwner.init(&.{ 0.1, 0.2, 0.3, 0.4 });
    const layers: [16]runtime.MusicGroupLayer = @splat(.{ .owner = &owner, .layout = channels.mono, .generation = 1, .gain = 0.125 });
    const group = try control.prepareMusicGroup(.{ .segment = 88, .generation = 1, .layout = channels.mono, .layers = &layers, .loop = .{ .start = 0, .end = 4 }, .ramp_frames = 2 }, channels.mono, 48_000);
    const commands = [_]runtime.ScheduledCommand{ startCommand(group, 1), .{ .identity = identity(1, 2, 3), .payload = .{ .group_seek = .{ .group = group, .cursor = 0 } } }, .{ .identity = identity(2, 3, 5), .payload = .{ .group_stop = .{ .group = group, .release_frames = 2 } } } };
    const block = try control.prepareSchedule(0, 8, &commands);
    try control.submitSchedule(block);
    try tick(control);
    const trace = try std.testing.allocator.create(runtime.MusicGroupTrace);
    defer std.testing.allocator.destroy(trace);
    trace.* = .{};
    var renderer = try runtime.RuntimeRenderer.initWithLayout(control, 48_000, channels.mono);
    renderer.music_trace = trace;
    var output: [8]f32 = undefined;
    renderer.render(&output, 8, 1);
    const expected_cursors = [_]u64{ 0, 0, 2 };
    for (commands, expected_cursors) |command, cursor| {
        const group_entry = trace.pop().?.event;
        try group_entry.validate();
        try std.testing.expectEqual(scheduler.trace.ScheduleKind.group, group_entry.kind);
        try std.testing.expectEqual(command.identity.execute_frame, group_entry.executed_frame);
        try std.testing.expectEqual(cursor, group_entry.cursor);
        var identities: [16]u64 = undefined;
        for (0..16) |i| {
            const layer = trace.pop().?.event;
            try layer.validate();
            try std.testing.expectEqual(scheduler.trace.ScheduleKind.layer, layer.kind);
            try std.testing.expectEqual(group_entry.executed_frame, layer.executed_frame);
            try std.testing.expectEqual(group_entry.cursor, layer.cursor);
            try std.testing.expectEqual(group_entry.group, layer.group);
            try std.testing.expectEqual(@as(u64, 88), layer.source_segment);
            for (identities[0..i]) |previous| try std.testing.expect(previous != layer.layer);
            identities[i] = layer.layer;
        }
    }
    try std.testing.expect(trace.pop() == null);
    try trace.requireComplete();
    try finish(control, block, group);
    owner.retire();
    try std.testing.expect(owner.canDestroy());
}

test "TASK005 group preparation and release honor single-Control nonreentrant ownership" {
    const control = try runtime.ControlRuntime.create(std.testing.allocator);
    defer std.testing.allocator.destroy(control);
    var owner = try runtime.SampleOwner.init(&.{0.1});
    const desc: runtime.MusicGroupDesc = .{ .segment = 1, .generation = 1, .layout = channels.mono, .layers = &.{.{ .owner = &owner, .layout = channels.mono, .generation = 1 }} };
    const handle = try control.prepareMusicGroup(desc, channels.mono, 48_000);
    control.control_active.store(true, .release);
    try std.testing.expectError(error.ConcurrentControl, control.prepareMusicGroup(desc, channels.mono, 48_000));
    try std.testing.expectError(error.ConcurrentControl, control.releaseMusicGroup(handle));
    control.control_active.store(false, .release);
    try control.releaseMusicGroup(handle);
    try control.destroy();
    owner.retire();
    try std.testing.expect(owner.canDestroy());
}

test "TASK005 recycled preparation slots reject stale group handles" {
    const control = try runtime.ControlRuntime.create(std.testing.allocator);
    defer std.testing.allocator.destroy(control);
    var owner = try runtime.SampleOwner.init(&.{0.1});
    const desc: runtime.MusicGroupDesc = .{ .segment = 1, .generation = 1, .layout = channels.mono, .layers = &.{.{ .owner = &owner, .layout = channels.mono, .generation = 1 }} };
    const old = try control.prepareMusicGroup(desc, channels.mono, 48_000);
    try control.releaseMusicGroup(old);
    const current = try control.prepareMusicGroup(desc, channels.mono, 48_000);
    try std.testing.expectEqual(old.index, current.index);
    try std.testing.expect(current.generation > old.generation);
    try std.testing.expectError(error.StaleInstance, control.prepareSchedule(0, 8, &.{startCommand(old, 0)}));
    try std.testing.expectError(error.StaleInstance, control.releaseMusicGroup(old));
    try std.testing.expectEqual(@as(usize, 1), control.active_count);
    try control.releaseMusicGroup(current);
    try control.destroy();
    owner.retire();
    try std.testing.expect(owner.canDestroy());
}

test "TASK005 four sixteen-layer payloads reserve and execute all64voices atomically" {
    const control = try runtime.ControlRuntime.create(std.testing.allocator);
    defer std.testing.allocator.destroy(control);
    var owner = try runtime.SampleOwner.init(&.{0.0078125});
    const layers: [16]runtime.MusicGroupLayer = @splat(.{ .owner = &owner, .layout = channels.mono, .generation = 1 });
    var handles: [4]runtime.GroupHandle = undefined;
    var commands: [4]runtime.ScheduledCommand = undefined;
    for (&handles, &commands, 0..) |*handle, *command, i| {
        handle.* = try control.prepareMusicGroup(.{ .segment = i + 1, .generation = 1, .layout = channels.mono, .layers = &layers }, channels.mono, 48_000);
        command.* = startCommand(handle.*, 0);
        command.identity.command_id = i + 1;
    }
    const block = try control.prepareSchedule(0, 8, &commands);
    try control.submitSchedule(block);
    try tick(control);
    var renderer = try runtime.RuntimeRenderer.initWithLayout(control, 48_000, channels.mono);
    var pcm: [8]f32 = undefined;
    renderer.render(&pcm, 8, 1);
    try std.testing.expectEqual(@as(f32, 0.5), pcm[0]);
    for (pcm[1..]) |sample| try std.testing.expectEqual(@as(f32, 0), sample);
    const result = (try control.scheduleResult(block)).?;
    for (result.receipts[0..result.count]) |receipt| try std.testing.expectEqual(scheduler.trace.Reason.none, receipt.reason);
    try control.releaseSchedule(block);
    try tick(control);
    for (handles) |handle| try control.releaseMusicGroup(handle);
    try control.destroy();
    owner.retire();
    try std.testing.expect(owner.canDestroy());
}

test "TASK005 legacy zero-gain group stop reclaims all slots and remains stereo-compatible" {
    var engine = try audio.Engine.init(.{});
    const handle = try engine.startMusicGroup(.{ .segment = 1, .generation = 1, .layout = channels.mono, .layers = &.{.{ .samples = &.{0.25}, .layout = channels.mono, .generation = 1 }}, .loop = .{ .start = 0, .end = 1 }, .gain = 0 });
    engine.stopAllVoices(8);
    var pcm: [16]f32 = undefined;
    engine.render(&pcm, 8);
    try std.testing.expectEqual(groups.State.finished, engine.mixer.groupFor(handle).?.state);
    try std.testing.expectEqual(@as(usize, 64), engine.mixer.freeVoiceCount());
    for (pcm) |sample| try std.testing.expectEqual(@as(f32, 0), sample);
    try engine.startSampleVoice(.{ .samples = &.{0.5}, .loop = true, .gain = 1, .lowpass_hz = 24_000 });
    var tail: [512]f32 = undefined;
    engine.render(&tail, 256);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5) * channels.half_power, tail[510], 0.000001);
    try std.testing.expectEqual(tail[510], tail[511]);
}

test "TASK005 legacy Engine accepts larger backing buffers without modifying their tails" {
    for (channels.canonical_layouts) |layout| {
        var engine = try audio.Engine.init(.{ .channels = layout.count });
        try engine.startSampleVoice(.{ .samples = &.{0.25}, .loop = true, .gain = 1, .lowpass_hz = 24_000 });
        var buffer: [1024 * 8]f32 = @splat(99);
        engine.render(&buffer, 256);
        try std.testing.expect(engine.telemetrySnapshot().rms > 0);
        try std.testing.expectEqual(@as(u64, 256), engine.telemetrySnapshot().rendered_frames);
        for (buffer[256 * layout.count ..]) |sample| try std.testing.expectEqual(@as(f32, 99), sample);
        const before = engine.telemetrySnapshot();
        engine.render(&buffer, 0);
        try std.testing.expectEqualDeep(before, engine.telemetrySnapshot());
        for (buffer[256 * layout.count ..]) |sample| try std.testing.expectEqual(@as(f32, 99), sample);
    }
}

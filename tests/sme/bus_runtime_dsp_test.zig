const std = @import("std");
const audio = @import("bugu_audio");
const rt = audio.runtime;
const br = @import("sme-bus-runtime");
const ch = @import("sme-channels");
const scheduler = @import("sme-scheduler");
const a = std.testing.allocator;

fn command(phase: u32, frame: u64, payload: rt.ScheduledPayload) rt.ScheduledCommand {
    return .{ .identity = .{ .command_id = phase + 1, .token = .{ .context = @enumFromInt(1), .transport_epoch = @enumFromInt(1), .plan_id = @enumFromInt(1), .plan_epoch = @enumFromInt(1), .phase_id = @enumFromInt(@as(u64, phase) + 1), .asset_generation = @enumFromInt(1) }, .phase_order = phase, .execute_frame = frame, .group_id = phase + 1 }, .payload = payload };
}
fn submit(control: *rt.ControlRuntime, commands: []const rt.ScheduledCommand, end: u64) !scheduler.Handle {
    const block = try control.prepareSchedule(0, end, commands);
    try control.submitSchedule(block);
    _ = try control.controlTick(rt.max_control_drain);
    return block;
}
fn rendererFor(control: *rt.ControlRuntime, layout: ch.ChannelLayout) !*rt.RuntimeRenderer {
    const renderer = try a.create(rt.RuntimeRenderer);
    errdefer a.destroy(renderer);
    renderer.* = try rt.RuntimeRenderer.initWithLayout(control, 48_000, layout);
    return renderer;
}
fn allSucceeded(control: *rt.ControlRuntime, block: scheduler.Handle, commands: []const rt.ScheduledCommand) !void {
    const result = (try control.scheduleResult(block)).?;
    try std.testing.expectEqual(commands.len, result.count);
    for (result.receipts[0..result.count], commands) |receipt, cmd| {
        try std.testing.expectEqual(scheduler.trace.Reason.none, receipt.reason);
        try std.testing.expectEqual(cmd.identity.execute_frame, receipt.executed_frame);
    }
}

fn runSidechain(layout: ch.ChannelLayout, quantum: u32) ![]f32 {
    const control = try rt.ControlRuntime.create(a);
    defer a.destroy(control);
    const graph = try control.prepareBusGraph(a, .{
        .buses = &.{
            .{ .id = 1, .layout = layout, .meter_window_frames = 17, .effects = &.{.{ .id = 101, .kind = .{ .compressor = .{ .detector_bus = 2, .preset = .{ .id = 77, .detector_mode = .peak, .rms_window_frames = 1, .peak_window_frames = 1, .meter_window_frames = 17, .threshold_dbfs = -12, .ratio = 2, .knee_db = 0, .attack_frames = 0, .hold_frames = 0, .release_frames = 0, .lookahead_frames = 3 } } } }} },
            .{ .id = 2, .layout = ch.stereo, .meter_window_frames = 17 },
            .{ .id = 4, .layout = layout, .meter_window_frames = 17 },
            .{ .id = 3, .layout = layout, .meter_window_frames = 17 },
        },
        .audio_edges = &.{ .{ .id = 1, .source = 1, .destination = 3 }, .{ .id = 2, .source = 4, .destination = 3 } },
        .output_bus = 3,
    }, .{}, .{ .music_bus = 1, .sfx_bus = 2 });
    const dry_route = try control.prepareBusRoutes(graph, layout, &.{.{ .bus = 4 }});
    const bypass = try control.prepareBusTargetBatch(graph, &.{.{ .target = .{ .target = .{ .effect_bypass = 101 }, .value = 1 } }});
    var program: [8]f32 = undefined;
    for (program[0..layout.count], 0..) |*value, i| value.* = @as(f32, @floatFromInt(i + 1)) / 64;
    var music_owner = try rt.SampleOwner.init(program[0..layout.count]);
    const group = try control.prepareMusicGroup(.{ .segment = 1, .generation = 1, .layout = layout, .loop = .{ .start = 0, .end = 1 }, .layers = &.{ .{ .owner = &music_owner, .layout = layout, .generation = 1 }, .{ .owner = &music_owner, .layout = layout, .generation = 1, .gain = 0.5 } } }, layout, 48_000);
    music_owner.retire();
    const dialogue_pcm = [_]f32{0.5} ** 200;
    var dialogue_owner = try rt.SampleOwner.init(&dialogue_pcm);
    const dialogue = try control.reserveInstance();
    const commands = [_]rt.ScheduledCommand{
        command(0, 7, .{ .graph_install = .{ .graph = graph } }),
        command(1, 11, .{ .group_start = .{ .group = group } }),
        command(2, 11, .{ .group_bus_route = .{ .group = group, .layer = 1, .route = dry_route } }),
        command(3, 11, .{ .play = .{ .instance = dialogue, .owner = &dialogue_owner, .params = .{ .gain = 1, .pan = -1, .lowpass_hz = 24_000, .bus = .sfx } } }),
        command(4, 131, .{ .update = .{ .instance = dialogue, .params = .{ .gain = 0.8 }, .ramp_frames = 1 } }),
        command(5, 173, .{ .graph_targets = .{ .batch = bypass } }),
        command(6, 211, .{ .group_stop = .{ .group = group, .release_frames = 0 } }),
        command(7, 240, .{ .graph_retire = .{ .graph = graph } }),
    };
    const block = try submit(control, &commands, 1024);
    dialogue_owner.retire();
    const renderer = try rendererFor(control, layout);
    defer a.destroy(renderer);
    var backend = try audio.RuntimeOfflineBackend.init(renderer, quantum, layout.count);
    const output = try backend.renderFrames(a, 1024);
    errdefer a.free(output);
    // Independent static hard-knee dB oracle. The SFX detector is hard-left:
    // exactly 0.5 before the one-frame gain update, then 0.4. It is never audio.
    const loud_gain = std.math.pow(f32, 10, -((20 * @log10(@as(f32, 0.5)) + 12) * 0.5) / 20);
    const quiet_gain = std.math.pow(f32, 10, -(@max(0, 20 * @log10(@as(f32, 0.4)) + 12) * 0.5) / 20);
    for (0..1024) |frame| for (0..layout.count) |channel| {
        const attenuation: f32 = if (frame < 132) loud_gain else if (frame < 173) quiet_gain else 1;
        const expected = if (frame >= 14 and frame < 214) program[channel] * (attenuation + 0.5) else 0;
        try std.testing.expectApproxEqAbs(expected, output[frame * layout.count + channel], 0.000001);
    };
    const observed = try control.musicVoiceObservation(group);
    try std.testing.expectEqual(@as(u64, 200), observed.layers[0].sample_reads);
    try std.testing.expectEqual(@as(u64, 200), observed.layers[1].sample_reads);
    try std.testing.expectEqual(@as(u64, 200), observed.loop_epoch);
    try allSucceeded(control, block, &commands);
    const meter = try control.busObservation(graph, 3);
    try std.testing.expectEqual(@as(u64, 7), meter.origin);
    try std.testing.expectEqual(@as(u64, 240), meter.frame);
    try std.testing.expectEqual(@as(u32, 3), meter.output_latency);
    try std.testing.expectEqual(@as(u64, 211), meter.completed.start_frame);
    try std.testing.expectEqual(@as(u64, 228), meter.completed.end_frame);
    try std.testing.expectEqual(@as(u32, 17), meter.completed.valid_frames);
    try std.testing.expect(!meter.completed.partial);
    try std.testing.expectEqual(@as(u64, 228), meter.partial.start_frame);
    try std.testing.expectEqual(@as(u64, 240), meter.partial.end_frame);
    try std.testing.expectEqual(@as(u32, 12), meter.partial.valid_frames);
    try std.testing.expectEqual(@as(f32, 0), meter.partial.peak);
    var power: f64 = 0;
    for (program[0..layout.count]) |value| power += @as(f64, value * 1.5) * @as(f64, value * 1.5);
    const rms: f32 = @floatCast(@sqrt(power / @as(f64, @floatFromInt(layout.count)) * 3 / 17));
    try std.testing.expectApproxEqAbs(program[layout.count - 1] * 1.5, meter.completed.peak, 0.000001);
    try std.testing.expectApproxEqAbs(rms, meter.completed.rms, 0.000001);
    const compressor = (try control.busObservation(graph, 1)).compressor.?;
    try std.testing.expectEqual(@as(u32, 3), compressor.lookahead_frames);
    try std.testing.expectEqual(@as(u64, 211), compressor.completed_meter.start_frame);
    try std.testing.expectEqual(@as(u64, 228), compressor.detector.completed_meter.end_frame);
    try control.releaseSchedule(block);
    _ = try control.controlTick(rt.max_control_drain);
    try control.releaseMusicGroup(group);
    try control.releaseBusGraph(graph);
    try control.destroy();
    try std.testing.expect(music_owner.canDestroy());
    try std.testing.expect(dialogue_owner.canDestroy());
    return output;
}

test "TASK013 scheduled SFX sidechain multichannel lookahead dry join tails absolute meters and callback invariance" {
    for (ch.canonical_layouts) |layout| {
        const reference = try runSidechain(layout, 1);
        defer a.free(reference);
        for ([_]u32{ 127, 256, 300, 513 }) |quantum| {
            const actual = try runSidechain(layout, quantum);
            defer a.free(actual);
            try std.testing.expectEqualSlices(u8, std.mem.sliceAsBytes(reference), std.mem.sliceAsBytes(actual));
        }
    }
}

fn append(commands: *std.ArrayList(rt.ScheduledCommand), frame: u64, payload: rt.ScheduledPayload) !void {
    try commands.append(a, command(@intCast(commands.items.len), frame, payload));
}
fn runLegacyAdapters(enabled: bool) ![]f32 {
    const control = try rt.ControlRuntime.create(a);
    defer a.destroy(control);
    const graph: ?br.Handle = if (enabled) try control.prepareBusGraph(a, .{
        .buses = &.{ .{ .id = 1, .layout = ch.stereo }, .{ .id = 2, .layout = ch.stereo }, .{ .id = 3, .layout = ch.stereo }, .{ .id = 4, .layout = ch.stereo }, .{ .id = 5, .layout = ch.stereo } },
        .audio_edges = &.{ .{ .id = 1, .source = 1, .destination = 5 }, .{ .id = 2, .source = 2, .destination = 5 }, .{ .id = 3, .source = 3, .destination = 5 }, .{ .id = 4, .source = 4, .destination = 5 } },
        .output_bus = 5,
    }, .{}, .{ .music_bus = 2, .sfx_bus = 1, .legacy_music_bus = 2, .legacy_master_bus = 3, .reverb_bus = 4 }) else null;
    const pcm = [_]f32{ 0.1, 0.2, -0.03, 0.12 } ** 4;
    var owner = try rt.SampleOwner.init(&pcm);
    var instances: [3]rt.InstanceHandle = undefined;
    for (&instances) |*instance| instance.* = try control.reserveInstance();
    var commands: std.ArrayList(rt.ScheduledCommand) = .empty;
    defer commands.deinit(a);
    if (graph) |handle| try append(&commands, 0, .{ .graph_install = .{ .graph = handle } });
    try append(&commands, 1, .{ .bus = .{ .bus = .sfx, .gain = 0.31, .ramp_frames = 0 } });
    try append(&commands, 1, .{ .bus = .{ .bus = .music, .gain = 0.47, .ramp_frames = 0 } });
    try append(&commands, 1, .{ .bus = .{ .bus = .master, .gain = 0.53, .ramp_frames = 0 } });
    for (instances, [_]audio.BusId{ .sfx, .music, .master }, 0..) |instance, bus, i| try append(&commands, 4, .{ .play = .{ .instance = instance, .owner = &owner, .params = .{ .bus = bus, .gain = 0.2 + @as(f32, @floatFromInt(i)) * 0.1, .pan = -0.4 + @as(f32, @floatFromInt(i)) * 0.4, .lowpass_hz = 12_000, .reverb_send = 0.6 } } });
    try append(&commands, 6, .{ .update = .{ .instance = instances[0], .params = .{ .gain = 0.8, .pan = 0.3, .pitch_ratio = 1.25, .reverb_send = 0.7 }, .ramp_frames = 3 } });
    if (graph) |handle| try append(&commands, 4170, .{ .graph_retire = .{ .graph = handle } });
    const block = try submit(control, commands.items, 4200);
    owner.retire();
    const renderer = try rendererFor(control, ch.stereo);
    defer a.destroy(renderer);
    renderer.mixer.setEffectBus(.reverb, .{ .return_gain = 0.37, .feedback = 0.4, .crossfeed = 0.1 });
    var backend = try audio.RuntimeOfflineBackend.init(renderer, 127, 2);
    const output = try backend.renderFrames(a, 4200);
    errdefer a.free(output);
    try allSucceeded(control, block, commands.items);
    try std.testing.expect(output[4100 * 2] > 0);
    try control.releaseSchedule(block);
    _ = try control.controlTick(rt.max_control_drain);
    if (graph) |handle| try control.releaseBusGraph(handle);
    try control.destroy();
    try std.testing.expect(owner.canDestroy());
    return output;
}

test "TASK013 RuntimeOfflineBackend scheduled legacy adapters bus gains updates and fixed reverb match legacy PCM" {
    const legacy = try runLegacyAdapters(false);
    defer a.free(legacy);
    const graph = try runLegacyAdapters(true);
    defer a.free(graph);
    for (legacy, graph) |expected, actual| try std.testing.expectApproxEqAbs(expected, actual, 0.0000001);
}

fn ringSource(ring: *audio.mixer.music_group.streaming.Ring) audio.mixer.music_group.streaming.Source {
    return .{ .ring = ring, .identity = .{ .asset = 1, .asset_generation = 1, .transport_epoch = 1, .stream_generation = ring.generation, .profile_id = 1, .profile_hash = @splat(0), .encoded_hash = @splat(0), .start_cursor = ring.start_cursor, .start_loop_epoch = ring.start_loop_epoch, .frame_count = ring.frames, .channels = ring.channels, .minimum_playable_frames = 1, .loop = ring.loop } };
}

test "TASK013 scheduled ring-backed multichannel fanout pause loop and Control ownership consume once" {
    const stream = audio.mixer.music_group.streaming;
    var backing: [256 * 6]f32 = undefined;
    var ring: stream.Ring = .{ .generation = 7, .pcm = &backing, .channels = 6, .capacity_frames = 256, .start_cursor = 0, .start_loop_epoch = 0, .frames = 4, .loop = .{ .start = 0, .end = 4 } };
    var published: [256 * 6]f32 = undefined;
    for (0..256) |ordinal| for (0..6) |c| {
        published[ordinal * 6 + c] = @as(f32, @floatFromInt((ordinal % 4) * 8 + c + 1)) / 512;
    };
    try ring.publish(&published);
    const control = try rt.ControlRuntime.create(a);
    defer a.destroy(control);
    const layout = ch.surround_5_1;
    const graph = try control.prepareBusGraph(a, .{ .buses = &.{ .{ .id = 1, .layout = layout }, .{ .id = 2, .layout = layout } }, .audio_edges = &.{.{ .id = 1, .source = 1, .destination = 2 }}, .output_bus = 2 }, .{}, .{ .music_bus = 1 });
    const route = try control.prepareBusRoutes(graph, layout, &.{ .{ .bus = 1, .gain = 0.5 }, .{ .bus = 2, .gain = 0.25 } });
    var owner = rt.SampleOwner.initStreamToken();
    const group = try control.prepareMusicGroup(.{ .segment = 1, .generation = 1, .layout = layout, .loop = .{ .start = 0, .end = 4 }, .layers = &.{.{ .owner = &owner, .layout = layout, .generation = 1, .stream = ringSource(&ring) }} }, layout, 48_000);
    owner.retire();
    const commands = [_]rt.ScheduledCommand{
        command(0, 3, .{ .graph_install = .{ .graph = graph } }),
        command(1, 7, .{ .group_start = .{ .group = group } }),
        command(2, 7, .{ .group_bus_route = .{ .group = group, .layer = 0, .route = route } }),
        command(3, 31, .{ .group_pause = .{ .group = group, .paused = true } }),
        command(4, 47, .{ .group_pause = .{ .group = group, .paused = false } }),
        command(5, 200, .{ .group_stop = .{ .group = group, .release_frames = 0 } }),
        command(6, 240, .{ .graph_retire = .{ .graph = graph } }),
    };
    const block = try submit(control, &commands, 256);
    const renderer = try rendererFor(control, layout);
    defer a.destroy(renderer);
    var backend = try audio.RuntimeOfflineBackend.init(renderer, 127, 6);
    const output = try backend.renderFrames(a, 256);
    defer a.free(output);
    var consumed: usize = 0;
    for (0..256) |frame| {
        const active = frame >= 7 and frame < 200 and !(frame >= 31 and frame < 47);
        for (0..6) |c| try std.testing.expectEqual(if (active) published[consumed * 6 + c] * 0.75 else @as(f32, 0), output[frame * 6 + c]);
        consumed += @intFromBool(active);
    }
    try allSucceeded(control, block, &commands);
    try std.testing.expectEqual(@as(usize, 177), consumed);
    try std.testing.expectEqual(@as(u64, consumed), ring.consumed.load(.acquire));
    const observation = try control.musicVoiceObservation(group);
    try std.testing.expectEqual(@as(u64, consumed), observation.layers[0].sample_reads);
    try std.testing.expectEqual(@as(u64, 44), observation.loop_epoch);
    try std.testing.expectEqual(@as(u64, 1), observation.cursor);
    try control.releaseSchedule(block);
    _ = try control.controlTick(rt.max_control_drain);
    try control.releaseMusicGroup(group);
    try control.releaseBusGraph(graph);
    try control.destroy();
    try std.testing.expectEqual(@as(u32, 0), ring.references.load(.acquire));
    try std.testing.expect(owner.canDestroy());
}

test "TASK013 scheduled detector-dependent virtual start rejects before source start" {
    const control = try rt.ControlRuntime.create(a);
    defer a.destroy(control);
    try control.admitVoiceCapacity(rt.virtual_voice.releasePlatform(), rt.virtual_voice.releaseProfile());
    const graph = try control.prepareBusGraph(a, .{ .buses = &.{
        .{ .id = 1, .layout = ch.mono },
        .{ .id = 2, .layout = ch.mono, .effects = &.{.{ .id = 10, .kind = .{ .compressor = .{ .detector_bus = 1, .preset = .{ .lookahead_frames = 0 } } } }} },
    }, .output_bus = 2 }, .{}, .{ .music_bus = 1 });
    var owner = try rt.SampleOwner.init(&.{0.5});
    const group = try control.prepareMusicGroup(.{ .segment = 1, .generation = 1, .layout = ch.mono, .loop = .{ .start = 0, .end = 1 }, .layers = &.{.{ .owner = &owner, .layout = ch.mono, .generation = 1, .required = false, .initial_state = .virtual, .authored = .{ .layer_id = 42 } }} }, ch.mono, 48_000);
    owner.retire();
    const commands = [_]rt.ScheduledCommand{
        command(0, 0, .{ .graph_install = .{ .graph = graph } }),
        command(1, 2, .{ .group_start = .{ .group = group } }),
        command(2, 8, .{ .graph_retire = .{ .graph = graph } }),
    };
    const block = try submit(control, &commands, 16);
    const renderer = try rendererFor(control, ch.mono);
    defer a.destroy(renderer);
    var backend = try audio.RuntimeOfflineBackend.init(renderer, 1, 1);
    const output = try backend.renderFrames(a, 16);
    defer a.free(output);
    for (output) |sample| try std.testing.expectEqual(@as(f32, 0), sample);
    const result = (try control.scheduleResult(block)).?;
    try std.testing.expectEqual(scheduler.trace.Reason.none, result.receipts[0].reason);
    try std.testing.expectEqual(scheduler.trace.Reason.invalid_state, result.receipts[1].reason);
    try std.testing.expect(renderer.musicGroup(group) == null);
    // Install was a preceding successful phase, so graph clocks/meters keep
    // advancing legitimately while the rejected group never begins capture.
    const installed = try control.busObservation(graph, 1);
    try std.testing.expectEqual(@as(u64, 0), installed.origin);
    try std.testing.expectEqual(@as(u64, 16), installed.frame);
    try control.releaseSchedule(block);
    try control.submitShutdown();
    _ = try control.controlTick(rt.max_control_drain);
    var scratch: [128]f32 = undefined;
    renderer.render(&scratch, 128, 1);
    _ = try control.controlTick(rt.max_control_drain);
    try control.destroy();
    try std.testing.expect(owner.canDestroy());
}

test "TASK013 scheduled graph retirement silences fixed reverb instead of leaking into legacy output" {
    const control = try rt.ControlRuntime.create(a);
    defer a.destroy(control);
    const graph = try control.prepareBusGraph(a, .{ .buses = &.{ .{ .id = 1, .layout = ch.stereo }, .{ .id = 2, .layout = ch.stereo }, .{ .id = 3, .layout = ch.stereo } }, .audio_edges = &.{ .{ .id = 1, .source = 1, .destination = 3 }, .{ .id = 2, .source = 2, .destination = 3 } }, .output_bus = 3 }, .{}, .{ .music_bus = 1, .sfx_bus = 1, .reverb_bus = 2 });
    var owner = try rt.SampleOwner.init(&.{0.2});
    const instance = try control.reserveInstance();
    const commands = [_]rt.ScheduledCommand{
        command(0, 0, .{ .graph_install = .{ .graph = graph } }),
        command(1, 0, .{ .play = .{ .instance = instance, .owner = &owner, .params = .{ .gain = 1, .lowpass_hz = 24_000, .reverb_send = 1 } } }),
        command(2, 4097, .{ .graph_retire = .{ .graph = graph } }),
    };
    const block = try submit(control, &commands, 8400);
    owner.retire();
    const renderer = try rendererFor(control, ch.stereo);
    defer a.destroy(renderer);
    var backend = try audio.RuntimeOfflineBackend.init(renderer, 127, 2);
    const output = try backend.renderFrames(a, 8400);
    defer a.free(output);
    try allSucceeded(control, block, &commands);
    try std.testing.expect(output[0] > 0 and output[1] > 0);
    for (output[2 .. 4096 * 2]) |sample| try std.testing.expectEqual(@as(f32, 0), sample);
    try std.testing.expect(output[4096 * 2] > 0 and output[4096 * 2 + 1] > 0);
    // Retire immediately after the audible first return. Its feedback echo
    // would recur at8192 without clearing the real fixed-reverb state.
    for (output[4097 * 2 ..]) |sample| try std.testing.expectEqual(@as(f32, 0), sample);
    try control.releaseSchedule(block);
    _ = try control.controlTick(rt.max_control_drain);
    try control.releaseBusGraph(graph);
    try control.destroy();
    try std.testing.expect(owner.canDestroy());
}

fn optionalDetectorStream(start_ready: bool, with_emergency: bool) !void {
    const stream = audio.mixer.music_group.streaming;
    var first_backing: [8]f32 = undefined;
    var optional_backing: [8]f32 = undefined;
    var first: stream.Ring = .{ .generation = 1, .pcm = &first_backing, .channels = 1, .capacity_frames = 8, .start_cursor = 0, .start_loop_epoch = 0, .frames = 4, .loop = null };
    var optional = first;
    optional.pcm = &optional_backing;
    try first.publish(&.{ 0.1, 0.2, 0.3, 0.4 });
    if (start_ready) try optional.publish(&.{0.9});
    const control = try rt.ControlRuntime.create(a);
    defer a.destroy(control);
    const graph = try control.prepareBusGraph(a, .{ .buses = &.{
        .{ .id = 1, .layout = ch.mono, .effects = &.{.{ .id = 10, .kind = .{ .compressor = .{ .detector_bus = 2, .preset = .{ .rms_window_frames = 1, .peak_window_frames = 1, .attack_frames = 0, .hold_frames = 0, .release_frames = 0, .lookahead_frames = 0 } } } }} },
        .{ .id = 2, .layout = ch.mono },
    }, .output_bus = 1 }, .{}, .{ .music_bus = 1 });
    const route = try control.prepareBusRoutes(graph, ch.mono, &.{.{ .bus = 2 }});
    var first_owner = rt.SampleOwner.initStreamToken();
    var optional_owner = rt.SampleOwner.initStreamToken();
    var emergency_owner = try rt.SampleOwner.init(&.{ 0.02, 0.02, 0.02, 0.02 });
    const emergency_layers = [_]rt.MusicGroupLayer{.{ .owner = &emergency_owner, .layout = ch.mono, .generation = 1 }};
    const group = try control.prepareMusicGroup(.{
        .segment = 1,
        .generation = 1,
        .layout = ch.mono,
        .layers = &.{
            .{ .owner = &first_owner, .layout = ch.mono, .generation = 1, .stream = ringSource(&first) },
            .{ .owner = &optional_owner, .layout = ch.mono, .generation = 1, .stream = ringSource(&optional), .required = false },
        },
        .emergency = if (with_emergency) .{ .segment = 99, .layout = ch.mono, .layers = &emergency_layers } else null,
    }, ch.mono, 48_000);
    first_owner.retire();
    optional_owner.retire();
    emergency_owner.retire();
    const commands = [_]rt.ScheduledCommand{
        command(0, 0, .{ .graph_install = .{ .graph = graph } }),
        command(1, 7, .{ .group_start = .{ .group = group } }),
        command(2, 7, .{ .group_bus_route = .{ .group = group, .layer = 1, .route = route } }),
        command(3, 12, .{ .graph_retire = .{ .graph = graph } }),
    };
    const block = try submit(control, &commands, 16);
    const renderer = try rendererFor(control, ch.mono);
    defer a.destroy(renderer);
    var backend = try audio.RuntimeOfflineBackend.init(renderer, 1, 1);
    const output = try backend.renderFrames(a, 16);
    defer a.free(output);
    for (output, 0..) |sample, frame| {
        const expected: f32 = if (start_ready and frame == 7) 0.1 * std.math.pow(f32, 10, -12.0 / 20.0) else if (start_ready and with_emergency and frame >= 8 and frame < 12) 0.02 else 0;
        try std.testing.expectApproxEqAbs(expected, sample, 0.000001);
    }
    try std.testing.expectEqual(@as(u64, if (start_ready) 1 else 0), first.consumed.load(.acquire));
    try std.testing.expectEqual(@as(u64, if (start_ready) 1 else 0), optional.consumed.load(.acquire));
    if (start_ready) {
        try allSucceeded(control, block, &commands);
        const captured_group = renderer.musicGroup(group).?;
        try std.testing.expectEqual(@as(u16, 0), captured_group.optional_dropped);
        try std.testing.expectEqual(@as(u64, if (with_emergency) 4 else 1), captured_group.cursor);
        const fault = control.pollStreamFault().?;
        try std.testing.expectEqual(@as(u64, 8), fault.frame);
        try std.testing.expectEqual(@as(u64, 1), fault.cursor);
        try std.testing.expectEqual(@as(u16, 1), fault.layer);
        try std.testing.expectEqual(with_emergency, fault.degraded);
    } else {
        const result = (try control.scheduleResult(block)).?;
        try std.testing.expectEqual(scheduler.trace.Reason.target_not_resident, result.receipts[1].reason);
        try std.testing.expect(renderer.musicGroup(group) == null);
        try std.testing.expect(control.pollStreamFault() == null);
    }
    // Missing detector input follows the normal release, and none of its PCM
    // is ever routed to the output. This reads the coherent published copy.
    const compressor = (try control.busObservation(graph, 1)).compressor.?;
    try std.testing.expectEqual(@as(f32, 0), compressor.detector.envelope);
    try std.testing.expectEqual(@as(f32, 0), compressor.signal_reduction_db);
    try control.releaseSchedule(block);
    if (start_ready) {
        _ = try control.controlTick(rt.max_control_drain);
        try control.releaseMusicGroup(group);
        try control.releaseBusGraph(graph);
    } else {
        try control.submitShutdown();
        _ = try control.controlTick(rt.max_control_drain);
        var scratch: [128]f32 = undefined;
        renderer.render(&scratch, 128, 1);
        _ = try control.controlTick(rt.max_control_drain);
    }
    try control.destroy();
    try std.testing.expectEqual(@as(u32, 0), first.references.load(.acquire));
    try std.testing.expectEqual(@as(u32, 0), optional.references.load(.acquire));
    try std.testing.expect(first_owner.canDestroy() and optional_owner.canDestroy() and emergency_owner.canDestroy());
}

test "TASK013 optional detector stream unavailable at scheduled start rejects without consumption" {
    try optionalDetectorStream(false, false);
}

test "TASK013 optional detector stream underrun uses required-set failure or resident emergency and releases detector" {
    try optionalDetectorStream(true, false);
    try optionalDetectorStream(true, true);
}

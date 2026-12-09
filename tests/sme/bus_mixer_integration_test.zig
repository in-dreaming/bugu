const std = @import("std");
const audio = @import("bugu_audio");
const mix = audio.mixer;
const ch = @import("sme-channels");
const bg = @import("sme-bus-graph");
const br = @import("sme-bus-runtime");
const streaming = @import("sme-streaming");
const groups = mix.music_group;

fn newMixer(layout: ch.ChannelLayout) !*mix.Mixer {
    const mixer = try std.testing.allocator.create(mix.Mixer);
    errdefer std.testing.allocator.destroy(mixer);
    try mixer.initInPlace(48_000, layout);
    return mixer;
}
fn routes(graph: *bg.Graph, generation: u64, source: ch.ChannelLayout, descriptions: []const br.RouteDesc) !br.PreparedRoutes {
    var result: br.PreparedRoutes = .{ .graph_generation = generation, .source_layout = source, .count = @intCast(descriptions.len) };
    for (descriptions, 0..) |desc, i| result.destinations[i] = .{ .bus = desc.bus, .gain = desc.gain, .matrix = desc.matrix orelse try ch.Matrix.compile(source, graph.buses[try graph.busIndex(desc.bus)].layout) };
    return result;
}
fn streamSource(ring: *streaming.Ring) streaming.Source {
    return .{ .ring = ring, .identity = .{
        .asset = 1,
        .asset_generation = 1,
        .transport_epoch = 1,
        .stream_generation = ring.generation,
        .profile_id = 1,
        .profile_hash = @splat(0),
        .encoded_hash = @splat(0),
        .start_cursor = ring.start_cursor,
        .start_loop_epoch = ring.start_loop_epoch,
        .frame_count = ring.frames,
        .channels = ring.channels,
        .minimum_playable_frames = 1,
        .loop = ring.loop,
    } };
}
fn splitGraph(layout: ch.ChannelLayout, second_gain: f32) !*bg.Graph {
    return bg.Graph.init(std.testing.allocator, .{
        .buses = &.{ .{ .id = 1, .layout = layout }, .{ .id = 2, .layout = layout, .gain = second_gain }, .{ .id = 3, .layout = layout } },
        .audio_edges = &.{ .{ .id = 1, .source = 1, .destination = 3 }, .{ .id = 2, .source = 2, .destination = 3 } },
        .output_bus = 3,
    }, .{});
}

test "TASK013 legacy capture wrapper preserves exact resident gain arithmetic bytes" {
    var pcm: [12 * 6]f32 = undefined;
    for (&pcm, 0..) |*value, i| value.* = @as(f32, @floatFromInt(i % 13 + 1)) / 113;
    const layers = [_]groups.Layer{
        .{ .samples = &pcm, .layout = ch.surround_5_1, .generation = 1, .gain = 0.137 },
        .{ .samples = &pcm, .layout = ch.surround_5_1, .generation = 1, .gain = 0.271, .required = false },
    };
    const prepared = try groups.Prepared.prepare(.{ .segment = 1, .generation = 1, .layout = ch.surround_5_1, .layers = &layers, .loop = .{ .start = 2, .end = 7 }, .gain = 0.813, .ramp_frames = 7 }, ch.stereo, 48_000);
    var group = groups.MusicVoiceGroup.start(.{ .index = 0, .generation = 1 }, &prepared, 0);
    group.layerGain(0, 0.321, 5);
    group.layers[1].state = .releasing;
    group.layers[1].release_target = .virtual;
    group.layers[1].release_total = 4;
    group.layers[1].release_remaining = 4;
    var cursor: usize = 0;
    var group_gain: f32 = 0;
    var first_gain: f32 = 0.137;
    const group_step: f32 = @as(f32, 0.813) / 7;
    const layer_step: f32 = (0.321 - @as(f32, 0.137)) / 5;
    for (0..13) |frame| {
        var expected = [_]f32{ 0.003, -0.005 };
        var actual = expected;
        for (0..2) |layer| {
            if (layer == 1 and frame >= 4) continue;
            const layer_gain: f32 = if (layer == 0) first_gain else 0.271;
            const release: f32 = if (layer == 1) @as(f32, @floatFromInt(4 - frame)) / 4 else 1;
            const gain = group_gain * layer_gain * @as(f32, 0.713) * release;
            // Independent pre-refactor arithmetic oracle, including per-layer
            // accumulation and destination-major source summation order.
            for (0..2) |o| {
                var sum: f32 = 0;
                for (0..6) |i| sum += pcm[cursor * 6 + i] * prepared.matrix.coefficients[o][i];
                expected[o] += sum * gain;
            }
        }
        group.addFrame(&actual, 0.713);
        try std.testing.expectEqualSlices(u8, std.mem.asBytes(&expected), std.mem.asBytes(&actual));
        if (frame < 5) first_gain = if (frame == 4) 0.321 else first_gain + layer_step;
        if (frame < 7) group_gain = if (frame == 6) 0.813 else group_gain + group_step;
        cursor += 1;
        if (cursor == 7) cursor = 2;
        try std.testing.expectEqual(cursor, group.cursor);
    }
    try std.testing.expectEqual(@as(u64, 13), group.rendered_frames);
}

test "TASK013 canonical resident fanout preserves raw channels and consumes once" {
    for (ch.canonical_layouts) |layout| {
        const graph = try splitGraph(layout, 1);
        defer graph.deinit(std.testing.allocator);
        const binding = try br.Binding.prepare(graph, 1, .{ .music_bus = 1 });
        const mixer = try newMixer(layout);
        defer std.testing.allocator.destroy(mixer);
        try mixer.bindGraphPrepared(&binding);
        var pcm: [4 * 8]f32 = undefined;
        for (0..4) |frame| for (0..layout.count) |c| {
            pcm[frame * layout.count + c] = @as(f32, @floatFromInt(frame * 8 + c + 1)) / 128;
        };
        const layers = [_]groups.Layer{.{ .samples = pcm[0 .. 4 * layout.count], .layout = layout, .generation = 1, .gain = 0.5 }};
        const prepared = try groups.Prepared.prepare(.{ .segment = 10, .generation = 1, .layout = layout, .layers = &layers, .gain = 0.75 }, layout, 48_000);
        const started = mixer.startMusicGroupReserved(&prepared, 0, 1);
        const fanout = try routes(graph, 1, layout, &.{ .{ .bus = 1, .gain = 0.5 }, .{ .bus = 2, .gain = 0.25 } });
        try mixer.setGroupLayerRoutes(started.group, 0, &fanout, 0);
        var output: [4 * 8]f32 = undefined;
        var telemetry: audio.core.TelemetryCounters = .{};
        mixer.render(output[0 .. 4 * layout.count], 4, layout.count, &telemetry);
        for (0..4 * layout.count) |i| try std.testing.expectEqual(pcm[i] * 0.5 * 0.75 * 0.75, output[i]);
        const group = mixer.groupFor(started.group).?;
        try std.testing.expectEqual(@as(u64, 4), group.layers[0].sample_reads);
        try std.testing.expectEqual(@as(u64, 4), group.cursor);
        try std.testing.expectEqual(@as(u64, 4), graph.rendered_frames);
    }
}

test "TASK013 real streaming fanout pause loop and virtual layer share one capture clock" {
    for (ch.canonical_layouts) |layout| {
        var backing: [8 * 8]f32 = undefined;
        var ring: streaming.Ring = .{ .generation = 1, .pcm = backing[0 .. 8 * layout.count], .channels = @intCast(layout.count), .capacity_frames = 8, .start_cursor = 0, .start_loop_epoch = 0, .frames = 4, .loop = .{ .start = 1, .end = 3 } };
        var accepted: [8 * 8]f32 = undefined;
        for (0..8) |ordinal| for (0..layout.count) |c| {
            accepted[ordinal * layout.count + c] = @as(f32, @floatFromInt(ring.coordinate(ordinal).?.cursor * 8 + c + 1)) / 256;
        };
        try ring.publish(accepted[0 .. 8 * layout.count]);
        const virtual_pcm = [_]f32{0} ** (4 * 8);
        const layers = [_]groups.Layer{
            .{ .samples = &.{}, .stream = streamSource(&ring), .layout = layout, .generation = 1 },
            .{ .samples = virtual_pcm[0 .. 4 * layout.count], .layout = layout, .generation = 1, .required = false, .initial_state = .virtual },
        };
        const prepared = try groups.Prepared.prepare(.{ .segment = 1, .generation = 1, .layout = layout, .layers = &layers, .loop = .{ .start = 1, .end = 3 } }, layout, 48_000);
        const graph = try splitGraph(layout, 1);
        defer graph.deinit(std.testing.allocator);
        const binding = try br.Binding.prepare(graph, 1, .{ .music_bus = 1 });
        const mixer = try newMixer(layout);
        defer std.testing.allocator.destroy(mixer);
        try mixer.bindGraphPrepared(&binding);
        const handle = mixer.startMusicGroupReserved(&prepared, 0, 1).group;
        const fanout = try routes(graph, 1, layout, &.{ .{ .bus = 1, .gain = 0.5 }, .{ .bus = 2, .gain = 0.25 } });
        try mixer.setGroupLayerRoutes(handle, 0, &fanout, 0);
        var telemetry: audio.core.TelemetryCounters = .{};
        var frame: [8]f32 = undefined;
        for (0..8) |ordinal| {
            if (ordinal == 2) {
                try mixer.groupFor(handle).?.pause(true);
                mixer.render(frame[0..layout.count], 1, layout.count, &telemetry);
                for (frame[0..layout.count]) |value| try std.testing.expectEqual(@as(f32, 0), value);
                try std.testing.expectEqual(@as(u64, 2), ring.consumed.load(.acquire));
                try mixer.groupFor(handle).?.pause(false);
            }
            mixer.render(frame[0..layout.count], 1, layout.count, &telemetry);
            for (0..layout.count) |c| try std.testing.expectEqual(accepted[ordinal * layout.count + c] * 0.75, frame[c]);
            try std.testing.expectEqual(ordinal + 1, ring.consumed.load(.acquire));
        }
        const group = mixer.groupFor(handle).?;
        try std.testing.expectEqual(@as(u64, 8), group.layers[0].sample_reads);
        try std.testing.expectEqual(@as(u64, 0), group.layers[1].sample_reads);
        try std.testing.expectEqual(ring.coordinate(8).?.cursor, group.cursor);
        try std.testing.expectEqual(ring.coordinate(8).?.loop_epoch, group.loop_epoch);
    }
}

test "TASK013 required failure consumes no original stream and resident emergency keeps canonical layout" {
    var backing_a: [8 * 2]f32 = undefined;
    var backing_b: [8 * 2]f32 = undefined;
    var first: streaming.Ring = .{ .generation = 1, .pcm = &backing_a, .channels = 2, .capacity_frames = 8, .start_cursor = 0, .start_loop_epoch = 0, .frames = 4, .loop = null };
    var failed = first;
    failed.pcm = &backing_b;
    try first.publish(&.{ 0.1, 0.2 });
    const replacement_pcm = [_]f32{ 0.01, 0.02, 0.03, 0.04, 0.05, 0.06 } ** 4;
    const replacement_layers = [_]groups.Layer{.{ .samples = &replacement_pcm, .layout = ch.surround_5_1, .generation = 2 }};
    const emergency = try groups.Prepared.prepare(.{ .segment = 99, .generation = 2, .layout = ch.surround_5_1, .layers = &replacement_layers }, ch.surround_5_1, 48_000);
    const layers = [_]groups.Layer{
        .{ .samples = &.{}, .stream = streamSource(&first), .layout = ch.stereo, .generation = 1 },
        .{ .samples = &.{}, .stream = streamSource(&failed), .layout = ch.stereo, .generation = 1 },
    };
    var prepared = try groups.Prepared.prepare(.{ .segment = 1, .generation = 1, .layout = ch.stereo, .layers = &layers }, ch.surround_5_1, 48_000);
    prepared.emergency = &emergency;
    const graph = try splitGraph(ch.surround_5_1, 1);
    defer graph.deinit(std.testing.allocator);
    const binding = try br.Binding.prepare(graph, 1, .{ .music_bus = 1 });
    const mixer = try newMixer(ch.surround_5_1);
    defer std.testing.allocator.destroy(mixer);
    try mixer.bindGraphPrepared(&binding);
    const handle = mixer.startMusicGroupReserved(&prepared, 0, 1).group;
    const incompatible = try routes(graph, 1, ch.stereo, &.{.{ .bus = 2 }});
    try std.testing.expectError(error.UnsupportedChannelLayout, mixer.setGroupLayerRoutes(handle, 0, &incompatible, 0));
    var telemetry: audio.core.TelemetryCounters = .{};
    var output: [6]f32 = undefined;
    mixer.render(&output, 1, 6, &telemetry);
    try std.testing.expectEqualSlices(f32, replacement_pcm[0..6], &output);
    try std.testing.expectEqual(@as(u64, 0), first.consumed.load(.acquire));
    try std.testing.expectEqual(@as(u64, 0), failed.consumed.load(.acquire));
    const group = mixer.groupFor(handle).?;
    try std.testing.expect(group.degraded);
    try std.testing.expectEqual(@as(u64, 1), group.cursor);
    try std.testing.expectEqual(@as(u64, 1), group.rendered_frames);
    try std.testing.expectEqual(@as(u64, 99), group.segment);
    var captured: groups.CapturedGroupFrame = .{};
    group.captureFrame(&captured);
    try std.testing.expectEqual(@as(u64, 2), captured.generation);
    try std.testing.expectEqual(@as(u64, 99), captured.segment);
    try std.testing.expectEqual(@as(u64, 1), captured.cursor);
    try std.testing.expectEqual(@as(u16, 6), captured.source_layout.count);
}

test "TASK013 source-route crossfade preflight pause and group-slot reuse are bounded" {
    const graph = try splitGraph(ch.mono, 0.25);
    defer graph.deinit(std.testing.allocator);
    var binding = try br.Binding.prepare(graph, 1, .{ .music_bus = 1 });
    binding.defaults[0].transfer_bound = 10;
    binding.metric_bounds[0] = 20;
    binding.detector_dependencies[0] = true;
    const mixer = try newMixer(ch.mono);
    defer std.testing.allocator.destroy(mixer);
    try mixer.bindGraphPrepared(&binding);
    const layers = [_]groups.Layer{.{ .samples = &.{ 0.25, 0.25, 0.25, 0.25 }, .layout = ch.mono, .generation = 1 }};
    const prepared = try groups.Prepared.prepare(.{ .segment = 1, .generation = 1, .layout = ch.mono, .layers = &layers, .loop = .{ .start = 0, .end = 4 } }, ch.mono, 48_000);
    const handle = mixer.startMusicGroupReserved(&prepared, 0, 1).group;
    var destination = try routes(graph, 1, ch.mono, &.{.{ .bus = 2 }});
    destination.transfer_bound = 20;
    try mixer.setGroupLayerRoutes(handle, 0, &destination, 4);
    try std.testing.expectEqual(@as(f64, 20), mixer.groupLayerRouteBound(handle, 0));
    try std.testing.expect(mixer.groupLayerDetectorDependency(handle, 0));
    var telemetry: audio.core.TelemetryCounters = .{};
    var output: [1]f32 = undefined;
    for (0..4) |i| {
        if (i == 1) {
            try std.testing.expectError(error.InvalidState, mixer.setGroupLayerRoutes(handle, 0, &binding.defaults[0], 0));
            try mixer.groupFor(handle).?.pause(true);
            mixer.render(&output, 1, 1, &telemetry);
            try std.testing.expectEqual(@as(f32, 0), output[0]);
            try mixer.groupFor(handle).?.pause(false);
        }
        mixer.render(&output, 1, 1, &telemetry);
        const alpha = @as(f32, @floatFromInt(i + 1)) / 4;
        try std.testing.expectEqual(0.25 * (1 - alpha) + 0.25 * 0.25 * alpha, output[0]);
    }
    try std.testing.expectEqual(@as(u64, 4), mixer.groupFor(handle).?.layers[0].sample_reads);
    var stale = destination;
    stale.graph_generation = 2;
    try std.testing.expectError(error.InvalidArgument, mixer.setGroupLayerRoutes(handle, 0, &stale, 0));
    try std.testing.expectError(error.InvalidState, mixer.unbindGraph());
    mixer.groupFor(handle).?.stop(0);
    mixer.finishStoppedGroup(handle);
    const replacement = mixer.startMusicGroupReserved(&prepared, 0, 2).group;
    try std.testing.expectEqual(handle.index, replacement.index);
    mixer.render(&output, 1, 1, &telemetry);
    try std.testing.expectEqual(@as(f32, 0.25), output[0]);
    // Publication bound includes every future prepared route after slot reuse.
    try std.testing.expectEqual(@as(f64, 20), mixer.groupLayerRouteBound(replacement, 0));
}

test "TASK013 graph legacy adapters preserve scalar gains and real fixed reverb" {
    const graph = try bg.Graph.init(std.testing.allocator, .{
        .buses = &.{ .{ .id = 1, .layout = ch.stereo }, .{ .id = 2, .layout = ch.stereo }, .{ .id = 3, .layout = ch.stereo }, .{ .id = 4, .layout = ch.stereo }, .{ .id = 5, .layout = ch.stereo }, .{ .id = 6, .layout = ch.stereo } },
        .audio_edges = &.{ .{ .id = 1, .source = 1, .destination = 6 }, .{ .id = 2, .source = 2, .destination = 6 }, .{ .id = 3, .source = 3, .destination = 6 }, .{ .id = 4, .source = 4, .destination = 6 }, .{ .id = 5, .source = 5, .destination = 6 } },
        .output_bus = 6,
    }, .{});
    defer graph.deinit(std.testing.allocator);
    const binding = try br.Binding.prepare(graph, 1, .{ .music_bus = 1, .sfx_bus = 2, .legacy_music_bus = 3, .legacy_master_bus = 4, .reverb_bus = 5 });
    const legacy = try newMixer(ch.stereo);
    defer std.testing.allocator.destroy(legacy);
    const routed = try newMixer(ch.stereo);
    defer std.testing.allocator.destroy(routed);
    try routed.bindGraphPrepared(&binding);
    var counters_a: audio.core.TelemetryCounters = .{};
    var counters_b: audio.core.TelemetryCounters = .{};
    for ([_]*mix.Mixer{ legacy, routed }, [_]*audio.core.TelemetryCounters{ &counters_a, &counters_b }) |mixer, telemetry| {
        mixer.setBusGain(.sfx, 0.31);
        mixer.setBusGain(.music, 0.47);
        mixer.setBusGain(.master, 0.53);
        mixer.setEffectBus(.reverb, .{ .return_gain = 0.37, .feedback = 0.4, .crossfeed = 0.1 });
        for ([_]mix.BusId{ .sfx, .music, .master }, 0..) |bus, i| {
            _ = mixer.startSampleVoiceReserved(.{ .samples = &.{ 0.11, 0.07, -0.03 }, .bus = bus, .gain = 0.2 + @as(f32, @floatFromInt(i)) * 0.1, .pan = -0.4 + @as(f32, @floatFromInt(i)) * 0.4, .lowpass_hz = 12_000, .reverb_send = 0.6 }, telemetry);
        }
    }
    const frames = 4200;
    const expected = try std.testing.allocator.alloc(f32, frames * 2);
    defer std.testing.allocator.free(expected);
    const actual = try std.testing.allocator.alloc(f32, frames * 2);
    defer std.testing.allocator.free(actual);
    legacy.render(expected, frames, 2, &counters_a);
    routed.render(actual, frames, 2, &counters_b);
    for (expected, actual) |a, b| try std.testing.expectApproxEqAbs(a, b, 0.0000001);
    try std.testing.expect(actual[4096 * 2] > 0);
    try std.testing.expectEqual(legacy.effectBusSnapshot(), routed.effectBusSnapshot());
    try std.testing.expectEqual(@as(u64, frames), graph.rendered_frames);
}

test "TASK013 missing adapters reject commands and detector edges never carry audio" {
    const graph = try bg.Graph.init(std.testing.allocator, .{
        .buses = &.{
            .{ .id = 1, .layout = ch.mono, .effects = &.{.{ .id = 1, .kind = .{ .compressor = .{ .detector_bus = 2, .preset = .{ .lookahead_frames = 0, .attack_frames = 1, .rms_window_frames = 1, .peak_window_frames = 1 } } } }} },
            .{ .id = 2, .layout = ch.mono },
        },
        .output_bus = 1,
    }, .{});
    defer graph.deinit(std.testing.allocator);
    const binding = try br.Binding.prepare(graph, 1, .{ .music_bus = 1 });
    const mixer = try newMixer(ch.mono);
    defer std.testing.allocator.destroy(mixer);
    try mixer.bindGraphPrepared(&binding);
    var telemetry: audio.core.TelemetryCounters = .{};
    try std.testing.expect(!mixer.canStartLegacyVoice(.sfx, 0));
    try std.testing.expectError(error.UnsupportedChannelLayout, mixer.startSampleVoiceWithHandle(.{ .samples = &.{0.1} }, &telemetry));
    const layers = [_]groups.Layer{
        .{ .samples = &.{ 0.05, 0.05, 0.05, 0.05 }, .layout = ch.mono, .generation = 1 },
        .{ .samples = &.{ 0.9, 0.9, 0.9, 0.9 }, .layout = ch.mono, .generation = 1 },
    };
    const prepared = try groups.Prepared.prepare(.{ .segment = 1, .generation = 1, .layout = ch.mono, .layers = &layers }, ch.mono, 48_000);
    const handle = mixer.startMusicGroupReserved(&prepared, 0, 1).group;
    const detector = try routes(graph, 1, ch.mono, &.{.{ .bus = 2 }});
    try mixer.setGroupLayerRoutes(handle, 1, &detector, 0);
    var output: [4]f32 = undefined;
    mixer.render(&output, 4, 1, &telemetry);
    for (output) |value| try std.testing.expect(value > 0 and value <= 0.05);
    try std.testing.expectEqual(@as(u64, 4), mixer.groupFor(handle).?.layers[1].sample_reads);
    try std.testing.expect(!mixer.canUpdateLegacyVoice(.{ .index = 0, .generation = 0 }, .{ .reverb_send = 1 }));
}

test "TASK013 missing reverb update preflight prevents partial gain mutation" {
    const graph = try splitGraph(ch.stereo, 1);
    defer graph.deinit(std.testing.allocator);
    const binding = try br.Binding.prepare(graph, 1, .{ .music_bus = 1, .sfx_bus = 2 });
    const mixer = try newMixer(ch.stereo);
    defer std.testing.allocator.destroy(mixer);
    try mixer.bindGraphPrepared(&binding);
    var telemetry: audio.core.TelemetryCounters = .{};
    const handle = mixer.startSampleVoiceReserved(.{ .samples = &.{0.2}, .gain = 0.5, .lowpass_hz = 24_000 }, &telemetry);
    try std.testing.expect(!mixer.canUpdateLegacyVoice(handle, .{ .gain = 0, .reverb_send = 1 }));
    try std.testing.expectError(error.UnsupportedChannelLayout, mixer.updateVoice(handle, .{ .gain = 0, .reverb_send = 1 }, 0));
    try std.testing.expect(mixer.canUpdateLegacyVoice(handle, .{ .gain = 0.5 }));
    var output: [2]f32 = undefined;
    mixer.render(&output, 1, 2, &telemetry);
    try std.testing.expectApproxEqAbs(@as(f32, 0.1) * ch.half_power, output[0], 0.0000001);
}

test "TASK013 graph unbind clears fixed reverb tail before legacy resumes" {
    const graph = try splitGraph(ch.stereo, 1);
    defer graph.deinit(std.testing.allocator);
    const binding = try br.Binding.prepare(graph, 1, .{ .music_bus = 1, .sfx_bus = 1, .reverb_bus = 2 });
    const mixer = try newMixer(ch.stereo);
    defer std.testing.allocator.destroy(mixer);
    try mixer.bindGraphPrepared(&binding);
    mixer.setEffectBus(.reverb, .{ .return_gain = 0.7, .feedback = 0.3 });
    var telemetry: audio.core.TelemetryCounters = .{};
    _ = mixer.startSampleVoiceReserved(.{ .samples = &.{0.2}, .gain = 1, .lowpass_hz = 24_000, .reverb_send = 1 }, &telemetry);
    var initial: [2]f32 = undefined;
    mixer.render(&initial, 1, 2, &telemetry);
    try std.testing.expect(initial[0] > 0);
    try std.testing.expect(mixer.effectBusSnapshot().reverb_send_peak > 0);
    const before_rejection = mixer.effectBusSnapshot();
    try std.testing.expectError(error.InvalidState, mixer.unbindGraph());
    try std.testing.expectEqual(before_rejection, mixer.effectBusSnapshot());
    const before_retire = try std.testing.allocator.alloc(f32, 4096 * 2);
    defer std.testing.allocator.free(before_retire);
    mixer.render(before_retire, 4096, 2, &telemetry);
    // Global frame4096 is a genuinely audible wet tail. The rejected unbind
    // must not have erased its buffers; accepted unbind cuts its future echo.
    try std.testing.expect(before_retire[4095 * 2] > 0);
    try mixer.unbindGraph();
    try std.testing.expectEqual(@as(f32, 0.7), mixer.effectBusSnapshot().reverb_return_gain);
    try std.testing.expectEqual(@as(f32, 0.3), mixer.effectBusSnapshot().reverb_feedback);
    const output = try std.testing.allocator.alloc(f32, 4200 * 2);
    defer std.testing.allocator.free(output);
    mixer.render(output, 4200, 2, &telemetry);
    for (output) |sample| try std.testing.expectEqual(@as(f32, 0), sample);
}

test "TASK013 protected capture promotes optional real stream failure without changing legacy mask zero" {
    for (0..3) |mode| {
        var first_backing: [8]f32 = undefined;
        var optional_backing: [8]f32 = undefined;
        var first: streaming.Ring = .{ .generation = 1, .pcm = &first_backing, .channels = 1, .capacity_frames = 8, .start_cursor = 0, .start_loop_epoch = 0, .frames = 4, .loop = null };
        var optional = first;
        optional.pcm = &optional_backing;
        try first.publish(&.{ 0.1, 0.2, 0.3, 0.4 });
        const layers = [_]groups.Layer{
            .{ .samples = &.{}, .stream = streamSource(&first), .layout = ch.mono, .generation = 1 },
            .{ .samples = &.{}, .stream = streamSource(&optional), .layout = ch.mono, .generation = 1, .required = false },
        };
        const emergency_layers = [_]groups.Layer{.{ .samples = &.{0.02}, .layout = ch.mono, .generation = 2 }};
        const emergency = try groups.Prepared.prepare(.{ .segment = 99, .generation = 2, .layout = ch.mono, .layers = &emergency_layers }, ch.mono, 48_000);
        var prepared = try groups.Prepared.prepare(.{ .segment = 1, .generation = 1, .layout = ch.mono, .layers = &layers }, ch.mono, 48_000);
        if (mode == 2) prepared.emergency = &emergency;
        var group = groups.MusicVoiceGroup.start(.{ .index = 0, .generation = 1 }, &prepared, 0);
        var captured: groups.CapturedGroupFrame = .{};
        if (mode == 0) group.captureFrame(&captured) else group.captureFrameProtected(&captured, 2);
        try std.testing.expectEqual(@as(u64, if (mode == 0) 1 else 0), first.consumed.load(.acquire));
        try std.testing.expectEqual(@as(u64, 0), optional.consumed.load(.acquire));
        try std.testing.expectEqual(@as(u16, if (mode == 0) 2 else 0), group.optional_dropped);
        if (mode == 1) {
            try std.testing.expectEqual(@as(u16, 0), captured.valid_layers);
            try std.testing.expectEqual(@as(u64, 0), group.cursor);
            try std.testing.expectEqual(groups.State.finished, group.state);
        } else {
            try std.testing.expectEqual(@as(u16, 1), captured.valid_layers);
            try std.testing.expectEqual(@as(f32, if (mode == 0) 0.1 else 0.02), captured.samples[0][0]);
            try std.testing.expectEqual(@as(u64, 1), group.cursor);
            try std.testing.expectEqual(mode == 2, group.degraded);
        }
    }
}

test "TASK013 direct graph group admission rejects virtual detector inputs" {
    const graph = try bg.Graph.init(std.testing.allocator, .{ .buses = &.{
        .{ .id = 1, .layout = ch.mono },
        .{ .id = 2, .layout = ch.mono, .effects = &.{.{ .id = 10, .kind = .{ .compressor = .{ .detector_bus = 1 } } }} },
    }, .output_bus = 2 }, .{});
    defer graph.deinit(std.testing.allocator);
    const binding = try br.Binding.prepare(graph, 1, .{ .music_bus = 1 });
    const mixer = try newMixer(ch.mono);
    defer std.testing.allocator.destroy(mixer);
    try mixer.bindGraphPrepared(&binding);
    const layers = [_]groups.Layer{.{ .samples = &.{0.1}, .layout = ch.mono, .generation = 1, .required = false, .initial_state = .virtual }};
    const prepared = try groups.Prepared.prepare(.{ .segment = 1, .generation = 1, .layout = ch.mono, .layers = &layers }, ch.mono, 48_000);
    try std.testing.expect(!mixer.canStartGroup(&prepared));
    try std.testing.expectEqual(@as(usize, mix.max_real_voices), mixer.freeVoiceCount());
    try std.testing.expectEqual(@as(u64, 0), graph.rendered_frames);
}
test "TASK013 low-level ordinary voice pressure cannot steal a detector-fed adapter source" {
    const a = std.testing.allocator;
    const graph = try bg.Graph.init(a, .{ .buses = &.{
        .{ .id = 1, .layout = ch.mono },
        .{ .id = 2, .layout = ch.mono, .effects = &.{.{ .id = 1, .kind = .{ .compressor = .{ .detector_bus = 1, .preset = .{ .rms_window_frames = 1, .peak_window_frames = 1, .attack_frames = 0, .lookahead_frames = 0 } } } }} },
    }, .output_bus = 2 }, .{});
    defer graph.deinit(a);
    const binding = try br.Binding.prepare(graph, 1, .{ .music_bus = 2, .sfx_bus = 1 });
    const mixer = try newMixer(ch.mono);
    defer a.destroy(mixer);
    try mixer.bindGraphPrepared(&binding);
    var telemetry: audio.core.TelemetryCounters = .{};
    const samples = [_]f32{0.5} ** 512;
    var handles: [64]mix.VoiceHandle = undefined;
    for (&handles) |*handle| handle.* = try mixer.startSampleVoiceWithHandle(.{ .samples = &samples, .loop = true, .bus = .sfx, .priority = 0.1, .gain = 0.001 }, &telemetry);
    var output: [128]f32 = undefined;
    mixer.renderSpan(&output, 128, 1, &telemetry);
    try std.testing.expect((try graph.compressorSnapshot(1)).detector.rms > 0);
    const before = mixer.voices[handles[0].index].cursor;
    try std.testing.expectError(error.VoiceBudgetExceeded, mixer.startSampleVoiceWithHandle(.{ .samples = &samples, .bus = .sfx, .priority = 100, .gain = 1 }, &telemetry));
    for (handles) |handle| try std.testing.expect(mixer.isVoiceActive(handle));
    try std.testing.expectEqual(@as(u64, 0), telemetry.stolen_voices.load(.monotonic));
    mixer.renderSpan(output[0..1], 1, 1, &telemetry);
    try std.testing.expectEqual(before + 1, mixer.voices[handles[0].index].cursor);
    try std.testing.expect((try graph.compressorSnapshot(1)).detector.rms > 0);
}

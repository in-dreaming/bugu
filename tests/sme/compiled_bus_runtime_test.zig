//! New composition evidence only: genuine Registry producers and serialized
//! MusicBank descriptors are consumed by the production Control/Render path.
//! This does not qualify TASK003 robustness, TASK006, or TASK014 startup policy.
const std = @import("std");
const audio = @import("bugu_audio");
const rt = audio.runtime;
const bank = @import("sme-bank");
const fixture = @import("sme-bus-bank-fixture");
const br = @import("sme-bus-runtime");
const ch = @import("sme-channels");
const scheduler = @import("sme-scheduler");
const a = std.testing.allocator;
const install_frame = 7;
const start_frame = 11;
const stop_frame = start_frame + fixture.segment_frames;
const retire_frame = stop_frame + 20;
const end_frame = retire_frame + 33;
const route_frame = 1210;

fn near(expected: f32, actual: f32) !void {
    try std.testing.expectApproxEqAbs(expected, actual, 0.000004);
}
fn load(layout: ch.ChannelLayout, fold: bool) !bank.MusicBank {
    const source = if (fold) try fixture.stereoSource(a, layout) else try fixture.graphSource(a, layout, .compressor);
    defer a.free(source);
    // The reused fixture registers the genuine media/tempo/selection/transition/
    // static-bus/full-graph producers, then serializes through the normal builder.
    const bytes = try fixture.buildLayoutSource(a, source, layout);
    defer a.free(bytes);
    return bank.MusicBank.load(a, bytes);
}
fn sample(loaded: *const bank.MusicBank, sound_index: usize, frame: usize, channel: usize) f32 {
    const sound = loaded.tables.sounds[sound_index];
    const offset = @as(usize, @intCast(sound.blob_offset)) + (frame * sound.channels + channel) * 4;
    return @bitCast(std.mem.readInt(u32, loaded.tables.blob[offset..][0..4], .little));
}
fn copyPcm(loaded: *const bank.MusicBank, sound_index: usize, mono_channel: bool) ![]f32 {
    const sound = loaded.tables.sounds[sound_index];
    const count: usize = if (mono_channel) 1 else sound.channels;
    const pcm = try a.alloc(f32, @as(usize, @intCast(sound.frames)) * count);
    errdefer a.free(pcm);
    const report = loaded.tables.import_reports[sound.import_report];
    try std.testing.expectEqual(bank.schema.AudioSourceFormat.wav_integer, report.source_format);
    try std.testing.expectEqual(fixture.sample_rate, report.source_sample_rate);
    try std.testing.expectEqual(bank.schema.CodecKind.pcm_f32le, loaded.tables.codecs[sound.codec].kind);
    for (0..@intCast(sound.frames)) |frame| for (0..count) |channel| {
        const value = sample(loaded, sound_index, frame, channel);
        // Independent source-WAV sample oracle, including imported channel order.
        try near(@as(f32, @floatFromInt(fixture.pcm16(fixture.pulses[sound_index], frame, channel))) / 32768, value);
        pcm[frame * count + channel] = value;
    };
    return pcm;
}
fn namedBus(loaded: *const bank.MusicBank, name: []const u8) !u32 {
    const id = try bank.schema.music.hashName(name);
    for (loaded.tables.buses, 0..) |bus, i| if (bus.key.id == id) return @intCast(i);
    return error.MissingFixtureBus;
}
fn write(owned: *const bank.bus_graph_adapter.Owned, name: []const u8, value: f32) !br.Operation {
    const entry = owned.target(try bank.schema.music.hashName(name)) orelse return error.MissingFixtureTarget;
    return .{ .target = .{ .target = entry.target, .value = value } };
}
fn command(phase: u32, frame: u64, payload: rt.ScheduledPayload) rt.ScheduledCommand {
    return .{ .identity = .{
        .command_id = phase + 1,
        .token = .{ .context = @enumFromInt(1), .transport_epoch = @enumFromInt(1), .plan_id = @enumFromInt(1), .plan_epoch = @enumFromInt(1), .phase_id = @enumFromInt(@as(u64, phase) + 1), .asset_generation = @enumFromInt(fixture.generation) },
        .phase_order = phase,
        .execute_frame = frame,
        .group_id = phase + 1,
    }, .payload = payload };
}

const Writes = struct {
    at: u64,
    operations: []const br.Operation,
};
/// Component oracle uses only the independently qualified loaded Graph DSP,
/// imported PCM, and explicit scalar legacy-SFX conversion. It is never bound to
/// a Mixer/RuntimeRenderer. The system under test below has its own prepared DSP.
fn oracle(loaded: *bank.MusicBank, input: ch.ChannelLayout, output: ch.ChannelLayout, pcm: [3][]f32, writes: []const Writes, direct_bus: u32) ![]f32 {
    const owned = &loaded.bus_graph.?;
    const result = try a.alloc(f32, end_frame * output.count);
    errdefer a.free(result);
    @memset(result, 0);
    for (install_frame..retire_frame) |frame| {
        for (writes) |batch| if (frame == batch.at) for (batch.operations) |op| {
            try owned.graph.applyTarget(op.target.target, op.target.value, op.target.ramp_frames);
        };
        try owned.graph.beginFrame();
        if (frame >= start_frame and frame < stop_frame) {
            const cursor = frame - start_frame;
            try owned.graph.addInputFrame(owned.adapter.music_bus, pcm[0][cursor * input.count ..][0..input.count], 1);
            try owned.graph.addInputFrame(if (frame < route_frame) owned.adapter.music_bus else direct_bus, pcm[1][cursor * input.count ..][0..input.count], 1);
            // Ordinary Runtime SFX is mono, hard-left and unfiltered. Its decoded
            // channel-zero PCM is explicitly copied, never interleaved-as-mono.
            // Stereo legacy adapter folds hard-left to mono with half_power and
            // maps it to FL unchanged for stereo/surround output buses.
            var detector: [8]f32 = @splat(0);
            detector[0] = pcm[2][cursor] * (if (input.kind == .mono) ch.half_power else @as(f32, 1));
            try owned.graph.addInputFrame(owned.adapter.sfx_bus.?, detector[0..input.count], 1);
        }
        try owned.graph.processFrame(result[frame * output.count ..][0..output.count]);
    }
    return result;
}

fn verifyReceipts(control: *rt.ControlRuntime, block: scheduler.Handle, commands: []const rt.ScheduledCommand, graph: br.Handle, trace: *rt.MusicGroupTrace) !void {
    const result = (try control.scheduleResult(block)).?;
    try std.testing.expectEqual(commands.len, result.count);
    for (result.receipts[0..result.count], commands) |receipt, cmd| {
        try std.testing.expectEqual(scheduler.trace.Result.success, receipt.result);
        try std.testing.expectEqual(scheduler.trace.Reason.none, receipt.reason);
        try std.testing.expectEqual(cmd.identity.command_id, receipt.command_id);
        try std.testing.expectEqual(cmd.identity.phase_order, receipt.phase_order);
        try std.testing.expectEqual(cmd.identity.execute_frame, receipt.planned_frame);
        try std.testing.expectEqual(cmd.identity.execute_frame, receipt.executed_frame);
        try std.testing.expectEqual(fixture.generation, receipt.asset_generation);
    }
    var events: [10]u16 = @splat(0);
    const manager = control.bus_manager.?;
    const graph_hash = (try manager.get(graph)).content_hash;
    while (trace.pop()) |entry| {
        try entry.validate();
        if (entry != .bus) continue;
        const event = entry.bus;
        const index: usize = @intCast(event.command_id - 1);
        try std.testing.expect(index < commands.len);
        const cmd = commands[index];
        try std.testing.expectEqual(scheduler.trace.Result.success, event.result);
        try std.testing.expectEqual(scheduler.trace.Reason.none, event.reason);
        try std.testing.expectEqual(cmd.identity.execute_frame, event.planned_frame);
        try std.testing.expectEqual(cmd.identity.execute_frame, event.executed_frame);
        try std.testing.expectEqual(cmd.identity.phase_order, event.phase_order);
        try std.testing.expectEqual(fixture.generation, event.asset_generation);
        try std.testing.expectEqual(graph.generation, event.graph_generation);
        try std.testing.expectEqualSlices(u8, &graph_hash, &event.graph_hash);
        try std.testing.expectEqual(events[index], event.operation_index);
        events[index] += 1;
        switch (cmd.payload) {
            .graph_install => try std.testing.expectEqual(scheduler.trace.BusOperation.install, event.operation),
            .graph_retire => try std.testing.expectEqual(scheduler.trace.BusOperation.retire, event.operation),
            .graph_targets => |v| {
                const batch = try manager.batch(v.batch);
                const target = batch.operations[event.operation_index].target;
                try std.testing.expectEqual(scheduler.trace.BusOperation.target, event.operation);
                try std.testing.expectEqual(batch.count, event.operation_count);
                try std.testing.expectEqual(v.batch.generation, event.artifact_generation);
                try std.testing.expectEqualSlices(u8, &batch.content_hash, &event.artifact_hash);
                try std.testing.expectEqual(@as(u32, @bitCast(target.value)), event.value_bits);
                try std.testing.expectEqual(target.ramp_frames, event.ramp_frames);
                const expected_tag: scheduler.trace.BusTarget = switch (target.target) {
                    inline else => |_, tag| @field(scheduler.trace.BusTarget, @tagName(tag)),
                };
                try std.testing.expectEqual(expected_tag, event.target);
                switch (target.target) {
                    .channel_gain => |v2| {
                        try std.testing.expectEqual(v2.bus, event.object);
                        try std.testing.expectEqual(v2.channel, event.auxiliary);
                    },
                    .prepared_route => |v2| {
                        try std.testing.expectEqual(v2.group, event.object);
                        try std.testing.expectEqual(v2.edge, event.auxiliary);
                    },
                    inline else => |id| try std.testing.expectEqual(id, event.object),
                }
            },
            .group_bus_route => |v| {
                const route = try manager.route(v.route);
                try std.testing.expectEqual(scheduler.trace.BusOperation.layer_route, event.operation);
                try std.testing.expectEqual(v.route.generation, event.artifact_generation);
                try std.testing.expectEqualSlices(u8, &route.content_hash, &event.artifact_hash);
                try std.testing.expectEqual(v.group.generation, event.group);
                try std.testing.expectEqual(v.layer, event.layer);
            },
            else => return error.UnexpectedBusTrace,
        }
    }
    for (commands, 0..) |cmd, i| {
        const expected: u16 = switch (cmd.payload) {
            .graph_targets => |v| (try manager.batch(v.batch)).count,
            .graph_install, .graph_retire, .group_bus_route => 1,
            else => 0,
        };
        try std.testing.expectEqual(expected, events[i]);
    }
    try trace.requireComplete();
}

fn run(layout: ch.ChannelLayout, fold: bool, quantum: u32) ![]f32 {
    var loaded = try load(layout, fold);
    var bank_live = true;
    defer if (bank_live) loaded.deinit();
    const output_layout = if (fold) ch.stereo else layout;
    const pcm = [3][]f32{ try copyPcm(&loaded, 0, false), try copyPcm(&loaded, 1, false), try copyPcm(&loaded, 4, true) };
    defer for (pcm) |samples| a.free(samples);
    var owners = [3]rt.SampleOwner{ try rt.SampleOwner.init(pcm[0]), try rt.SampleOwner.init(pcm[1]), try rt.SampleOwner.init(pcm[2]) };
    const control = try rt.ControlRuntime.create(a);
    defer a.destroy(control);
    control.scheduled.asset_generation = loaded.metadata.generation;
    const owned = &loaded.bus_graph.?;
    const adapters = owned.adapter;
    const graph = try control.prepareBusGraph(a, owned.desc, owned.profile, .{
        .music_bus = adapters.music_bus,
        .sfx_bus = adapters.sfx_bus,
        .legacy_music_bus = adapters.legacy_music_bus,
        .legacy_master_bus = adapters.legacy_master_bus,
        .reverb_bus = adapters.reverb_bus,
    });
    const manager = control.bus_manager.?;
    const prepared = try manager.get(graph);
    try std.testing.expect(prepared.graph != owned.graph);
    try std.testing.expectEqualDeep(owned.profile, prepared.catalog.profile);
    try std.testing.expectEqual(owned.report.graph.latency_frames, prepared.catalog.latency_frames);
    try std.testing.expectEqual(@as(u32, 10), prepared.catalog.latency_frames);
    try std.testing.expectEqual(owned.report.graph.state_bytes, manager.dsp_bytes);
    // This coexistence sum is deliberately additive. Manager.dsp_bytes is only
    // Runtime DSP accounting; the bank's separately owned DSP is still live.
    const transient_dsp_bytes = owned.report.graph.state_bytes + manager.dsp_bytes;
    try std.testing.expectEqual(2 * manager.dsp_bytes, transient_dsp_bytes);
    const bank_adapter_bytes = owned.report.owned_bytes;
    try std.testing.expect(bank_adapter_bytes > owned.report.graph.state_bytes);
    if (fold) {
        try std.testing.expectEqual(@as(usize, 1), loaded.tables.graph_matrices.len);
        try std.testing.expectEqualDeep(loaded.tables.graph_matrices[0].coefficients, owned.desc.audio_edges[5].matrix.?.coefficients);
        try std.testing.expectEqualDeep(owned.desc.audio_edges[5].matrix.?, prepared.graph.edges[5].matrix);
    }
    const direct_bus = try namedBus(&loaded, "output");
    const route = try control.prepareBusRoutes(graph, layout, &.{.{ .bus = direct_bus }});
    const first = [_]br.Operation{ try write(owned, "bus_gain", 0.5), try write(owned, "channel_gain", 0.75), try write(owned, "send_gain", 0.75) };
    const second = [_]br.Operation{try write(owned, "prepared_route", 1)};
    const third = [_]br.Operation{ try write(owned, "effect_gain", 0.5), try write(owned, "compressor_threshold_dbfs", -30) };
    const batches = [_]br.BatchHandle{ try control.prepareBusTargetBatch(graph, &first), try control.prepareBusTargetBatch(graph, &second), try control.prepareBusTargetBatch(graph, &third) };
    const segment = loaded.tables.segments[fixture.segment_calm_index];
    const group = try control.prepareMusicGroup(.{
        .segment = segment.key.id,
        .generation = loaded.metadata.generation,
        .layout = layout,
        .loop = .{ .start = segment.loop_start, .end = segment.loop_end },
        .layers = &.{ .{ .owner = &owners[0], .layout = layout, .generation = loaded.metadata.generation }, .{ .owner = &owners[1], .layout = layout, .generation = loaded.metadata.generation } },
    }, output_layout, fixture.sample_rate);
    const dialogue = try control.reserveInstance();
    const commands = [_]rt.ScheduledCommand{
        command(0, install_frame, .{ .graph_install = .{ .graph = graph } }),
        command(1, start_frame, .{ .group_start = .{ .group = group } }),
        command(2, start_frame, .{ .play = .{ .instance = dialogue, .owner = &owners[2], .params = .{ .bus = .sfx, .pan = -1, .lowpass_hz = 24_000 } } }),
        command(3, 490, .{ .graph_targets = .{ .batch = batches[0] } }),
        command(4, 610, .{ .graph_targets = .{ .batch = batches[1] } }),
        command(5, 970, .{ .graph_targets = .{ .batch = batches[2] } }),
        command(6, route_frame, .{ .group_bus_route = .{ .group = group, .layer = 1, .route = route } }),
        command(7, stop_frame, .{ .group_stop = .{ .group = group, .release_frames = 0 } }),
        command(8, retire_frame, .{ .graph_retire = .{ .graph = graph } }),
    };
    const block = try control.prepareSchedule(0, end_frame, &commands);
    try control.submitSchedule(block);
    _ = try control.controlTick(rt.max_control_drain);
    for (&owners) |*owner| {
        owner.retire();
        try std.testing.expect(owner.referenceCount() > 0);
    }
    const expected = try oracle(&loaded, layout, output_layout, pcm, &.{ .{ .at = 490, .operations = &first }, .{ .at = 610, .operations = &second }, .{ .at = 970, .operations = &third } }, direct_bus);
    defer a.free(expected);
    // Destroy all bank-owned descriptor slices, table backing and Graph DSP
    // before creating/rendering the production renderer. PCM copies are pinned.
    loaded.deinit();
    bank_live = false;
    const reused_storage = try a.alloc(u8, bank.bus_graph_adapter.metadata_storage_bytes);
    defer a.free(reused_storage);
    @memset(reused_storage, 0xa5);
    try std.testing.expectEqual(transient_dsp_bytes / 2, manager.dsp_bytes);
    const renderer = try a.create(rt.RuntimeRenderer);
    defer a.destroy(renderer);
    renderer.* = try rt.RuntimeRenderer.initWithLayout(control, fixture.sample_rate, output_layout);
    var trace: rt.MusicGroupTrace = .{};
    renderer.music_trace = &trace;
    var backend = try audio.RuntimeOfflineBackend.init(renderer, quantum, output_layout.count);
    const prefix = try backend.renderFrames(a, start_frame + 1);
    defer a.free(prefix);
    if (!fold) {
        // OfflineBackend may render ahead to fill a whole fixed quantum.
        // Telemetry describes the published Render coordinate, not how many
        // already-buffered output frames the caller has requested so far.
        const observation = try control.busObservation(graph, adapters.music_bus);
        try std.testing.expectEqual(renderer.renderFrame(), observation.frame);
        const snapshot = observation.compressor.?;
        const cursor: usize = @intCast(observation.frame - 1 - start_frame);
        const level = @abs(pcm[2][cursor]) * (if (layout.kind == .mono) ch.half_power else @as(f32, 1));
        const reduction = if (level == 0) 0 else @max(0, 20 * @log10(level) + 24) * 0.75;
        if (quantum == 1) try std.testing.expect(reduction > 6);
        try near(reduction, snapshot.signal_reduction_db);
        try std.testing.expectEqual(@as(u32, 130), snapshot.preset_id);
        try std.testing.expectEqual(@as(u32, 3), snapshot.lookahead_frames);
    }
    const suffix = try backend.renderFrames(a, end_frame - (start_frame + 1));
    defer a.free(suffix);
    const actual = try a.alloc(f32, expected.len);
    errdefer a.free(actual);
    @memcpy(actual[0..prefix.len], prefix);
    @memcpy(actual[prefix.len..], suffix);
    for (expected, actual) |left, right| try near(left, right);
    // Independent scalar baseline before any writes: aligned dry+send is 1.5x.
    // Dialogue controls gain only; it has no audio edge to the output.
    if (!fold) {
        const detector: f32 = 0.25 * (if (layout.kind == .mono) ch.half_power else @as(f32, 1));
        const gain = std.math.pow(f32, 10, -((20 * @log10(detector) + 24) * 0.75) / 20);
        for (0..layout.count) |channel| try near(pcm[0][channel] * gain * 1.5, actual[(start_frame + 10) * layout.count + channel]);
    }
    const observed = try control.musicVoiceObservation(group);
    for (observed.layers[0..2]) |layer| try std.testing.expectEqual(fixture.segment_frames, layer.sample_reads);
    try std.testing.expectEqual(@as(u64, 1), observed.loop_epoch);
    try verifyReceipts(control, block, &commands, graph, &trace);
    const meter = try control.busObservation(graph, direct_bus);
    try std.testing.expectEqual(@as(u64, install_frame), meter.origin);
    try std.testing.expectEqual(@as(u64, retire_frame), meter.frame);
    try std.testing.expectEqual(@as(u32, 10), meter.output_latency);
    try std.testing.expectEqual(@as(u64, 0), meter.invalid_samples);
    try std.testing.expect(renderer.bus_graph == null);
    try std.testing.expectError(error.GraphBusy, control.releaseBusGraph(graph));
    try control.releaseSchedule(block);
    _ = try control.controlTick(rt.max_control_drain);
    try std.testing.expectEqual(@as(u16, 0), prepared.references);
    for (batches) |batch| {
        try std.testing.expectEqual(@as(u16, 0), (try manager.batch(batch)).references);
        try control.releaseBusTargetBatch(batch);
    }
    try std.testing.expectEqual(@as(u16, 0), (try manager.route(route)).references);
    try control.releaseBusRoutes(route);
    try control.releaseMusicGroup(group);
    try control.releaseBusGraph(graph);
    try std.testing.expectEqual(@as(usize, 0), manager.dsp_bytes);
    try control.drainStatus();
    try control.destroy();
    for (&owners) |*owner| {
        try std.testing.expectEqual(@as(u32, 0), owner.referenceCount());
        try std.testing.expect(owner.canDestroy());
    }
    const telemetry = control.telemetry();
    try std.testing.expectEqual(@as(u64, 0), telemetry.live_instances);
    try std.testing.expectEqual(@as(u64, 0), telemetry.render_pins);
    try std.testing.expectEqual(@as(u64, 0), telemetry.snapshot_pins);
    try std.testing.expectEqual(@as(u64, 0), telemetry.completion_overflow);
    if (quantum == 1) std.debug.print("compiled-bus {s} fold={} bank_adapter={} bank_dsp={} runtime_dsp={} coexist_dsp={} pcm_copy={} bytes\n", .{ @tagName(layout.kind), fold, bank_adapter_bytes, transient_dsp_bytes / 2, transient_dsp_bytes / 2, transient_dsp_bytes, (pcm[0].len + pcm[1].len + pcm[2].len) * 4 });
    return actual;
}

test "compiled authored graphs feed production renderer real music ordinary SFX sidechain targets routes and zero lease teardown" {
    for (ch.canonical_layouts) |layout| {
        const reference = try run(layout, false, 1);
        defer a.free(reference);
        const partitioned = try run(layout, false, 127);
        defer a.free(partitioned);
        try std.testing.expectEqualSlices(u8, std.mem.sliceAsBytes(reference), std.mem.sliceAsBytes(partitioned));
    }
}

test "compiled authored 1 2 6 8 channel matrices survive bank destruction before production stereo rendering" {
    for (ch.canonical_layouts) |layout| {
        const reference = try run(layout, true, 1);
        defer a.free(reference);
        const partitioned = try run(layout, true, 257);
        defer a.free(partitioned);
        try std.testing.expectEqualSlices(u8, std.mem.sliceAsBytes(reference), std.mem.sliceAsBytes(partitioned));
    }
}

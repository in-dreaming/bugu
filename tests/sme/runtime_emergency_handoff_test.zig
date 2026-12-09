//! Lower-runtime emergency handoff consumers. Real file-backed encoded media,
//! genuine Worker decode and Render starvation; no fabricated rings/readiness.
//! This is not a public music-owner fallback/binding qualification.
const std = @import("std");
const audio = @import("bugu_audio");
const rt = audio.runtime;
const ch = @import("sme-channels");
const streaming = @import("sme-streaming");
const indexer = @import("sme-stream-index");
const opus = @import("sme-opus");
const fixtures = @import("sme-opus-fixtures");
const compile = @import("sme-layer-span-compile");
const layers = @import("sme-layer-graph-targets");
const a = std.testing.allocator;

fn command(plan: u64, index: u32, frame: u64, payload: rt.ScheduledPayload) rt.ScheduledCommand {
    return .{ .identity = .{ .command_id = index + 1, .token = .{ .context = @enumFromInt(1), .transport_epoch = @enumFromInt(1), .plan_id = @enumFromInt(plan), .plan_epoch = @enumFromInt(1), .phase_id = @enumFromInt(index + 1), .asset_generation = @enumFromInt(1) }, .phase_order = index, .execute_frame = frame, .group_id = index + 1 }, .payload = payload };
}
fn tick(control: *rt.ControlRuntime) !void {
    _ = try control.controlTick(rt.max_control_drain);
}
fn submit(control: *rt.ControlRuntime, commands: []const rt.ScheduledCommand) !rt.scheduler.Handle {
    const block = try control.prepareSchedule(commands[0].identity.execute_frame, commands[commands.len - 1].identity.execute_frame + 1, commands);
    try control.submitSchedule(block);
    try tick(control);
    return block;
}
fn expectExecuted(control: *rt.ControlRuntime, block: rt.scheduler.Handle) !void {
    const result = (try control.scheduleResult(block)).?;
    for (result.receipts[0..result.count]) |receipt| try std.testing.expectEqual(.none, receipt.reason);
}
fn cleanup(control: *rt.ControlRuntime, renderer: *rt.RuntimeRenderer) !void {
    try control.submitShutdown();
    try tick(control);
    var output: [256]f32 = undefined;
    renderer.render(&output, output.len, 1);
    try tick(control);
    try control.destroy();
}
fn decodeResident(encoded: []const u8) ![]f32 {
    var scan = try opus.inspect(a, encoded);
    defer scan.deinit();
    var decoder = try opus.Decoder.prepare(a, scan.info, opus.scanReader(&scan), scan.packets[2].byte_offset);
    defer decoder.deinit();
    const pcm = try a.alloc(f32, @intCast(scan.info.audible_frames * scan.info.channels));
    errdefer a.free(pcm);
    try std.testing.expect((try decoder.decode(pcm)).eos);
    try decoder.validatePayloadToEnd();
    return pcm;
}
const Media = struct {
    temporary: std.testing.TmpDir,
    file_source: streaming.FileSource,
    index: indexer.Index,
    service: *streaming.Service,
    asset: streaming.Asset,
    handle: ?streaming.Handle = null,
    fn create() !*Media {
        const self = try a.create(Media);
        errdefer a.destroy(self);
        self.handle = null;
        const fixture = fixtures.cases[0];
        self.temporary = std.testing.tmpDir(.{});
        errdefer self.temporary.cleanup();
        try self.temporary.dir.writeFile(std.testing.io, .{ .sub_path = "handoff.opus", .data = fixture.encoded });
        const file = try self.temporary.dir.openFile(std.testing.io, "handoff.opus", .{});
        errdefer file.close(std.testing.io);
        self.file_source = .{ .file = file, .io = std.testing.io, .length = fixture.encoded.len };
        self.index = try indexer.build(a, fixture.encoded, .{ .interval_frames = 4800, .target_chunk_bytes = 8192 });
        errdefer self.index.deinit();
        self.service = try streaming.Service.create(a, .{ .max_streams = 4, .job_capacity = 4, .completion_capacity = 4, .ring_frames = 1024, .decode_chunk_frames = 128, .critical_frames = 64, .low_frames = 256, .high_frames = 768, .max_encoded_chunk_bytes = 65536 });
        errdefer self.service.destroy() catch {};
        const index = &self.index;
        try std.testing.expectEqual(@as(u8, 1), index.info.channels);
        try std.testing.expect(index.info.audible_frames >= 2048);
        self.asset = try self.service.prepareAsset(.{ .sound_index = 0, .sound = .{ .key = .{ .id = 11 }, .storage = .streaming, .layout = index.info.layout, .channels = index.info.channels, .channel_mask = index.info.channel_mask, .frames = index.info.audible_frames, .blob_length = fixture.encoded.len, .audio_hash = index.encoded_hash, .chunks = .{ .count = @intCast(index.chunks.len) }, .seeks = .{ .count = @intCast(index.seeks.len) } }, .codec = index.info.codec(@splat(1)), .chunks = index.chunks, .seeks = index.seeks, .source = self.file_source.source() });
        return self;
    }
    fn open(self: *Media) !streaming.Source {
        const handle = try self.service.open(&self.asset, .{ .generation = 1, .transport_epoch = 1, .group = 1, .layer = 500, .deadline_frame = 128 });
        self.handle = handle;
        // Admit precisely four genuine 128-frame completions. Control is not
        // attached to this service, so no implicit refill can mask starvation.
        for (0..4) |i| {
            _ = (try self.service.request(handle)).?;
            _ = (try self.service.workerOne()).?;
            _ = (try self.service.acceptCompleted(.{ .accepted_control_frame = 0, .control_tick = i + 1, .input_order = 0 })).?;
        }
        try std.testing.expectEqual(@as(u64, 512), (try self.service.ringFor(handle)).available());
        return self.service.renderSource(handle);
    }
    fn destroy(self: *Media) !void {
        if (self.handle) |handle| try self.service.close(handle);
        self.asset.retire();
        try std.testing.expect(self.asset.canDestroy());
        try self.service.destroy();
        self.index.deinit();
        self.file_source.file.close(std.testing.io);
        self.temporary.cleanup();
        a.destroy(self);
    }
};

test "lower emergency handoff publishes durable source fact and clears real old route blend before fallback PCM" {
    const media = try Media.create();
    defer media.destroy() catch @panic("emergency media leases did not retire");
    const resident = try decodeResident(fixtures.cases[0].encoded);
    defer a.free(resident);
    try std.testing.expect(resident.len >= 1064);
    var token = rt.SampleOwner.initStreamToken();
    defer token.retire();
    var emergency = try rt.SampleOwner.init(resident);
    defer emergency.retire();
    const control = try rt.ControlRuntime.create(a);
    defer a.destroy(control);
    const renderer = try a.create(rt.RuntimeRenderer);
    defer a.destroy(renderer);
    renderer.* = try rt.RuntimeRenderer.initWithLayout(control, 48000, ch.mono);
    var cleaned = false;
    defer if (!cleaned) cleanup(control, renderer) catch @panic("emergency runtime cleanup failed");
    const group = try control.prepareMusicGroup(.{ .segment = 100, .generation = 1, .layout = ch.mono, .segment_frames = 2048, .layers = &.{.{ .owner = &token, .layout = ch.mono, .generation = 1, .stream = try media.open(), .authored = .{ .layer_id = 500 } }}, .emergency = .{ .segment = 200, .layout = ch.mono, .segment_frames = 64, .layers = &.{.{ .owner = &emergency, .layout = ch.mono, .generation = 1, .asset_frame_origin = 1000 }} } }, ch.mono, 48000);
    try std.testing.expect((try control.musicGroupSourceSwitch(group)) == null);
    const original_source = try control.musicGroupSource(group);
    try std.testing.expectEqual(@as(u64, 1), original_source.source_incarnation);
    try std.testing.expectEqual(@as(u64, 100), original_source.segment);
    try std.testing.expectEqual(@as(u64, 2048), original_source.frames);
    try std.testing.expect(original_source.layers[0].streamed);
    try std.testing.expectEqual(@as(u64, 500), original_source.layers[0].stable_layer_id);
    const graph = try control.prepareBusGraph(a, .{ .buses = &.{ .{ .id = 1, .layout = ch.mono }, .{ .id = 10, .layout = ch.mono }, .{ .id = 20, .layout = ch.mono }, .{ .id = 99, .layout = ch.mono } }, .audio_edges = &.{ .{ .id = 1, .source = 1, .destination = 99 }, .{ .id = 10, .source = 10, .destination = 99 }, .{ .id = 20, .source = 20, .destination = 99 } }, .output_bus = 99 }, .{}, .{ .music_bus = 1 });
    const old_route = try control.prepareBusRoutes(graph, ch.mono, &.{.{ .bus = 10, .gain = 0.25 }});
    const next_route = try control.prepareBusRoutes(graph, ch.mono, &.{.{ .bus = 20, .gain = 0.5 }});
    const batch = try control.prepareBusTargetBatch(graph, &.{.{ .target = .{ .target = .{ .channel_gain = .{ .bus = 10, .channel = 0 } }, .value = 0, .ramp_frames = 1024 } }});
    const started = try submit(control, &.{ command(1, 0, 0, .{ .graph_install = .{ .graph = graph } }), command(1, 1, 0, .{ .group_start = .{ .group = group } }), command(1, 2, 0, .{ .group_bus_route = .{ .group = group, .layer = 0, .route = old_route } }) });
    var prefix: [64]f32 = undefined;
    renderer.render(&prefix, prefix.len, 1);
    try expectExecuted(control, started);
    for (prefix, 0..) |sample, i| try std.testing.expectApproxEqAbs(resident[i] * 0.25, sample, 0.0002);
    try control.releaseSchedule(started);
    const at = try control.earliestPlanFrame();
    try std.testing.expect(at < 512);
    const before = try control.musicVoiceObservation(group);
    const anchor = try control.layerProgramAnchor(group, at, 1, 1, null);
    var compiled = try compile.compile(a, anchor, &.{.{ .ordinal = 0, .stable_layer_id = 500, .from = 1, .to = 0, .duration = .{ .frames = 1024 } }}, null, .{});
    defer compiled.deinit();
    const gain = try control.prepareLayerProgram(a, compiled.desc);
    const changed = try submit(control, &.{ command(2, 0, at, .{ .graph_targets = .{ .batch = batch } }), command(2, 1, at, .{ .group_bus_route = .{ .group = group, .layer = 0, .route = next_route, .ramp_frames = 1024 } }), command(2, 2, at, .{ .group_layer_automation = .{ .group = group, .program = gain } }) });
    // This is legitimately prepared against original incarnation 1, but
    // executes after the unforeseen fallback and must not reroute its new source.
    const stale_writes = try submit(control, &.{command(3, 0, 544, .{ .group_bus_route = .{ .group = group, .layer = 0, .route = old_route } })});
    const usage = try control.busResourceUsage();
    try std.testing.expectError(error.InvalidLayerLane, layers.Binding.prepare(control, .{ .layer_id = 500, .graph = graph, .group = group, .ordinal = 0, .ingress_bus = 10 }));
    const graph_anchor = try control.graphProgramAnchor(group, at, 1, 1, null);
    var failing = std.testing.FailingAllocator.init(a, .{ .fail_index = 0 });
    try std.testing.expectError(error.InvalidLayerLane, control.prepareGraphSourceProgram(failing.allocator(), .{ .graph = graph, .group = group, .ordinal = 0, .stable_layer_id = 500, .anchor = graph_anchor, .duration = .{ .frames = 8 }, .targets = &.{.{ .target = .{ .channel_gain = .{ .bus = 10, .channel = 0 } }, .value = 0 }} }));
    try std.testing.expectEqual(@as(usize, 0), failing.alloc_index);
    try std.testing.expectEqualDeep(usage, try control.busResourceUsage());
    const reads = media.file_source.read_calls;
    var original: [448]f32 = undefined;
    renderer.render(&original, original.len, 1);
    try expectExecuted(control, changed);
    // Independent PCM oracle composes the real M2 source-frame envelope,
    // ingress blend, and graph-frame trim ramp while all three are in flight.
    for (original, 0..) |sample, i| {
        const frame = 64 + i;
        const elapsed: f32 = if (frame < at) 0 else @floatFromInt(frame - at);
        const weight: f32 = if (frame < at) 0 else (elapsed + 1) / 1024;
        const gain_value: f32 = if (frame < at) 1 else 1 - elapsed / 1024;
        const trim: f32 = 1 - weight;
        const routed = 0.25 * (1 - weight) * trim + 0.5 * weight;
        try std.testing.expectApproxEqAbs(resident[frame] * gain_value * routed, sample, 0.0002);
    }
    try std.testing.expect((try control.layerProgramResult(gain)) == null);
    try std.testing.expect((try control.musicGroupSourceSwitch(group)) == null);
    try std.testing.expect((try control.musicGroupTerminal(group)) == null);
    try std.testing.expectError(error.DrainPending, control.releaseLayerProgram(gain));
    var first: [1]f32 = undefined;
    renderer.render(&first, 1, 1); // Actual empty ring at physical frame 512.
    try std.testing.expectApproxEqAbs(resident[1000], first[0], 0.0000001);
    try std.testing.expectEqual(reads, media.file_source.read_calls);
    const switched = (try control.musicGroupSourceSwitch(group)).?;
    const fallback_source = try control.musicGroupSource(group);
    try std.testing.expect(group.eql(fallback_source.group));
    try std.testing.expectEqual(@as(u64, 1), fallback_source.bank_generation);
    try std.testing.expectEqual(@as(u64, 2), fallback_source.source_incarnation);
    try std.testing.expectEqual(@as(u64, 200), fallback_source.segment);
    try std.testing.expectEqual(@as(u64, 64), fallback_source.frames);
    try std.testing.expectEqual(@as(u16, 1), fallback_source.layer_count);
    try std.testing.expect(fallback_source.degraded);
    try std.testing.expect(!fallback_source.layers[0].streamed);
    try std.testing.expectEqual(@as(u64, 1000), fallback_source.layers[0].asset_frame_origin);
    try std.testing.expectError(error.UnsupportedLayerSource, control.layerProgramAnchor(group, try control.earliestPlanFrame(), 1, 1, null));
    // An invalid token must fail at the checked Tick seam, without falling back
    // to the unguarded copied-metadata readers. No live tick is fabricated.
    const invalid_tick: rt.ControlRuntime.TickV1 = .{ .runtime = control, .serial = 0 };
    try std.testing.expectError(error.InvalidState, invalid_tick.musicGroupSourceSwitch(group));
    try std.testing.expectError(error.InvalidState, invalid_tick.musicGroupSource(group));
    try std.testing.expect(group.eql(switched.group));
    try std.testing.expectEqual(@as(u64, 1), switched.bank_generation);
    try std.testing.expectEqual(@as(u64, 100), switched.original_segment);
    try std.testing.expectEqual(@as(u64, 200), switched.emergency_segment);
    try std.testing.expectEqual(@as(u64, 512), switched.frame);
    try std.testing.expectEqual(@as(u64, 512), switched.cursor);
    try std.testing.expectEqual(@as(u64, 0), switched.loop_epoch);
    try std.testing.expectEqual(@as(u16, 0), switched.layer);
    try std.testing.expectEqual(@as(u64, 1), switched.original_source_incarnation);
    try std.testing.expectEqual(@as(u64, 2), switched.source_incarnation);
    try std.testing.expectEqual(before.mutation_epoch, switched.old_mutation_epoch);
    try std.testing.expectEqual(before.mutation_epoch + 1, switched.new_mutation_epoch);
    // Another consumer takes the disposable notification. The one-shot cell is
    // independent of polling and remains readable until the group is released.
    const fault = control.pollStreamFault().?;
    try std.testing.expect(fault.degraded);
    try std.testing.expectEqual(switched.frame, fault.frame);
    try std.testing.expect(control.pollStreamFault() == null);
    try std.testing.expectEqualDeep(switched, (try control.musicGroupSourceSwitch(group)).?);
    const result = (try control.layerProgramResult(gain)).?;
    try std.testing.expectEqual(@as(u16, 1), result.track_count);
    try std.testing.expectEqual(.source_replaced, result.tracks[0].reason);
    try std.testing.expectEqual(switched.frame, result.tracks[0].frame);
    try std.testing.expectEqual(switched.frame, result.release_frontier);
    try std.testing.expect((try control.musicGroupTerminal(group)) == null);
    // The source-switch fact is not a terminal or an ownership-release grant.
    try std.testing.expectError(error.DrainPending, control.releaseMusicGroup(group));
    try std.testing.expectError(error.DrainPending, media.service.close(media.handle.?));
    try control.releaseSchedule(changed);
    try control.releaseLayerProgram(gain);
    var tail: [87]f32 = undefined;
    renderer.render(&tail, tail.len, 1);
    for (tail[0..63], 0..) |sample, i| try std.testing.expectApproxEqAbs(resident[1001 + i], sample, 0.0000001);
    for (tail[63..]) |sample| try std.testing.expectEqual(@as(f32, 0), sample);
    try std.testing.expectEqual(reads, media.file_source.read_calls);
    const stale_result = (try control.scheduleResult(stale_writes)).?;
    try std.testing.expectEqual(@as(usize, 1), stale_result.count);
    for (stale_result.receipts[0..stale_result.count]) |receipt| try std.testing.expectEqual(.stale_epoch, receipt.reason);
    try control.releaseSchedule(stale_writes);
    try std.testing.expectEqual(fallback_source.source_incarnation, (try control.musicGroupSource(group)).source_incarnation);
    const terminal = (try control.musicGroupTerminal(group)).?;
    try std.testing.expectEqual(.natural, terminal.reason);
    try std.testing.expectEqual(@as(u64, 576), terminal.boundary_frame);
    try std.testing.expectEqual(@as(?u64, 575), terminal.last_sample_frame);
    try std.testing.expectEqualDeep(switched, (try control.musicGroupSourceSwitch(group)).?);
    try std.testing.expect(control.pollStreamFault() == null);
    const retire_at = try control.earliestPlanFrame();
    const retired = try submit(control, &.{command(4, 0, retire_at, .{ .graph_retire = .{ .graph = graph } })});
    var scratch: [256]f32 = undefined;
    while (renderer.renderFrame() <= retire_at) {
        const n: u32 = @intCast(@min(scratch.len, retire_at + 1 - renderer.renderFrame()));
        renderer.render(scratch[0..n], n, 1);
    }
    try expectExecuted(control, retired);
    try control.releaseSchedule(retired);
    try tick(control);
    try control.releaseBusTargetBatch(batch);
    try control.releaseBusRoutes(old_route);
    try control.releaseBusRoutes(next_route);
    try control.releaseBusGraph(graph);
    try std.testing.expectEqualDeep(switched, (try control.musicGroupSourceSwitch(group)).?);
    try control.releaseMusicGroup(group);
    try std.testing.expectError(error.StaleInstance, control.musicGroupSourceSwitch(group));
    const replacement = try control.prepareMusicGroup(.{ .segment = 300, .generation = 1, .layout = ch.mono, .segment_frames = 64, .layers = &.{.{ .owner = &emergency, .layout = ch.mono, .generation = 1 }} }, ch.mono, 48000);
    try std.testing.expectEqual(group.index, replacement.index);
    try std.testing.expect(group.generation != replacement.generation);
    try std.testing.expect((try control.musicGroupSourceSwitch(replacement)) == null);
    try std.testing.expectError(error.StaleInstance, control.musicGroupSourceSwitch(group));
    try control.releaseMusicGroup(replacement);
    // Group/schedule and Worker/ring leases retire before the independent
    // immutable snapshot pins. Closing the real source proves that frontier.
    try control.drainStatus();
    try std.testing.expectEqual(@as(u32, 0), control.telemetry().live_instances);
    try std.testing.expectEqual(@as(u32, 0), control.telemetry().render_pins);
    try media.service.close(media.handle.?);
    media.handle = null;
    try std.testing.expectEqual(@as(u32, 1), control.telemetry().snapshot_pins);
    // Host-quiesced destruction releases every old snapshot slot. Keep both
    // owners alive, and disarm failure cleanup before checking final custody.
    try control.destroy();
    cleaned = true;
    try std.testing.expectEqual(@as(u32, 0), control.telemetry().snapshot_pins);
    try std.testing.expectEqual(@as(u32, 0), control.telemetry().render_pins);
    try std.testing.expectEqual(@as(u32, 1), token.referenceCount());
    try std.testing.expectEqual(@as(u32, 1), emergency.referenceCount());
}

test "lower nongraph emergency expands layer count and binds raw gain to the fallback ordinal before stop" {
    const media = try Media.create();
    defer media.destroy() catch @panic("nongraph emergency media leases did not retire");
    const resident = try decodeResident(fixtures.cases[0].encoded);
    defer a.free(resident);
    var token = rt.SampleOwner.initStreamToken();
    defer token.retire();
    var emergency = try rt.SampleOwner.init(resident);
    defer emergency.retire();
    const control = try rt.ControlRuntime.create(a);
    defer a.destroy(control);
    const renderer = try a.create(rt.RuntimeRenderer);
    defer a.destroy(renderer);
    renderer.* = try rt.RuntimeRenderer.initWithLayout(control, 48000, ch.mono);
    var cleaned = false;
    defer if (!cleaned) cleanup(control, renderer) catch @panic("nongraph emergency runtime cleanup failed");
    const group = try control.prepareMusicGroup(.{ .segment = 100, .generation = 1, .layout = ch.mono, .segment_frames = 2048, .layers = &.{.{ .owner = &token, .layout = ch.mono, .generation = 1, .stream = try media.open() }}, .emergency = .{ .segment = 200, .layout = ch.mono, .segment_frames = 2048, .layers = &.{
        .{ .owner = &emergency, .layout = ch.mono, .generation = 1, .asset_frame_origin = 1000, .gain = 0.25, .authored = .{ .layer_id = 501 } },
        .{ .owner = &emergency, .layout = ch.mono, .generation = 1, .asset_frame_origin = 3000, .gain = 0.5, .authored = .{ .layer_id = 502 } },
    } } }, ch.mono, 48000);
    try std.testing.expectEqual(@as(u16, 1), (try control.musicGroupSource(group)).layer_count);
    const started = try submit(control, &.{command(1, 0, 0, .{ .group_start = .{ .group = group } })});
    const stale_gain = try submit(control, &.{command(2, 0, 544, .{ .group_layer_gain = .{ .group = group, .layer = 0, .gain = 0, .ramp_frames = 0 } })});
    const reads = media.file_source.read_calls;
    var first: [513]f32 = undefined;
    renderer.render(&first, first.len, 1);
    try expectExecuted(control, started);
    try control.releaseSchedule(started);
    for (first[0..512], 0..) |sample, i| try std.testing.expectApproxEqAbs(resident[i], sample, 0.0002);
    try std.testing.expectApproxEqAbs(resident[1000] * 0.25 + resident[3000] * 0.5, first[512], 0.0000001);
    const switched = (try control.musicGroupSourceSwitch(group)).?;
    try std.testing.expectEqual(@as(u64, 512), switched.frame);
    const source = try control.musicGroupSource(group);
    try std.testing.expectEqual(@as(u64, 2), source.source_incarnation);
    try std.testing.expectEqual(@as(u64, 200), source.segment);
    try std.testing.expectEqual(@as(u16, 2), source.layer_count);
    try std.testing.expectEqual(@as(u64, 501), source.layers[0].stable_layer_id);
    try std.testing.expectEqual(@as(u64, 502), source.layers[1].stable_layer_id);
    try std.testing.expect(!source.layers[0].streamed and !source.layers[1].streamed);
    const at = try control.earliestPlanFrame();
    try std.testing.expect(at > 544 and at + 64 < 512 + source.frames);
    // Ordinal 1 exists only in the two-layer fallback. Original-source bounds
    // would reject this valid explicit write; ordinal 2 must still reject.
    const invalid = command(3, 0, at, .{ .group_layer_gain = .{ .group = group, .layer = 2, .gain = 0.125, .ramp_frames = 0, .source_incarnation = source.source_incarnation } });
    try std.testing.expectError(error.InvalidArgument, control.prepareSchedule(at, at + 1, &.{invalid}));
    const new_gain = try submit(control, &.{command(3, 0, at, .{ .group_layer_gain = .{ .group = group, .layer = 1, .gain = 0.125, .ramp_frames = 0, .source_incarnation = source.source_incarnation } })});
    const stop_frame = at + 64;
    const stopped = try submit(control, &.{command(4, 0, stop_frame, .{ .group_stop = .{ .group = group, .release_frames = 0 } })});
    const count: u32 = @intCast(stop_frame + 1 - renderer.renderFrame());
    const output = try a.alloc(f32, count);
    defer a.free(output);
    renderer.render(output, count, 1);
    try std.testing.expectEqual(reads, media.file_source.read_calls);
    for (output, 0..) |sample, i| {
        const frame = 513 + i;
        const expected = if (frame >= stop_frame) @as(f32, 0) else resident[1000 + frame - 512] * 0.25 + resident[3000 + frame - 512] * @as(f32, if (frame >= at) 0.125 else 0.5);
        try std.testing.expectApproxEqAbs(expected, sample, 0.0000001);
    }
    const rejected = (try control.scheduleResult(stale_gain)).?;
    try std.testing.expectEqual(@as(usize, 1), rejected.count);
    try std.testing.expectEqual(.stale_epoch, rejected.receipts[0].reason);
    try expectExecuted(control, new_gain);
    try expectExecuted(control, stopped);
    const stop_receipt = (try control.scheduleResult(stopped)).?.receipts[0];
    try std.testing.expectEqual(stop_frame, stop_receipt.executed_frame);
    const terminal = (try control.musicGroupTerminal(group)).?;
    try std.testing.expectEqual(.stopped, terminal.reason);
    try std.testing.expectEqual(stop_frame, terminal.boundary_frame);
    try std.testing.expectEqual(@as(?u64, stop_frame - 1), terminal.last_sample_frame);
    _ = control.pollStreamFault().?;
    try std.testing.expect(control.pollStreamFault() == null);
    try std.testing.expectEqualDeep(switched, (try control.musicGroupSourceSwitch(group)).?);
    try control.releaseSchedule(stale_gain);
    try control.releaseSchedule(new_gain);
    try control.releaseSchedule(stopped);
    try tick(control);
    try control.releaseMusicGroup(group);
    try std.testing.expectError(error.StaleInstance, control.musicGroupSourceSwitch(group));
    try std.testing.expectError(error.StaleInstance, control.musicGroupSource(group));
    // Group/schedule and Worker/ring leases retire before the independent
    // immutable snapshot pins. Closing the real source proves that frontier.
    try control.drainStatus();
    try std.testing.expectEqual(@as(u32, 0), control.telemetry().live_instances);
    try std.testing.expectEqual(@as(u32, 0), control.telemetry().render_pins);
    try media.service.close(media.handle.?);
    media.handle = null;
    try std.testing.expectEqual(@as(u32, 4), control.telemetry().snapshot_pins);
    // Host-quiesced destruction releases every old snapshot slot. Keep both
    // owners alive, and disarm failure cleanup before checking final custody.
    try control.destroy();
    cleaned = true;
    try std.testing.expectEqual(@as(u32, 0), control.telemetry().snapshot_pins);
    try std.testing.expectEqual(@as(u32, 0), control.telemetry().render_pins);
    try std.testing.expectEqual(@as(u32, 1), token.referenceCount());
    try std.testing.expectEqual(@as(u32, 1), emergency.referenceCount());
}

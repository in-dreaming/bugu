//! Newly reconstructed continuity witnesses. Real Opus Service sources feed the
//! same Mixer/graph DSP; no compiler result is asserted by this source file.
const std = @import("std");
const audio = @import("bugu_audio");
const rt = audio.runtime;
const mix = audio.mixer;
const groups = mix.music_group;
const ch = @import("sme-channels");
const bg = @import("sme-bus-graph");
const br = @import("sme-bus-runtime");
const gc = @import("sme-layer-graph-clock");
const gr = @import("sme-graph-clock-runtime");
const layers = @import("sme-layer-graph-targets");
const streaming = @import("sme-streaming");
const opus = @import("sme-opus");
const indexer = @import("sme-stream-index");
const fixtures = @import("sme-opus-fixtures");
const scheduler = @import("sme-scheduler");
const a = std.testing.allocator;
const Media = struct {
    index: indexer.Index,
    asset: streaming.Asset = undefined,
    service: *streaming.Service,
    handles: [4]?streaming.Handle = @splat(null),
    sources: [4]?streaming.Source = @splat(null),
    retained: [4]bool = @splat(false),
    reads: usize = 0,
    sequence: u64 = 1,
    fn read(raw: *anyopaque, offset: u64, destination: []u8) opus.Error!void {
        const self: *Media = @ptrCast(@alignCast(raw));
        self.reads += 1;
        const encoded = fixtures.cases[0].encoded;
        if (offset > encoded.len or destination.len > encoded.len - offset) return error.TruncatedContainer;
        @memcpy(destination, encoded[@intCast(offset)..][0..destination.len]);
    }
    fn create() !*Media {
        const self = try a.create(Media);
        errdefer a.destroy(self);
        var index = try indexer.build(a, fixtures.cases[0].encoded, .{});
        errdefer index.deinit();
        const service = try streaming.Service.create(a, .{ .max_streams = 4, .job_capacity = 4, .completion_capacity = 4, .ring_frames = 1024, .decode_chunk_frames = 128, .critical_frames = 64, .low_frames = 256, .high_frames = 768, .max_encoded_chunk_bytes = 65536 });
        self.* = .{ .index = index, .service = service };
        self.asset = .{ .sound_index = 0, .sound = .{ .key = .{ .id = 11 }, .storage = .streaming, .layout = index.info.layout, .channels = index.info.channels, .channel_mask = index.info.channel_mask, .frames = index.info.audible_frames, .blob_length = fixtures.cases[0].encoded.len, .audio_hash = index.encoded_hash, .chunks = .{ .count = @intCast(index.chunks.len) }, .seeks = .{ .count = @intCast(index.seeks.len) } }, .codec = index.info.codec(@splat(1)), .info = index.info, .chunks = index.chunks, .seeks = index.seeks, .source = .{ .context = self, .length = fixtures.cases[0].encoded.len, .read_at = read } };
        return self;
    }
    fn open(self: *Media, i: usize, epoch: u64, cursor: u64, loop_epoch: u64) !streaming.Source {
        const handle = try self.service.open(&self.asset, .{ .generation = 1, .transport_epoch = epoch, .group = 1, .layer = 500, .start_cursor = 17 + cursor, .loop_epoch = loop_epoch, .loop = .{ .start = 17, .end = 81 } });
        self.handles[i] = handle;
        self.sources[i] = try self.service.renderSource(handle);
        return self.sources[i].?;
    }
    fn fill(self: *Media, i: usize, control: ?*rt.ControlRuntime) !void {
        while (try self.service.request(self.handles[i].?) != null) {
            _ = (try self.service.workerOne()).?;
            if (control) |owner| {
                _ = try owner.controlTick(rt.max_control_drain);
            } else {
                _ = (try self.service.acceptCompleted(.{ .accepted_control_frame = self.sequence * 64, .control_tick = self.sequence, .input_order = 0 })).?;
                self.sequence += 1;
            }
        }
    }
    fn retain(self: *Media, i: usize) !void {
        try self.sources[i].?.retain();
        self.retained[i] = true;
    }
    fn closeSource(self: *Media, i: usize) !void {
        const handle = self.handles[i] orelse return;
        if (self.retained[i]) {
            self.sources[i].?.release();
            self.retained[i] = false;
        }
        try self.service.close(handle);
        self.handles[i] = null;
    }
    fn close(self: *Media) !void {
        for (0..self.handles.len) |i| try self.closeSource(i);
        try self.service.destroy();
        self.asset.retire();
        try std.testing.expect(self.asset.canDestroy());
        self.index.deinit();
        a.destroy(self);
    }
};
const graph_desc: bg.BusGraphDesc = .{ .buses = &.{ .{ .id = 1, .layout = ch.mono, .effects = &.{.{ .id = 11, .kind = .{ .lowpass_hz = 20000 } }} }, .{ .id = 2, .layout = ch.mono } }, .audio_edges = &.{.{ .id = 10, .source = 1, .destination = 2 }}, .output_bus = 2 };
const writes = [_]gc.Write{ .{ .target = .{ .channel_gain = .{ .bus = 1, .channel = 0 } }, .value = 0.25 }, .{ .target = .{ .lowpass_hz = 11 }, .value = 1000 }, .{ .target = .{ .send_gain = 10 }, .value = 0.5 } };
const Rig = struct {
    media: *Media,
    graph: *bg.Graph,
    binding: br.Binding = undefined,
    mixer: *mix.Mixer,
    prepared: groups.Prepared = undefined,
    group: *groups.MusicVoiceGroup = undefined,
    manager: *gr.Manager,
    program: gc.Handle = undefined,
    plan_epoch: std.atomic.Value(u64) = .init(1),
    descs: [2]groups.SourceContinuity = undefined,
    frame: u64 = 0,
    telemetry: audio.core.TelemetryCounters = .{},
    fn create() !*Rig {
        const self = try a.create(Rig);
        errdefer a.destroy(self);
        const media = try Media.create();
        errdefer media.close() catch unreachable;
        const source = try media.open(0, 1, 0, 0);
        try media.fill(0, null);
        try media.retain(0);
        const graph = try bg.Graph.init(a, graph_desc, .{});
        errdefer graph.deinit(a);
        const mixer = try a.create(mix.Mixer);
        errdefer a.destroy(mixer);
        try mixer.initInPlace(48000, ch.mono);
        const manager = try gr.Manager.create(a, @sizeOf([gc.max_programs]?mix.GraphProgramBridge), .{});
        errdefer manager.deinit() catch unreachable;
        self.* = .{ .media = media, .graph = graph, .mixer = mixer, .manager = manager };
        self.prepared = try groups.Prepared.prepare(.{ .segment = 1, .generation = 1, .layout = ch.mono, .segment_frames = 64, .loop = .{ .start = 0, .end = 64 }, .layers = &.{.{ .samples = &.{}, .stream = source, .asset_frame_origin = 17, .layout = ch.mono, .generation = 1, .authored = .{ .layer_id = 500 } }} }, ch.mono, 48000);
        self.binding = try br.Binding.prepare(graph, 1, .{ .music_bus = 1 });
        try mixer.bindGraphPrepared(&self.binding);
        const started = mixer.startMusicGroupReserved(&self.prepared, 0, 7);
        self.group = mixer.groupFor(started.group).?;
        var compiled = try gc.compile(a, .{ .context = 1, .index = 0, .generation = 1 }, .{ .context = 1, .group = .{ .index = 9, .generation = 7 }, .bank_generation = 1, .mutation_epoch = 1, .transport_epoch = 1, .install_frame = 0, .cursor = 0, .loop_epoch = 0, .source_frames = 64, .sample_rate = 48000, .channels = 1, .loop = .{ .start = 0, .end = 64 } }, 0, 500, .{ .frames = 64 }, null, &writes, null, .{}, gc.max_metadata_bytes / 2);
        defer compiled.deinit();
        self.program = try manager.prepare(compiled.desc);
        manager.bindInstall(self.program, .{ .plan_epoch = 1, .admitted_epoch = &self.plan_epoch });
        mixer.installGraphProgram(manager, self.program, self.group, 0);
        return self;
    }
    fn render(self: *Rig) f32 {
        var output: [1]f32 = undefined;
        self.mixer.renderSpanAt(&output, 1, 1, &self.telemetry, self.frame);
        self.frame += 1;
        return output[0];
    }
    fn progress(self: *Rig) *gc.Progress {
        return &(self.manager.get(self.program) catch unreachable).progress;
    }
    fn pause(self: *Rig) !void {
        self.descs[0] = .{ .group = .{ .index = 9, .generation = 7 }, .bank_generation = 1, .old_transport_epoch = 1, .new_transport_epoch = 2, .mutation_epoch = self.group.mutation_epoch, .paused = true, .layer_count = 1 };
        self.descs[0].old_sources[0] = self.group.layers[0].stream().?.identity;
        self.descs[0].old_handles[0] = self.media.handles[0];
        try std.testing.expect(self.group.checkSourceContinuity(&self.descs[0], 1, 0));
        try std.testing.expect(self.mixer.checkGroupGraphContinuity(self.group, &self.descs[0]));
        self.mixer.commitGroupGraphContinuity(self.group, &self.descs[0]);
        _ = self.group.commitSourceContinuity(&self.descs[0], self.frame);
    }
    fn resumeDesc(self: *Rig) !*groups.SourceContinuity {
        const fresh = try self.media.open(1, 3, self.group.cursor, self.group.loop_epoch);
        try self.media.fill(1, null);
        try self.media.retain(1);
        self.descs[1] = .{ .group = .{ .index = 9, .generation = 7 }, .bank_generation = 1, .old_transport_epoch = 2, .new_transport_epoch = 3, .mutation_epoch = self.group.mutation_epoch, .paused = false, .cursor = self.group.cursor, .loop_epoch = self.group.loop_epoch, .layer_count = 1 };
        self.descs[1].old_sources[0] = self.group.layers[0].stream().?.identity;
        self.descs[1].old_handles[0] = self.media.handles[0];
        self.descs[1].sources[0] = fresh;
        self.descs[1].handles[0] = self.media.handles[1];
        return &self.descs[1];
    }
    fn close(self: *Rig) !void {
        self.mixer.detachAllGraphPrograms(.shutdown, self.frame);
        self.group.stop(0);
        self.manager.releaseCommand(self.program, false);
        _ = try self.manager.release(self.program, std.math.maxInt(u64));
        try self.manager.deinit();
        try self.media.close();
        self.graph.deinit(a);
        a.destroy(self.mixer);
        a.destroy(self);
    }
};
fn bits(expected: f32, actual: f32) !void {
    try std.testing.expectEqual(@as(u32, @bitCast(expected)), @as(u32, @bitCast(actual)));
}
fn scalar(start: f32, target: f32, elapsed: u64) f32 {
    if (elapsed == 64) return target;
    const delta: f32 = target - start;
    const scaled: f32 = delta * (@as(f32, @floatFromInt(elapsed)) / 64);
    return std.math.clamp(start + scaled, @min(start, target), @max(start, target));
}

test "graph continuity preserves exact progress and filter trim send PCM through real Opus close and slot reuse" {
    const rig = try Rig.create();
    defer rig.close() catch unreachable;
    for (0..16) |_| _ = rig.render();
    try rig.pause();
    const elapsed = rig.progress().elapsed;
    const held = rig.progress().current[0..3].*;
    for (0..11) |_| _ = rig.render();
    try std.testing.expectEqual(elapsed, rig.progress().elapsed);
    try std.testing.expectEqualSlices(f32, &held, rig.progress().current[0..3]);
    try std.testing.expectEqual(@as(u64, 16), rig.media.sources[0].?.ring.consumed.load(.acquire));
    const desc = try rig.resumeDesc();
    const before = rig.graph.effects[0].state.lowpass.state;
    try std.testing.expect(rig.group.checkSourceContinuity(desc, 2, 0));
    try std.testing.expect(rig.mixer.checkGroupGraphContinuity(rig.group, desc));
    rig.mixer.commitGroupGraphContinuity(rig.group, desc);
    _ = rig.group.commitSourceContinuity(desc, rig.frame);
    try std.testing.expectEqualSlices(f32, &before, &rig.graph.effects[0].state.lowpass.state);
    try std.testing.expectEqual(elapsed, rig.progress().elapsed);
    try std.testing.expectEqual(@as(?u64, 3), rig.mixer.graphProgramTransportEpoch(rig.program));
    var filter = before[0];
    var raw: [1]f32 = undefined;
    for (16..65) |k| {
        try std.testing.expect(rig.group.layers[0].stream().?.ring.peek(17 + rig.group.cursor, rig.group.loop_epoch, &raw));
        const trim = scalar(1, 0.25, k);
        const cutoff = scalar(20000, 1000, k);
        const send = scalar(1, 0.5, k);
        const alpha: f32 = 1 - @exp(-2 * std.math.pi * cutoff / 48000);
        filter = filter + alpha * (raw[0] - filter);
        const wet: f32 = raw[0] + (filter - raw[0]) * 1;
        const trimmed: f32 = wet * trim;
        const sent: f32 = trimmed * send;
        const reads = rig.media.reads;
        try bits(sent, rig.render());
        try std.testing.expectEqual(reads, rig.media.reads);
        if (k == 16) {
            // Direct Render harness has crossed the transfer frontier. Actual
            // Service close/reopen now replaces the old physical incarnation.
            const old = rig.media.handles[0].?;
            try rig.media.closeSource(0);
            const reused = try rig.media.open(2, 9, 0, 0);
            try std.testing.expectEqual(old.index, rig.media.handles[2].?.index);
            try std.testing.expect(reused.identity.stream_generation != old.generation);
        }
    }
    const terminal = (try rig.manager.observe(rig.program, rig.frame)).?;
    try std.testing.expectEqual(gc.Reason.completed, terminal.reason);
    try std.testing.expectEqual(@as(u64, 64), terminal.elapsed_source_frames);
    try std.testing.expectEqual(@as(u32, @bitCast(@as(f32, 0.25))), terminal.value_bits[0]);
    try std.testing.expectEqual(@as(u64, 49), rig.media.sources[1].?.ring.consumed.load(.acquire));
}

test "graph continuity stale physical identity handle epoch and cursor preflight is mutation free" {
    const rig = try Rig.create();
    defer rig.close() catch unreachable;
    for (0..8) |_| _ = rig.render();
    try rig.pause();
    const desc = try rig.resumeDesc();
    const before = rig.progress().current[0..3].*;
    const elapsed = rig.progress().elapsed;
    for (0..5) |kind| {
        var bad = desc.*;
        switch (kind) {
            0 => bad.old_sources[0].?.stream_generation += 1,
            1 => bad.old_transport_epoch += 1,
            2 => bad.cursor += 1,
            3 => bad.sources[0].?.identity.asset += 1,
            4 => bad.old_handles[0].?.generation += 1,
            else => unreachable,
        }
        try std.testing.expect(!rig.mixer.checkGroupGraphContinuity(rig.group, &bad));
        try std.testing.expectEqual(@as(?u64, 2), rig.mixer.graphProgramTransportEpoch(rig.program));
        try std.testing.expectEqual(elapsed, rig.progress().elapsed);
        try std.testing.expectEqualSlices(f32, &before, rig.progress().current[0..3]);
        try std.testing.expect(rig.mixer.graphProgramSourceMatches(rig.program, rig.group));
        try std.testing.expectEqual(@as(u64, 0), rig.media.sources[1].?.ring.consumed.load(.acquire));
    }
}

test "continuity second source acquisition failure rolls back its first pin and permits a real retry" {
    const rig = try Rig.create();
    defer rig.close() catch unreachable;
    for (0..8) |_| _ = rig.render();
    try rig.pause();
    const desc = try rig.resumeDesc();
    rig.media.sources[1].?.release();
    rig.media.retained[1] = false;
    var duplicate = desc.*;
    duplicate.layer_count = 2;
    duplicate.old_sources[1] = duplicate.old_sources[0];
    duplicate.old_handles[1] = duplicate.old_handles[0];
    duplicate.sources[1] = duplicate.sources[0];
    duplicate.handles[1] = duplicate.handles[0];
    var manager: rt.source_continuity.Manager = .{ .allocator = a };
    try std.testing.expectError(error.InvalidState, manager.prepare(duplicate));
    try std.testing.expectEqual(@as(usize, 0), manager.retained());
    try std.testing.expectEqual(@as(u32, 0), rig.media.sources[1].?.ring.references.load(.acquire));
    try std.testing.expectEqual(@as(u32, 1), rig.media.sources[0].?.ring.references.load(.acquire));
    try std.testing.expect(rig.mixer.graphProgramSourceMatches(rig.program, rig.group));
    try rig.media.retain(1);
    try std.testing.expect(rig.group.checkSourceContinuity(desc, 2, 0));
    try std.testing.expect(rig.mixer.checkGroupGraphContinuity(rig.group, desc));
    rig.mixer.commitGroupGraphContinuity(rig.group, desc);
    _ = rig.group.commitSourceContinuity(desc, rig.frame);
    const elapsed = rig.progress().elapsed;
    _ = rig.render();
    try std.testing.expectEqual(elapsed + 1, rig.progress().elapsed);
}

test "graph continuity fixed bridge storage is charged using actual ABI sizes" {
    const bytes = @sizeOf([gc.max_programs]?mix.GraphProgramBridge);
    const manager = try gr.Manager.create(a, bytes, .{});
    defer manager.deinit() catch unreachable;
    try std.testing.expectEqual(@sizeOf(gr.Manager) + bytes, manager.usage().retained_metadata_bytes);
    std.debug.print("GRAPH_CONTINUITY_ABI source={d} bridge={d} bridges={d} manager={d}\n", .{ @sizeOf(mix.GraphProgramSource), @sizeOf(mix.GraphProgramBridge), bytes, @sizeOf(gr.Manager) });
}

fn command(plan: u64, phase: u32, frame: u64, epoch: u64, payload: rt.ScheduledPayload) rt.ScheduledCommand {
    return .{ .identity = .{ .command_id = phase + 1, .token = .{ .context = @enumFromInt(1), .transport_epoch = @enumFromInt(epoch), .plan_id = @enumFromInt(plan), .plan_epoch = @enumFromInt(1), .phase_id = @enumFromInt(phase + 1), .asset_generation = @enumFromInt(1) }, .phase_order = phase, .execute_frame = frame, .group_id = phase + 1 }, .payload = payload };
}
const ScheduledRig = struct {
    media: *Media,
    control: *rt.ControlRuntime,
    renderer: *rt.RuntimeRenderer,
    owner: *rt.SampleOwner,
    group: rt.GroupHandle,
    graph: br.Handle,
    binding: layers.Binding,
    fn create() !ScheduledRig {
        const media = try Media.create();
        const control = try rt.ControlRuntime.create(a);
        try control.attachStreaming(media.service, null);
        const source = try media.open(0, 1, 0, 0);
        try media.fill(0, control);
        const owner = try a.create(rt.SampleOwner);
        owner.* = rt.SampleOwner.initStreamToken();
        const group = try control.prepareMusicGroup(.{ .segment = 1, .generation = 1, .layout = ch.mono, .segment_frames = 64, .loop = .{ .start = 0, .end = 64 }, .layers = &.{.{ .owner = owner, .stream = source, .asset_frame_origin = 17, .layout = ch.mono, .generation = 1, .authored = .{ .layer_id = 500 } }} }, ch.mono, 48000);
        owner.retire();
        const graph = try control.prepareBusGraph(a, .{ .buses = &.{ .{ .id = 1, .layout = ch.mono }, .{ .id = 10, .layout = ch.mono }, .{ .id = 99, .layout = ch.mono } }, .audio_edges = &.{ .{ .id = 1, .source = 1, .destination = 99 }, .{ .id = 101, .source = 10, .destination = 99 } }, .output_bus = 99 }, .{}, .{ .music_bus = 1 });
        const binding = try layers.Binding.prepare(control, .{ .layer_id = 500, .graph = graph, .group = group, .ordinal = 0, .ingress_bus = 10 });
        const renderer = try a.create(rt.RuntimeRenderer);
        renderer.* = try rt.RuntimeRenderer.initWithLayout(control, 48000, ch.mono);
        var self: ScheduledRig = .{ .media = media, .control = control, .renderer = renderer, .owner = owner, .group = group, .graph = graph, .binding = binding };
        const started = try self.submit(&.{ command(1, 0, 0, 1, .{ .graph_install = .{ .graph = graph } }), command(1, 1, 0, 1, .{ .group_start = .{ .group = group } }), command(1, 2, 0, 1, binding.routeCommand()) });
        self.advance(64);
        try self.success(started);
        try control.releaseSchedule(started);
        return self;
    }
    fn submit(self: *ScheduledRig, commands: []const rt.ScheduledCommand) !scheduler.Handle {
        const block = try self.control.prepareSchedule(commands[0].identity.execute_frame, commands[commands.len - 1].identity.execute_frame + 1, commands);
        try self.control.submitSchedule(block);
        _ = try self.control.controlTick(rt.max_control_drain);
        return block;
    }
    fn success(self: *ScheduledRig, block: scheduler.Handle) !void {
        const result = (try self.control.scheduleResult(block)).?;
        for (result.receipts[0..result.count]) |receipt| try std.testing.expectEqual(scheduler.trace.Reason.none, receipt.reason);
    }
    fn advance(self: *ScheduledRig, frame: u64) void {
        var output: [64]f32 = undefined;
        while (self.renderer.renderFrame() < frame) {
            const count: u32 = @intCast(@min(output.len, frame - self.renderer.renderFrame()));
            self.renderer.render(output[0..count], count, 1);
        }
    }
    fn program(self: *ScheduledRig, at: u64, frames: u64, target: f32, previous: ?gc.Handle) !rt.ScheduledPayload {
        const anchor = try self.control.graphProgramAnchor(self.group, at, 1, 1, null);
        return (try self.binding.prepareSourceClock(self.control, a, .{ .channel_trim = &.{.{ .channel = 0, .gain = target }} }, .{ .anchor = anchor, .duration = .{ .frames = frames }, .previous = previous })).?;
    }
    fn close(self: *ScheduledRig) !void {
        try self.control.submitShutdown();
        _ = try self.control.controlTick(rt.max_control_drain);
        self.advance(self.renderer.renderFrame() + 128);
        _ = try self.control.controlTick(rt.max_control_drain);
        for (self.media.handles) |maybe| if (maybe) |handle| try self.media.service.cancel(handle);
        while (try self.media.service.workerOne() != null) _ = try self.control.controlTick(rt.max_control_drain);
        _ = try self.control.controlTick(rt.max_control_drain);
        try self.control.destroy();
        try self.media.close();
        try std.testing.expect(self.owner.canDestroy());
        a.destroy(self.owner);
        a.destroy(self.renderer);
        a.destroy(self.control);
    }
};

test "scheduled graph continuity retains active progress rejects old pending successor and admits new resumed binding" {
    var rig = try ScheduledRig.create();
    defer rig.close() catch unreachable;
    const active_at = try rig.control.earliestPlanFrame();
    const active_payload = try rig.program(active_at, 4096, 0.25, null);
    const active = active_payload.graph_source_program.program;
    const active_block = try rig.submit(&.{command(2, 0, active_at, 1, active_payload)});
    rig.advance(active_at + 64);
    try rig.success(active_block);
    const pause_at = try rig.control.earliestPlanFrame();
    const pending_at = pause_at + 256;
    const pending_payload = try rig.program(pending_at, 8, 0, active);
    const pending = pending_payload.graph_source_program.program;
    const pending_block = try rig.submit(&.{command(3, 0, pending_at, 1, pending_payload)});
    const pause_handle = try rig.control.prepareMusicContinuity(a, .{ .group = rig.group, .paused = true, .next_transport_epoch = 2 });
    const pause_block = try rig.submit(&.{command(4, 0, pause_at, 1, .{ .group_pause = .{ .group = rig.group, .paused = true, .next_transport_epoch = 2, .continuity = pause_handle } })});
    rig.advance(pause_at + 1);
    try rig.success(pause_block);
    const paused = (try rig.control.musicContinuityResult(pause_handle)).?;
    try std.testing.expect(paused.paused);
    try rig.control.releaseSchedule(pause_block);
    // Single test thread has exclusive Render ownership between callbacks.
    // These inspections assert actual state; production Control never reads it.
    const manager = rig.control.graph_clock_manager.?;
    const elapsed = (try manager.get(active)).progress.elapsed;
    const held = (try manager.get(active)).progress.current[0];
    rig.advance(pause_at + 16);
    try std.testing.expectEqual(elapsed, (try manager.get(active)).progress.elapsed);
    try bits(held, try rig.renderer.mixer.graph.?.sourceClockValue(.{ .channel_gain = .{ .bus = 10, .channel = 0 } }));
    const fresh_source = try rig.media.open(1, 3, paused.cursor, paused.loop_epoch);
    try rig.media.fill(1, rig.control);
    const resume_handle = try rig.control.prepareMusicContinuity(a, .{ .group = rig.group, .paused = false, .next_transport_epoch = 3, .expected_pause = paused, .sources = &.{fresh_source} });
    const resume_at = try rig.control.earliestPlanFrame();
    try std.testing.expect(resume_at + 1 < pending_at);
    const resumed_block = try rig.submit(&.{command(5, 0, resume_at, 2, .{ .group_pause = .{ .group = rig.group, .paused = false, .next_transport_epoch = 3, .continuity = resume_handle } })});
    rig.advance(resume_at + 1);
    try rig.success(resumed_block);
    const resumed = (try rig.control.musicContinuityResult(resume_handle)).?;
    try std.testing.expect(!resumed.paused);
    try std.testing.expectEqual(paused.cursor, resumed.cursor);
    try std.testing.expectEqual(paused.loop_epoch, resumed.loop_epoch);
    try std.testing.expectEqual(elapsed + 1, (try manager.get(active)).progress.elapsed);
    try std.testing.expectEqual(@as(?u64, 3), rig.renderer.mixer.graphProgramTransportEpoch(active));
    try rig.control.releaseSchedule(resumed_block);
    _ = try rig.control.controlTick(rt.max_control_drain);
    // The actual acknowledged transfer/frontier owns this close, not a guessed
    // group lifetime or a forged completion. Metadata for the old program lives.
    const old = rig.media.handles[0].?;
    try rig.media.closeSource(0);
    const reused = try rig.media.open(2, 9, 0, 0);
    try std.testing.expectEqual(old.index, rig.media.handles[2].?.index);
    try std.testing.expect(reused.identity.stream_generation != old.generation);
    rig.advance(pending_at + 1);
    const rejected = (try rig.control.scheduleResult(pending_block)).?;
    try std.testing.expectEqual(scheduler.trace.Reason.stale_epoch, rejected.receipts[0].reason);
    try std.testing.expectEqual(gr.State.active, (try manager.get(active)).state.load(.acquire));
    try rig.control.releaseSchedule(pending_block);
    const terminal = (try rig.control.graphProgramResult(pending)).?;
    try std.testing.expectEqual(gc.Reason.install_rejected, terminal.reason);
    try rig.control.releaseGraphSourceProgram(pending);
    const replacement_at = try rig.control.earliestPlanFrame();
    const replacement_payload = try rig.program(replacement_at, 8, 0.75, active);
    const replacement = replacement_payload.graph_source_program.program;
    const admitted = try manager.get(replacement);
    try std.testing.expectEqual(fresh_source.identity.stream_generation, admitted.source_binding.handle.?.generation);
    try std.testing.expect(!std.mem.eql(u8, &(try manager.get(active)).source_binding.hash, &admitted.source_binding.hash));
    const replacement_block = try rig.submit(&.{command(6, 0, replacement_at, 3, replacement_payload)});
    rig.advance(replacement_at);
    const actual_seed = try rig.renderer.mixer.graph.?.sourceClockValue(.{ .channel_gain = .{ .bus = 10, .channel = 0 } });
    const before_capture = try rig.control.musicVoiceObservation(rig.group);
    var raw: [1]f32 = undefined;
    try std.testing.expect(fresh_source.ring.peek(17 + before_capture.cursor, before_capture.loop_epoch, &raw));
    const reads = rig.media.reads;
    var pcm: [1]f32 = undefined;
    rig.renderer.render(&pcm, 1, 1);
    try bits(actual_seed, try rig.renderer.mixer.graph.?.sourceClockValue(.{ .channel_gain = .{ .bus = 10, .channel = 0 } }));
    try bits(raw[0] * actual_seed, pcm[0]);
    try std.testing.expectEqual(reads, rig.media.reads);
    rig.advance(replacement_at + 9);
    try rig.success(replacement_block);
    try std.testing.expectEqual(gc.Reason.superseded, (try rig.control.graphProgramResult(active)).?.reason);
    const completed = (try rig.control.graphProgramResult(replacement)).?;
    try std.testing.expectEqual(gc.Reason.completed, completed.reason);
    try std.testing.expectEqual(@as(u32, @bitCast(@as(f32, 0.75))), completed.value_bits[0]);
    try rig.control.releaseSchedule(active_block);
    try rig.control.releaseGraphSourceProgram(active);
    try rig.control.releaseSchedule(replacement_block);
    try rig.control.releaseGraphSourceProgram(replacement);
}

//! New typed consumers of prepared source windows and the owned TickV1
//! readiness seam. No whole-bank/TASK006 qualification or public streaming claim.
const std = @import("std");
const audio = @import("bugu_audio");
const rt = audio.runtime;
const channels = @import("sme-channels");
const streaming = @import("sme-streaming");
const planner = @import("sme-planner");
const indexer = @import("sme-stream-index");
const fixtures = @import("sme-opus-fixtures");
const f = @import("sme-runtime-v1-fixture");
const a = std.testing.allocator;

fn identity(phase: u32, frame: u64) rt.scheduler.CommandIdentity {
    return .{ .command_id = @as(u64, phase) + 1, .token = .{ .context = @enumFromInt(1), .transport_epoch = @enumFromInt(1), .plan_id = @enumFromInt(1), .plan_epoch = @enumFromInt(1), .phase_id = @enumFromInt(@as(u64, phase) + 1), .asset_generation = @enumFromInt(1) }, .phase_order = phase, .execute_frame = frame, .group_id = @as(u64, phase) + 1 };
}
fn tick(control: *rt.ControlRuntime) !void {
    _ = try control.controlTick(rt.max_control_drain);
}
fn marker(frame: usize, channel: usize, layer: usize) f32 {
    return @as(f32, @floatFromInt(1 + frame * 3 + channel * 5 + layer * 7)) / 4096;
}

test "R14 windows four unequal assets share logical seek loop and exact stereo PCM" {
    const control = try rt.ControlRuntime.create(a);
    defer a.destroy(control);
    const renderer = try a.create(rt.RuntimeRenderer);
    defer a.destroy(renderer);
    renderer.* = try rt.RuntimeRenderer.initWithLayout(control, 48000, channels.stereo);
    var samples: [4][64]f32 = undefined;
    var owners: [4]rt.SampleOwner = undefined;
    var layers: [4]rt.MusicGroupLayer = undefined;
    for (0..4) |i| {
        const frames = 20 + i * 2;
        for (0..frames) |frame| for (0..2) |c| { samples[i][frame * 2 + c] = marker(frame, c, i); };
        owners[i] = try rt.SampleOwner.init(samples[i][0 .. frames * 2]);
        layers[i] = .{ .owner = &owners[i], .layout = channels.stereo, .generation = 1, .asset_frame_origin = 1 + i * 2 };
    }
    const group = try control.prepareMusicGroup(.{ .segment = 11, .generation = 1, .layout = channels.stereo, .layers = &layers, .segment_frames = 8, .start_cursor = 1, .loop = .{ .start = 2, .end = 7 } }, channels.stereo, 48000);
    const commands = [_]rt.ScheduledCommand{
        .{ .identity = identity(0, 1), .payload = .{ .group_start = .{ .group = group } } },
        .{ .identity = identity(1, 5), .payload = .{ .group_seek = .{ .group = group, .cursor = 4 } } },
        .{ .identity = identity(2, 17), .payload = .{ .group_stop = .{ .group = group, .release_frames = 0 } } },
    };
    const block = try control.prepareSchedule(0, 32, &commands);
    try control.submitSchedule(block);
    try tick(control);
    for (&owners) |*owner| owner.retire();
    var output: [64]f32 = undefined;
    renderer.render(&output, 32, 2);
    var cursor: usize = 1;
    var epoch: u64 = 0;
    for (0..32) |frame| {
        if (frame == 5) cursor = 4;
        for (0..2) |c| {
            var expected: f32 = 0;
            if (frame >= 1 and frame < 17) for (0..4) |i| { expected += marker(1 + i * 2 + cursor, c, i); };
            try std.testing.expectEqual(expected, output[frame * 2 + c]);
        }
        if (frame >= 1 and frame < 17) {
            cursor += 1;
            if (cursor == 7) { cursor = 2; epoch += 1; }
        }
    }
    const observed = renderer.musicGroup(group).?.snapshot();
    try std.testing.expectEqual(cursor, observed.cursor);
    try std.testing.expectEqual(epoch, observed.loop_epoch);
    try std.testing.expectEqual(@as(u64, 8), renderer.musicGroup(group).?.frames);
    const result = (try control.scheduleResult(block)).?;
    for (result.receipts[0..result.count], commands) |receipt, command| {
        try std.testing.expectEqual(.none, receipt.reason);
        try std.testing.expectEqual(command.identity.execute_frame, receipt.executed_frame);
    }
    try control.releaseSchedule(block);
    try tick(control);
    try control.releaseMusicGroup(group);
    try control.destroy();
    for (&owners) |*owner| try std.testing.expect(owner.canDestroy());
}

test "R14 windows invalid bounds and overflow reject before leases or generation mutation" {
    const control = try rt.ControlRuntime.create(a);
    defer a.destroy(control);
    var owner = try rt.SampleOwner.init(&.{ 0.1, 0.2, 0.3, 0.4 });
    var layers = [_]rt.MusicGroupLayer{.{ .owner = &owner, .layout = channels.mono, .generation = 1, .asset_frame_origin = 1 }};
    var desc: rt.MusicGroupDesc = .{ .segment = 1, .generation = 1, .layout = channels.mono, .layers = &layers, .segment_frames = 4 };
    try std.testing.expectError(error.InvalidArgument, control.prepareMusicGroup(desc, channels.mono, 48000));
    layers[0].asset_frame_origin = std.math.maxInt(u64);
    try std.testing.expectError(error.InvalidArgument, control.prepareMusicGroup(desc, channels.mono, 48000));
    layers[0].asset_frame_origin = 0;
    desc.segment_frames = 0;
    try std.testing.expectError(error.MisalignedStems, control.prepareMusicGroup(desc, channels.mono, 48000));
    desc.segment_frames = 3;
    desc.start_cursor = 3;
    try std.testing.expectError(error.InvalidArgument, control.prepareMusicGroup(desc, channels.mono, 48000));
    desc.start_cursor = 0;
    desc.loop = .{ .start = 0, .end = 4 };
    try std.testing.expectError(error.InvalidArgument, control.prepareMusicGroup(desc, channels.mono, 48000));
    try std.testing.expectEqual(@as(u32, 1), owner.referenceCount());
    try std.testing.expectEqual(@as(u64, 1), control.next_group_generation);
    try std.testing.expectEqual(@as(u32, 0), control.telemetry().live_instances);
    try std.testing.expectEqual(@as(usize, 0), control.active_count);
    try control.destroy();
    owner.retire();
    try std.testing.expect(owner.canDestroy());
}

fn windowHash(origin: u64, extent: ?u64) ![32]u8 {
    const control = try rt.ControlRuntime.create(a);
    defer a.destroy(control);
    var owner = try rt.SampleOwner.init(&.{ 0.1, 0.1, 0.1, 0.1 });
    const group = try control.prepareMusicGroup(.{ .segment = 1, .generation = 1, .layout = channels.mono, .segment_frames = extent, .layers = &.{.{ .owner = &owner, .layout = channels.mono, .generation = 1, .asset_frame_origin = origin }} }, channels.mono, 48000);
    const hash = control.prepared_groups[group.index].content_hash;
    try control.releaseMusicGroup(group);
    try control.destroy();
    owner.retire();
    try std.testing.expect(owner.canDestroy());
    return hash;
}
test "R14 windows default full extent preserves hash while nondefault origin is bound" {
    const legacy = try windowHash(0, null);
    const explicit_full = try windowHash(0, 4);
    const prefix = try windowHash(0, 2);
    const shifted = try windowHash(1, 2);
    try std.testing.expectEqual(legacy, explicit_full);
    try std.testing.expect(!std.mem.eql(u8, &prefix, &shifted));
    try std.testing.expect(!std.mem.eql(u8, &legacy, &prefix));
}

const Media = struct {
    temporary: std.testing.TmpDir,
    file_source: streaming.FileSource,
    index: indexer.Index,
    service: *streaming.Service,
    asset: streaming.Asset,
    fn create() !*Media {
        const self = try a.create(Media);
        errdefer a.destroy(self);
        const fixture = fixtures.cases[0];
        self.temporary = std.testing.tmpDir(.{});
        errdefer self.temporary.cleanup();
        try self.temporary.dir.writeFile(std.testing.io, .{ .sub_path = "window.opus", .data = fixture.encoded });
        const file = try self.temporary.dir.openFile(std.testing.io, "window.opus", .{});
        errdefer file.close(std.testing.io);
        self.file_source = .{ .file = file, .io = std.testing.io, .length = fixture.encoded.len };
        self.index = try indexer.build(a, fixture.encoded, .{ .interval_frames = 4800, .target_chunk_bytes = 8192 });
        errdefer self.index.deinit();
        self.service = try streaming.Service.create(a, .{ .max_streams = 4, .job_capacity = 4, .completion_capacity = 4, .ring_frames = 1024, .decode_chunk_frames = 128, .critical_frames = 64, .low_frames = 256, .high_frames = 768, .max_encoded_chunk_bytes = 65536 });
        errdefer self.service.destroy() catch {};
        const index = &self.index;
        self.asset = try self.service.prepareAsset(.{ .sound_index = 0, .sound = .{ .key = .{ .id = 11 }, .storage = .streaming, .layout = index.info.layout, .channels = index.info.channels, .channel_mask = index.info.channel_mask, .frames = index.info.audible_frames, .blob_length = fixture.encoded.len, .audio_hash = index.encoded_hash, .chunks = .{ .count = @intCast(index.chunks.len) }, .seeks = .{ .count = @intCast(index.seeks.len) } }, .codec = index.info.codec(@splat(1)), .chunks = index.chunks, .seeks = index.seeks, .source = self.file_source.source() });
        return self;
    }
    fn destroy(self: *Media) !void {
        self.asset.retire();
        try std.testing.expect(self.asset.canDestroy());
        try self.service.destroy();
        self.index.deinit();
        self.file_source.file.close(std.testing.io);
        self.temporary.cleanup();
        a.destroy(self);
    }
    fn open(self: *Media, layer: u64, origin: u64, start: u64, loop: ?streaming.Loop) !streaming.Handle {
        return self.service.open(&self.asset, .{ .generation = 1, .transport_epoch = 1, .group = 1, .layer = layer, .start_cursor = origin + start, .loop = loop, .deadline_frame = 128 });
    }
    fn fill(self: *Media, control: *rt.ControlRuntime, handle: streaming.Handle) !void {
        while (try self.service.request(handle) != null) {
            try std.testing.expect(try self.service.workerOne() != null);
            try tick(control);
        }
    }
};
fn oracle(frame: usize) f32 {
    return @bitCast(std.mem.readInt(u32, fixtures.cases[0].oracle[frame * 4 ..][0..4], .little));
}

test "R14 windows authentic file stream maps loop readiness peek and whole source lifetime" {
    const media = try Media.create();
    defer media.destroy() catch |err| { std.debug.print("source-window fixture cleanup retained resources: {t}\n", .{err}); };
    const control = try rt.ControlRuntime.create(a);
    defer a.destroy(control);
    try control.attachStreaming(media.service, null);
    const renderer = try a.create(rt.RuntimeRenderer);
    defer a.destroy(renderer);
    renderer.* = try rt.RuntimeRenderer.initWithLayout(control, 48000, channels.mono);
    const origin: u64 = 17017;
    const handle = try media.open(31, origin, 40, .{ .start = origin + 32, .end = origin + 192 });
    const source = try media.service.renderSource(handle);
    try std.testing.expectEqual(media.asset.sound.frames, source.identity.frame_count);
    var owner = rt.SampleOwner.initStreamToken();
    const group = try control.prepareMusicGroup(.{ .segment = 1, .generation = 1, .layout = channels.mono, .segment_frames = 256, .start_cursor = 40, .loop = .{ .start = 32, .end = 192 }, .layers = &.{.{ .owner = &owner, .layout = channels.mono, .generation = 1, .asset_frame_origin = origin, .stream = source }} }, channels.mono, 48000);
    const prepared = &control.prepared_groups[group.index].prepared;
    try std.testing.expect(!prepared.minimumPlayable(40, 0));
    try std.testing.expectError(error.DrainPending, media.service.close(handle));
    try media.fill(control, handle);
    const observed = try control.streamReadiness(handle, 1, 1);
    try std.testing.expectEqual(origin + 40, observed.payload.readiness_snapshot.facts.pcm_start);
    try std.testing.expectEqual(origin + 192, observed.payload.readiness_snapshot.facts.pcm_end);
    // Accepted worker PCM remains gated until the actual renderer sees it.
    try std.testing.expect(!prepared.minimumPlayable(40, 0));
    const commands = [_]rt.ScheduledCommand{
        .{ .identity = identity(0, 128), .payload = .{ .group_start = .{ .group = group } } },
        .{ .identity = identity(1, 448), .payload = .{ .group_stop = .{ .group = group, .release_frames = 0 } } },
    };
    const block = try control.prepareSchedule(0, 512, &commands);
    try control.submitSchedule(block);
    try tick(control);
    media.asset.retire();
    owner.retire();
    try std.testing.expect(!media.asset.canDestroy());
    const reads = media.file_source.read_calls;
    var output: [512]f32 = undefined;
    renderer.render(&output, 512, 1);
    try std.testing.expectEqual(reads, media.file_source.read_calls);
    var cursor: usize = 40;
    var epoch: u64 = 0;
    for (output, 0..) |sample, frame| {
        if (frame >= 128 and frame < 448) {
            try std.testing.expectApproxEqAbs(oracle(@intCast(origin + cursor)), sample, 0.0002);
            cursor += 1;
            if (cursor == 192) { cursor = 32; epoch += 1; }
        } else try std.testing.expectEqual(@as(f32, 0), sample);
    }
    try std.testing.expectEqual(cursor, renderer.musicGroup(group).?.cursor);
    try std.testing.expectEqual(epoch, renderer.musicGroup(group).?.loop_epoch);
    try std.testing.expectEqual(@as(u64, 320), source.ring.consumed.load(.acquire));
    try std.testing.expectError(error.InvalidState, renderer.musicGroup(group).?.seek(42));
    _ = (try control.scheduleResult(block)).?;
    try control.releaseSchedule(block);
    try tick(control);
    try control.releaseMusicGroup(group);
    try media.service.close(handle);
    try std.testing.expect(!source.validate());
    try std.testing.expect(media.asset.canDestroy());
    try control.destroy();
    try std.testing.expect(owner.canDestroy());
}

test "R14 windows stream identity rejects unshifted start and loop without taking leases" {
    const media = try Media.create();
    defer media.destroy() catch |err| { std.debug.print("source-window fixture cleanup retained resources: {t}\n", .{err}); };
    const control = try rt.ControlRuntime.create(a);
    defer a.destroy(control);
    const handle = try media.open(31, 0, 0, .{ .start = 0, .end = 100 });
    const source = try media.service.renderSource(handle);
    var owner = rt.SampleOwner.initStreamToken();
    var desc: rt.MusicGroupDesc = .{ .segment = 1, .generation = 1, .layout = channels.mono, .segment_frames = 100, .loop = .{ .start = 0, .end = 100 }, .layers = &.{.{ .owner = &owner, .layout = channels.mono, .generation = 1, .asset_frame_origin = 1, .stream = source }} };
    try std.testing.expectError(error.InvalidArgument, control.prepareMusicGroup(desc, channels.mono, 48000));
    desc.layers = &.{.{ .owner = &owner, .layout = channels.mono, .generation = 1, .stream = source }};
    desc.loop = .{ .start = 0, .end = 99 };
    try std.testing.expectError(error.InvalidArgument, control.prepareMusicGroup(desc, channels.mono, 48000));
    try std.testing.expectEqual(@as(u32, 0), source.ring.references.load(.acquire));
    try std.testing.expectEqual(@as(u32, 1), owner.referenceCount());
    try std.testing.expectEqual(@as(u32, 0), control.telemetry().live_instances);
    try media.service.close(handle);
    try control.destroy();
    owner.retire();
    try std.testing.expect(owner.canDestroy());
}

const ReadinessProbe = struct {
    run: *f.Run,
    bindings: []const planner.StreamBinding,
    snapshot: *planner.ReadinessSnapshot,
    advance_between: bool = false,
    calls: usize = 0,
    scope: ?rt.ControlRuntime.TickV1 = null,
    failure: ?anyerror = null,
    pub fn readinessService(self: *@This()) !*streaming.Service { return self.scope.?.readinessService(); }
    pub fn streamReadiness(self: *@This(), handle: streaming.Handle, context: u64, epoch: u64) !audio.music.trace.Input {
        if (self.advance_between and self.calls == 1) {
            const pcm = try self.run.render(256);
            a.free(pcm);
        }
        self.calls += 1;
        return self.scope.?.streamReadiness(handle, context, epoch);
    }
    fn foreign(scope: rt.ControlRuntime.TickV1, handle: streaming.Handle, failed: *bool) void {
        _ = scope.streamReadiness(handle, 1, 1) catch |err| { failed.* = err == error.InvalidState; return; };
    }
    fn check(self: *@This()) !void {
        self.scope = self.run.owner.tick_scope.?;
        self.calls = 0;
        try std.testing.expectError(error.ConcurrentControl, self.run.control.streamReadiness(self.bindings[0].handle, 1, 1));
        var rejected = false;
        const thread = try std.Thread.spawn(.{}, foreign, .{ self.scope.?, self.bindings[0].handle, &rejected });
        thread.join();
        try std.testing.expect(rejected);
        if (self.advance_between) {
            try std.testing.expectError(error.InvalidState, self.snapshot.collectTick(self, self.bindings, 1, 1));
            try std.testing.expect(!self.snapshot.complete);
            try std.testing.expectEqual(@as(u16, 1), self.snapshot.count);
        } else {
            try self.snapshot.collectTick(self.scope.?, self.bindings, 1, 1);
            try std.testing.expect(self.snapshot.complete);
            try std.testing.expectEqual(@as(u16, 2), self.snapshot.count);
            for (self.snapshot.observations[0..2], self.bindings) |input, binding| {
                try std.testing.expectEqual(binding.source_cursor, input.payload.readiness_snapshot.facts.pcm_start);
                try std.testing.expectEqual(self.run.control.tick_v1.frame, input.position.accepted_control_frame);
            }
        }
    }
    fn call(raw: *anyopaque, stage: audio.music.MusicRuntime.TickStage) void {
        const self: *@This() = @ptrCast(@alignCast(raw));
        if (stage == .after_prepare) self.check() catch |err| { self.failure = err; };
    }
};

test "R14 owned readiness rejects stale foreign and changing frontier without mixing frames" {
    const media = try Media.create();
    defer media.destroy() catch |err| { std.debug.print("source-window fixture cleanup retained resources: {t}\n", .{err}); };
    const run = try f.Run.create(.{ .control_driver = .integrated });
    defer run.finish() catch |err| { std.debug.print("source-window owner cleanup retained resources: {t}\n", .{err}); };
    try run.control.attachStreaming(media.service, null);
    const first = try media.open(31, 1000, 10, null);
    defer media.service.close(first) catch unreachable;
    const second = try media.open(32, 2000, 20, null);
    defer media.service.close(second) catch unreachable;
    const bindings = [_]planner.StreamBinding{
        .{ .sound = 11, .layer = 31, .segment = 1, .cue = 1, .source_cursor = 1010, .handle = first },
        .{ .sound = 11, .layer = 32, .segment = 1, .cue = 1, .source_cursor = 2020, .handle = second },
    };
    const snapshot = try a.create(planner.ReadinessSnapshot);
    defer a.destroy(snapshot);
    snapshot.* = .{};
    var probe: ReadinessProbe = .{ .run = run, .bindings = &bindings, .snapshot = snapshot, .advance_between = true };
    run.owner.test_tick_hook = .{ .context = &probe, .call = ReadinessProbe.call };
    defer run.owner.test_tick_hook = null;
    try run.pump();
    if (probe.failure) |err| return err;
    try std.testing.expectEqual(@as(u64, 0), snapshot.observations[0].position.accepted_control_frame);
    try std.testing.expectEqual(@as(u64, 256), run.renderer.renderFrame());
    const stale = probe.scope.?;
    const order = run.control.stream_input_order;
    try std.testing.expectError(error.InvalidState, stale.streamReadiness(first, 1, 1));
    try std.testing.expectEqual(order, run.control.stream_input_order);
    probe.advance_between = false;
    try run.pump();
    if (probe.failure) |err| return err;
    try std.testing.expectEqual(@as(u64, 256), snapshot.observations[0].position.accepted_control_frame);
    try std.testing.expect(!snapshot.observations[0].payload.readiness_snapshot.expected.ready);
    try std.testing.expect(!snapshot.observations[1].payload.readiness_snapshot.expected.ready);
    try std.testing.expect(snapshot.observations[1].position.input_order > snapshot.observations[0].position.input_order);
    try std.testing.expectError(error.InvalidState, snapshot.collectTick(stale, &bindings, 1, 1));
    try std.testing.expect(!snapshot.complete);
}

fn renderUntil(renderer: *rt.RuntimeRenderer, end: u64) void {
    var output: [256]f32 = undefined;
    while (renderer.renderFrame() < end) {
        const count: u32 = @intCast(@min(output.len, end - renderer.renderFrame()));
        renderer.render(output[0..count], count, 1);
    }
}
fn submitOne(control: *rt.ControlRuntime, plan: u64, frame: u64, payload: rt.ScheduledPayload) !rt.scheduler.Handle {
    var id = identity(0, frame);
    id.token.plan_id = @enumFromInt(plan);
    const block = try control.prepareSchedule(frame, frame + 1, &.{.{ .identity = id, .payload = payload }});
    try control.submitSchedule(block);
    try tick(control);
    return block;
}

test "R14 windows virtual replacement keeps logical ticket and translates genuine stream generation" {
    const media = try Media.create();
    defer media.destroy() catch |err| { std.debug.print("source-window fixture cleanup retained resources: {t}\n", .{err}); };
    const control = try rt.ControlRuntime.create(a);
    defer a.destroy(control);
    try control.attachStreaming(media.service, null);
    try control.admitVoiceCapacity(rt.virtual_voice.releasePlatform(), rt.virtual_voice.releaseProfile());
    const renderer = try a.create(rt.RuntimeRenderer);
    defer a.destroy(renderer);
    renderer.* = try rt.RuntimeRenderer.initWithLayout(control, 48000, channels.mono);
    const origin: u64 = 17017;
    const initial = try media.open(31, origin, 0, .{ .start = origin, .end = origin + 256 });
    var owner = rt.SampleOwner.initStreamToken();
    const group = try control.prepareMusicGroup(.{ .segment = 1, .generation = 1, .layout = channels.mono, .segment_frames = 256, .loop = .{ .start = 0, .end = 256 }, .layers = &.{.{ .owner = &owner, .layout = channels.mono, .generation = 1, .asset_frame_origin = origin, .stream = try media.service.renderSource(initial), .required = false, .initial_state = .virtual, .authored = .{ .layer_id = 31 } }} }, channels.mono, 48000);
    const start = try submitOne(control, 1, 0, .{ .group_start = .{ .group = group } });
    // Respect the existing voice-policy hold using actual silent virtual render.
    renderUntil(renderer, rt.virtual_voice.releaseProfile().minimum_hold_frames);
    try control.releaseSchedule(start);
    const cancelled = try control.beginMusicRealize(group, 0, &media.asset);
    try std.testing.expectEqual(origin + cancelled.ticket.cursor, (try media.service.openOptions(cancelled.stream)).start_cursor);
    try std.testing.expect((try control.cancelMusicRealize(cancelled, null)) == null);
    try media.service.close(cancelled.stream);
    const fresh = try control.beginMusicRealize(group, 0, &media.asset);
    const replacement = try media.service.renderSource(fresh.stream);
    try std.testing.expectEqual(media.asset.sound.frames, replacement.identity.frame_count);
    try std.testing.expectEqual(origin, replacement.identity.loop.?.start);
    try std.testing.expectEqual(origin + 256, replacement.identity.loop.?.end);
    try std.testing.expectEqual(origin + fresh.ticket.cursor, replacement.identity.start_cursor);
    try std.testing.expectEqual(fresh.ticket.loop_epoch, replacement.identity.start_loop_epoch);
    try media.fill(control, fresh.stream);
    const edit = try control.prepareMusicRealize(fresh, 1, 1);
    const realization = try submitOne(control, 2, fresh.ticket.realize_frame, .{ .group_layer = .{ .group = group, .change = edit } });
    renderUntil(renderer, fresh.ticket.realize_frame);
    const reads = media.file_source.read_calls;
    for (0..64) |i| {
        var sample: [1]f32 = undefined;
        renderer.render(&sample, 1, 1);
        const logical = (fresh.ticket.cursor + i) % 256;
        try std.testing.expectApproxEqAbs(oracle(@intCast(origin + logical)), sample[0], 0.0002);
        const observed = try control.musicVoiceObservation(group);
        const coordinate = replacement.ring.coordinate(replacement.ring.consumed.load(.acquire)).?;
        try std.testing.expectEqual(origin + observed.cursor, coordinate.cursor);
        try std.testing.expectEqual(observed.loop_epoch, coordinate.loop_epoch);
    }
    try std.testing.expectEqual(reads, media.file_source.read_calls);
    try control.releaseSchedule(realization);
    const stop_frame = try control.earliestPlanFrame();
    const stop = try submitOne(control, 3, stop_frame, .{ .group_stop = .{ .group = group, .release_frames = 0 } });
    renderUntil(renderer, stop_frame + 1);
    try tick(control);
    try control.releaseSchedule(stop);
    try control.releaseMusicGroup(group);
    try media.service.close(fresh.stream);
    try media.service.close(initial);
    owner.retire();
    try control.destroy();
    try std.testing.expect(owner.canDestroy());
}

test "R14 windows resident emergency reads its own explicit extent and origin" {
    const media = try Media.create();
    defer media.destroy() catch |err| { std.debug.print("source-window fixture cleanup retained resources: {t}\n", .{err}); };
    const control = try rt.ControlRuntime.create(a);
    defer a.destroy(control);
    try control.attachStreaming(media.service, null);
    const renderer = try a.create(rt.RuntimeRenderer);
    defer a.destroy(renderer);
    renderer.* = try rt.RuntimeRenderer.initWithLayout(control, 48000, channels.mono);
    const handle = try media.open(31, 1000, 0, null);
    var token = rt.SampleOwner.initStreamToken();
    var emergency = try rt.SampleOwner.init(&.{ 0.7, 0.6, 0.1, 0.2, 0.3, 0.4, 0.8 });
    const group = try control.prepareMusicGroup(.{ .segment = 1, .generation = 1, .layout = channels.mono, .segment_frames = 256, .layers = &.{.{ .owner = &token, .layout = channels.mono, .generation = 1, .asset_frame_origin = 1000, .stream = try media.service.renderSource(handle) }}, .emergency = .{ .segment = 2, .layout = channels.mono, .segment_frames = 4, .layers = &.{.{ .owner = &emergency, .layout = channels.mono, .generation = 1, .asset_frame_origin = 2 }} } }, channels.mono, 48000);
    // One actual 128-frame decode admits the start. With no refill, the
    // longer group window reaches a real underrun and takes its resident leaf.
    _ = (try media.service.request(handle)).?;
    _ = (try media.service.workerOne()).?;
    try tick(control);
    const start = try submitOne(control, 1, 128, .{ .group_start = .{ .group = group } });
    const reads = media.file_source.read_calls;
    var output: [512]f32 = undefined;
    renderer.render(&output, 512, 1);
    try std.testing.expectEqual(reads, media.file_source.read_calls);
    for (output, 0..) |sample, frame| {
        if (frame >= 128 and frame < 256) {
            try std.testing.expectApproxEqAbs(oracle(1000 + frame - 128), sample, 0.0002);
        } else if (frame >= 256 and frame < 260) {
            const expected = [_]f32{ 0.1, 0.2, 0.3, 0.4 };
            try std.testing.expectEqual(expected[frame - 256], sample);
        } else try std.testing.expectEqual(@as(f32, 0), sample);
    }
    const actual = renderer.musicGroup(group).?;
    try std.testing.expect(actual.degraded);
    try std.testing.expectEqual(@as(?u64, 256), actual.underrun_frame);
    try std.testing.expectEqual(@as(u64, 2), actual.segment);
    try std.testing.expectEqual(rt.music_group.State.finished, actual.state);
    try control.releaseSchedule(start);
    try tick(control);
    try control.releaseMusicGroup(group);
    try media.service.close(handle);
    try control.destroy();
    token.retire();
    emergency.retire();
    try std.testing.expect(token.canDestroy() and emergency.canDestroy());
}

test "R14 windows detector start validates translated asset readiness and consumes exact extent" {
    const media = try Media.create();
    defer media.destroy() catch |err| { std.debug.print("source-window fixture cleanup retained resources: {t}\n", .{err}); };
    const control = try rt.ControlRuntime.create(a);
    defer a.destroy(control);
    try control.attachStreaming(media.service, null);
    const renderer = try a.create(rt.RuntimeRenderer);
    defer a.destroy(renderer);
    renderer.* = try rt.RuntimeRenderer.initWithLayout(control, 48000, channels.mono);
    const graph = try control.prepareBusGraph(a, .{ .buses = &.{
        .{ .id = 1, .layout = channels.mono },
        .{ .id = 2, .layout = channels.mono, .effects = &.{.{ .id = 10, .kind = .{ .compressor = .{ .detector_bus = 1, .preset = .{ .lookahead_frames = 0 } } } }} },
    }, .audio_edges = &.{.{ .id = 1, .source = 1, .destination = 2 }}, .output_bus = 2 }, .{}, .{ .music_bus = 1 });
    const origin: u64 = 17017;
    const handle = try media.open(31, origin, 0, null);
    const source = try media.service.renderSource(handle);
    var token = rt.SampleOwner.initStreamToken();
    const group = try control.prepareMusicGroup(.{ .segment = 1, .generation = 1, .layout = channels.mono, .segment_frames = 64, .layers = &.{.{ .owner = &token, .layout = channels.mono, .generation = 1, .asset_frame_origin = origin, .stream = source }} }, channels.mono, 48000);
    token.retire();
    try media.fill(control, handle);
    const commands = [_]rt.ScheduledCommand{
        .{ .identity = identity(0, 0), .payload = .{ .graph_install = .{ .graph = graph } } },
        .{ .identity = identity(1, 128), .payload = .{ .group_start = .{ .group = group } } },
        .{ .identity = identity(2, 192), .payload = .{ .group_stop = .{ .group = group, .release_frames = 0 } } },
        .{ .identity = identity(3, 224), .payload = .{ .graph_retire = .{ .graph = graph } } },
    };
    const block = try control.prepareSchedule(0, 256, &commands);
    try control.submitSchedule(block);
    try tick(control);
    const reads = media.file_source.read_calls;
    var output: [128]f32 = undefined;
    renderer.render(&output, 128, 1);
    const prepared = &control.prepared_groups[group.index].prepared;
    const translated_ready = prepared.minimumPlayable(0, 0);
    const mixer_ready = renderer.mixer.canStartGroup(prepared);
    renderer.render(&output, 128, 1);
    const result = (try control.scheduleResult(block)).?;
    const graph_reason = result.receipts[0].reason;
    const start_reason = result.receipts[1].reason;
    const consumed = source.ring.consumed.load(.acquire);
    const logical_cursor = renderer.musicGroup(group).?.cursor;
    var audible = false;
    for (output[0..64]) |sample| audible = audible or @abs(sample) > 0.000001;
    const no_render_reads = reads == media.file_source.read_calls;
    // Cleanup precedes assertions so a real failure does not get masked by a
    // deferred lease-retirement assertion.
    try control.releaseSchedule(block);
    try control.submitShutdown();
    try tick(control);
    renderer.render(&output, 128, 1);
    try tick(control);
    try control.destroy();
    try media.service.close(handle);
    try std.testing.expect(token.canDestroy());
    try std.testing.expectEqual(rt.scheduler.trace.Reason.none, graph_reason);
    try std.testing.expect(translated_ready);
    try std.testing.expect(no_render_reads);
    try std.testing.expectEqual(rt.scheduler.trace.Reason.none, start_reason);
    try std.testing.expect(mixer_ready);
    try std.testing.expectEqual(@as(u64, 64), consumed);
    try std.testing.expectEqual(@as(u64, 64), logical_cursor);
    try std.testing.expect(audible);
}

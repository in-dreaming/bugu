const std = @import("std");
const voice = @import("sme-virtual-voice");
test "TASK006 actual Platform binding and full voice profile canonical identity" {
    const p = voice.releaseProfile();
    const platform = voice.releasePlatform();
    const admitted = try voice.admitWithPlatform(platform, p);
    try std.testing.expectEqualSlices(u8, &p.hash(), &admitted.hash);
    try std.testing.expectError(error.ProfileMismatch, voice.admitWithPlatform(platform, null));
    var changed = platform;
    changed.max_grid_entries -= 1;
    try std.testing.expectError(error.ProfileMismatch, voice.admitWithPlatform(changed, p));
    inline for (@typeInfo(voice.VoiceCapacityProfile).@"struct".fields) |field| {
        var modified = p;
        if (@TypeOf(@field(modified, field.name)) == [32]u8) @field(modified, field.name)[0] ^= 1 else @field(modified, field.name) += 1;
        try std.testing.expect(!std.mem.eql(u8, &p.hash(), &modified.hash()));
    }
}
test "TASK006 deterministic priority and protected minimum fail closed" {
    var p = voice.releaseProfile();
    p.max_real_voices = 2;
    p.max_stingers = 1;
    p.max_virtual_voices = 1;
    const candidates = [_]voice.Candidate{
        .{ .authored = .{ .layer_id = 4 }, .state = .real, .audibility_q24 = voice.amplitude_one },
        .{ .authored = .{ .layer_id = 2 }, .state = .real, .audibility_q24 = voice.amplitude_one },
        .{ .authored = .{ .layer_id = 3 }, .state = .real, .audibility_q24 = voice.amplitude_one },
        .{ .authored = .{ .layer_id = 1, .protection = .base }, .state = .real, .audibility_q24 = 0, .required = true },
    };
    const plan = try voice.plan(p, 4800, &candidates, 0);
    try std.testing.expectEqual(@as(u16, 2), plan.real);
    try std.testing.expectEqual(voice.State.real, plan.decisions[0].to);
    try std.testing.expectEqual(@as(u64, 2), plan.decisions[1].layer_id);
    try std.testing.expectEqual(voice.State.virtual, plan.decisions[2].to);
    try std.testing.expectEqual(voice.State.stolen, plan.decisions[3].to);
    const held = try voice.plan(p, 1, &candidates, 0);
    try std.testing.expectEqual(voice.Reason.required_minimum, held.failure.?.reason);
}
test "TASK006 integer audibility window and loop prediction" {
    const p = voice.releaseProfile();
    var metric: voice.Audibility = .{};
    try std.testing.expectEqual(voice.amplitude_one, try metric.sample(p, 0, 1, 1, 1, 1));
    try std.testing.expectEqual(voice.amplitude_one / 2, try metric.sample(p, 1200, 0, 1, 1, 1));
    const position = try voice.predict(23, 7, 100, .{ .start = 10, .end = 90 }, 100 * 192000);
    try std.testing.expectEqual(@as(u64, 23), position.cursor);
    try std.testing.expectEqual(@as(u64, 240007), position.loop_epoch);
}

const audio = @import("bugu_audio");
const runtime = audio.runtime;
const channels = @import("sme-channels");
const scheduler = @import("sme-scheduler");
fn command(plan_id: u64, frame: u64, payload: runtime.ScheduledPayload) runtime.ScheduledCommand {
    return .{ .identity = .{ .command_id = plan_id, .token = .{ .context = @enumFromInt(1), .transport_epoch = @enumFromInt(1), .plan_id = @enumFromInt(plan_id), .plan_epoch = @enumFromInt(1), .phase_id = @enumFromInt(1), .asset_generation = @enumFromInt(1) }, .phase_order = 0, .execute_frame = frame, .group_id = plan_id }, .payload = payload };
}
fn tick(control: *runtime.ControlRuntime) !void {
    _ = try control.controlTick(runtime.max_control_drain);
}
fn schedule(control: *runtime.ControlRuntime, plan_id: u64, frame: u64, payload: runtime.ScheduledPayload) !scheduler.Handle {
    const block = try control.prepareSchedule(frame, frame + 64, &.{command(plan_id, frame, payload)});
    try control.submitSchedule(block);
    try tick(control);
    return block;
}
fn acknowledge(control: *runtime.ControlRuntime, block: scheduler.Handle) !void {
    const result = (try control.scheduleResult(block)).?;
    try std.testing.expectEqual(scheduler.trace.Reason.none, result.receipts[0].reason);
    try control.releaseSchedule(block);
    try tick(control);
}
fn renderTo(renderer: *runtime.RuntimeRenderer, target: u64) void {
    var output: [256]f32 = undefined;
    while (renderer.renderFrame() < target) {
        const count: u32 = @intCast(@min(256, target - renderer.renderFrame()));
        renderer.render(output[0..count], count, 1);
    }
}
test "TASK006 production virtual resident advances automation and exact cursor without sample reads" {
    const allocator = std.testing.allocator;
    const control = try runtime.ControlRuntime.create(allocator);
    defer allocator.destroy(control);
    try control.admitVoiceCapacity(voice.releasePlatform(), voice.releaseProfile());
    var owner = try runtime.SampleOwner.init(&.{ 0.1, 0.2, 0.3, 0.4 });
    const group = try control.prepareMusicGroup(.{ .segment = 1, .generation = 1, .layout = channels.mono, .loop = .{ .start = 0, .end = 4 }, .layers = &.{.{ .owner = &owner, .layout = channels.mono, .generation = 1, .required = false, .initial_state = .virtual, .authored = .{ .layer_id = 101 } }} }, channels.mono, 48000);
    owner.retire();
    const renderer = try allocator.create(runtime.RuntimeRenderer);
    defer allocator.destroy(renderer);
    renderer.* = try runtime.RuntimeRenderer.initWithLayout(control, 48000, channels.mono);
    const start = try schedule(control, 1, 0, .{ .group_start = .{ .group = group } });
    renderTo(renderer, 4800);
    try acknowledge(control, start);
    const initial = try control.musicVoiceObservation(group);
    try std.testing.expectEqual(@as(u64, 1200), initial.loop_epoch);
    try std.testing.expectEqual(@as(u64, 0), initial.layers[0].sample_reads);
    const gain = try schedule(control, 2, 6848, .{ .group_layer_gain = .{ .group = group, .layer = 0, .gain = 0.5, .ramp_frames = 64 } });
    renderTo(renderer, 6912);
    try acknowledge(control, gain);
    try std.testing.expectEqual(@as(f32, 0.5), (try control.musicVoiceObservation(group)).layers[0].gain);
    const change = try control.prepareMusicLayerState(group, 0, .real, 9001);
    const realize = try schedule(control, 3, 9001, .{ .group_layer = .{ .group = group, .change = change } });
    renderTo(renderer, 9001);
    var output: [8]f32 = undefined;
    renderer.render(&output, 8, 1);
    for (output, 0..) |sample, i| try std.testing.expectApproxEqAbs(owner.samples[(9001 + i) % 4] * 0.5, sample, 0.000001);
    try acknowledge(control, realize);
    try std.testing.expectEqual(@as(u64, 8), (try control.musicVoiceObservation(group)).layers[0].sample_reads);
    const stop = try schedule(control, 4, 11100, .{ .group_stop = .{ .group = group, .release_frames = 0 } });
    renderTo(renderer, 11101);
    try acknowledge(control, stop);
    try control.releaseMusicGroup(group);
    try control.destroy();
    try std.testing.expect(owner.canDestroy());
}

const streaming = @import("sme-streaming");
const opus = @import("sme-opus");
const indexer = @import("sme-stream-index");
fn streamProfile() streaming.StreamCapacityProfile {
    return .{ .max_streams = 4, .job_capacity = 4, .completion_capacity = 4, .ring_frames = 1024, .decode_chunk_frames = 128, .critical_frames = 64, .low_frames = 256, .high_frames = 768, .max_encoded_chunk_bytes = 65536 };
}
fn supply(control: *runtime.ControlRuntime, service: *streaming.Service, handle: streaming.Handle, count: usize) !void {
    for (0..count) |_| {
        _ = (try service.request(handle)).?;
        _ = (try service.workerOne()).?;
        try tick(control);
    }
}
fn oracleWindow(encoded: []const u8, target: u64, frames: usize, output: []f32) !void {
    const allocator = std.testing.allocator;
    var scan = try opus.inspect(allocator, encoded);
    defer scan.deinit();
    var decoder = try opus.Decoder.prepare(allocator, scan.info, opus.scanReader(&scan), scan.packets[2].byte_offset);
    defer decoder.deinit();
    var scratch: [480 * 8]f32 = undefined;
    var position: u64 = 0;
    var written: usize = 0;
    while (written < frames) {
        const count: usize = @intCast(@min(480, scan.info.audible_frames - position));
        const decoded = try decoder.decode(scratch[0 .. count * scan.info.channels]);
        _ = decoded;
        for (0..count) |i| {
            if (position + i >= target) {
                @memcpy(output[written * scan.info.channels ..][0..scan.info.channels], scratch[i * scan.info.channels ..][0..scan.info.channels]);
                written += 1;
                if (written == frames) break;
            }
        }
        position += count;
        if (position == scan.info.audible_frames and written < frames) {
            decoder.deinit();
            decoder = try opus.Decoder.prepare(allocator, scan.info, opus.scanReader(&scan), scan.packets[2].byte_offset);
            position = 0;
            // Remaining output is the start of the next logical loop.
            while (written < frames) {
                const n: usize = @min(480, frames - written);
                _ = try decoder.decode(output[written * scan.info.channels ..][0 .. n * scan.info.channels]);
                written += n;
            }
        }
    }
}
test "TASK006 real long file Opus remains virtual 100 bars then exact future realization through loop and ring wrap" {
    const allocator = std.testing.allocator;
    const frames: u64 = 699_051;
    const count_channels: usize = 6;
    const virtual_frames: u64 = 100 * 4 * 48_000 * 60 / 120;
    try std.testing.expect(frames * count_channels * 4 > voice.releaseProfile().segment_resident_limit_bytes);
    var encoder = try opus.Encoder.prepare(allocator, .surround_5_1);
    defer encoder.deinit();
    var pcm: [480 * count_channels]f32 = undefined;
    var at: usize = 0;
    while (at < frames) {
        const count = @min(480, frames - at);
        for (0..count) |f| for (0..count_channels) |c| {
            pcm[f * count_channels + c] = @as(f32, @floatFromInt(@as(i32, @intCast((at + f) % (211 + 13 * c))) - @as(i32, @intCast((211 + 13 * c) / 2)))) / 8192;
        };
        try encoder.encode(pcm[0 .. count * count_channels]);
        at += count;
    }
    var encoded = try encoder.finalize();
    defer encoded.deinit();
    var index = try indexer.build(allocator, encoded.bytes, .{ .interval_frames = 4800, .target_chunk_bytes = 8192 });
    defer index.deinit();
    var temp = std.testing.tmpDir(.{});
    defer temp.cleanup();
    try temp.dir.writeFile(std.testing.io, .{ .sub_path = "virtual-long.opus", .data = encoded.bytes });
    const file = try temp.dir.openFile(std.testing.io, "virtual-long.opus", .{});
    defer file.close(std.testing.io);
    var file_source: streaming.FileSource = .{ .file = file, .io = std.testing.io, .length = encoded.bytes.len };
    const service = try streaming.Service.create(allocator, streamProfile());
    defer service.destroy() catch unreachable;
    var media = try service.prepareAsset(.{ .sound_index = 0, .sound = .{ .key = .{ .id = 11 }, .storage = .streaming, .layout = index.info.layout, .channels = index.info.channels, .channel_mask = index.info.channel_mask, .frames = frames, .blob_length = encoded.bytes.len, .audio_hash = index.encoded_hash, .chunks = .{ .count = @intCast(index.chunks.len) }, .seeks = .{ .count = @intCast(index.seeks.len) } }, .codec = index.info.codec(@splat(1)), .chunks = index.chunks, .seeks = index.seeks, .source = file_source.source() });
    const control = try runtime.ControlRuntime.create(allocator);
    defer allocator.destroy(control);
    var inputs: runtime.StreamingInputRing = .{};
    try control.attachStreaming(service, &inputs);
    try control.admitVoiceCapacity(voice.releasePlatform(), voice.releaseProfile());
    const initial_cursor = (frames - ((virtual_frames + voice.releaseProfile().realize_lead_frames) % frames) + frames - 128) % frames;
    const initial = try service.open(&media, .{ .generation = 1, .transport_epoch = 1, .group = 1, .layer = 101, .start_cursor = initial_cursor, .loop = .{ .start = 0, .end = frames }, .priority = .optional });
    var owner = runtime.SampleOwner.initStreamToken();
    const group = try control.prepareMusicGroup(.{ .segment = 1, .generation = 1, .layout = channels.surround_5_1, .start_cursor = initial_cursor, .loop = .{ .start = 0, .end = frames }, .layers = &.{.{ .owner = &owner, .layout = channels.surround_5_1, .generation = 1, .stream = try service.renderSource(initial), .required = false, .initial_state = .virtual, .authored = .{ .layer_id = 101 } }} }, channels.surround_5_1, 48000);
    owner.retire();
    const renderer = try allocator.create(runtime.RuntimeRenderer);
    defer allocator.destroy(renderer);
    renderer.* = try runtime.RuntimeRenderer.initWithLayout(control, 48000, channels.surround_5_1);
    const start = try schedule(control, 1, 0, .{ .group_start = .{ .group = group } });
    const reads_before = file_source.read_calls;
    var output: [256 * count_channels]f32 = undefined;
    while (renderer.renderFrame() < virtual_frames) {
        const n: u32 = @intCast(@min(256, virtual_frames - renderer.renderFrame()));
        renderer.render(output[0 .. n * count_channels], n, count_channels);
        for (output[0 .. n * count_channels]) |sample| try std.testing.expectEqual(@as(f32, 0), sample);
    }
    try acknowledge(control, start);
    try std.testing.expectEqual(reads_before, file_source.read_calls);
    const observed = try control.musicVoiceObservation(group);
    try std.testing.expectEqual(@as(u64, 0), observed.layers[0].sample_reads);
    try std.testing.expect(observed.loop_epoch > 0);
    const ranked = try control.planMusicVoiceBudget();
    try std.testing.expectEqual(voice.State.real, ranked.decisions[0].to);
    try std.testing.expectEqual(group.generation, ranked.decisions[0].instance_id);
    const realization = try control.beginMusicRealize(group, 0, &media);
    try std.testing.expectEqual(frames - 128, realization.ticket.cursor);
    try supply(control, service, realization.stream, 6);
    const change = try control.prepareMusicRealize(realization, 1, 1);
    const block = try schedule(control, 2, realization.ticket.realize_frame, .{ .group_layer = .{ .group = group, .change = change } });
    while (renderer.renderFrame() < realization.ticket.realize_frame) {
        const n: u32 = @intCast(@min(256, realization.ticket.realize_frame - renderer.renderFrame()));
        renderer.render(output[0 .. n * count_channels], n, count_channels);
    }
    var expected: [2048 * count_channels]f32 = undefined;
    try oracleWindow(encoded.bytes, realization.ticket.cursor, 2048, &expected);
    for (0..2048) |sample_frame| {
        renderer.render(output[0..count_channels], 1, count_channels);
        for (output[0..count_channels], expected[sample_frame * count_channels ..][0..count_channels]) |actual, wanted| try std.testing.expectApproxEqAbs(wanted, actual, 0.0002);
        const current = try control.musicVoiceObservation(group);
        const consumed = try service.ringFor(realization.stream);
        const coordinate = consumed.coordinate(consumed.consumed.load(.acquire)).?;
        try std.testing.expectEqual(coordinate.cursor, current.cursor);
        try std.testing.expectEqual(coordinate.loop_epoch, current.loop_epoch);
        if ((sample_frame + 1) % 128 == 0) {
            try tick(control);
            try supply(control, service, realization.stream, 1);
        }
    }
    try acknowledge(control, block);
    try std.testing.expectEqual(@as(u64, 2048), (try control.musicVoiceObservation(group)).layers[0].sample_reads);
    const stop_frame = try control.earliestPlanFrame();
    const stop = try schedule(control, 3, stop_frame, .{ .group_stop = .{ .group = group, .release_frames = 0 } });
    while (renderer.renderFrame() <= stop_frame) {
        const n: u32 = @intCast(@min(128, stop_frame + 1 - renderer.renderFrame()));
        renderer.render(output[0 .. n * count_channels], n, count_channels);
    }
    try acknowledge(control, stop);
    try control.releaseMusicGroup(group);
    try service.close(initial);
    try service.close(realization.stream);
    try control.requireStreamingTraceComplete();
    try control.destroy();
    try std.testing.expect(owner.canDestroy());
    media.retire();
    try std.testing.expect(media.canDestroy());
    std.debug.print("TASK006 virtual Opus frames={d} decoded_bytes={d} virtual_bars=100 virtual_sample_reads=0 realized_frames=2048 cursor_skew=0 ring_frames=1024 file_reads={d}\n", .{ frames, frames * count_channels * 4, file_source.read_calls });
}

const fixtures = @import("sme-opus-fixtures");
const TestMemory = struct {
    bytes: []const u8,
    fn read(context: *anyopaque, offset: u64, destination: []u8) opus.Error!void {
        const self: *@This() = @ptrCast(@alignCast(context));
        if (offset > self.bytes.len or destination.len > self.bytes.len - offset) return error.TruncatedContainer;
        @memcpy(destination, self.bytes[@intCast(offset)..][0..destination.len]);
    }
    fn source(self: *@This()) opus.ByteSource {
        return .{ .context = self, .length = self.bytes.len, .read_at = read };
    }
};
fn testAsset(source: *TestMemory, index: *const indexer.Index) streaming.Asset {
    return .{ .sound_index = 0, .sound = .{ .key = .{ .id = 11 }, .storage = .streaming, .layout = index.info.layout, .channels = index.info.channels, .channel_mask = index.info.channel_mask, .frames = index.info.audible_frames, .blob_length = source.bytes.len, .audio_hash = index.encoded_hash, .chunks = .{ .count = @intCast(index.chunks.len) }, .seeks = .{ .count = @intCast(index.seeks.len) } }, .codec = index.info.codec(@splat(1)), .info = index.info, .chunks = index.chunks, .seeks = index.seeks, .source = source.source() };
}
test "TASK006 cancellation uses actual scheduler claim and exact prepared stream generation" {
    const allocator = std.testing.allocator;
    var index = try indexer.build(allocator, fixtures.cases[0].encoded, .{});
    defer index.deinit();
    var source: TestMemory = .{ .bytes = fixtures.cases[0].encoded };
    var media = testAsset(&source, &index);
    for ([_]bool{ false, true }) |after_claim| {
        const service = try streaming.Service.create(allocator, streamProfile());
        defer service.destroy() catch unreachable;
        const control = try runtime.ControlRuntime.create(allocator);
        defer allocator.destroy(control);
        var inputs: runtime.StreamingInputRing = .{};
        try control.attachStreaming(service, &inputs);
        try control.admitVoiceCapacity(voice.releasePlatform(), voice.releaseProfile());
        const initial = try service.open(&media, .{ .generation = 1, .transport_epoch = 1, .group = 1, .layer = 101, .loop = .{ .start = 0, .end = index.info.audible_frames } });
        var owner = runtime.SampleOwner.initStreamToken();
        const group = try control.prepareMusicGroup(.{ .segment = 1, .generation = 1, .layout = channels.mono, .loop = .{ .start = 0, .end = index.info.audible_frames }, .layers = &.{.{ .owner = &owner, .layout = channels.mono, .generation = 1, .stream = try service.renderSource(initial), .required = false, .initial_state = .virtual, .authored = .{ .layer_id = 101 } }} }, channels.mono, 48000);
        owner.retire();
        const renderer = try allocator.create(runtime.RuntimeRenderer);
        defer allocator.destroy(renderer);
        renderer.* = try runtime.RuntimeRenderer.initWithLayout(control, 48000, channels.mono);
        const start = try schedule(control, 1, 0, .{ .group_start = .{ .group = group } });
        renderTo(renderer, 4800);
        try acknowledge(control, start);
        const realization = try control.beginMusicRealize(group, 0, &media);
        try supply(control, service, realization.stream, 4);
        const change = try control.prepareMusicRealize(realization, 1, 1);
        const block = try schedule(control, 2, realization.ticket.realize_frame, .{ .group_layer = .{ .group = group, .change = change } });
        if (after_claim) renderTo(renderer, realization.ticket.realize_frame + 1);
        const cancellation = try control.cancelMusicRealize(realization, block);
        try tick(control);
        renderTo(renderer, if (after_claim) renderer.renderFrame() + 1 else realization.ticket.realize_frame + 1);
        if (cancellation) |handle| {
            const receipt = (try control.cancellationResult(handle)).?;
            try std.testing.expectEqual(if (after_claim) scheduler.trace.ScheduleKind.cancel_too_late else .cancel_effective, receipt.receipt.kind);
        }
        const result = (try control.scheduleResult(block)).?;
        try std.testing.expectEqual(if (after_claim) scheduler.trace.Result.success else .cancelled, result.receipts[0].result);
        try control.releaseSchedule(block);
        try tick(control);
        try std.testing.expectEqual(if (after_claim) voice.State.real else .virtual, (try control.musicVoiceObservation(group)).layers[0].state);
        const stop_frame = try control.earliestPlanFrame();
        const stop = try schedule(control, 3, stop_frame, .{ .group_stop = .{ .group = group, .release_frames = 0 } });
        renderTo(renderer, stop_frame + 1);
        try acknowledge(control, stop);
        try control.releaseMusicGroup(group);
        try service.close(initial);
        try service.close(realization.stream);
        try control.destroy();
        try std.testing.expect(owner.canDestroy());
    }
}

const trace = @import("sme-trace");
fn voiceHeader() trace.Header {
    return .{ .compiler_version = 1, .algorithm_version = 1, .bank_content_hash = @splat(1), .profile = voice.releaseProfile().id, .seed = 7, .initial_state_hash = @splat(2), .sample_rate = 48000, .quantum_frames = 256, .bank_major = 1, .bank_minor = 0, .bank_build_id = 1, .generation = 1, .capacity_profile_hash = voice.releaseProfile().hash() };
}
fn replayVisibilityAtFrontier(control: *runtime.ControlRuntime, renderer: *runtime.RuntimeRenderer, recording: []const trace.Input, seen: []bool) !void {
    for (recording, 0..) |input, i| if (!seen[i] and input.payload == .admission and input.position.control_tick == control.stream_control_tick and input.position.accepted_control_frame == renderer.renderFrame()) {
        const admission = input.payload.admission;
        const release: trace.replay.GateRelease = .{ .position = input.position, .batch_id = admission.batch_id, .kind = admission.kind, .gate = admission.gate, .frame = admission.frame, .gate_order = admission.gate_order };
        const actual = try renderer.releaseStreamVisibility(release);
        try std.testing.expectEqual(admission.disposition, actual.disposition);
        try std.testing.expectEqual(admission.commit_horizon, actual.commit_horizon);
        try control.acceptStreamVisibilityReplay(release);
        seen[i] = true;
    };
}
test "TASK006 actual recorded worker readiness visibility facts replay the same realization and canonical voice trace" {
    const allocator = std.testing.allocator;
    var index = try indexer.build(allocator, fixtures.cases[0].encoded, .{});
    defer index.deinit();
    var source: TestMemory = .{ .bytes = fixtures.cases[0].encoded };
    var media = testAsset(&source, &index);
    for ([_]u8{ 0, 1, 2 }) |cancel_mode| {
        var recording: [16]trace.Input = undefined;
        var recorded_count: usize = 0;
        var live_pcm: [64]f32 = undefined;
        var live_receipt: scheduler.trace.ScheduleRecord = undefined;
        var live_admission: scheduler.trace.Admission = undefined;
        var live_voice_bytes: [2048]u8 = undefined;
        var live_voice_len: usize = 0;
        var live_cancel: ?runtime.CancellationResult = null;
        for ([_]bool{ false, true }) |replay| {
            const service = try streaming.Service.create(allocator, streamProfile());
            defer service.destroy() catch unreachable;
            const control = try runtime.ControlRuntime.create(allocator);
            defer allocator.destroy(control);
            var inputs: runtime.StreamingInputRing = .{};
            try control.attachStreaming(service, &inputs);
            try control.admitVoiceCapacity(voice.releasePlatform(), voice.releaseProfile());
            service.replay_mode = replay;
            var replay_seen: [16]bool = @splat(false);
            const initial = try service.open(&media, .{ .generation = 1, .transport_epoch = 1, .group = 1, .layer = 101, .loop = .{ .start = 0, .end = index.info.audible_frames } });
            var owner = runtime.SampleOwner.initStreamToken();
            const group = try control.prepareMusicGroup(.{ .segment = 1, .generation = 1, .layout = channels.mono, .loop = .{ .start = 0, .end = index.info.audible_frames }, .layers = &.{.{ .owner = &owner, .layout = channels.mono, .generation = 1, .stream = try service.renderSource(initial), .required = false, .initial_state = .virtual, .authored = .{ .layer_id = 101 } }} }, channels.mono, 48000);
            owner.retire();
            const renderer = try allocator.create(runtime.RuntimeRenderer);
            defer allocator.destroy(renderer);
            renderer.* = try runtime.RuntimeRenderer.initWithLayout(control, 48000, channels.mono);
            const start = try schedule(control, 1, 0, .{ .group_start = .{ .group = group } });
            renderTo(renderer, 4800);
            try acknowledge(control, start);
            const realization = try control.beginMusicRealize(group, 0, &media);
            if (!replay) try supply(control, service, realization.stream, 4) else {
                for (recording[0..recorded_count]) |input| {
                    if (input.payload == .admission) continue;
                    if (input.payload == .worker) {
                        // Decode before its recorded acceptance tick on replay.
                        _ = (try service.request(realization.stream)).?;
                        _ = (try service.workerOne()).?;
                    }
                    while (control.stream_control_tick < input.position.control_tick) try tick(control);
                    if (input.payload == .worker) try control.injectStreamReplay(input) else if (input.payload == .readiness_snapshot) {
                        const actual = try control.recomputeStreamReadiness(input.position, input.payload.readiness_snapshot.facts);
                        try std.testing.expectEqualDeep(input.payload.readiness_snapshot.expected, actual);
                    } else return error.UnexpectedReplayFact;
                }
                for (recording[0..recorded_count]) |input| if (input.payload == .admission) try control.prepareStreamVisibilityReplay(input);
            }
            const change = try control.prepareMusicRealize(realization, 1, 1);
            const block = try schedule(control, 2, realization.ticket.realize_frame, .{ .group_layer = .{ .group = group, .change = change } });
            var cancellation: ?scheduler.Handle = null;
            if (cancel_mode == 1) {
                cancellation = try control.cancelMusicRealize(realization, block);
                try tick(control);
            }
            renderTo(renderer, realization.ticket.realize_frame);
            var output: [64]f32 = undefined;
            renderer.render(&output, 64, 1);
            if (cancel_mode == 2) {
                cancellation = try control.cancelMusicRealize(realization, block);
                try tick(control);
                if (replay) try replayVisibilityAtFrontier(control, renderer, recording[0..recorded_count], &replay_seen);
                var tail: [1]f32 = undefined;
                renderer.render(&tail, 1, 1);
            }
            try tick(control);
            const cancelled = if (cancellation) |h| (try control.cancellationResult(h)).? else null;
            if (cancelled) |c| try std.testing.expectEqual(if (cancel_mode == 1) scheduler.trace.ScheduleKind.cancel_effective else .cancel_too_late, c.receipt.kind);
            if (replay) {
                try replayVisibilityAtFrontier(control, renderer, recording[0..recorded_count], &replay_seen);
                for (recording[0..recorded_count], 0..) |input, i| if (input.payload == .admission) try std.testing.expect(replay_seen[i]);
                try service.verifyReplayComplete();
            } else while (inputs.pop()) |input| {
                recording[recorded_count] = input;
                recorded_count += 1;
            }
            const result = (try control.scheduleResult(block)).?;
            const admission = (try control.scheduleAdmission(block)).?;
            const event = control.pollVoiceBudgetEntry().?;
            try event.validate();
            var actual_bytes: [2048]u8 = undefined;
            const bytes = try trace.encode(trace.ScheduleEntry, &actual_bytes, voiceHeader(), &.{event});
            if (!replay) {
                live_pcm = output;
                live_receipt = result.receipts[0];
                live_admission = admission;
                live_cancel = cancelled;
                @memcpy(live_voice_bytes[0..bytes.len], bytes);
                live_voice_len = bytes.len;
            } else {
                try std.testing.expectEqualSlices(f32, &live_pcm, &output);
                try std.testing.expectEqualDeep(live_receipt, result.receipts[0]);
                try std.testing.expectEqualDeep(live_admission, admission);
                try std.testing.expectEqualDeep(live_cancel, cancelled);
                try std.testing.expectEqualSlices(u8, live_voice_bytes[0..live_voice_len], bytes);
            }
            try control.releaseSchedule(block);
            try tick(control);
            const stop_frame = try control.earliestPlanFrame();
            const stop = try schedule(control, 3, stop_frame, .{ .group_stop = .{ .group = group, .release_frames = 0 } });
            renderTo(renderer, stop_frame + 1);
            try acknowledge(control, stop);
            try control.releaseMusicGroup(group);
            try service.close(initial);
            try service.close(realization.stream);
            try control.requireVoiceTraceComplete();
            try control.destroy();
            try std.testing.expect(owner.canDestroy());
        }
        try std.testing.expectEqual(@as(usize, 10), recorded_count);
    }
}

test "TASK006 exact 64 real plus 256 virtual capacity survives snapshots shutdown and owner reclamation" {
    const allocator = std.testing.allocator;
    const control = try runtime.ControlRuntime.create(allocator);
    defer allocator.destroy(control);
    try control.admitVoiceCapacity(voice.releasePlatform(), voice.releaseProfile());
    var owner = try runtime.SampleOwner.init(&.{ 0.0001, 0.0002 });
    var groups: [20]runtime.GroupHandle = undefined;
    var blocks: [20]scheduler.Handle = undefined;
    for (&groups, 0..) |*group, i| {
        var layers: [16]runtime.MusicGroupLayer = undefined;
        for (&layers, 0..) |*layer, n| layer.* = .{ .owner = &owner, .layout = channels.mono, .generation = 1, .required = false, .initial_state = if (i < 16) .virtual else .real, .authored = .{ .layer_id = n + 1 } };
        group.* = try control.prepareMusicGroup(.{ .segment = 1, .generation = 1, .layout = channels.mono, .loop = .{ .start = 0, .end = 2 }, .layers = &layers }, channels.mono, 48000);
    }
    try std.testing.expectEqual(@as(usize, 320), control.active_count);
    try std.testing.expectError(error.VoiceBudgetExceeded, control.prepareMusicGroup(.{ .segment = 1, .generation = 1, .layout = channels.mono, .layers = &.{.{ .owner = &owner, .layout = channels.mono, .generation = 1, .required = false, .initial_state = .virtual }} }, channels.mono, 48000));
    const failure = control.pollVoiceBudgetEntry().?;
    try failure.validate();
    try std.testing.expectEqual(trace.schema.VoiceReason.virtual_capacity, failure.voice_budget.reason);
    try std.testing.expectEqual(@as(u64, 257), failure.voice_budget.required);
    try std.testing.expectEqual(@as(u64, 256), failure.voice_budget.available);
    for (groups, &blocks, 0..) |group, *block, i| block.* = try schedule(control, i + 1, 0, .{ .group_start = .{ .group = group } });
    owner.retire();
    const renderer = try allocator.create(runtime.RuntimeRenderer);
    defer allocator.destroy(renderer);
    renderer.* = try runtime.RuntimeRenderer.initWithLayout(control, 48000, channels.mono);
    renderTo(renderer, 64);
    for (blocks) |block| try acknowledge(control, block);
    try std.testing.expectEqual(@as(usize, 320), renderer.activeVoiceCount());
    const plan = try control.planMusicVoiceBudget();
    try std.testing.expect(plan.failure == null);
    try std.testing.expectEqual(@as(usize, 320), plan.count);
    try control.submitShutdown();
    try tick(control);
    renderTo(renderer, 192);
    try tick(control);
    for (groups) |group| try control.releaseMusicGroup(group);
    try control.requireVoiceTraceComplete();
    try control.destroy();
    try std.testing.expect(owner.canDestroy());
    std.debug.print("TASK006 profile_hash={s} policy_workspace={d} ControlRuntime={d} RuntimeRenderer={d} LayerChange={d}\n", .{ std.fmt.bytesToHex(voice.releaseProfile().hash(), .lower), try voice.releaseProfile().policyBytes(), @sizeOf(runtime.ControlRuntime), @sizeOf(runtime.RuntimeRenderer), @sizeOf(audio.mixer.music_group.LayerChange) });
}

const Rig = struct {
    control: *runtime.ControlRuntime,
    renderer: *runtime.RuntimeRenderer,
    service: *streaming.Service,
    owner: *runtime.SampleOwner,
    group: runtime.GroupHandle,
    streams: [4]streaming.Handle = undefined,
    stream_count: usize = 1,
    fn init(media: *streaming.Asset) !Rig {
        return initProfile(media, voice.releaseProfile());
    }
    fn initProfile(media: *streaming.Asset, profile: voice.VoiceCapacityProfile) !Rig {
        const allocator = std.testing.allocator;
        const control = try runtime.ControlRuntime.create(allocator);
        const service = try streaming.Service.create(allocator, streamProfile());
        try control.attachStreaming(service, null);
        try control.admitVoiceCapacity(voice.releasePlatform(), profile);
        const initial = try service.open(media, .{ .generation = 1, .transport_epoch = 1, .group = 1, .layer = 101, .loop = .{ .start = 0, .end = media.info.audible_frames } });
        const owner = try allocator.create(runtime.SampleOwner);
        owner.* = runtime.SampleOwner.initStreamToken();
        const group = try control.prepareMusicGroup(.{ .segment = 1, .generation = 1, .layout = channels.mono, .loop = .{ .start = 0, .end = media.info.audible_frames }, .layers = &.{.{ .owner = owner, .layout = channels.mono, .generation = 1, .stream = try service.renderSource(initial), .required = false, .initial_state = .virtual, .authored = .{ .layer_id = 101 } }} }, channels.mono, 48000);
        owner.retire();
        const renderer = try allocator.create(runtime.RuntimeRenderer);
        renderer.* = try runtime.RuntimeRenderer.initWithLayout(control, 48000, channels.mono);
        const start = try schedule(control, 1, 0, .{ .group_start = .{ .group = group } });
        renderTo(renderer, 4800);
        try acknowledge(control, start);
        var self: Rig = .{ .control = control, .renderer = renderer, .service = service, .owner = owner, .group = group };
        self.streams[0] = initial;
        return self;
    }
    fn begin(self: *Rig, media: *streaming.Asset) !runtime.Realization {
        const realization = try self.control.beginMusicRealize(self.group, 0, media);
        self.streams[self.stream_count] = realization.stream;
        self.stream_count += 1;
        return realization;
    }
    fn finish(self: *Rig) !void {
        const stop_frame = try self.control.earliestPlanFrame();
        const stop = try schedule(self.control, 1000, stop_frame, .{ .group_stop = .{ .group = self.group, .release_frames = 0 } });
        renderTo(self.renderer, stop_frame + 1);
        try acknowledge(self.control, stop);
        try self.control.releaseMusicGroup(self.group);
        for (self.streams[0..self.stream_count]) |stream| self.service.cancel(stream) catch |err| {
            if (err != error.StaleStream) return err;
        };
        while (try self.service.workerOne() != null) try tick(self.control);
        try tick(self.control);
        for (self.streams[0..self.stream_count]) |stream| self.service.close(stream) catch |err| {
            if (err != error.StaleStream) return err;
        };
        try self.control.destroy();
        try self.service.destroy();
        try std.testing.expect(self.owner.canDestroy());
        std.testing.allocator.destroy(self.owner);
        std.testing.allocator.destroy(self.renderer);
        std.testing.allocator.destroy(self.control);
    }
};
test "TASK006 reversed real worker preparation and cancellation bind the exact stream not identical coordinates" {
    var index = try indexer.build(std.testing.allocator, fixtures.cases[0].encoded, .{});
    defer index.deinit();
    var source: TestMemory = .{ .bytes = fixtures.cases[0].encoded };
    var media = testAsset(&source, &index);
    var rig = try Rig.init(&media);
    const first = try rig.begin(&media);
    const second = try rig.begin(&media);
    try std.testing.expectEqualDeep(first.ticket, second.ticket);
    try std.testing.expect(first.stream.generation != second.stream.generation);
    try supply(rig.control, rig.service, second.stream, 2);
    try supply(rig.control, rig.service, first.stream, 2);
    const second_change = try rig.control.prepareMusicRealize(second, 1, 1);
    _ = try rig.control.cancelMusicRealize(first, null);
    try std.testing.expect(try rig.service.canPrepareRealize(second.stream));
    try std.testing.expect(!(try rig.service.ringFor(second.stream)).stopped.load(.acquire));
    try rig.control.discardMusicLayerChange(second_change);
    try rig.finish();
}
test "TASK006 late completion remains virtual and re-predicts an actual future seek generation" {
    var index = try indexer.build(std.testing.allocator, fixtures.cases[0].encoded, .{});
    defer index.deinit();
    var source: TestMemory = .{ .bytes = fixtures.cases[0].encoded };
    var media = testAsset(&source, &index);
    var rig = try Rig.init(&media);
    const late = try rig.begin(&media);
    renderTo(rig.renderer, late.ticket.realize_frame + 1);
    try supply(rig.control, rig.service, late.stream, 2);
    try std.testing.expectError(error.InvalidState, rig.control.prepareMusicRealize(late, 1, 1));
    try std.testing.expectEqual(voice.State.virtual, (try rig.control.musicVoiceObservation(rig.group)).layers[0].state);
    const deferred = rig.control.pollVoiceBudgetEvent().?;
    try std.testing.expectEqual(trace.schema.VoiceReason.late_prepare, deferred.reason);
    const replacement = try rig.control.reprepareMusicRealize(late, &media);
    rig.streams[rig.stream_count] = replacement.next.stream;
    rig.stream_count += 1;
    try std.testing.expect(replacement.next.ticket.realize_frame > late.ticket.realize_frame);
    try std.testing.expect(replacement.next.stream.generation != late.stream.generation);
    try supply(rig.control, rig.service, replacement.next.stream, 4);
    const edit = try rig.control.prepareMusicRealize(replacement.next, 1, 1);
    const block = try schedule(rig.control, 2, replacement.next.ticket.realize_frame, .{ .group_layer = .{ .group = rig.group, .change = edit } });
    renderTo(rig.renderer, replacement.next.ticket.realize_frame + 64);
    try acknowledge(rig.control, block);
    const observed = try rig.control.musicVoiceObservation(rig.group);
    const ring = try rig.service.ringFor(replacement.next.stream);
    const coordinate = ring.coordinate(ring.consumed.load(.acquire)).?;
    try std.testing.expectEqual(coordinate.cursor, observed.cursor);
    try std.testing.expectEqual(coordinate.loop_epoch, observed.loop_epoch);
    try rig.finish();
}
test "TASK006 pause resume invalidates a prepared realization despite resumed playing state" {
    var index = try indexer.build(std.testing.allocator, fixtures.cases[0].encoded, .{});
    defer index.deinit();
    var source: TestMemory = .{ .bytes = fixtures.cases[0].encoded };
    var media = testAsset(&source, &index);
    var rig = try Rig.init(&media);
    const realization = try rig.begin(&media);
    try supply(rig.control, rig.service, realization.stream, 4);
    const edit = try rig.control.prepareMusicRealize(realization, 1, 1);
    const block = try schedule(rig.control, 2, realization.ticket.realize_frame, .{ .group_layer = .{ .group = rig.group, .change = edit } });
    const pause = try schedule(rig.control, 3, 5000, .{ .group_pause = .{ .group = rig.group, .paused = true } });
    const resume_block = try schedule(rig.control, 4, 5500, .{ .group_pause = .{ .group = rig.group, .paused = false } });
    renderTo(rig.renderer, realization.ticket.realize_frame + 1);
    try acknowledge(rig.control, pause);
    try acknowledge(rig.control, resume_block);
    const result = (try rig.control.scheduleResult(block)).?;
    try std.testing.expectEqual(scheduler.trace.Reason.stale_epoch, result.receipts[0].reason);
    try rig.control.releaseSchedule(block);
    try std.testing.expectEqual(voice.State.virtual, (try rig.control.musicVoiceObservation(rig.group)).layers[0].state);
    try std.testing.expectEqual(@as(u64, 0), (try rig.control.musicVoiceObservation(rig.group)).layers[0].sample_reads);
    try rig.finish();
}
const RenderBarrier = struct {
    entered: std.atomic.Value(bool) = .init(false),
    proceed: std.atomic.Value(bool) = .init(false),
    fn hook(context: *anyopaque, stage: scheduler.GateStage) void {
        const self: *@This() = @ptrCast(@alignCast(context));
        if (stage != .before_span or self.entered.swap(true, .acq_rel)) return;
        while (!self.proceed.load(.acquire)) std.Thread.yield() catch {};
    }
};
const RenderOnce = struct {
    renderer: *runtime.RuntimeRenderer,
    output: [64]f32 = undefined,
    fn run(self: *@This()) void {
        self.renderer.render(&self.output, 64, 1);
    }
};
test "TASK006 512KiB Render claim acknowledgment retains PCM until the completed frontier" {
    var index = try indexer.build(std.testing.allocator, fixtures.cases[0].encoded, .{});
    defer index.deinit();
    var source: TestMemory = .{ .bytes = fixtures.cases[0].encoded };
    var media = testAsset(&source, &index);
    var rig = try Rig.init(&media);
    const realization = try rig.begin(&media);
    try supply(rig.control, rig.service, realization.stream, 4);
    const edit = try rig.control.prepareMusicRealize(realization, 1, 1);
    const block = try schedule(rig.control, 2, realization.ticket.realize_frame, .{ .group_layer = .{ .group = rig.group, .change = edit } });
    renderTo(rig.renderer, realization.ticket.realize_frame);
    var barrier: RenderBarrier = .{};
    var render_once: RenderOnce = .{ .renderer = rig.renderer };
    rig.control.scheduled.test_hook = .{ .context = &barrier, .call = RenderBarrier.hook };
    const thread = try std.Thread.spawn(.{ .stack_size = 512 * 1024 }, RenderOnce.run, .{&render_once});
    while (!barrier.entered.load(.acquire)) std.Thread.yield() catch {};
    const result = (try rig.control.scheduleResult(block)).?;
    try std.testing.expectEqual(scheduler.trace.Result.success, result.receipts[0].result);
    try rig.control.releaseSchedule(block);
    const ring = try rig.service.ringFor(realization.stream);
    const retained = ring.references.load(.acquire) == 1 and !ring.stopped.load(.acquire);
    barrier.proceed.store(true, .release);
    thread.join();
    rig.control.scheduled.test_hook = null;
    try std.testing.expect(retained);
    var expected: [64]f32 = undefined;
    try oracleWindow(fixtures.cases[0].encoded, realization.ticket.cursor, 64, &expected);
    for (render_once.output, expected) |actual, wanted| try std.testing.expectApproxEqAbs(wanted, actual, 0.0002);
    try std.testing.expectEqual(@as(u64, 64), (try rig.control.musicVoiceObservation(rig.group)).layers[0].sample_reads);
    try rig.finish();
}

test "TASK006 borrowed descriptors survive release cancellation and exact slot reuse" {
    var index = try indexer.build(std.testing.allocator, fixtures.cases[0].encoded, .{});
    defer index.deinit();
    var source: TestMemory = .{ .bytes = fixtures.cases[0].encoded };
    var media = testAsset(&source, &index);
    var profile = voice.releaseProfile();
    profile.audibility_window_frames = 16;
    profile.minimum_hold_frames = 32;
    profile.release_frames = 8;
    profile.realize_lead_frames = 128;
    var rig = try Rig.initProfile(&media, profile);
    try std.testing.expectError(error.InvalidState, runtime.RuntimeRenderer.initWithLayout(rig.control, 48000, channels.mono));
    const first = try rig.begin(&media);
    try supply(rig.control, rig.service, first.stream, 4);
    const first_edit = try rig.control.prepareMusicRealize(first, 1, 1);
    const first_block = try schedule(rig.control, 2, first.ticket.realize_frame, .{ .group_layer = .{ .group = rig.group, .change = first_edit } });
    renderTo(rig.renderer, first.ticket.realize_frame + 64);
    try acknowledge(rig.control, first_block);
    try std.testing.expectError(error.DrainPending, rig.control.discardMusicLayerChange(first_edit));
    const virtual_frame = try rig.control.earliestPlanFrame();
    const release_edit = try rig.control.prepareMusicLayerState(rig.group, 0, .virtual, virtual_frame);
    const release_block = try schedule(rig.control, 3, virtual_frame, .{ .group_layer = .{ .group = rig.group, .change = release_edit } });
    renderTo(rig.renderer, virtual_frame + 1);
    try acknowledge(rig.control, release_block);
    try std.testing.expectEqual(voice.State.releasing, (try rig.control.musicVoiceObservation(rig.group)).layers[0].state);
    try std.testing.expectEqual(@as(u32, 1), (try rig.service.ringFor(first.stream)).references.load(.acquire));
    renderTo(rig.renderer, virtual_frame + 8);
    try tick(rig.control);
    const virtual = try rig.control.musicVoiceObservation(rig.group);
    try std.testing.expectEqual(voice.State.virtual, virtual.layers[0].state);
    try std.testing.expectEqual(@as(u64, 1), virtual.virtualized);
    try std.testing.expectEqual(@as(u64, 1), virtual.realized);
    try std.testing.expectEqual(@as(u64, 0), virtual.dropped + virtual.stolen);
    try std.testing.expectError(error.StaleInstance, rig.control.discardMusicLayerChange(first_edit));
    try rig.service.close(first.stream);
    const second = try rig.begin(&media);
    try std.testing.expectEqual(first.stream.index, second.stream.index);
    try std.testing.expect(first.stream.generation != second.stream.generation);
    try supply(rig.control, rig.service, second.stream, 4);
    const second_edit = try rig.control.prepareMusicRealize(second, 1, 1);
    try std.testing.expectEqual(first_edit.index, second_edit.index);
    try std.testing.expect(first_edit.generation != second_edit.generation);
    try std.testing.expectError(error.StaleStream, rig.control.cancelMusicRealize(first, null));
    const second_block = try schedule(rig.control, 4, second.ticket.realize_frame, .{ .group_layer = .{ .group = rig.group, .change = second_edit } });
    renderTo(rig.renderer, second.ticket.realize_frame);
    var output: [64]f32 = undefined;
    rig.renderer.render(&output, 64, 1);
    try acknowledge(rig.control, second_block);
    var expected: [64]f32 = undefined;
    try oracleWindow(fixtures.cases[0].encoded, second.ticket.cursor, 64, &expected);
    for (output, expected) |actual, wanted| try std.testing.expectApproxEqAbs(wanted, actual, 0.0002);
    try std.testing.expectEqual(@as(u64, 2), (try rig.control.musicVoiceObservation(rig.group)).realized);
    try rig.finish();
}

test "TASK006 profile numeric boundaries audibility hysteresis and owner allocation failure" {
    var p = voice.releaseProfile();
    p.allocation_budget_bytes = try p.policyBytes();
    try p.validate();
    p.allocation_budget_bytes -= 1;
    try std.testing.expectError(error.InvalidVoiceProfile, p.validate());
    inline for (.{ "version", "id", "platform_id", "sample_rate", "max_real_voices", "max_groups", "resident_budget_bytes", "stream_budget_bytes", "segment_resident_limit_bytes", "audibility_window_frames", "realize_lead_frames", "release_frames", "allocation_budget_bytes" }) |name| {
        var invalid = voice.releaseProfile();
        @field(invalid, name) = 0;
        try std.testing.expectError(error.InvalidVoiceProfile, invalid.validate());
    }
    p = voice.releaseProfile();
    p.max_real_voices = 65;
    try std.testing.expectError(error.InvalidVoiceProfile, p.validate());
    p = voice.releaseProfile();
    p.max_virtual_voices = 257;
    try std.testing.expectError(error.InvalidVoiceProfile, p.validate());
    p = voice.releaseProfile();
    p.max_groups = 65;
    try std.testing.expectError(error.InvalidVoiceProfile, p.validate());
    p = voice.releaseProfile();
    p.max_stingers = 65;
    try std.testing.expectError(error.InvalidVoiceProfile, p.validate());
    p = voice.releaseProfile();
    var metric: voice.Audibility = .{};
    try std.testing.expectEqual(@as(u32, 64 * voice.amplitude_one), try metric.sample(p, 0, 4, 4, 4, 1));
    try std.testing.expectError(error.InvalidArgument, metric.sample(p, 1, std.math.nan(f32), 1, 1, 1));
    try std.testing.expectError(error.InvalidArgument, metric.sample(p, 1, 1, 1, 1, 1.01));
    var candidate: voice.Candidate = .{ .authored = .{ .layer_id = 1 }, .state = .real, .audibility_q24 = (p.virtualize_threshold_q24 + p.realize_threshold_q24) / 2 };
    try std.testing.expectEqual(voice.State.real, (try voice.plan(p, p.minimum_hold_frames, &.{candidate}, 0)).decisions[0].to);
    candidate.state = .virtual;
    try std.testing.expectEqual(voice.State.virtual, (try voice.plan(p, p.minimum_hold_frames, &.{candidate}, 0)).decisions[0].to);
    candidate.audibility_q24 = p.realize_threshold_q24;
    try std.testing.expectEqual(voice.State.real, (try voice.plan(p, p.minimum_hold_frames, &.{candidate}, 0)).decisions[0].to);
    try std.testing.expectEqual(voice.State.virtual, (try voice.plan(p, p.minimum_hold_frames - 1, &.{candidate}, 0)).decisions[0].to);
    candidate.state = .stolen;
    candidate.required = true;
    candidate.authored.protection = .base;
    try std.testing.expectError(error.InvalidState, voice.plan(p, p.minimum_hold_frames, &.{candidate}, 0));
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    try std.testing.expectError(error.OutOfMemory, runtime.ControlRuntime.create(failing.allocator()));
}

test "TASK006 per segment and global resident budgets emergency protection and structured failures" {
    var platform = voice.releasePlatform();
    platform.resident_limit_bytes = 8;
    platform.profile_hash = voice.platformHash(platform);
    var profile = voice.releaseProfile();
    profile.platform_hash = platform.profile_hash;
    profile.segment_resident_limit_bytes = 8;
    profile.resident_budget_bytes = 16;
    const control = try runtime.ControlRuntime.create(std.testing.allocator);
    defer std.testing.allocator.destroy(control);
    try control.admitVoiceCapacity(platform, profile);
    var owner = try runtime.SampleOwner.init(&.{ 0.1, 0.2 });
    const layer: runtime.MusicGroupLayer = .{ .owner = &owner, .layout = channels.mono, .generation = 1 };
    const group = try control.prepareMusicGroup(.{ .segment = 1, .generation = 1, .layout = channels.mono, .layers = &.{layer}, .emergency = .{ .segment = 2, .layout = channels.mono, .layers = &.{layer} } }, channels.mono, 48000);
    // Each segment is exactly8 bytes; together exactly16 global resident bytes.
    try std.testing.expectError(error.VoiceBudgetExceeded, control.prepareMusicGroup(.{ .segment = 3, .generation = 1, .layout = channels.mono, .layers = &.{layer} }, channels.mono, 48000));
    var failure = control.pollVoiceBudgetEntry().?;
    try failure.validate();
    try std.testing.expectEqual(trace.schema.VoiceReason.resident_budget, failure.voice_budget.reason);
    try std.testing.expectEqual(@as(u64, 24), failure.voice_budget.required);
    try std.testing.expectEqual(@as(u64, 16), failure.voice_budget.available);
    try control.releaseMusicGroup(group);
    var stingers: [9]runtime.MusicGroupLayer = @splat(layer);
    for (&stingers) |*l| l.authored.protection = .stinger;
    try std.testing.expectError(error.VoiceBudgetExceeded, control.prepareMusicGroup(.{ .segment = 1, .generation = 1, .layout = channels.mono, .layers = &.{layer}, .emergency = .{ .segment = 2, .layout = channels.mono, .layers = &stingers } }, channels.mono, 48000));
    failure = control.pollVoiceBudgetEntry().?;
    try failure.validate();
    try std.testing.expectEqual(trace.schema.VoiceReason.stinger_capacity, failure.voice_budget.reason);
    try std.testing.expectEqual(@as(u64, 9), failure.voice_budget.required);
    try std.testing.expectEqual(@as(u64, 8), failure.voice_budget.available);
    try control.requireVoiceTraceComplete();
    owner.retire();
    try control.destroy();
    try std.testing.expect(owner.canDestroy());
    const service = try streaming.Service.create(std.testing.allocator, streamProfile());
    defer service.destroy() catch unreachable;
    const other = try runtime.ControlRuntime.create(std.testing.allocator);
    defer std.testing.allocator.destroy(other);
    try other.attachStreaming(service, null);
    profile = voice.releaseProfile();
    profile.stream_budget_bytes = service.profile.allocation_budget_bytes - 1;
    try std.testing.expectError(error.VoiceBudgetExceeded, other.admitVoiceCapacity(voice.releasePlatform(), profile));
    failure = other.pollVoiceBudgetEntry().?;
    try failure.validate();
    try std.testing.expectEqual(trace.schema.VoiceReason.stream_budget, failure.voice_budget.reason);
    try std.testing.expectEqual(service.profile.allocation_budget_bytes, failure.voice_budget.required);
    try std.testing.expectEqual(profile.stream_budget_bytes, failure.voice_budget.available);
    try std.testing.expect(other.voice_admission == null);
    try other.destroy();
}

test "TASK006 last terminal layer finishes group before descriptor ownership is released" {
    for ([_]voice.State{ .virtual, .real }) |initial| {
        const control = try runtime.ControlRuntime.create(std.testing.allocator);
        defer std.testing.allocator.destroy(control);
        try control.admitVoiceCapacity(voice.releasePlatform(), voice.releaseProfile());
        var owner = try runtime.SampleOwner.init(&.{ 0.1, 0.2 });
        const group = try control.prepareMusicGroup(.{ .segment = 1, .generation = 1, .layout = channels.mono, .loop = .{ .start = 0, .end = 2 }, .layers = &.{.{ .owner = &owner, .layout = channels.mono, .generation = 1, .required = false, .initial_state = initial }} }, channels.mono, 48000);
        owner.retire();
        const renderer = try std.testing.allocator.create(runtime.RuntimeRenderer);
        defer std.testing.allocator.destroy(renderer);
        renderer.* = try runtime.RuntimeRenderer.initWithLayout(control, 48000, channels.mono);
        const start = try schedule(control, 1, 0, .{ .group_start = .{ .group = group } });
        renderTo(renderer, 64);
        try acknowledge(control, start);
        const edit = try control.prepareMusicLayerState(group, 0, .stolen, 4800);
        const block = try schedule(control, 2, 4800, .{ .group_layer = .{ .group = group, .change = edit } });
        renderTo(renderer, 4864);
        try acknowledge(control, block);
        const observed = try control.musicVoiceObservation(group);
        // Cleanup before asserting so a pre-fix failure is still leak-free.
        const stop_frame = try control.earliestPlanFrame();
        const stop = try schedule(control, 3, stop_frame, .{ .group_stop = .{ .group = group, .release_frames = 0 } });
        renderTo(renderer, stop_frame + 1);
        _ = try control.scheduleResult(stop);
        try control.releaseSchedule(stop);
        try tick(control);
        try control.releaseMusicGroup(group);
        try control.destroy();
        try std.testing.expect(owner.canDestroy());
        try std.testing.expectEqual(audio.mixer.music_group.State.finished, observed.state);
        try std.testing.expectEqual(@as(u64, @intFromBool(initial == .virtual)), observed.dropped);
        try std.testing.expectEqual(@as(u64, @intFromBool(initial == .real)), observed.stolen);
    }
}
fn constructRate(control: *runtime.ControlRuntime, sample_rate: u32) runtime.RuntimeError!void {
    _ = try runtime.RuntimeRenderer.initWithLayout(control, sample_rate, channels.mono);
}

test "TASK006 rate binding preserves both admission orders and legacy playback" {
    const allocator = std.testing.allocator;
    {
        const control = try runtime.ControlRuntime.create(allocator);
        defer allocator.destroy(control);
        try std.testing.expectEqual(@as(?u32, null), control.rendererSampleRate());
        try control.admitVoiceCapacityForContext(7, voice.releasePlatform(), voice.releaseProfile());
        const hash = control.voice_admission.?.hash;
        try std.testing.expectError(error.InvalidArgument, constructRate(control, 44100));
        try std.testing.expectEqual(@as(?u32, null), control.rendererSampleRate());
        try std.testing.expectEqualSlices(u8, &hash, &control.voice_admission.?.hash);
        try std.testing.expectEqual(@as(u64, 7), control.voice_context_id);
        try std.testing.expectError(error.InvalidArgument, constructRate(control, 0));
        try constructRate(control, 48000);
        try std.testing.expectEqual(@as(?u32, 48000), control.rendererSampleRate());
        try std.testing.expectError(error.InvalidState, constructRate(control, 48000));
        try std.testing.expectEqual(@as(u32, 48000), control.render_mixer.sample_rate);
        try control.destroy();
    }
    {
        const control = try runtime.ControlRuntime.create(allocator);
        defer allocator.destroy(control);
        try constructRate(control, 48000);
        try control.admitVoiceCapacityForContext(8, voice.releasePlatform(), voice.releaseProfile());
        try std.testing.expectEqual(@as(?u32, 48000), control.rendererSampleRate());
        try std.testing.expectEqual(@as(u64, 8), control.voice_context_id);
        try std.testing.expectEqualSlices(u8, &voice.releaseProfile().hash(), &control.voice_admission.?.hash);
        try control.destroy();
    }
    {
        const control = try runtime.ControlRuntime.create(allocator);
        defer allocator.destroy(control);
        const renderer = try allocator.create(runtime.RuntimeRenderer);
        defer allocator.destroy(renderer);
        renderer.* = try runtime.RuntimeRenderer.initWithLayout(control, 44100, channels.mono);
        try std.testing.expectError(error.InvalidVoiceProfile, control.admitVoiceCapacityForContext(9, voice.releasePlatform(), voice.releaseProfile()));
        try std.testing.expect(control.voice_admission == null);
        try std.testing.expectEqual(@as(u64, 1), control.voice_context_id);
        try std.testing.expectEqual(@as(?u32, 44100), control.rendererSampleRate());
        var owner = try runtime.SampleOwner.init(&.{ 0.1, 0.2, 0.3, 0.4 });
        const group = try control.prepareMusicGroup(.{ .segment = 1, .generation = 1, .layout = channels.mono, .loop = .{ .start = 0, .end = 4 }, .layers = &.{.{ .owner = &owner, .layout = channels.mono, .generation = 1, .sample_rate = 44100 }} }, channels.mono, 44100);
        owner.retire();
        const start = try schedule(control, 1, 0, .{ .group_start = .{ .group = group } });
        var output: [4]f32 = undefined;
        renderer.render(&output, 4, 1);
        try acknowledge(control, start);
        const stop_frame = try control.earliestPlanFrame();
        const stop = try schedule(control, 2, stop_frame, .{ .group_stop = .{ .group = group, .release_frames = 0 } });
        renderTo(renderer, stop_frame + 1);
        try acknowledge(control, stop);
        try control.releaseMusicGroup(group);
        try control.destroy();
        try std.testing.expect(owner.canDestroy());
        for (output, [_]f32{ 0.1, 0.2, 0.3, 0.4 }) |actual, expected| try std.testing.expectApproxEqAbs(expected, actual, 0.00001);
    }
}

const VoiceBindingRace = struct {
    control: *runtime.ControlRuntime,
    stage: runtime.VoiceBindingStage,
    entered: std.atomic.Value(bool) = .init(false),
    proceed: std.atomic.Value(bool) = .init(false),
    failure: ?runtime.RuntimeError = null,
    succeeded: bool = false,
    fn hook(context: *anyopaque, stage: runtime.VoiceBindingStage) void {
        const self: *@This() = @ptrCast(@alignCast(context));
        if (stage != self.stage) return;
        self.entered.store(true, .release);
        while (!self.proceed.load(.acquire)) std.Thread.yield() catch {};
    }
    fn run(self: *@This()) void {
        switch (self.stage) {
            .admission_claimed => self.control.admitVoiceCapacityForContext(7, voice.releasePlatform(), voice.releaseProfile()) catch |err| {
                self.failure = err;
                return;
            },
            .renderer_claimed => constructRate(self.control, 44100) catch |err| {
                self.failure = err;
                return;
            },
        }
        self.succeeded = true;
    }
};

test "TASK006 rate binding rejects controlled concurrent contention without mutation" {
    for ([_]runtime.VoiceBindingStage{ .admission_claimed, .renderer_claimed }) |stage| {
        const control = try runtime.ControlRuntime.create(std.testing.allocator);
        defer std.testing.allocator.destroy(control);
        var race: VoiceBindingRace = .{ .control = control, .stage = stage };
        control.voice_binding_test_hook = .{ .context = &race, .call = VoiceBindingRace.hook };
        const thread = try std.Thread.spawn(.{}, VoiceBindingRace.run, .{&race});
        while (!race.entered.load(.acquire)) std.Thread.yield() catch {};
        const result: ?runtime.RuntimeError = if (stage == .admission_claimed)
            if (constructRate(control, 44100)) |_| null else |err| err
        else if (control.admitVoiceCapacityForContext(9, voice.releasePlatform(), voice.releaseProfile())) |_| null else |err| err;
        const before_rate = control.rendererSampleRate();
        const before_profile_absent = control.voice_admission == null;
        const before_context = control.voice_context_id;
        race.proceed.store(true, .release);
        thread.join();
        control.voice_binding_test_hook = null;
        try std.testing.expectEqual(@as(?runtime.RuntimeError, error.ConcurrentControl), result);
        try std.testing.expectEqual(@as(?u32, null), before_rate);
        try std.testing.expect(before_profile_absent);
        try std.testing.expectEqual(@as(u64, 1), before_context);
        try std.testing.expect(race.succeeded);
        try std.testing.expect(race.failure == null);
        try std.testing.expect(!control.voice_binding_active.load(.acquire));
        try std.testing.expect(!control.control_active.load(.acquire));
        if (stage == .admission_claimed) {
            try std.testing.expectEqual(@as(u64, 7), control.voice_context_id);
            try std.testing.expectError(error.InvalidArgument, constructRate(control, 44100));
            try constructRate(control, 48000);
            try std.testing.expectEqual(@as(?u32, 48000), control.rendererSampleRate());
        } else {
            try std.testing.expectEqual(@as(?u32, 44100), control.rendererSampleRate());
            try std.testing.expectError(error.InvalidVoiceProfile, control.admitVoiceCapacityForContext(9, voice.releasePlatform(), voice.releaseProfile()));
            try std.testing.expect(control.voice_admission == null);
            try std.testing.expectEqual(@as(u64, 1), control.voice_context_id);
        }
        try control.destroy();
    }
}

const std = @import("std");
const audio = @import("bugu_audio");
const channels = @import("sme-channels");
const device = audio.device;
const runtime = audio.runtime;
const allocator = std.testing.allocator;
const callback_sizes = [_]u32{ 1, 127, 255, 257, 1025 };
const source_frames = 521;

fn markers(layout: channels.ChannelLayout) ![]f32 {
    const samples = try allocator.alloc(f32, source_frames * layout.count);
    @memset(samples, 0);
    for (0..source_frames) |frame| samples[frame * layout.count + frame % layout.count] = @as(f32, @floatFromInt(frame % 97 + 1)) / 128;
    return samples;
}

fn startLegacy(engine: *audio.Engine, samples: []const f32, layout: channels.ChannelLayout) !void {
    _ = try engine.startMusicGroup(.{ .segment = 1, .generation = 1, .layout = layout, .layers = &.{.{ .samples = samples, .layout = layout, .generation = 1 }}, .loop = .{ .start = 0, .end = source_frames } });
}

const RuntimeFixture = struct {
    control: *runtime.ControlRuntime,
    renderer: *runtime.RuntimeRenderer,
    owner: *runtime.SampleOwner,
    group: runtime.GroupHandle,
    block: @import("sme-scheduler").Handle,

    fn init(samples: []const f32, layout: channels.ChannelLayout) !RuntimeFixture {
        const control = try runtime.ControlRuntime.create(allocator);
        errdefer allocator.destroy(control);
        const owner = try allocator.create(runtime.SampleOwner);
        errdefer allocator.destroy(owner);
        owner.* = try runtime.SampleOwner.init(samples);
        const renderer = try allocator.create(runtime.RuntimeRenderer);
        errdefer allocator.destroy(renderer);
        renderer.* = try runtime.RuntimeRenderer.initWithLayout(control, 48_000, layout);
        const group = try control.prepareMusicGroup(.{ .segment = 1, .generation = 1, .layout = layout, .layers = &.{.{ .owner = owner, .layout = layout, .generation = 1 }}, .loop = .{ .start = 0, .end = source_frames } }, layout, 48_000);
        const command: runtime.ScheduledCommand = .{
            .identity = .{ .command_id = 1, .token = .{ .context = @enumFromInt(1), .transport_epoch = @enumFromInt(1), .plan_id = @enumFromInt(1), .plan_epoch = @enumFromInt(1), .phase_id = @enumFromInt(1), .asset_generation = @enumFromInt(1) }, .phase_order = 0, .execute_frame = 0, .group_id = 1 },
            .payload = .{ .group_start = .{ .group = group } },
        };
        const block = try control.prepareSchedule(0, 1, &.{command});
        try control.submitSchedule(block);
        _ = try control.controlTick(runtime.max_control_drain);
        return .{ .control = control, .renderer = renderer, .owner = owner, .group = group, .block = block };
    }

    fn deinit(self: RuntimeFixture) !void {
        const result = (try self.control.scheduleResult(self.block)).?;
        try std.testing.expectEqual(@as(u64, 0), result.receipts[0].executed_frame);
        try self.control.releaseSchedule(self.block);
        try self.control.submitShutdown();
        _ = try self.control.controlTick(runtime.max_control_drain);
        var tail: [256 * 8]f32 = undefined;
        const count = self.renderer.mixer.output_layout.count;
        self.renderer.render(tail[0 .. 256 * count], 256, count);
        _ = try self.control.controlTick(runtime.max_control_drain);
        try self.control.releaseMusicGroup(self.group);
        self.owner.retire();
        try self.control.destroy();
        try std.testing.expect(self.owner.canDestroy());
        allocator.destroy(self.owner);
        allocator.destroy(self.renderer);
        allocator.destroy(self.control);
    }
};

fn checkMarkers(output: []const f32, source: []const f32, channels_count: u16, first: usize) !void {
    for (output, 0..) |sample, i| try std.testing.expectEqual(source[((first + i / channels_count) % source_frames) * channels_count + i % channels_count], sample);
}

fn checkConservation(adapter: *const device.RuntimeFixedQuantumAdapter, submitted: u64) !void {
    const a = adapter.accounting();
    const publication = adapter.tryAccounting().?;
    try std.testing.expectEqual(submitted, a.submitted_frames);
    try std.testing.expectEqual(a.generated_frames, a.submitted_frames + a.pending_frames + a.flushed_frames);
    try std.testing.expectEqual(a.generated_frames, publication.generated_frames);
    try std.testing.expectEqual(a.pending_frames, a.pending_end_frame - a.pending_start_frame);
    try std.testing.expectEqual(a.pending_frames, publication.pending_frames);
}

test "TASK005 legacy and runtime FIFOs route 1 2 6 8 channels across all partial callbacks" {
    for (channels.canonical_layouts) |layout| {
        const source = try markers(layout);
        defer allocator.free(source);
        for ([_]u32{ 256, 1024 }) |quantum| {
            const engine = try allocator.create(audio.Engine);
            defer allocator.destroy(engine);
            engine.* = try audio.Engine.init(.{ .channels = layout.count, .output_layout = layout, .quantum_frames = quantum });
            try startLegacy(engine, source, layout);
            var legacy = try device.FixedQuantumAdapter.init(engine);
            const fixture = try RuntimeFixture.init(source, layout);
            var production = try device.RuntimeFixedQuantumAdapter.init(fixture.renderer, quantum, layout.count);
            var total: usize = 0;
            for (0..3) |_| for (callback_sizes) |frames| {
                const count = try channels.sampleCount(frames, layout.count);
                const guarded = try allocator.alloc(f32, count + 2);
                defer allocator.free(guarded);
                @memset(guarded, -999);
                try legacy.renderChecked(guarded[1 .. count + 1], frames);
                try std.testing.expectEqual(@as(f32, -999), guarded[0]);
                try std.testing.expectEqual(@as(f32, -999), guarded[count + 1]);
                try checkMarkers(guarded[1 .. count + 1], source, layout.count, total);
                @memset(guarded, -777);
                try production.renderChecked(guarded[1 .. count + 1], frames);
                try std.testing.expectEqual(@as(f32, -777), guarded[0]);
                try std.testing.expectEqual(@as(f32, -777), guarded[count + 1]);
                try checkMarkers(guarded[1 .. count + 1], source, layout.count, total);
                total += frames;
                try checkConservation(&production, total);
                try std.testing.expectEqual(@as(usize, 0), legacy.pending_len % layout.count);
                try std.testing.expectEqual(@as(usize, 0), legacy.pending_start % layout.count);
                try std.testing.expectEqual(@as(usize, 0), production.pending_len % layout.count);
                try std.testing.expectEqual(@as(u64, total + legacy.pending_len / layout.count), engine.telemetrySnapshot().rendered_frames);
            };
            try std.testing.expectEqual(@as(u64, 15), engine.telemetrySnapshot().callback_count);
            try std.testing.expectEqual(@as(u64, 15), fixture.renderer.telemetry.snapshot().callback_count);
            const flushed = try production.changeEpoch(2);
            try std.testing.expectEqual(flushed.discarded.end - flushed.discarded.start, production.accounting().flushed_frames);
            try checkConservation(&production, total);
            try fixture.deinit();
        }
    }
}

test "TASK005 adapters reject invalid counts lengths and overflow before rendering" {
    const engine = try allocator.create(audio.Engine);
    defer allocator.destroy(engine);
    engine.* = try audio.Engine.init(.{});
    var legacy = try device.FixedQuantumAdapter.init(engine);
    var wrong: [3]f32 = @splat(123);
    try std.testing.expectError(error.InvalidArgument, legacy.renderChecked(&wrong, 2));
    try std.testing.expectEqual(@as(u64, 0), engine.telemetrySnapshot().rendered_frames);
    engine.config.channels = 0;
    try std.testing.expectError(error.UnsupportedChannelLayout, device.FixedQuantumAdapter.init(engine));
    engine.config.channels = 9;
    try std.testing.expectError(error.UnsupportedChannelLayout, device.FixedQuantumAdapter.init(engine));
    const control = try runtime.ControlRuntime.create(allocator);
    defer allocator.destroy(control);
    var renderer = runtime.RuntimeRenderer.init(control, 48_000);
    try std.testing.expectError(error.UnsupportedChannelLayout, device.RuntimeFixedQuantumAdapter.init(&renderer, 256, 0));
    try std.testing.expectError(error.UnsupportedChannelLayout, device.RuntimeFixedQuantumAdapter.init(&renderer, 256, 6));
    try std.testing.expectError(error.InvalidArgument, device.RuntimeFixedQuantumAdapter.init(&renderer, 1025, 2));
    var adapter = try device.RuntimeFixedQuantumAdapter.init(&renderer, 256, 2);
    try std.testing.expectError(error.InvalidArgument, adapter.renderChecked(&wrong, 2));
    try std.testing.expectEqual(@as(u64, 0), renderer.renderFrame());
    try std.testing.expectError(error.ArithmeticOverflow, channels.sampleCount(std.math.maxInt(usize), 8));
    try control.destroy();
}

const ParsedWav = struct {
    count: u16,
    mask: u32,
    rate: u32,
    data: []const u8,
    extensible: bool,
};
fn u16le(bytes: []const u8) u16 {
    return std.mem.readInt(u16, bytes[0..2], .little);
}
fn u32le(bytes: []const u8) u32 {
    return std.mem.readInt(u32, bytes[0..4], .little);
}
fn parseWav(bytes: []const u8) !ParsedWav {
    try std.testing.expectEqualStrings("RIFF", bytes[0..4]);
    try std.testing.expectEqual(bytes.len - 8, u32le(bytes[4..8]));
    try std.testing.expectEqualStrings("WAVE", bytes[8..12]);
    var result: ParsedWav = undefined;
    var found_fmt = false;
    var found_data = false;
    var offset: usize = 12;
    while (offset + 8 <= bytes.len) {
        const tag = bytes[offset..][0..4];
        const size = u32le(bytes[offset + 4 ..]);
        const chunk = bytes[offset + 8 ..][0..size];
        if (std.mem.eql(u8, tag, "fmt ")) {
            result.count = u16le(chunk[2..]);
            result.rate = u32le(chunk[4..]);
            result.extensible = u16le(chunk) == 0xfffe;
            try std.testing.expectEqual(@as(u16, 16), u16le(chunk[14..]));
            try std.testing.expectEqual(result.count * 2, u16le(chunk[12..]));
            try std.testing.expectEqual(result.rate * result.count * 2, u32le(chunk[8..]));
            if (result.extensible) {
                try std.testing.expectEqual(@as(u32, 40), size);
                try std.testing.expectEqual(@as(u16, 22), u16le(chunk[16..]));
                try std.testing.expectEqual(@as(u16, 16), u16le(chunk[18..]));
                result.mask = u32le(chunk[20..]);
                try std.testing.expectEqualSlices(u8, &.{ 1, 0, 0, 0, 0, 0, 0x10, 0, 0x80, 0, 0, 0xaa, 0, 0x38, 0x9b, 0x71 }, chunk[24..40]);
            } else {
                try std.testing.expectEqual(@as(u16, 1), u16le(chunk));
                result.mask = if (result.count == 1) 4 else 3;
            }
            found_fmt = true;
        } else if (std.mem.eql(u8, tag, "data")) {
            result.data = chunk;
            found_data = true;
        }
        offset += 8 + size + size % 2;
    }
    try std.testing.expect(found_fmt and found_data and offset == bytes.len);
    return result;
}

fn checkWav(bytes: []const u8, layout: channels.ChannelLayout, source: []const f32, frames: u32, first_frame: usize) !void {
    const parsed = try parseWav(bytes);
    try std.testing.expectEqual(layout.count, parsed.count);
    try std.testing.expectEqual(layout.mask, parsed.mask);
    try std.testing.expectEqual(@as(u32, 48_000), parsed.rate);
    try std.testing.expectEqual(frames * layout.count * 2, parsed.data.len);
    var max_quantization_error: f32 = 0;
    for (0..frames * layout.count) |i| {
        const pcm = std.mem.readInt(i16, parsed.data[i * 2 ..][0..2], .little);
        const decoded: f32 = @as(f32, @floatFromInt(pcm)) / 32767;
        const expected = source[(first_frame * layout.count + i) % source.len];
        if (expected == 0) try std.testing.expectEqual(@as(i16, 0), pcm);
        max_quantization_error = @max(max_quantization_error, @abs(expected - decoded));
    }
    // Separate from exact float PCM checks: truncation is at most one PCM16 LSB.
    try std.testing.expect(max_quantization_error <= 1.0 / 32767.0);
}

test "TASK005 legacy and public runtime offline PCM WAV round trips preserve speaker masks" {
    const layouts = channels.canonical_layouts ++ [_]channels.ChannelLayout{
        try channels.ChannelLayout.init(.explicit_mask, 3, 0x10005),
        try channels.ChannelLayout.init(.explicit_mask, 2, 0x600),
        try channels.ChannelLayout.init(.explicit_mask, 1, 0x1000),
        try channels.ChannelLayout.init(.explicit_mask, 4, 0xf),
        try channels.ChannelLayout.init(.explicit_mask, 5, 0x1f),
        try channels.ChannelLayout.init(.explicit_mask, 7, 0x7f),
    };
    for (layouts) |layout| {
        const source = try markers(layout);
        defer allocator.free(source);
        const engine = try allocator.create(audio.Engine);
        defer allocator.destroy(engine);
        engine.* = try audio.Engine.init(.{ .channels = layout.count, .output_layout = layout });
        try startLegacy(engine, source, layout);
        var legacy = device.OfflineBackend.init(engine);
        const pcm = try legacy.renderPcm(allocator, source_frames);
        defer pcm.deinit(allocator);
        try std.testing.expectEqual(layout.mask, pcm.layout.mask);
        try std.testing.expectEqual(layout.count, pcm.layout.count);
        try checkMarkers(pcm.samples, source, layout.count, 0);
        // Exactly one source loop consumed; WAV starts at the same marker.
        var legacy_bytes: [10000]u8 = undefined;
        var legacy_writer = std.Io.Writer.fixed(&legacy_bytes);
        try legacy.renderWav(&legacy_writer, 529);
        try checkWav(legacy_writer.buffered(), layout, source, 529, 0);
        const fixture = try RuntimeFixture.init(source, layout);
        var production = try device.RuntimeOfflineBackend.init(fixture.renderer, 256, layout.count);
        const runtime_pcm = try production.renderPcm(allocator, source_frames);
        defer runtime_pcm.deinit(allocator);
        try std.testing.expectEqual(layout.mask, runtime_pcm.layout.mask);
        try std.testing.expectEqualSlices(f32, pcm.samples, runtime_pcm.samples);
        var runtime_bytes: [10000]u8 = undefined;
        var runtime_writer = std.Io.Writer.fixed(&runtime_bytes);
        try production.renderWav(&runtime_writer, 529);
        try checkWav(runtime_writer.buffered(), layout, source, 529, 0);
        try std.testing.expectEqualSlices(u8, legacy_writer.buffered(), runtime_writer.buffered());
        try checkConservation(&production.adapter, source_frames + 529);
        var temporary = std.testing.tmpDir(.{});
        defer temporary.cleanup();
        try temporary.dir.writeFile(std.testing.io, .{ .sub_path = "legacy.wav", .data = "" });
        try temporary.dir.writeFile(std.testing.io, .{ .sub_path = "runtime.wav", .data = "" });
        const legacy_path = try temporary.dir.realPathFileAlloc(std.testing.io, "legacy.wav", allocator);
        defer allocator.free(legacy_path);
        const runtime_path = try temporary.dir.realPathFileAlloc(std.testing.io, "runtime.wav", allocator);
        defer allocator.free(runtime_path);
        // 1/64 second is exact in binary and produces exactly 750 frames.
        try legacy.renderWavFile(std.testing.io, legacy_path, 1.0 / 64.0);
        try production.renderWavFile(std.testing.io, runtime_path, 1.0 / 64.0);
        const legacy_file = try temporary.dir.readFileAlloc(std.testing.io, "legacy.wav", allocator, .limited(20000));
        defer allocator.free(legacy_file);
        const runtime_file = try temporary.dir.readFileAlloc(std.testing.io, "runtime.wav", allocator, .limited(20000));
        defer allocator.free(runtime_file);
        try checkWav(legacy_file, layout, source, 750, source_frames + 529);
        try checkWav(runtime_file, layout, source, 750, source_frames + 529);
        try std.testing.expectEqualSlices(u8, legacy_file, runtime_file);
        try checkConservation(&production.adapter, source_frames + 529 + 750);
        try fixture.deinit();
    }
}

test "TASK005 WAV sizes are checked before header writes" {
    var bytes: [68]u8 = @splat(0xab);
    var writer = std.Io.Writer.fixed(&bytes);
    try std.testing.expectError(error.ArithmeticOverflow, device.writeWavHeader(&writer, std.math.maxInt(u32), 48_000, channels.surround_7_1));
    try std.testing.expectEqual(@as(usize, 0), writer.buffered().len);
    try std.testing.expectError(error.ArithmeticOverflow, device.writeWavHeader(&writer, 1, std.math.maxInt(u32), channels.stereo));
    try std.testing.expectEqual(@as(usize, 0), writer.buffered().len);
}

test "TASK005 strict native negotiation refuses hidden downmix and unknown speakers" {
    const stereo = channels.stereo.order[0..2];
    const surround = channels.surround_5_1.order[0..6];
    try std.testing.expectError(error.UnsupportedChannelLayout, device.NegotiatedOutput.prepare(.{ .layout = channels.surround_5_1 }, stereo, surround));
    try std.testing.expectError(error.UnsupportedChannelLayout, device.NegotiatedOutput.prepare(.{ .layout = channels.surround_5_1 }, surround, stereo));
    try std.testing.expectError(error.UnsupportedChannelLayout, device.NegotiatedOutput.prepare(.{}, &.{ .fl, .fl }, stereo));
    try std.testing.expectError(error.UnsupportedChannelLayout, device.NegotiatedOutput.prepare(.{}, &.{ .fc, .lfe }, stereo));
    try std.testing.expectError(error.InvalidArgument, device.NegotiatedOutput.prepare(.{ .policy = .explicit_conversion }, stereo, stereo));
    const prepared = try device.NegotiatedOutput.prepare(.{ .layout = channels.surround_5_1, .policy = .explicit_conversion, .conversion_target = channels.stereo }, stereo, &.{ .fr, .fl });
    try std.testing.expectEqual(channels.surround_5_1.mask, prepared.record.requested.mask);
    try std.testing.expectEqual(channels.stereo.mask, prepared.record.negotiated.layout.mask);
    try std.testing.expectEqual(.explicit_conversion, prepared.record.reason);
    try std.testing.expectEqual(prepared.matrix.id, prepared.record.matrix_id);
    try std.testing.expectEqual(@as(u8, 1), prepared.permutation.source_for_destination[0]);
}

test "TASK005 bounded explicit conversion and reordered callback preserve frame accounting" {
    const layout = channels.surround_7_1;
    const source = try markers(layout);
    defer allocator.free(source);
    const prepared = try device.NegotiatedOutput.prepare(.{ .layout = layout, .policy = .explicit_conversion, .conversion_target = channels.stereo }, &.{ .fr, .fl }, &.{ .fr, .fl });
    const engine = try allocator.create(audio.Engine);
    defer allocator.destroy(engine);
    engine.* = try audio.Engine.init(.{ .channels = layout.count, .output_layout = layout });
    try startLegacy(engine, source, layout);
    var legacy = try device.FixedQuantumAdapter.init(engine);
    const fixture = try RuntimeFixture.init(source, layout);
    var production = try device.RuntimeFixedQuantumAdapter.init(fixture.renderer, 256, layout.count);
    var scratch: [device.max_pending_samples]f32 = undefined;
    var guarded: [1025 * 2 + 2]f32 = @splat(-333);
    var expected_buffer: [1025 * 2 + 2]f32 = @splat(-444);
    var first: usize = 0;
    for (callback_sizes) |frames| {
        const count = frames * 2;
        try prepared.render(&legacy, &scratch, expected_buffer[1 .. count + 1], frames);
        try prepared.render(&production, &scratch, guarded[1 .. count + 1], frames);
        try std.testing.expectEqualSlices(f32, expected_buffer[1 .. count + 1], guarded[1 .. count + 1]);
        for (0..frames) |frame| {
            const source_frame = (first + frame) % source_frames;
            const speaker = source_frame % layout.count;
            const value = source[source_frame * layout.count + speaker];
            var left: f32 = 0;
            var right: f32 = 0;
            switch (speaker) {
                0 => left = value,
                1 => right = value,
                2 => {
                    left = value * channels.half_power;
                    right = left;
                },
                3 => {},
                4, 6 => left = value * channels.half_power,
                5, 7 => right = value * channels.half_power,
                else => unreachable,
            }
            try std.testing.expectEqual(right, guarded[1 + frame * 2]);
            try std.testing.expectEqual(left, guarded[2 + frame * 2]);
        }
        first += frames;
        try checkConservation(&production, first);
    }
    try std.testing.expectEqual(@as(f32, -333), guarded[0]);
    try std.testing.expectEqual(@as(f32, -333), guarded[guarded.len - 1]);
    try std.testing.expectEqual(@as(u64, 5), fixture.renderer.telemetry.snapshot().callback_count);
    try fixture.deinit();
}

test "TASK005 real miniaudio explicit null backend negotiates 1 2 6 8 channels" {
    for (channels.canonical_layouts) |layout| {
        const engine = try allocator.create(audio.Engine);
        defer allocator.destroy(engine);
        engine.* = try audio.Engine.init(.{ .channels = layout.count, .output_layout = layout });
        var legacy = device.MiniaudioBackend.init(engine);
        try legacy.open(.{ .channels = layout.count, .backend = .null_backend });
        try std.testing.expectEqual(layout.mask, legacy.output.?.record.negotiated.layout.mask);
        try std.testing.expectEqual(layout.count, legacy.output.?.record.callback.layout.count);
        try std.testing.expectEqual(.null_backend, legacy.output.?.record.backend);
        legacy.deinit();
        const control = try runtime.ControlRuntime.create(allocator);
        defer allocator.destroy(control);
        var renderer = try runtime.RuntimeRenderer.initWithLayout(control, 48_000, layout);
        var backend = try device.RuntimeMiniaudioBackend.init(&renderer, 256, layout.count);
        try backend.open(.{ .channels = layout.count, .backend = .null_backend });
        try std.testing.expectEqual(layout.mask, backend.output.?.record.negotiated.layout.mask);
        try std.testing.expectEqual(layout.count, backend.output.?.record.callback.layout.count);
        try std.testing.expectEqual(.null_backend, backend.output.?.record.backend);
        backend.deinit();
        try control.destroy();
    }
}

test "TASK005 matching permutation routes every 7.1 speaker without implicit conversion" {
    const layout = channels.surround_7_1;
    const order = [_]channels.Speaker{ .sr, .fl, .lfe, .br, .fc, .sl, .fr, .bl };
    const prepared = try device.NegotiatedOutput.prepare(.{ .layout = layout }, &order, &order);
    const samples = try markers(layout);
    defer allocator.free(samples);
    const fixture = try RuntimeFixture.init(samples, layout);
    var adapter = try device.RuntimeFixedQuantumAdapter.init(fixture.renderer, 256, layout.count);
    var scratch: [device.max_pending_samples]f32 = undefined;
    var output: [257 * 8]f32 = undefined;
    try prepared.render(&adapter, &scratch, &output, 257);
    for (0..257) |frame| for (order, 0..) |speaker, destination| {
        try std.testing.expectEqual(samples[frame * 8 + layout.index(speaker).?], output[frame * 8 + destination]);
    };
    try std.testing.expectEqual(.strict_match, prepared.record.reason);
    try checkConservation(&adapter, 257);
    try fixture.deinit();
}

test "TASK005 explicit stereo conversion opens real null device without changing source FIFO" {
    const control = try runtime.ControlRuntime.create(allocator);
    defer allocator.destroy(control);
    var renderer = try runtime.RuntimeRenderer.initWithLayout(control, 48_000, channels.surround_5_1);
    var backend = try device.RuntimeMiniaudioBackend.init(&renderer, 256, 6);
    try std.testing.expectError(error.UnsupportedChannelLayout, backend.open(.{ .channels = 2, .backend = .null_backend }));
    try std.testing.expectEqual(.closed, backend.state);
    try std.testing.expect(!backend.context_initialized);
    try backend.open(.{ .channels = 2, .backend = .null_backend, .output_layout_request = .{ .layout = channels.surround_5_1, .policy = .explicit_conversion, .conversion_target = channels.stereo } });
    try std.testing.expectEqual(@as(u16, 6), backend.adapter.channels);
    try std.testing.expectEqual(@as(u16, 6), renderer.mixer.output_layout.count);
    try std.testing.expectEqual(@as(u16, 2), backend.output.?.record.negotiated.layout.count);
    try std.testing.expectEqual(.explicit_conversion, backend.output.?.record.reason);
    try backend.start();
    // Observe the real null worker's callback, with a bounded startup allowance.
    for (0..100) |_| {
        if (renderer.telemetry.snapshot().callback_count != 0) break;
        try std.Io.sleep(std.testing.io, .fromMilliseconds(10), .awake);
    }
    backend.notifyLost();
    try std.testing.expectEqual(.lost, backend.state);
    try std.testing.expectEqual(@as(u64, 2), backend.adapter.device_epoch);
    try std.testing.expect(!backend.context_initialized);
    try backend.reopen();
    try std.testing.expectEqual(.running, backend.state);
    try std.testing.expectEqual(@as(u32, 2), backend.generation);
    try std.testing.expectEqual(.explicit_conversion, backend.output.?.record.reason);
    backend.stop();
    try std.testing.expect(renderer.telemetry.snapshot().callback_count > 0);
    try std.testing.expectEqual(.stopped, backend.state);
    try std.testing.expect(!backend.context_initialized);
    try checkConservation(&backend.adapter, backend.adapter.submitted_frames);
    backend.deinit();
    try control.destroy();
}

test "TASK005 explicit device downmix keeps above-unity float values before export clipping" {
    const layout = channels.surround_5_1;
    const source = try markers(layout);
    defer allocator.free(source);
    @memset(source, 0.5);
    const fixture = try RuntimeFixture.init(source, layout);
    var adapter = try device.RuntimeFixedQuantumAdapter.init(fixture.renderer, 256, layout.count);
    const prepared = try device.NegotiatedOutput.prepare(.{ .layout = layout, .policy = .explicit_conversion, .conversion_target = channels.stereo }, &.{ .fl, .fr }, &.{ .fl, .fr });
    var scratch: [device.max_pending_samples]f32 = undefined;
    var output: [2]f32 = undefined;
    try prepared.render(&adapter, &scratch, &output, 1);
    const expected: f32 = 0.5 + 0.5 * channels.half_power + 0.5 * channels.half_power;
    try std.testing.expect(expected > 1);
    try std.testing.expectEqual(expected, output[0]);
    try std.testing.expectEqual(expected, output[1]);
    try fixture.deinit();
}

test "TASK005 quantum-ahead frontier overflow fails atomically on both adapters and explicit conversion" {
    const control = try runtime.ControlRuntime.create(allocator);
    defer allocator.destroy(control);
    control.scheduled.render_frame.store(std.math.maxInt(u64) - 128, .release);
    var renderer = try runtime.RuntimeRenderer.initWithLayout(control, 48_000, channels.surround_5_1);
    var adapter = try device.RuntimeFixedQuantumAdapter.init(&renderer, 256, 6);
    var output: [6]f32 = @splat(77);
    try std.testing.expectError(error.ArithmeticOverflow, adapter.renderChecked(&output, 1));
    try std.testing.expectEqual(@as(u64, 0), adapter.submitted_frames);
    try std.testing.expectEqual(@as(usize, 0), adapter.pending_len);
    try std.testing.expectEqual(@as(u64, 0), renderer.telemetry.snapshot().callback_count);
    for (output) |sample| try std.testing.expectEqual(@as(f32, 77), sample);
    const converted = try device.NegotiatedOutput.prepare(.{ .layout = channels.surround_5_1, .policy = .explicit_conversion, .conversion_target = channels.stereo }, &.{ .fl, .fr }, &.{ .fl, .fr });
    var scratch: [device.max_pending_samples]f32 = undefined;
    try std.testing.expectError(error.ArithmeticOverflow, converted.render(&adapter, &scratch, output[0..2], 1));
    try std.testing.expectEqual(@as(u64, 0), adapter.submitted_frames);
    try std.testing.expectEqual(@as(u64, 0), renderer.telemetry.snapshot().callback_count);
    try control.destroy();
    var engine = try audio.Engine.init(.{});
    engine.telemetry.rendered_frames.store(std.math.maxInt(u64) - 128, .monotonic);
    var legacy = try device.FixedQuantumAdapter.init(&engine);
    try std.testing.expectError(error.ArithmeticOverflow, legacy.renderChecked(output[0..2], 1));
    try std.testing.expectEqual(@as(usize, 0), legacy.pending_len);
    try std.testing.expectEqual(@as(u64, 0), engine.telemetry.snapshot().callback_count);
}

test "TASK005 existing pending frames remain consumable at the final representable render frontier" {
    const control = try runtime.ControlRuntime.create(allocator);
    defer allocator.destroy(control);
    control.scheduled.render_frame.store(std.math.maxInt(u64) - 256, .release);
    var renderer = try runtime.RuntimeRenderer.initWithLayout(control, 48_000, channels.mono);
    var adapter = try device.RuntimeFixedQuantumAdapter.init(&renderer, 256, 1);
    var first: [1]f32 = undefined;
    try adapter.renderChecked(&first, 1);
    try std.testing.expectEqual(std.math.maxInt(u64), renderer.renderFrame());
    var guard: [256]f32 = @splat(99);
    const before = adapter.accounting();
    try std.testing.expectError(error.ArithmeticOverflow, adapter.renderChecked(&guard, 256));
    try std.testing.expectEqualDeep(before, adapter.accounting());
    for (guard) |sample| try std.testing.expectEqual(@as(f32, 99), sample);
    const identity_output = try device.NegotiatedOutput.prepare(.{ .layout = channels.mono }, &.{.fc}, &.{.fc});
    var scratch: [device.max_pending_samples]f32 = undefined;
    try std.testing.expectError(error.ArithmeticOverflow, identity_output.render(&adapter, &scratch, &guard, 256));
    try std.testing.expectEqualDeep(before, adapter.accounting());
    for (guard) |sample| try std.testing.expectEqual(@as(f32, 99), sample);
    try adapter.renderChecked(guard[0..0], 0);
    try identity_output.render(&adapter, &scratch, guard[0..0], 0);
    try std.testing.expectEqualDeep(before, adapter.accounting());
    var pending: [255]f32 = undefined;
    try adapter.renderChecked(&pending, 255);
    try std.testing.expectEqual(@as(u64, 256), adapter.submitted_frames);
    try std.testing.expectEqual(@as(usize, 0), adapter.pending_len);
    try checkConservation(&adapter, 256);
    try std.testing.expectError(error.ArithmeticOverflow, adapter.renderChecked(&first, 1));
    try checkConservation(&adapter, 256);
    try control.destroy();
}

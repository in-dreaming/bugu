const std = @import("std");
const streaming = @import("sme-streaming");
const opus = @import("sme-opus");
const indexer = @import("sme-stream-index");
const fixtures = @import("sme-opus-fixtures");
const trace = @import("sme-trace");
const a = std.testing.allocator;
const Memory = struct {
    bytes: []const u8,
    reads: usize = 0,
    max_read: usize = 0,
    fail: bool = false,
    fn read(context: *anyopaque, offset: u64, destination: []u8) opus.Error!void {
        const self: *Memory = @ptrCast(@alignCast(context));
        self.reads += 1;
        self.max_read = @max(self.max_read, destination.len);
        if (self.fail or offset > self.bytes.len or destination.len > self.bytes.len - offset) return error.TruncatedContainer;
        @memcpy(destination, self.bytes[@intCast(offset)..][0..destination.len]);
    }
    fn source(self: *Memory) opus.ByteSource {
        return .{ .context = self, .length = self.bytes.len, .read_at = read };
    }
};
fn asset(memory: *Memory, index: *const indexer.Index) streaming.Asset {
    return .{ .sound_index = 0, .sound = .{ .key = .{ .id = 11 }, .storage = .streaming, .layout = index.info.layout, .channels = index.info.channels, .channel_mask = index.info.channel_mask, .frames = index.info.audible_frames, .blob_length = memory.bytes.len, .audio_hash = index.encoded_hash, .chunks = .{ .count = @intCast(index.chunks.len) }, .seeks = .{ .count = @intCast(index.seeks.len) } }, .codec = index.info.codec(@splat(1)), .info = index.info, .chunks = index.chunks, .seeks = index.seeks, .source = memory.source() };
}
fn profile() streaming.StreamCapacityProfile {
    return .{ .max_streams = 4, .job_capacity = 4, .completion_capacity = 4, .ring_frames = 1024, .decode_chunk_frames = 128, .critical_frames = 64, .low_frames = 256, .high_frames = 768, .max_encoded_chunk_bytes = 65536 };
}
fn options() streaming.stream.Open {
    return .{ .generation = 1, .transport_epoch = 1, .group = 21, .layer = 31, .deadline_frame = 2400 };
}
fn position(order: u64) trace.schema.Position {
    return .{ .accepted_control_frame = order * 64, .control_tick = order, .input_order = 0 };
}
fn fill(service: *streaming.Service, handle: streaming.Handle, sequence: *u64) !void {
    while (try service.request(handle) != null) {
        _ = try service.workerOne();
        _ = (try service.acceptCompleted(position(sequence.*))).?;
        sequence.* += 1;
    }
}
fn continuous(encoded: []const u8) ![]f32 {
    var scan = try opus.inspect(a, encoded);
    defer scan.deinit();
    var decoder = try opus.Decoder.prepare(a, scan.info, opus.scanReader(&scan), scan.packets[2].byte_offset);
    defer decoder.deinit();
    const pcm = try a.alloc(f32, @intCast(scan.info.audible_frames * scan.info.channels));
    errdefer a.free(pcm);
    const result = try decoder.decode(pcm);
    try std.testing.expect(result.eos);
    try decoder.validatePayloadToEnd();
    return pcm;
}
test "release profile exact frame capacities, hashes, checked units and watermark edges" {
    const p = streaming.release_profile;
    try p.validate();
    try std.testing.expectEqual(@as(u32, 8192), p.ring_frames);
    try std.testing.expectEqual(@as(u32, 1024), p.decode_chunk_frames);
    try std.testing.expectEqual(@as(u16, 48), p.max_streams);
    try std.testing.expectEqual(@as(usize, 14_155_776), try p.pcmBytes());
    const f = streaming.prefetch;
    try std.testing.expectEqual(f.Watermark.critical, f.watermark(p, p.critical_frames - 1));
    try std.testing.expectEqual(f.Watermark.low, f.watermark(p, p.critical_frames));
    try std.testing.expectEqual(f.Watermark.low, f.watermark(p, p.low_frames - 1));
    try std.testing.expectEqual(f.Watermark.filling, f.watermark(p, p.low_frames));
    try std.testing.expectEqual(f.Watermark.filling, f.watermark(p, p.high_frames - 1));
    try std.testing.expectEqual(f.Watermark.high, f.watermark(p, p.high_frames));
    var bad = p;
    bad.low_frames = bad.high_frames;
    try std.testing.expectError(error.InvalidStreamProfile, bad.validate());
    bad = p;
    bad.ring_frames = bad.high_frames + 1;
    try std.testing.expectError(error.InvalidStreamProfile, bad.validate());
    bad = p;
    bad.max_channels = 0;
    try std.testing.expectError(error.InvalidStreamProfile, bad.validate());
    try std.testing.expect(!std.mem.eql(u8, &p.hash(), &bad.hash()));
    const unknown = f.project(p, 100, 0, 1024, 0, null, 96000, 512);
    try std.testing.expect(!unknown.ready and unknown.estimated_ready_frame == null);
    var rate: f.Throughput = .{};
    try rate.observe(48000, 1_000_000_000);
    try std.testing.expectEqual(@as(?u64, 24000), rate.frames_per_second);
    const estimated = f.project(p, 100, 0, 1024, 1024, rate.frames_per_second, 96000, 512);
    try std.testing.expectEqual(@as(?u64, 5220), estimated.estimated_ready_frame);
}
test "real Opus continuously wraps small ring with no render I/O and exact PCM" {
    for (fixtures.cases) |fixture| {
        var index = try indexer.build(a, fixture.encoded, .{ .interval_frames = 4800, .target_chunk_bytes = 1200, .max_chunk_bytes = 65536 });
        defer index.deinit();
        var source: Memory = .{ .bytes = fixture.encoded };
        var media = asset(&source, &index);
        const expected = try continuous(fixture.encoded);
        defer a.free(expected);
        const service = try streaming.Service.create(a, profile());
        defer service.destroy() catch unreachable;
        const handle = try service.open(&media, options());
        const ring = try service.ringFor(handle);
        try ring.retain();
        var sequence: u64 = 1;
        var output: [8]f32 = undefined;
        for (0..@intCast(index.info.audible_frames)) |frame| {
            if (ring.available() < profile().low_frames) try fill(service, handle, &sequence);
            const reads = source.reads;
            try std.testing.expect(ring.peek(frame, 0, output[0..index.info.channels]));
            try std.testing.expectEqualSlices(f32, expected[frame * index.info.channels ..][0..index.info.channels], output[0..index.info.channels]);
            ring.consume();
            try std.testing.expectEqual(reads, source.reads);
        }
        try std.testing.expectEqual(@as(u64, 0), ring.available());
        try std.testing.expect((try service.request(handle)) == null);
        ring.release();
        try service.close(handle);
        try std.testing.expectEqual(@as(u32, 1), media.references.load(.acquire));
        try std.testing.expect(source.reads > 0 and source.max_read <= profile().max_encoded_chunk_bytes);
    }
}
test "required data late is not ready, cancellation discards real completed work and retains leases" {
    var index = try indexer.build(a, fixtures.cases[0].encoded, .{});
    defer index.deinit();
    var source: Memory = .{ .bytes = fixtures.cases[0].encoded };
    var media = asset(&source, &index);
    const service = try streaming.Service.create(a, profile());
    defer service.destroy() catch unreachable;
    const handle = try service.open(&media, options());
    const ring = try service.ringFor(handle);
    try ring.retain();
    _ = try service.request(handle);
    const unready = try service.readiness(handle, position(1), 1, 1);
    try std.testing.expect(!unready.payload.readiness_snapshot.expected.ready);
    try std.testing.expect(unready.payload.readiness_snapshot.expected.estimated_ready_frame == null);
    try std.testing.expect((try service.acceptCompleted(position(2))) == null);
    _ = try service.workerOne();
    try service.cancel(handle);
    try std.testing.expectError(error.DrainPending, service.close(handle));
    const result = (try service.acceptCompleted(position(3))).?;
    try std.testing.expect(result.stale);
    try std.testing.expectEqual(trace.schema.Readiness.cancelled, result.input.payload.worker.state);
    try std.testing.expectEqual(@as(u64, 0), ring.available());
    try std.testing.expectError(error.DrainPending, service.close(handle));
    media.retire();
    try std.testing.expect(!media.canDestroy());
    ring.release();
    try service.close(handle);
    try std.testing.expect(media.canDestroy());
    try std.testing.expectError(error.StaleStream, service.ringFor(handle));
}
test "actual corrupt chunk and failing source become accepted typed failures" {
    var index = try indexer.build(a, fixtures.cases[0].encoded, .{});
    defer index.deinit();
    const bytes = try a.dupe(u8, fixtures.cases[0].encoded);
    defer a.free(bytes);
    var source: Memory = .{ .bytes = bytes };
    var media = asset(&source, &index);
    const service = try streaming.Service.create(a, profile());
    defer service.destroy() catch unreachable;
    bytes[bytes.len - 1] ^= 1;
    const handle = try service.open(&media, options());
    _ = try service.request(handle);
    _ = try service.workerOne();
    const failed = (try service.acceptCompleted(position(1))).?;
    try std.testing.expectEqual(@intFromEnum(streaming.stream.Failure.hash), failed.input.payload.worker.failure_code);
    try std.testing.expectEqual(streaming.stream.Failure.hash, try service.failure(handle));
    try service.close(handle);
    source.fail = true;
    const io_handle = try service.open(&media, options());
    _ = try service.request(io_handle);
    _ = try service.workerOne();
    const io_failed = (try service.acceptCompleted(position(2))).?;
    try std.testing.expectEqual(@intFromEnum(streaming.stream.Failure.io), io_failed.input.payload.worker.failure_code);
    try service.close(io_handle);
}

test "real index replacement seeks, loop boundaries and trimmed EOS match continuous oracle" {
    const frames: usize = 48_017;
    const channels: usize = 6;
    var encoder = try opus.Encoder.prepare(a, .surround_5_1);
    defer encoder.deinit();
    var block: [257 * channels]f32 = undefined;
    var at: usize = 0;
    while (at < frames) {
        const count = @min(257, frames - at);
        for (0..count) |f| for (0..channels) |c| {
            block[f * channels + c] = @as(f32, @floatFromInt(@as(i32, @intCast((at + f) % (131 + 7 * c))) - 64)) * 0.0002;
        };
        try encoder.encode(block[0 .. count * channels]);
        at += count;
    }
    var encoded = try encoder.finalize();
    defer encoded.deinit();
    var index = try indexer.build(a, encoded.bytes, .{ .interval_frames = 4800, .target_chunk_bytes = 1024, .max_chunk_bytes = 65536 });
    defer index.deinit();
    var source: Memory = .{ .bytes = encoded.bytes };
    var media = asset(&source, &index);
    const expected = try continuous(encoded.bytes);
    defer a.free(expected);
    const service = try streaming.Service.create(a, profile());
    defer service.destroy() catch unreachable;
    const original = try service.open(&media, options());
    var sequence: u64 = 1;
    for ([_]u64{ 0, 1, 959, 960, 4799, 11520, 17017, 47999, frames - 1 }) |target| {
        const handle = try service.prepareSeek(original, target, 2);
        const ring = try service.ringFor(handle);
        try ring.retain();
        try fill(service, handle, &sequence);
        var output: [channels]f32 = undefined;
        for (0..@min(137, frames - target)) |i| {
            try std.testing.expect(ring.peek(target + i, 0, &output));
            for (output, 0..) |sample, c| try std.testing.expectApproxEqAbs(expected[(@as(usize, @intCast(target)) + i) * channels + c], sample, 0.0002);
            ring.consume();
        }
        ring.release();
        try service.close(handle);
    }
    try service.close(original);
    var loop_options = options();
    loop_options.start_cursor = 17800;
    loop_options.loop = .{ .start = 17017, .end = 17977 };
    const handle = try service.open(&media, loop_options);
    const ring = try service.ringFor(handle);
    try ring.retain();
    var output: [channels]f32 = undefined;
    for (0..4096) |ordinal| {
        if (ring.available() < profile().low_frames) try fill(service, handle, &sequence);
        const coordinate = ring.coordinate(ordinal).?;
        try std.testing.expect(ring.peek(coordinate.cursor, coordinate.loop_epoch, &output));
        for (output, 0..) |sample, c| try std.testing.expectApproxEqAbs(expected[@as(usize, @intCast(coordinate.cursor)) * channels + c], sample, 0.0002);
        ring.consume();
    }
    ring.release();
    try service.close(handle);
}

const Meter = struct {
    backing: std.mem.Allocator,
    live: usize = 0,
    peak: usize = 0,
    calls: usize = 0,
    fn allocator(self: *Meter) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }
    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret: usize) ?[*]u8 {
        const self: *Meter = @ptrCast(@alignCast(ctx));
        const ptr = self.backing.rawAlloc(len, alignment, ret) orelse return null;
        self.live += len;
        self.peak = @max(self.peak, self.live);
        self.calls += 1;
        return ptr;
    }
    fn resize(ctx: *anyopaque, bytes: []u8, alignment: std.mem.Alignment, len: usize, ret: usize) bool {
        const self: *Meter = @ptrCast(@alignCast(ctx));
        if (!self.backing.rawResize(bytes, alignment, len, ret)) return false;
        self.live = self.live - bytes.len + len;
        self.peak = @max(self.peak, self.live);
        self.calls += 1;
        return true;
    }
    fn remap(ctx: *anyopaque, bytes: []u8, alignment: std.mem.Alignment, len: usize, ret: usize) ?[*]u8 {
        const self: *Meter = @ptrCast(@alignCast(ctx));
        const ptr = self.backing.rawRemap(bytes, alignment, len, ret) orelse return null;
        self.live = self.live - bytes.len + len;
        self.peak = @max(self.peak, self.live);
        self.calls += 1;
        return ptr;
    }
    fn free(ctx: *anyopaque, bytes: []u8, alignment: std.mem.Alignment, ret: usize) void {
        const self: *Meter = @ptrCast(@alignCast(ctx));
        self.live -= bytes.len;
        self.backing.rawFree(bytes, alignment, ret);
    }
};
test "decoder accounting includes actual native state and Zig scratch for every layout" {
    for (fixtures.cases) |fixture| {
        var scan = try opus.inspect(a, fixture.encoded);
        defer scan.deinit();
        var meter: Meter = .{ .backing = a };
        var decoder = try opus.Decoder.prepare(meter.allocator(), scan.info, opus.scanReader(&scan), scan.packets[2].byte_offset);
        const native = decoder.nativeStateBytes();
        try std.testing.expect(native > 0 and native <= opus.max_native_state_bytes);
        try std.testing.expectEqual(meter.live + native, decoder.allocatedBytes());
        decoder.deinit();
        try std.testing.expectEqual(@as(usize, 0), meter.live);
    }
}
fn oomExercise(allocator: std.mem.Allocator) !void {
    var index = try indexer.build(a, fixtures.cases[0].encoded, .{});
    defer index.deinit();
    var source: Memory = .{ .bytes = fixtures.cases[0].encoded };
    var media = asset(&source, &index);
    const service = try streaming.Service.create(allocator, profile());
    defer service.destroy() catch unreachable;
    const handle = try service.open(&media, options());
    defer service.close(handle) catch unreachable;
    _ = try service.request(handle);
    _ = try service.workerOne();
    const result = (try service.acceptCompleted(position(1))).?;
    if (result.input.payload.worker.state == .failed) return error.OutOfMemory;
}
test "all partial service and lazy decoder allocation failures clean up" {
    try std.testing.checkAllAllocationFailures(a, oomExercise, .{});
}

test "source fill target jobs use explicit priority and bounded completion slots" {
    var index = try indexer.build(a, fixtures.cases[0].encoded, .{});
    defer index.deinit();
    var source: Memory = .{ .bytes = fixtures.cases[0].encoded };
    var media = asset(&source, &index);
    var p = profile();
    p.job_capacity = 3;
    p.completion_capacity = 3;
    const service = try streaming.Service.create(a, p);
    defer service.destroy() catch unreachable;
    var handles: [4]streaming.Handle = undefined;
    for (&handles, 0..) |*handle, i| {
        var opts = options();
        opts.layer += i;
        opts.priority = @enumFromInt(3 - i);
        handle.* = try service.open(&media, opts);
    }
    const optional = (try service.request(handles[0])).?;
    const virtual = (try service.request(handles[1])).?;
    const active = (try service.request(handles[2])).?;
    try std.testing.expectError(error.JobCapacity, service.request(handles[3]));
    try std.testing.expectEqual(@as(?u64, active), try service.workerOne());
    _ = (try service.acceptCompleted(position(1))).?;
    const imminent = (try service.request(handles[3])).?;
    try std.testing.expectEqual(@as(?u64, imminent), try service.workerOne());
    try std.testing.expectEqual(@as(?u64, virtual), try service.workerOne());
    try std.testing.expectEqual(@as(?u64, optional), try service.workerOne());
    try std.testing.expect((try service.workerOne()) == null);
    for (0..3) |i| _ = (try service.acceptCompleted(position(i + 2))).?;
    for (handles) |handle| try service.close(handle);
}

const media_pipeline = @import("sme-media-pipeline");
const compiler = @import("sme-compiler");
const CompilerSource = struct {
    bytes: []const u8,
    fn read(context: *anyopaque, allocator: std.mem.Allocator, _: compiler.SoundSource, limit: usize) media_pipeline.Error![]u8 {
        const self: *CompilerSource = @ptrCast(@alignCast(context));
        if (self.bytes.len > limit) return error.ResourceLimitExceeded;
        return allocator.dupe(u8, self.bytes);
    }
};
test "real default-limit plus eight bytes multichannel producer stays bounded through continuous streaming" {
    // Original deterministic analytic fixture: 699051 frames * 6 channels * 4
    // bytes = 16777224, genuinely eight bytes above the default 16MiB gate.
    const frames: usize = 699_051;
    const channels: usize = 6;
    var encoder = try opus.Encoder.prepare(a, .surround_5_1);
    defer encoder.deinit();
    var block: [480 * channels]f32 = undefined;
    var at: usize = 0;
    while (at < frames) {
        const count = @min(480, frames - at);
        for (0..count) |f| for (0..channels) |c| {
            block[f * channels + c] = @as(f32, @floatFromInt(@as(i32, @intCast((at + f) % (211 + 13 * c))) - @as(i32, @intCast((211 + 13 * c) / 2)))) / 8192;
        };
        try encoder.encode(block[0 .. count * channels]);
        at += count;
    }
    var encoded = try encoder.finalize();
    defer encoded.deinit();
    var ast = try compiler.parse(a,
        \\schema="bugu.music.source/v1"
        \\generation=1
        \\initial_state="idle"
        \\profile="stream"
        \\required_capabilities=["core","streaming"]
        \\[[states]]
        \\id="idle"
        \\[[platforms]]
        \\id="stream"
        \\resident_limit_bytes=16777216
        \\profile_hash="1111111111111111111111111111111111111111111111111111111111111111"
        \\[[sounds]]
        \\id="long-six"
        \\source="long-six.opus"
        \\layout="surround_5_1"
        \\channels=6
        \\channel_mask=63
        \\[[segments]]
        \\id="long-segment"
        \\storage="resident"
        \\layers={first=0,count=1}
        \\[[layers]]
        \\id="six-layer"
        \\segment="long-segment"
        \\sound="long-six"
        \\
    );
    defer ast.deinit();
    var source: CompilerSource = .{ .bytes = encoded.bytes };
    const pipeline: media_pipeline.Pipeline = .{ .resolver = .{ .context = &source, .read = CompilerSource.read }, .seek_interval_frames = 4800, .target_chunk_bytes = 8192 };
    var produced = try pipeline.compile(a, &ast);
    defer produced.deinit();
    const sound = produced.ir.tables.sounds[0];
    try std.testing.expectEqual(@as(u64, frames), sound.frames);
    try std.testing.expect(produced.storage_decisions[0].forced_streaming);
    try std.testing.expectEqual(@as(u64, 16_777_224), produced.storage_decisions[0].decoded_bytes);
    const bytes = produced.ir.tables.blob[@intCast(sound.blob_offset)..][0..@intCast(sound.blob_length)];
    var temp = std.testing.tmpDir(.{});
    defer temp.cleanup();
    try temp.dir.writeFile(std.testing.io, .{ .sub_path = "long-six.opus", .data = bytes });
    const file = try temp.dir.openFile(std.testing.io, "long-six.opus", .{});
    defer file.close(std.testing.io);
    var memory_source: streaming.FileSource = .{ .file = file, .io = std.testing.io, .length = bytes.len };
    const expected = try continuous(bytes);
    defer a.free(expected);
    var meter: Meter = .{ .backing = a };
    var small = profile();
    small.max_streams = 1;
    small.job_capacity = 1;
    small.completion_capacity = 1;
    const service = try streaming.Service.create(meter.allocator(), small);
    var media = try service.prepareAsset(.{ .sound_index = 0, .sound = sound, .codec = produced.ir.tables.codecs[sound.codec], .chunks = produced.ir.tables.chunks[sound.chunks.first..][0..sound.chunks.count], .seeks = produced.ir.tables.seeks[sound.seeks.first..][0..sound.seeks.count], .source = memory_source.source() });
    const handle = try service.open(&media, options());
    const ring = try service.ringFor(handle);
    try ring.retain();
    var sequence: u64 = 1;
    var output: [channels]f32 = undefined;
    for (0..frames) |frame| {
        if (ring.available() < small.low_frames) try fill(service, handle, &sequence);
        const calls = meter.calls;
        const reads = memory_source.read_calls;
        try std.testing.expect(ring.peek(frame, 0, &output));
        try std.testing.expectEqualSlices(f32, expected[frame * channels ..][0..channels], &output);
        ring.consume();
        try std.testing.expectEqual(calls, meter.calls);
        try std.testing.expectEqual(reads, memory_source.read_calls);
    }
    const measured = service.memory();
    try std.testing.expectEqual(meter.live, measured.owned_bytes);
    try std.testing.expectEqual(meter.peak, meter.live);
    try std.testing.expect(measured.total_requested_bytes < 2 * 1024 * 1024);
    try std.testing.expect(measured.total_requested_bytes <= try streaming.Service.capacityBytes(small));
    try std.testing.expectEqual(@as(usize, (1024 + 128) * 8 * 4), measured.pcm_capacity_bytes);
    std.debug.print("TASK011 long fixture: frames={d} channels={d} decoded_bytes={d} encoded_bytes={d} chunks={d} seeks={d} ring_frames={d} measured_zig_peak={d} native_bytes={d} total_peak={d} render_io=0 render_alloc=0\n", .{ frames, channels, frames * channels * 4, bytes.len, media.chunks.len, media.seeks.len, small.ring_frames, meter.peak, measured.native_decoder_bytes, meter.peak + measured.native_decoder_bytes });
    try std.testing.expect(memory_source.read_calls > 1);
    try std.testing.expect(memory_source.max_read_bytes <= small.max_encoded_chunk_bytes);
    std.debug.print("TASK011 actual file ReadAt: calls={d} max_read={d} source_storage={d} service_plus_source_peak={d}\n", .{ memory_source.read_calls, memory_source.max_read_bytes, @sizeOf(streaming.FileSource), measured.total_requested_bytes + @sizeOf(streaming.FileSource) });
    ring.release();
    try service.close(handle);
    try service.destroy();
    try std.testing.expectEqual(@as(usize, 0), meter.live);
}

fn replayHeader() trace.Header {
    return .{ .compiler_version = 1, .algorithm_version = 1, .bank_content_hash = @splat(1), .profile = profile().id, .seed = 7, .initial_state_hash = @splat(2), .sample_rate = 48000, .quantum_frames = 256, .bank_major = 1, .bank_minor = 0, .bank_build_id = 1, .generation = 1, .capacity_profile_hash = profile().hash() };
}
test "real accepted completion and readiness replay ignore wall worker timing and reject missing or changed facts" {
    var index = try indexer.build(a, fixtures.cases[0].encoded, .{});
    defer index.deinit();
    var source: Memory = .{ .bytes = fixtures.cases[0].encoded };
    var media = asset(&source, &index);
    const live = try streaming.Service.create(a, profile());
    defer live.destroy() catch unreachable;
    const handle = try live.open(&media, options());
    _ = try live.request(handle);
    const before = try live.readiness(handle, position(1), 1, 1);
    _ = try live.workerOne();
    const completed = (try live.acceptCompleted(position(2))).?.input;
    const ready = try live.readiness(handle, position(3), 1, 1);
    try std.testing.expect(ready.payload.readiness_snapshot.expected.ready);
    const inputs = [_]trace.Input{ before, completed, ready };
    var encoded: [8192]u8 = undefined;
    _ = try trace.encode(trace.Input, &encoded, replayHeader(), &inputs);
    try live.close(handle);
    for (0..4) |variant| {
        const service = try streaming.Service.create(a, profile());
        defer service.destroy() catch unreachable;
        service.replay_mode = true;
        const next = try service.open(&media, options());
        _ = try service.request(next);
        // Decode before any accepted frame (different live timing) but PCM is
        // withheld from the ring until the recorded completion injection.
        _ = try service.workerOne();
        try std.testing.expectEqual(@as(u64, 0), (try service.ringFor(next)).available());
        var events = inputs;
        if (variant == 1) events[2].position.accepted_control_frame += 1;
        if (variant == 2) events[1].payload.worker.content_hash[0] ^= 1;
        var driver = try trace.replay.Driver.init(replayHeader(), replayHeader(), if (variant == 3) events[0..1] else &events);
        _ = try driver.injectTick(1, service);
        if (variant == 2) {
            try std.testing.expectError(error.HashMismatch, driver.injectTick(2, service));
        } else if (variant == 3) {
            try std.testing.expectError(error.IncompleteTrace, driver.finish(service));
        } else {
            _ = try driver.injectTick(2, service);
            // Omitted accepted readiness is not silently recomputed from the
            // faster replay worker, even though actual PCM is already present.
            try std.testing.expectError(error.IncompleteTrace, service.readiness(next, position(3), 1, 1));
            if (variant == 1) {
                try std.testing.expectError(error.ReadinessMismatch, driver.injectTick(3, service));
            } else {
                _ = try driver.injectTick(3, service);
                const restored = try service.readiness(next, position(3), 1, 1);
                try std.testing.expectEqualDeep(ready, restored);
                try driver.finish(service);
            }
        }
        service.replay_mode = false;
        try service.cancel(next);
        _ = try service.acceptCompleted(position(4));
        try service.close(next);
    }
}

const WorkerThread = struct {
    service: *streaming.Service,
    done: std.atomic.Value(bool) = .init(false),
    failed: std.atomic.Value(bool) = .init(false),
    fn run(self: *WorkerThread) void {
        while (!self.done.load(.acquire)) {
            const result = self.service.workerOne() catch {
                self.failed.store(true, .release);
                return;
            };
            if (result == null) std.Thread.yield() catch {};
        }
    }
};
const RenderThread = struct {
    ring: *streaming.Ring,
    expected: []const f32,
    frames: usize,
    channels: usize,
    done: std.atomic.Value(bool) = .init(false),
    failed: std.atomic.Value(bool) = .init(false),
    fn run(self: *RenderThread) void {
        var pcm: [8]f32 = undefined;
        for (0..self.frames) |frame| {
            // Deliberately pause the test consumer until data exists; production
            // instead takes the required-atomic emergency/stop branch.
            while (!self.ring.peek(frame, 0, pcm[0..self.channels])) std.Thread.yield() catch {};
            for (pcm[0..self.channels], self.expected[frame * self.channels ..][0..self.channels]) |actual, expected| if (actual != expected) self.failed.store(true, .release);
            self.ring.consume();
        }
        self.done.store(true, .release);
    }
};
test "three real threads preserve ring frames and worker Control completion ownership" {
    const fixture = fixtures.cases[3];
    var index = try indexer.build(a, fixture.encoded, .{});
    defer index.deinit();
    var source: Memory = .{ .bytes = fixture.encoded };
    var media = asset(&source, &index);
    const expected = try continuous(fixture.encoded);
    defer a.free(expected);
    const service = try streaming.Service.create(a, profile());
    defer service.destroy() catch unreachable;
    const handle = try service.open(&media, options());
    const ring = try service.ringFor(handle);
    try ring.retain();
    var worker_context: WorkerThread = .{ .service = service };
    const worker = try std.Thread.spawn(.{ .stack_size = 512 * 1024 }, WorkerThread.run, .{&worker_context});
    var worker_joined = false;
    defer if (!worker_joined) {
        worker_context.done.store(true, .release);
        worker.join();
    };
    var render_context: RenderThread = .{ .ring = ring, .expected = expected, .frames = @intCast(media.info.audible_frames), .channels = media.info.channels };
    const renderer = try std.Thread.spawn(.{ .stack_size = 512 * 1024 }, RenderThread.run, .{&render_context});
    var sequence: u64 = 1;
    while (!render_context.done.load(.acquire)) {
        _ = try service.request(handle);
        if (try service.acceptCompleted(position(sequence))) |_| sequence += 1;
        std.Thread.yield() catch {};
    }
    renderer.join();
    worker_context.done.store(true, .release);
    worker.join();
    worker_joined = true;
    try std.testing.expect(!worker_context.failed.load(.acquire));
    try std.testing.expect(!render_context.failed.load(.acquire));
    ring.release();
    try service.close(handle);
}

test "selected peak budget rejects excessive profiles before first allocation" {
    var p = streaming.release_profile;
    try std.testing.expect(try streaming.Service.capacityBytes(p) < p.allocation_budget_bytes);
    p.ring_frames = std.math.maxInt(u32);
    try std.testing.expectError(error.InvalidStreamProfile, p.validate());
    p = streaming.release_profile;
    p.allocation_budget_bytes = 64 * 1024;
    var meter: Meter = .{ .backing = a };
    try std.testing.expectError(error.InvalidStreamProfile, streaming.Service.create(meter.allocator(), p));
    try std.testing.expectEqual(@as(usize, 0), meter.calls);
    p = streaming.release_profile;
    p.allocation_budget_bytes = 257 * 1024 * 1024;
    try std.testing.expectError(error.InvalidStreamProfile, p.validate());
}

const audio = @import("bugu_audio");
const runtime = audio.runtime;
const channels_layout = @import("sme-channels");
const scheduler = @import("sme-scheduler");
fn commandIdentity(phase: u32, command: u64, frame: u64) scheduler.CommandIdentity {
    return .{ .command_id = command, .token = .{ .context = @enumFromInt(1), .transport_epoch = @enumFromInt(1), .plan_id = @enumFromInt(1), .plan_epoch = @enumFromInt(1), .phase_id = @enumFromInt(@as(u64, phase) + 1), .asset_generation = @enumFromInt(1) }, .phase_order = phase, .execute_frame = frame, .group_id = phase + 1 };
}
fn controlTick(control: *runtime.ControlRuntime) !void {
    _ = try control.controlTick(runtime.max_control_drain);
}
fn controlFill(control: *runtime.ControlRuntime, service: *streaming.Service, handle: streaming.Handle, count: usize) !void {
    for (0..count) |_| {
        _ = (try service.request(handle)).?;
        _ = (try service.workerOne()).?;
        try controlTick(control);
    }
}
test "production group atomically stops or enters reserved resident emergency, optional policy explicitly drops" {
    const fixture = fixtures.cases[0];
    var index = try indexer.build(a, fixture.encoded, .{});
    defer index.deinit();
    const expected = try continuous(fixture.encoded);
    defer a.free(expected);
    for (0..3) |mode| {
        var memory_source: Memory = .{ .bytes = fixture.encoded };
        var media = asset(&memory_source, &index);
        const service = try streaming.Service.create(a, profile());
        defer service.destroy() catch unreachable;
        const control = try runtime.ControlRuntime.create(a);
        defer a.destroy(control);
        var inputs: runtime.StreamingInputRing = .{};
        try control.attachStreaming(service, &inputs);
        const first = try service.open(&media, options());
        var next_options = options();
        next_options.layer = 32;
        const second = try service.open(&media, next_options);
        var owners = [_]runtime.SampleOwner{ runtime.SampleOwner.initStreamToken(), runtime.SampleOwner.initStreamToken() };
        const layers = [_]runtime.MusicGroupLayer{
            .{ .owner = &owners[0], .layout = channels_layout.mono, .generation = 1, .stream = try service.renderSource(first) },
            .{ .owner = &owners[1], .layout = channels_layout.mono, .generation = 1, .stream = try service.renderSource(second), .required = mode != 2 },
        };
        const emergency_a = [_]f32{0.125} ** 32;
        const emergency_b = [_]f32{0.25} ** 32;
        var emergency_owners = [_]runtime.SampleOwner{ try runtime.SampleOwner.init(&emergency_a), try runtime.SampleOwner.init(&emergency_b) };
        const emergency_layers = [_]runtime.MusicGroupLayer{ .{ .owner = &emergency_owners[0], .layout = channels_layout.mono, .generation = 1 }, .{ .owner = &emergency_owners[1], .layout = channels_layout.mono, .generation = 1 } };
        const group = try control.prepareMusicGroup(.{ .segment = 100, .generation = 1, .layout = channels_layout.mono, .layers = &layers, .emergency = if (mode == 1) .{ .segment = 200, .layout = channels_layout.mono, .layers = &emergency_layers } else null }, channels_layout.mono, 48000);
        for (&owners) |*owner| owner.retire();
        for (&emergency_owners) |*owner| owner.retire();
        try controlFill(control, service, first, 2);
        try controlFill(control, service, second, 1);
        var worker_events: usize = 0;
        while (inputs.pop()) |input| {
            try input.validate();
            try std.testing.expectEqual(trace.schema.InputTag.worker, std.meta.activeTag(input.payload));
            worker_events += 1;
        }
        try std.testing.expectEqual(@as(usize, 3), worker_events);
        const commands = [_]runtime.ScheduledCommand{
            .{ .identity = commandIdentity(0, 1, 0), .payload = .{ .group_start = .{ .group = group } } },
            .{ .identity = commandIdentity(1, 2, 200), .payload = .{ .group_stop = .{ .group = group, .release_frames = 0 } } },
        };
        const block = try control.prepareSchedule(0, 512, &commands);
        try control.submitSchedule(block);
        try controlTick(control);
        var renderer = try runtime.RuntimeRenderer.initWithLayout(control, 48000, channels_layout.mono);
        var music_trace: runtime.MusicGroupTrace = .{};
        renderer.music_trace = &music_trace;
        var output: [256]f32 = undefined;
        const reads = memory_source.reads;
        renderer.render(&output, 256, 1);
        try std.testing.expectEqual(reads, memory_source.reads);
        for (output, 0..) |sample, i| {
            const wanted: f32 = if (i < 128) expected[i] * 2 else if (mode == 1 and i < 160) 0.375 else if (mode == 2 and i < 200) expected[i] else 0;
            try std.testing.expectApproxEqAbs(wanted, sample, 0.000001);
        }
        const ring_a = try service.ringFor(first);
        const ring_b = try service.ringFor(second);
        try std.testing.expectEqual(@as(u64, if (mode == 2) 200 else 128), ring_a.consumed.load(.acquire));
        try std.testing.expectEqual(@as(u64, 128), ring_b.consumed.load(.acquire));
        const result = (try control.scheduleResult(block)).?;
        try std.testing.expectEqual(scheduler.trace.Reason.none, result.receipts[0].reason);
        if (mode == 2) {
            try std.testing.expect(control.pollStreamFault() == null);
            try std.testing.expectEqual(@as(u64, 0), renderer.stream_starvation.read().value);
            try std.testing.expectEqual(@as(u16, 2), renderer.musicGroup(group).?.optional_dropped);
        } else {
            const fault = control.pollStreamFault().?;
            try std.testing.expectEqual(@as(u64, 128), fault.frame);
            try std.testing.expectEqual(mode == 1, fault.degraded);
            try std.testing.expectEqual(@as(u64, 128), fault.cursor);
            try std.testing.expectEqual(@as(u16, 1), fault.layer);
            try std.testing.expectEqual(@as(u64, 1), renderer.stream_starvation.read().value);
            var saw_fault = false;
            while (music_trace.pop()) |entry| switch (entry) {
                .event => |event| if (event.reason == .stream_underrun) {
                    saw_fault = true;
                    try std.testing.expectEqual(@as(u64, 128), event.effective_frame);
                },
                else => {},
            };
            try std.testing.expect(saw_fault);
        }
        try control.releaseSchedule(block);
        try controlTick(control);
        try control.releaseMusicGroup(group);
        try service.close(first);
        try service.close(second);
        try control.destroy();
        for (&owners) |*owner| try std.testing.expect(owner.canDestroy());
        for (&emergency_owners) |*owner| try std.testing.expect(owner.canDestroy());
    }
}

test "production admission requires every required ring and failed phase emits no partial PCM" {
    var index = try indexer.build(a, fixtures.cases[0].encoded, .{});
    defer index.deinit();
    var source: Memory = .{ .bytes = fixtures.cases[0].encoded };
    var media = asset(&source, &index);
    const service = try streaming.Service.create(a, profile());
    defer service.destroy() catch unreachable;
    const control = try runtime.ControlRuntime.create(a);
    defer a.destroy(control);
    try control.attachStreaming(service, null);
    const handle = try service.open(&media, options());
    var owner = runtime.SampleOwner.initStreamToken();
    const group = try control.prepareMusicGroup(.{ .segment = 9, .generation = 1, .layout = channels_layout.mono, .layers = &.{.{ .owner = &owner, .layout = channels_layout.mono, .generation = 1, .stream = try service.renderSource(handle) }} }, channels_layout.mono, 48000);
    owner.retire();
    const commands = [_]runtime.ScheduledCommand{.{ .identity = commandIdentity(0, 1, 0), .payload = .{ .group_start = .{ .group = group } } }};
    const block = try control.prepareSchedule(0, 512, &commands);
    try control.submitSchedule(block);
    try controlTick(control);
    var renderer = try runtime.RuntimeRenderer.initWithLayout(control, 48000, channels_layout.mono);
    var pcm: [64]f32 = undefined;
    renderer.render(&pcm, 64, 1);
    try std.testing.expectEqualSlices(f32, &([_]f32{0} ** 64), &pcm);
    const result = (try control.scheduleResult(block)).?;
    try std.testing.expectEqual(scheduler.trace.Reason.target_not_resident, result.receipts[0].reason);
    try std.testing.expectEqual(@as(usize, 0), renderer.activeVoiceCount());
    try control.releaseSchedule(block);
    try controlTick(control);
    try control.releaseMusicGroup(group);
    try service.close(handle);
    try control.destroy();
    try std.testing.expect(owner.canDestroy());
}

test "production replacement seek is an admitted atomic old-stop new-start with exact source cursor" {
    const fixture = fixtures.cases[0];
    var index = try indexer.build(a, fixture.encoded, .{ .interval_frames = 480 });
    defer index.deinit();
    var source: Memory = .{ .bytes = fixture.encoded };
    var media = asset(&source, &index);
    const expected = try continuous(fixture.encoded);
    defer a.free(expected);
    const service = try streaming.Service.create(a, profile());
    defer service.destroy() catch unreachable;
    const control = try runtime.ControlRuntime.create(a);
    defer a.destroy(control);
    try control.attachStreaming(service, null);
    const first = try service.open(&media, options());
    const replacement = try service.prepareSeek(first, 777, 1);
    var owners = [_]runtime.SampleOwner{ runtime.SampleOwner.initStreamToken(), runtime.SampleOwner.initStreamToken() };
    const old_group = try control.prepareMusicGroup(.{ .segment = 1, .generation = 1, .layout = channels_layout.mono, .layers = &.{.{ .owner = &owners[0], .layout = channels_layout.mono, .generation = 1, .stream = try service.renderSource(first) }} }, channels_layout.mono, 48000);
    const new_group = try control.prepareMusicGroup(.{ .segment = 2, .generation = 1, .layout = channels_layout.mono, .start_cursor = 777, .layers = &.{.{ .owner = &owners[1], .layout = channels_layout.mono, .generation = 1, .stream = try service.renderSource(replacement) }} }, channels_layout.mono, 48000);
    for (&owners) |*owner| owner.retire();
    try controlFill(control, service, first, 1);
    try controlFill(control, service, replacement, 1);
    const commands = [_]runtime.ScheduledCommand{
        .{ .identity = commandIdentity(0, 1, 0), .payload = .{ .group_start = .{ .group = old_group } } },
        .{ .identity = commandIdentity(1, 2, 64), .payload = .{ .group_stop = .{ .group = old_group, .release_frames = 0 } } },
        .{ .identity = commandIdentity(1, 3, 64), .payload = .{ .group_start = .{ .group = new_group } } },
        .{ .identity = commandIdentity(2, 4, 128), .payload = .{ .group_stop = .{ .group = new_group, .release_frames = 0 } } },
    };
    const block = try control.prepareSchedule(0, 512, &commands);
    try control.submitSchedule(block);
    for (0..10) |_| try controlTick(control); // Token is not a one-frame clip.
    const snapshot = control.acquireSnapshot();
    try std.testing.expectEqual(@as(u16, 2), snapshot.snapshot.voice_count);
    for (snapshot.snapshot.voices[0..snapshot.snapshot.voice_count]) |voice| try std.testing.expect(voice.owner.stream_token);
    var renderer = try runtime.RuntimeRenderer.initWithLayout(control, 48000, channels_layout.mono);
    var pcm: [160]f32 = undefined;
    renderer.render(pcm[0..32], 32, 1);
    for (0..10) |_| try controlTick(control);
    renderer.render(pcm[32..], 128, 1);
    for (pcm, 0..) |sample, frame| {
        const wanted = if (frame < 64) expected[frame] else if (frame < 128) expected[777 + frame - 64] else 0;
        try std.testing.expectApproxEqAbs(wanted, sample, 0.0002);
    }
    const result = (try control.scheduleResult(block)).?;
    for (result.receipts[0..result.count]) |receipt| try std.testing.expectEqual(scheduler.trace.Reason.none, receipt.reason);
    try std.testing.expect(control.pollStreamFault() == null);
    try control.releaseSchedule(block);
    try controlTick(control);
    try control.releaseMusicGroup(old_group);
    try control.releaseMusicGroup(new_group);
    try service.close(first);
    try service.close(replacement);
    // Snapshot still contains inert tokens, not an alias into recycled rings.
    try std.testing.expect(!owners[0].canDestroy());
    const recycled = try service.open(&media, options());
    try std.testing.expect(recycled.generation != first.generation);
    try std.testing.expectEqualSlices(f32, &.{0}, snapshot.snapshot.voices[0].owner.samples);
    try service.close(recycled);
    snapshot.release();
    try control.destroy();
    for (&owners) |*owner| try std.testing.expect(owner.canDestroy());
}
const RaceBarrier = struct {
    entered: std.atomic.Value(bool) = .init(false),
    proceed: std.atomic.Value(bool) = .init(false),
    fn hook(context: *anyopaque, _: u64) void {
        const self: *RaceBarrier = @ptrCast(@alignCast(context));
        self.entered.store(true, .release);
        while (!self.proceed.load(.acquire)) std.Thread.yield() catch {};
    }
};
const OneWorker = struct {
    service: *streaming.Service,
    failed: bool = false,
    fn run(self: *OneWorker) void {
        _ = self.service.workerOne() catch {
            self.failed = true;
            return;
        };
    }
};
const RuntimeRace = struct {
    renderer: *runtime.RuntimeRenderer,
    barrier: *RaceBarrier,
    output: [256]f32 = undefined,
    fn run(self: *RuntimeRace) void {
        self.renderer.render(self.output[0..64], 64, 1);
        self.barrier.entered.store(true, .release);
        while (!self.barrier.proceed.load(.acquire)) std.Thread.yield() catch {};
        self.renderer.render(self.output[64..], 192, 1);
    }
};
test "actual production Control worker Render cancellation unload interleaving obeys all acknowledgements on 512KiB stacks" {
    var index = try indexer.build(a, fixtures.cases[0].encoded, .{});
    defer index.deinit();
    var source: Memory = .{ .bytes = fixtures.cases[0].encoded };
    var media = asset(&source, &index);
    const service = try streaming.Service.create(a, profile());
    defer service.destroy() catch unreachable;
    const control = try runtime.ControlRuntime.create(a);
    defer a.destroy(control);
    try control.attachStreaming(service, null);
    const handle = try service.open(&media, options());
    var token = runtime.SampleOwner.initStreamToken();
    const group = try control.prepareMusicGroup(.{ .segment = 1, .generation = 1, .layout = channels_layout.mono, .layers = &.{.{ .owner = &token, .layout = channels_layout.mono, .generation = 1, .stream = try service.renderSource(handle) }} }, channels_layout.mono, 48000);
    token.retire();
    try controlFill(control, service, handle, 2);
    const commands = [_]runtime.ScheduledCommand{
        .{ .identity = commandIdentity(0, 1, 0), .payload = .{ .group_start = .{ .group = group } } },
        .{ .identity = commandIdentity(1, 2, 200), .payload = .{ .group_stop = .{ .group = group, .release_frames = 0 } } },
    };
    const block = try control.prepareSchedule(0, 512, &commands);
    try control.submitSchedule(block);
    try controlTick(control);
    const renderer = try a.create(runtime.RuntimeRenderer);
    defer a.destroy(renderer);
    renderer.* = try runtime.RuntimeRenderer.initWithLayout(control, 48000, channels_layout.mono);
    var render_barrier: RaceBarrier = .{};
    var render_context: RuntimeRace = .{ .renderer = renderer, .barrier = &render_barrier };
    const render_thread = try std.Thread.spawn(.{ .stack_size = 512 * 1024 }, RuntimeRace.run, .{&render_context});
    while (!render_barrier.entered.load(.acquire)) std.Thread.yield() catch {};
    var worker_barrier: RaceBarrier = .{};
    service.test_worker_hook = .{ .context = &worker_barrier, .call = RaceBarrier.hook };
    _ = (try service.request(handle)).?;
    var worker_context: OneWorker = .{ .service = service };
    const worker_thread = try std.Thread.spawn(.{ .stack_size = 512 * 1024 }, OneWorker.run, .{&worker_context});
    while (!worker_barrier.entered.load(.acquire)) std.Thread.yield() catch {};
    try service.cancel(handle);
    media.retire();
    try std.testing.expectError(error.DrainPending, service.close(handle));
    try std.testing.expect(!media.canDestroy());
    render_barrier.proceed.store(true, .release);
    render_thread.join();
    _ = (try control.scheduleResult(block)).?;
    try control.releaseSchedule(block);
    try controlTick(control);
    try control.releaseMusicGroup(group);
    try std.testing.expectError(error.DrainPending, service.close(handle));
    worker_barrier.proceed.store(true, .release);
    worker_thread.join();
    try std.testing.expect(!worker_context.failed);
    service.test_worker_hook = null;
    try controlTick(control);
    try std.testing.expect(service.stale_completions > 0);
    try service.close(handle);
    try std.testing.expect(media.canDestroy());
    try control.destroy();
    try std.testing.expect(token.canDestroy());
}

const ProductionReplay = struct {
    control: *runtime.ControlRuntime,
    renderer: *runtime.RuntimeRenderer,
    service: *streaming.Service,
    block: scheduler.Handle,
    pcm: [320]f32 = @splat(0),
    batch_bytes: [2048]u8 = undefined,
    seen_admission: bool = false,
    calendar: []const trace.Input = &.{},
    calendar_prepared: bool = false,
    fn advanceTick(self: *ProductionReplay, tick: u64) !void {
        if (self.control.stream_control_tick > tick) return error.ReplayMismatch;
        while (self.control.stream_control_tick < tick) try controlTick(self.control);
    }
    fn renderTo(self: *ProductionReplay, end: u64) void {
        std.debug.assert(end <= self.pcm.len);
        while (self.renderer.renderFrame() < end) {
            const start: usize = @intCast(self.renderer.renderFrame());
            const count: u32 = @intCast(@min(64, end - start));
            self.renderer.render(self.pcm[start..][0..count], count, 1);
        }
    }
    pub fn computedJobDescriptor(self: *ProductionReplay, id: u64) ![]const u8 {
        return self.service.computedJobDescriptor(id);
    }
    pub fn preparePcm(self: *ProductionReplay, event: trace.schema.Worker) !trace.replay.PreparedPcm {
        return self.service.preparePcm(event);
    }
    pub fn computedBatch(self: *ProductionReplay, id: u64, kind: trace.schema.BatchKind) !trace.replay.ComputedBatch {
        if (kind == .stream_visibility) return self.service.computedBatch(id, kind);
        if (kind != .commands) return error.UnsupportedOperation;
        try self.advanceTick(1);
        const bytes = try runtime.encodeScheduledBlock(&(try self.control.scheduled.get(self.block)).block, &self.batch_bytes);
        return .{ .batch_id = id, .kind = kind, .content_hash = trace.replay.hashPcm(bytes), .canonical_bytes = bytes };
    }
    pub fn releaseBatch(self: *ProductionReplay, release: trace.replay.GateRelease) !trace.replay.GateObservation {
        if (release.kind == .stream_visibility) {
            self.renderTo(release.position.accepted_control_frame);
            try self.advanceTick(release.position.control_tick);
            const observed = try self.renderer.releaseStreamVisibility(release);
            try self.control.acceptStreamVisibilityReplay(release);
            return observed;
        }
        self.renderTo(release.frame + 64);
        const observed = (try self.control.scheduleAdmission(self.block)) orelse return error.MissingAdmission;
        if (observed.batch_id != release.batch_id or observed.gate != release.gate or observed.gate_order != release.gate_order or observed.frame != release.frame) return error.AdmissionMismatch;
        self.seen_admission = true;
        return .{ .commit_horizon = observed.commit_horizon, .disposition = observed.disposition };
    }
    pub fn inject(self: *ProductionReplay, input: trace.Input) !void {
        self.renderTo(input.position.accepted_control_frame);
        try self.advanceTick(input.position.control_tick);
        try self.control.injectStreamReplay(input);
        if (!self.calendar_prepared) {
            for (self.calendar) |fact| if (fact.payload == .admission and fact.payload.admission.kind == .stream_visibility) try self.control.prepareStreamVisibilityReplay(fact);
            self.calendar_prepared = true;
        }
    }
    pub fn recomputeReadiness(self: *ProductionReplay, at: trace.schema.Position, facts: trace.schema.readiness.Facts) !trace.schema.readiness.Projection {
        self.renderTo(at.accepted_control_frame);
        try self.advanceTick(at.control_tick);
        const projection = try self.control.recomputeStreamReadiness(at, facts);
        // Planner's subsequent public Control query must retrieve the accepted
        // fact without inventing/consuming another external input order.
        const snapshot = try self.control.streamReadiness(.{ .index = 0, .generation = 1 }, facts.context, facts.control_epoch);
        try std.testing.expectEqualDeep(projection, snapshot.payload.readiness_snapshot.expected);
        return projection;
    }
    pub fn verifyReplayComplete(self: *ProductionReplay) !void {
        if (!self.seen_admission) return error.MissingAdmission;
        try self.service.verifyReplayComplete();
    }
};
test "actual production Replay Driver injects worker facts at accepted frames and preserves canonical schedule bytes" {
    var index = try indexer.build(a, fixtures.cases[0].encoded, .{});
    defer index.deinit();
    var source: Memory = .{ .bytes = fixtures.cases[0].encoded };
    var media = asset(&source, &index);
    var recording: [5]trace.Input = undefined;
    var live_pcm: [320]f32 = undefined;
    var expected_schedule: [8192]u8 = undefined;
    var expected_len: usize = 0;
    for (0..4) |variant| {
        const service = try streaming.Service.create(a, profile());
        defer service.destroy() catch unreachable;
        const control = try runtime.ControlRuntime.create(a);
        defer a.destroy(control);
        var sink: runtime.StreamingInputRing = .{};
        try control.attachStreaming(service, &sink);
        service.replay_mode = variant != 0;
        const handle = try service.open(&media, options());
        var token = runtime.SampleOwner.initStreamToken();
        const group = try control.prepareMusicGroup(.{ .segment = 1, .generation = 1, .layout = channels_layout.mono, .layers = &.{.{ .owner = &token, .layout = channels_layout.mono, .generation = 1, .stream = try service.renderSource(handle) }} }, channels_layout.mono, 48000);
        token.retire();
        _ = (try service.request(handle)).?;
        const commands = [_]runtime.ScheduledCommand{
            .{ .identity = commandIdentity(0, 1, 128), .payload = .{ .group_start = .{ .group = group } } },
            .{ .identity = commandIdentity(1, 2, 256), .payload = .{ .group_stop = .{ .group = group, .release_frames = 0 } } },
        };
        const block = try control.prepareSchedule(0, 512, &commands);
        try control.submitSchedule(block);
        var renderer = try runtime.RuntimeRenderer.initWithLayout(control, 48000, channels_layout.mono);
        var consumer: ProductionReplay = .{ .control = control, .renderer = &renderer, .service = service, .block = block };
        if (variant == 0) {
            try controlTick(control);
            consumer.renderTo(64);
            recording[0] = .{ .position = .{ .accepted_control_frame = 0, .control_tick = 1, .input_order = 0 }, .payload = .{ .admission = (try control.scheduleAdmission(block)).? } };
            _ = try service.workerOne(); // Live decode intentionally happens late.
            try controlTick(control);
            recording[1] = sink.pop().?;
            recording[2] = try control.streamReadiness(handle, 1, 1);
            consumer.renderTo(320);
            try controlTick(control); // Drain actual gate64 receipt after four more DSP gates.
            _ = sink.pop(); // readiness already captured directly above.
            recording[3] = sink.pop().?;
            recording[4] = try control.streamReadiness(handle, 1, 1);
            try std.testing.expectEqual(trace.schema.BatchKind.stream_visibility, recording[3].payload.admission.kind);
            try std.testing.expectEqual(@as(u64, 64), recording[3].payload.admission.frame);
            try std.testing.expectEqual(@as(u64, 320), recording[3].position.accepted_control_frame);
            live_pcm = consumer.pcm;
            const result = (try control.scheduleResult(block)).?;
            expected_len = (try trace.encode(trace.ScheduleRecord, &expected_schedule, replayHeader(), result.receipts[0..result.count])).len;
        } else {
            _ = try service.workerOne(); // Replay decode already done at frame0.
            var inputs = recording;
            consumer.calendar = &inputs;
            if (variant == 2) {
                inputs[1].position.accepted_control_frame = 192;
                inputs[2].position.accepted_control_frame = 192;
            }
            const missing = [_]trace.Input{ inputs[0], inputs[2] };
            var driver = try trace.replay.Driver.init(replayHeader(), replayHeader(), if (variant == 3) &missing else &inputs);
            _ = try driver.injectTick(1, &consumer);
            if (variant == 2) {
                try std.testing.expectError(error.ReplayMismatch, driver.injectTick(2, &consumer));
            } else if (variant == 3) {
                // Missing completion leaves Control's expected input order and
                // actual playable window unmatched; never assumes ready=true.
                try std.testing.expectError(error.ReplayMismatch, driver.injectTick(2, &consumer));
            } else {
                _ = try driver.injectTick(2, &consumer);
                _ = try driver.injectTick(3, &consumer);
                try driver.finish(&consumer);
            }
            consumer.renderTo(320);
            const result = (try control.scheduleResult(block)).?;
            var schedule_bytes: [8192]u8 = undefined;
            const actual = try trace.encode(trace.ScheduleRecord, &schedule_bytes, replayHeader(), result.receipts[0..result.count]);
            if (variant == 1) {
                try std.testing.expectEqualSlices(u8, expected_schedule[0..expected_len], actual);
                try std.testing.expectEqualSlices(f32, &live_pcm, &consumer.pcm);
            } else try std.testing.expect(!std.mem.eql(u8, expected_schedule[0..expected_len], actual));
        }
        try control.releaseSchedule(block);
        try controlTick(control);
        try control.releaseMusicGroup(group);
        service.replay_mode = false;
        try service.discardVisibilityQuiescent();
        try service.cancel(handle);
        try controlTick(control);
        try service.close(handle);
        try control.destroy();
        try std.testing.expect(token.canDestroy());
    }
}

test "release 48-stream profile exercises all decoder job completion and PCM reservations with exact measured peak" {
    const fixture = fixtures.cases[3];
    var index = try indexer.build(a, fixture.encoded, .{});
    defer index.deinit();
    var source: Memory = .{ .bytes = fixture.encoded };
    var media = asset(&source, &index);
    var meter: Meter = .{ .backing = a };
    const p = streaming.release_profile;
    const service = try streaming.Service.create(meter.allocator(), p);
    var handles: [48]streaming.Handle = undefined;
    for (&handles, 0..) |*handle, i| {
        var opt = options();
        opt.group = i / 16 + 1;
        opt.layer = i + 1;
        opt.priority = if (i < 16) .active_required else .imminent_target_fill;
        handle.* = try service.open(&media, opt);
        _ = (try service.request(handle.*)).?;
    }
    try std.testing.expectError(error.StreamCapacity, service.open(&media, options()));
    for (handles) |_| _ = (try service.workerOne()).?;
    try std.testing.expect((try service.workerOne()) == null);
    for (handles, 0..) |_, i| _ = (try service.acceptCompleted(position(i + 1))).?;
    const memory = service.memory();
    try std.testing.expectEqual(meter.live, memory.owned_bytes);
    try std.testing.expectEqual(meter.live, meter.peak);
    try std.testing.expectEqual(memory.native_decoder_bytes, memory.peak_native_decoder_bytes);
    try std.testing.expect(memory.total_requested_bytes <= try streaming.Service.capacityBytes(p));
    try std.testing.expect(try streaming.Service.capacityBytes(p) <= p.allocation_budget_bytes);
    std.debug.print("TASK011 release profile: ring={d} chunk={d} critical={d} low={d} high={d} streams={d} jobs={d} completions={d} lead={d} deadline_margin={d} pcm_capacity={d} measured_zig_peak={d} native_peak={d} total_payload_peak={d} conservative_profile_bound={d} budget={d} profile_hash={x}\n", .{ p.ring_frames, p.decode_chunk_frames, p.critical_frames, p.low_frames, p.high_frames, p.max_streams, p.job_capacity, p.completion_capacity, p.prefetch_lead_frames, p.deadline_margin_frames, memory.pcm_capacity_bytes, meter.peak, memory.native_decoder_bytes, memory.total_requested_bytes, try streaming.Service.capacityBytes(p), p.allocation_budget_bytes, p.hash() });
    for (handles) |handle| try service.close(handle);
    try service.destroy();
    try std.testing.expectEqual(@as(usize, 0), meter.live);
}

test "stream tokens reject resident playback and actual readiness trace overflow is explicit" {
    const control = try runtime.ControlRuntime.create(a);
    defer a.destroy(control);
    var token = runtime.SampleOwner.initStreamToken();
    const instance = try control.reserveInstance();
    try std.testing.expectError(error.InvalidArgument, control.submitPlay(.{ .instance = instance, .owner = &token, .params = .{} }));
    const commands = [_]runtime.ScheduledCommand{.{ .identity = commandIdentity(0, 1, 0), .payload = .{ .play = .{ .instance = instance, .owner = &token, .params = .{} } } }};
    try std.testing.expectError(error.InvalidArgument, control.prepareSchedule(0, 512, &commands));
    try control.submitStop(.{ .instance = instance, .fade_frames = 0 });
    try controlTick(control);
    token.retire();
    try std.testing.expect(token.canDestroy());
    var index = try indexer.build(a, fixtures.cases[0].encoded, .{});
    defer index.deinit();
    var source: Memory = .{ .bytes = fixtures.cases[0].encoded };
    var media = asset(&source, &index);
    const service = try streaming.Service.create(a, profile());
    defer service.destroy() catch unreachable;
    var sink: runtime.StreamingInputRing = .{};
    try control.attachStreaming(service, &sink);
    const handle = try service.open(&media, options());
    for (0..300) |_| _ = try control.streamReadiness(handle, 1, 1);
    try std.testing.expect(control.stream_input_overflow > 0);
    try std.testing.expectError(error.IncompleteTrace, control.requireStreamingTraceComplete());
    try std.testing.expectEqual(@as(usize, 0), source.reads);
    try std.testing.expectEqual(@as(u64, 0), (try service.ringFor(handle)).available());
    const stale_source = try service.renderSource(handle);
    try service.close(handle);
    try std.testing.expect(!stale_source.validate());
    try std.testing.expectError(error.InvalidState, stale_source.retain());
    const replacement = try service.open(&media, options());
    try std.testing.expectEqual(handle.index, replacement.index);
    try std.testing.expect(!stale_source.validate());
    try std.testing.expectError(error.InvalidState, stale_source.retain());
    try service.close(replacement);
    try control.destroy();
}

test "prepared stream stop-before-first-render and larger emergency reservation leave no orphan leases" {
    var index = try indexer.build(a, fixtures.cases[0].encoded, .{});
    defer index.deinit();
    var source: Memory = .{ .bytes = fixtures.cases[0].encoded };
    var media = asset(&source, &index);
    const service = try streaming.Service.create(a, profile());
    defer service.destroy() catch unreachable;
    const control = try runtime.ControlRuntime.create(a);
    defer a.destroy(control);
    try control.attachStreaming(service, null);
    const handle = try service.open(&media, options());
    var token = runtime.SampleOwner.initStreamToken();
    var emergency_owner = try runtime.SampleOwner.init(&.{ 0.1, 0.2, 0.1, 0.2 });
    const emergency_layers = [_]runtime.MusicGroupLayer{.{ .owner = &emergency_owner, .layout = channels_layout.mono, .generation = 1 }} ** 3;
    const group = try control.prepareMusicGroup(.{ .segment = 1, .generation = 1, .layout = channels_layout.mono, .layers = &.{.{ .owner = &token, .layout = channels_layout.mono, .generation = 1, .stream = try service.renderSource(handle) }}, .emergency = .{ .segment = 2, .layout = channels_layout.mono, .layers = &emergency_layers } }, channels_layout.mono, 48000);
    try std.testing.expectEqual(@as(usize, 3), control.active_count);
    token.retire();
    emergency_owner.retire();
    const commands = [_]runtime.ScheduledCommand{.{ .identity = commandIdentity(0, 1, 128), .payload = .{ .group_start = .{ .group = group } } }};
    const block = try control.prepareSchedule(0, 512, &commands);
    try control.submitSchedule(block);
    try control.submitShutdown();
    try controlTick(control);
    var renderer = try runtime.RuntimeRenderer.initWithLayout(control, 48000, channels_layout.mono);
    var pcm: [256]f32 = undefined;
    renderer.render(&pcm, 256, 1);
    try std.testing.expectEqualSlices(f32, &([_]f32{0} ** 256), &pcm);
    _ = (try control.scheduleResult(block)).?;
    try control.releaseSchedule(block);
    try controlTick(control);
    try control.releaseMusicGroup(group);
    try service.close(handle);
    try control.destroy();
    try std.testing.expect(token.canDestroy());
    try std.testing.expect(emergency_owner.canDestroy());
}

test "shipping prefetch honors exact lead deadline and low high hysteresis frames" {
    var index = try indexer.build(a, fixtures.cases[0].encoded, .{});
    defer index.deinit();
    var source: Memory = .{ .bytes = fixtures.cases[0].encoded };
    var media = asset(&source, &index);
    const service = try streaming.Service.create(a, profile());
    defer service.destroy() catch unreachable;
    var target = options();
    target.priority = .imminent_target_fill;
    target.deadline_frame = 200000;
    const handle = try service.open(&media, target);
    const threshold = target.deadline_frame - profile().prefetch_lead_frames;
    try std.testing.expect((try service.prefetch(handle, threshold - 1)) == null);
    try std.testing.expect((try service.prefetch(handle, threshold)) != null);
    _ = try service.workerOne();
    _ = try service.acceptCompleted(position(1));
    var sequence: u64 = 2;
    while (try service.prefetch(handle, target.deadline_frame + 1) != null) {
        _ = try service.workerOne();
        _ = try service.acceptCompleted(position(sequence));
        sequence += 1;
    }
    try std.testing.expectEqual(@as(u64, profile().high_frames), (try service.ringFor(handle)).available());
    try service.close(handle);
    const active = try service.open(&media, options());
    var ordinal: u64 = 0;
    while (try service.prefetch(active, 0) != null) {
        _ = try service.workerOne();
        _ = try service.acceptCompleted(position(sequence));
        sequence += 1;
    }
    const ring = try service.ringFor(active);
    var pcm: [1]f32 = undefined;
    while (ring.available() > profile().low_frames) : (ordinal += 1) {
        try std.testing.expect(ring.peek(ordinal, 0, &pcm));
        ring.consume();
    }
    try std.testing.expect((try service.prefetch(active, 1)) == null);
    try std.testing.expect(ring.peek(ordinal, 0, &pcm));
    ring.consume();
    try std.testing.expect((try service.prefetch(active, 1)) != null);
    _ = try service.workerOne();
    _ = try service.acceptCompleted(position(sequence));
    sequence += 1;
    try std.testing.expect(ring.available() > profile().low_frames);
    try std.testing.expect((try service.prefetch(active, 1)) != null); // still filling
    _ = try service.workerOne();
    _ = try service.acceptCompleted(position(sequence));
    try service.close(active);
}

test "shipping Asset derives foreign OpusHead gain serial mapping EOS and recovery from bounded authenticated source" {
    for (fixtures.cases) |fixture| {
        const encoded = try a.dupe(u8, fixture.encoded);
        defer a.free(encoded);
        const head_body: usize = 27 + encoded[26];
        std.mem.writeInt(i16, encoded[head_body + 16 ..][0..2], 1536, .little); // actual +6dB foreign header
        var head_size: usize = head_body;
        for (encoded[27..head_body]) |lace| head_size += lace;
        std.mem.writeInt(u32, encoded[22..26], opus.container.pageCrc(encoded[0..head_size]), .little);
        var index = try indexer.build(a, encoded, .{ .interval_frames = 4800, .target_chunk_bytes = 1024, .max_chunk_bytes = 65536 });
        defer index.deinit();
        var source: Memory = .{ .bytes = encoded };
        const descriptor_asset = asset(&source, &index);
        const descriptor: streaming.Asset.Descriptor = .{ .sound_index = 0, .sound = descriptor_asset.sound, .codec = descriptor_asset.codec, .chunks = index.chunks, .seeks = index.seeks, .source = source.source() };
        const service = try streaming.Service.create(a, profile());
        defer service.destroy() catch unreachable;
        var actual = try service.prepareAsset(descriptor);
        try std.testing.expectEqualDeep(index.info, actual.info);
        try std.testing.expectEqual(@as(i16, 1536), actual.info.output_gain_q8);
        try std.testing.expect(source.reads <= 2);
        const expected = try continuous(encoded);
        defer a.free(expected);
        const handle = try service.open(&actual, options());
        _ = try service.request(handle);
        _ = try service.workerOne();
        _ = try service.acceptCompleted(position(1));
        const ring = try service.ringFor(handle);
        var output: [8]f32 = undefined;
        for (0..128) |frame| {
            try std.testing.expect(ring.peek(frame, 0, output[0..actual.info.channels]));
            try std.testing.expectEqualSlices(f32, expected[frame * actual.info.channels ..][0..actual.info.channels], output[0..actual.info.channels]);
            ring.consume();
        }
        try service.close(handle);
        var bad = descriptor;
        bad.codec.pre_skip += 1;
        try std.testing.expectError(error.InvalidStreamAsset, service.prepareAsset(bad));
        const original_recovery = index.seeks[0].recovery_byte_offset;
        index.seeks[0].recovery_byte_offset += 1;
        try std.testing.expectError(error.InvalidStreamAsset, service.prepareAsset(descriptor));
        index.seeks[0].recovery_byte_offset = original_recovery;
        encoded[head_body + 16] ^= 1;
        try std.testing.expectError(error.HashMismatch, service.prepareAsset(descriptor));
    }
}

// Independently reproduced races retained as production regressions.
const VisibilityGroupGate = struct {
    stage: scheduler.GateStage,
    reached: std.atomic.Value(bool) = .init(false),
    proceed: std.atomic.Value(bool) = .init(false),
    fn hook(ctx: *anyopaque, stage: scheduler.GateStage) void {
        const self: *VisibilityGroupGate = @ptrCast(@alignCast(ctx));
        if (stage != self.stage or self.reached.load(.acquire)) return;
        self.reached.store(true, .release);
        while (!self.proceed.load(.acquire)) std.Thread.yield() catch {};
    }
};
const VisibilityRenderRun = struct {
    renderer: *runtime.RuntimeRenderer,
    output: [192]f32 = undefined,
    fn run(self: *VisibilityRenderRun) void {
        self.renderer.render(&self.output, 192, 1);
    }
};
test "production gate snapshot makes before versus after claim completion placement deterministic" {
    var index = try indexer.build(a, fixtures.cases[0].encoded, .{});
    defer index.deinit();
    var input: Memory = .{ .bytes = fixtures.cases[0].encoded };
    var media = asset(&input, &index);
    var recorded: [2]trace.Input = undefined;
    var reasons: [2]trace.schema.Reason = undefined;
    for (0..2) |variant| {
        const service = try streaming.Service.create(a, profile());
        defer service.destroy() catch unreachable;
        const control = try runtime.ControlRuntime.create(a);
        defer a.destroy(control);
        var sink: runtime.StreamingInputRing = .{};
        try control.attachStreaming(service, &sink);
        const h = try service.open(&media, options());
        var token = runtime.SampleOwner.initStreamToken();
        const group = try control.prepareMusicGroup(.{ .segment = 11, .generation = 1, .layout = channels_layout.mono, .layers = &.{.{ .owner = &token, .layout = channels_layout.mono, .generation = 1, .stream = try service.renderSource(h) }} }, channels_layout.mono, 48000);
        const commands = [_]runtime.ScheduledCommand{ .{ .identity = commandIdentity(0, 1, 0), .payload = .{ .group_start = .{ .group = group } } }, .{ .identity = commandIdentity(1, 2, 128), .payload = .{ .group_stop = .{ .group = group, .release_frames = 0 } } } };
        _ = try service.request(h);
        const block = try control.prepareSchedule(0, 256, &commands);
        try control.submitSchedule(block);
        try controlTick(control);
        _ = try service.workerOne();
        const renderer = try a.create(runtime.RuntimeRenderer);
        defer a.destroy(renderer);
        renderer.* = try runtime.RuntimeRenderer.initWithLayout(control, 48000, channels_layout.mono);
        var gate: VisibilityGroupGate = .{ .stage = if (variant == 0) .before_group else .after_group };
        control.scheduled.test_hook = .{ .context = &gate, .call = VisibilityGroupGate.hook };
        var run: VisibilityRenderRun = .{ .renderer = renderer };
        const thread = try std.Thread.spawn(.{ .stack_size = 512 * 1024 }, VisibilityRenderRun.run, .{&run});
        while (!gate.reached.load(.acquire)) std.Thread.yield() catch {};
        try controlTick(control);
        recorded[variant] = sink.pop().?;
        gate.proceed.store(true, .release);
        thread.join();
        control.scheduled.test_hook = null;
        const result = (try control.scheduleResult(block)).?;
        reasons[variant] = result.receipts[0].reason;
        std.debug.print("independent acceptance race variant={d} accepted_frame={d} tick={d} order={d} start_reason={s}\n", .{ variant, recorded[variant].position.accepted_control_frame, recorded[variant].position.control_tick, recorded[variant].position.input_order, @tagName(reasons[variant]) });
        try control.releaseSchedule(block);
        try controlTick(control);
        try control.releaseMusicGroup(group);
        try service.close(h);
        try control.destroy();
        token.retire();
        try std.testing.expect(token.canDestroy());
    }
    try std.testing.expectEqualDeep(recorded[0], recorded[1]);
    try std.testing.expectEqual(reasons[0], reasons[1]);
}

const VisibilitySampleGate = struct {
    ordinal: u64,
    reached: std.atomic.Value(bool) = .init(false),
    proceed: std.atomic.Value(bool) = .init(false),
    fn hook(ctx: *anyopaque, at: u64) void {
        const self: *VisibilitySampleGate = @ptrCast(@alignCast(ctx));
        if (at != self.ordinal or self.reached.load(.acquire)) return;
        self.reached.store(true, .release);
        while (!self.proceed.load(.acquire)) std.Thread.yield() catch {};
    }
};
test "production gate snapshot makes actual between sample completion placement deterministic" {
    var index = try indexer.build(a, fixtures.cases[0].encoded, .{});
    defer index.deinit();
    var input: Memory = .{ .bytes = fixtures.cases[0].encoded };
    var media = asset(&input, &index);
    var accepted: [2]trace.Input = undefined;
    var pcm: [2][192]f32 = undefined;
    var faults: [2]?runtime.StreamFault = undefined;
    for (0..2) |variant| {
        var p = profile();
        p.decode_chunk_frames = 32;
        p.critical_frames = 16;
        const service = try streaming.Service.create(a, p);
        defer service.destroy() catch unreachable;
        const control = try runtime.ControlRuntime.create(a);
        defer a.destroy(control);
        var sink: runtime.StreamingInputRing = .{};
        try control.attachStreaming(service, &sink);
        const tested = try service.open(&media, options());
        var anchor_options = options();
        anchor_options.layer = 9;
        const anchor = try service.open(&media, anchor_options);
        for ([_]streaming.Handle{ tested, anchor, anchor, anchor }) |h| {
            _ = try service.request(h);
            _ = try service.workerOne();
            try controlTick(control);
        }
        while (sink.pop() != null) {}
        var owners = [_]runtime.SampleOwner{ runtime.SampleOwner.initStreamToken(), runtime.SampleOwner.initStreamToken() };
        var groups: [2]runtime.GroupHandle = undefined;
        for ([_]streaming.Handle{ tested, anchor }, 0..) |h, i| groups[i] = try control.prepareMusicGroup(.{ .segment = 11 + i, .generation = 1, .layout = channels_layout.mono, .layers = &.{.{ .owner = &owners[i], .layout = channels_layout.mono, .generation = 1, .stream = try service.renderSource(h) }} }, channels_layout.mono, 48000);
        const commands = [_]runtime.ScheduledCommand{ .{ .identity = commandIdentity(0, 1, 0), .payload = .{ .group_start = .{ .group = groups[0] } } }, .{ .identity = commandIdentity(1, 2, 0), .payload = .{ .group_start = .{ .group = groups[1] } } }, .{ .identity = commandIdentity(2, 3, 64), .payload = .{ .group_stop = .{ .group = groups[0], .release_frames = 0 } } }, .{ .identity = commandIdentity(3, 4, 64), .payload = .{ .group_stop = .{ .group = groups[1], .release_frames = 0 } } } };
        const block = try control.prepareSchedule(0, 256, &commands);
        try control.submitSchedule(block);
        _ = try service.request(tested);
        try controlTick(control);
        _ = try service.workerOne();
        const renderer = try a.create(runtime.RuntimeRenderer);
        defer a.destroy(renderer);
        renderer.* = try runtime.RuntimeRenderer.initWithLayout(control, 48000, channels_layout.mono);
        var trace_sink: runtime.MusicGroupTrace = .{};
        renderer.music_trace = &trace_sink;
        var gate: VisibilitySampleGate = .{ .ordinal = if (variant == 0) 16 else 48 };
        const anchor_ring = try service.ringFor(anchor);
        anchor_ring.test_peek_hook = .{ .context = &gate, .call = VisibilitySampleGate.hook };
        var run: VisibilityRenderRun = .{ .renderer = renderer };
        const thread = try std.Thread.spawn(.{ .stack_size = 512 * 1024 }, VisibilityRenderRun.run, .{&run});
        while (!gate.reached.load(.acquire)) std.Thread.yield() catch {};
        try controlTick(control);
        var got_worker = false;
        while (sink.pop()) |input_fact| {
            if (input_fact.payload == .worker) {
                accepted[variant] = input_fact;
                got_worker = true;
            }
        }
        try std.testing.expect(got_worker);
        gate.proceed.store(true, .release);
        thread.join();
        anchor_ring.test_peek_hook = null;
        pcm[variant] = run.output;
        faults[variant] = control.pollStreamFault();
        const result = (try control.scheduleResult(block)).?;
        try std.testing.expectEqual(trace.schema.Reason.none, result.receipts[0].reason);
        std.debug.print("independent midspan variant={d} pause_sample={d} accepted_frame={d} tick={d} order={d} consumed={d} fault={any} pcm_sha256={x}\n", .{ variant, gate.ordinal, accepted[variant].position.accepted_control_frame, accepted[variant].position.control_tick, accepted[variant].position.input_order, (try service.ringFor(tested)).consumed.load(.acquire), if (faults[variant]) |f| @as(?u64, f.frame) else null, streaming.stream.hashPcm(&pcm[variant]) });
        try control.releaseSchedule(block);
        try controlTick(control);
        for (groups) |g| try control.releaseMusicGroup(g);
        try service.close(tested);
        try service.close(anchor);
        try control.destroy();
        for (&owners) |*owner| {
            owner.retire();
            try std.testing.expect(owner.canDestroy());
        }
    }
    try std.testing.expectEqualDeep(accepted[0], accepted[1]);
    try std.testing.expectEqualDeep(faults[0], faults[1]);
    try std.testing.expectEqualSlices(f32, &pcm[0], &pcm[1]);
}

test "publication ledger bounds priming, rejects stopped prefixes, and retains service until detach" {
    var index = try indexer.build(a, fixtures.cases[0].encoded, .{});
    defer index.deinit();
    var source: Memory = .{ .bytes = fixtures.cases[0].encoded };
    var media = asset(&source, &index);
    var p = profile();
    p.visibility_capacity = 1;
    const service = try streaming.Service.create(a, p);
    try service.attachRuntime();
    const handle = try service.open(&media, options());
    _ = try service.request(handle);
    _ = try service.workerOne();
    _ = (try service.acceptCompletedWithBatch(.{ .accepted_control_frame = 0, .control_tick = 1, .input_order = 0 }, 1)).?;
    _ = try service.request(handle);
    _ = try service.workerOne();
    try std.testing.expect((try service.acceptCompletedWithBatch(.{ .accepted_control_frame = 0, .control_tick = 2, .input_order = 0 }, 2)) == null);
    try std.testing.expectEqual(@as(u64, 1), service.visibility_backpressure);
    try std.testing.expectError(error.DrainPending, service.close(handle));
    const ring = try service.ringFor(handle);
    try std.testing.expectEqual(@as(u64, 0), ring.renderProduced());
    ring.stopped.store(true, .release);
    const admission = (try service.admitPublication(service.publicationFrontier(), 1, 0, 0)).?;
    try std.testing.expectEqual(trace.schema.AdmissionDisposition.rejected, admission.disposition);
    try std.testing.expectError(error.DrainPending, service.close(handle)); // Receipt still retains it.
    _ = service.pollVisibility().?;
    _ = (try service.acceptCompletedWithBatch(.{ .accepted_control_frame = 0, .control_tick = 3, .input_order = 0 }, 2)).?; // Stopped worker is cancelled.
    try service.close(handle);
    try std.testing.expectError(error.DrainPending, service.destroy()); // Attachment itself is a lease.
    try service.detachRuntimeQuiescent();
    try service.destroy();
}

test "completed render frontier never advertises consumed PCM and malformed replay windows fail" {
    var index = try indexer.build(a, fixtures.cases[0].encoded, .{});
    defer index.deinit();
    var source: Memory = .{ .bytes = fixtures.cases[0].encoded };
    var media = asset(&source, &index);
    var p = profile();
    p.decode_chunk_frames = 64;
    const service = try streaming.Service.create(a, p);
    defer service.destroy() catch unreachable;
    const control = try runtime.ControlRuntime.create(a);
    defer a.destroy(control);
    try control.attachStreaming(service, null);
    const handle = try service.open(&media, options());
    var token = runtime.SampleOwner.initStreamToken();
    const group = try control.prepareMusicGroup(.{ .segment = 1, .generation = 1, .layout = channels_layout.mono, .layers = &.{.{ .owner = &token, .layout = channels_layout.mono, .generation = 1, .stream = try service.renderSource(handle) }} }, channels_layout.mono, 48000);
    try controlFill(control, service, handle, 1);
    const commands = [_]runtime.ScheduledCommand{
        .{ .identity = commandIdentity(0, 1, 0), .payload = .{ .group_start = .{ .group = group } } },
        .{ .identity = commandIdentity(1, 2, 64), .payload = .{ .group_stop = .{ .group = group, .release_frames = 0 } } },
    };
    const block = try control.prepareSchedule(0, 256, &commands);
    try control.submitSchedule(block);
    try controlTick(control);
    var renderer = try runtime.RuntimeRenderer.initWithLayout(control, 48000, channels_layout.mono);
    var output: [64]f32 = undefined;
    renderer.render(&output, 64, 1);
    const snapshot = try control.streamReadiness(handle, 1, 1);
    const facts = snapshot.payload.readiness_snapshot.facts;
    try std.testing.expectEqual(@as(u64, 64), facts.pcm_start);
    try std.testing.expectEqual(@as(u64, 0), facts.available_frames);
    try std.testing.expect(!snapshot.payload.readiness_snapshot.expected.ready);
    service.replay_mode = true;
    _ = try service.recomputeReadiness(snapshot.position, facts);
    var bad = facts;
    bad.pcm_start -= 1;
    try std.testing.expectError(error.ReplayMismatch, service.recomputeReadiness(snapshot.position, bad));
    bad = facts;
    bad.available_frames = 65;
    bad.pcm_end += 65;
    try std.testing.expectError(error.ReplayMismatch, service.recomputeReadiness(snapshot.position, bad));
    service.replay_mode = false;
    renderer.render(&output, 64, 1);
    _ = (try control.scheduleResult(block)).?;
    try control.releaseSchedule(block);
    try controlTick(control);
    try control.releaseMusicGroup(group);
    try service.close(handle);
    try control.destroy();
    token.retire();
    try std.testing.expect(token.canDestroy());
}

test "visibility calendar binds real prefixes, canonical enum wire, ordering and exact acceptance position" {
    var index = try indexer.build(a, fixtures.cases[0].encoded, .{});
    defer index.deinit();
    var source: Memory = .{ .bytes = fixtures.cases[0].encoded };
    var media = asset(&source, &index);
    const service = try streaming.Service.create(a, profile());
    defer service.destroy() catch unreachable;
    try service.attachRuntime();
    const handle = try service.open(&media, options());
    for (0..2) |i| {
        _ = try service.request(handle);
        _ = try service.workerOne();
        _ = (try service.acceptCompletedWithBatch(.{ .accepted_control_frame = 0, .control_tick = i + 1, .input_order = 0 }, i + 7)).?;
    }
    var inputs: [2]trace.Input = undefined;
    for (&inputs, 0..) |*input, i| {
        const batch = try service.computedBatch(i + 7, .stream_visibility);
        input.* = .{ .position = .{ .accepted_control_frame = 64, .control_tick = 3, .input_order = i }, .payload = .{ .admission = .{ .batch_id = i + 7, .content_hash = batch.content_hash, .kind = .stream_visibility, .gate = 1, .frame = 0, .commit_horizon = 0, .gate_order = @intCast(i), .disposition = .admitted } } };
        try trace.replay.verifyBatch(input.payload.admission, batch);
        var decoder: trace.codec.Decoder = .{ .bytes = batch.canonical_bytes };
        const descriptor = try decoder.get(streaming.visibility.Descriptor);
        try decoder.finish();
        try std.testing.expectEqual(@as(u64, i * 128), descriptor.prefix_start);
        try std.testing.expectEqual(@as(u64, (i + 1) * 128), descriptor.prefix_end);
        try std.testing.expectEqual(@as(u64, i + 1), descriptor.worker_job);
    }
    var wire: [4096]u8 = undefined;
    const bytes = try trace.encode(trace.Input, &wire, replayHeader(), &inputs);
    var roundtrip = try trace.decode(trace.Input, a, bytes, 2);
    defer roundtrip.deinit();
    try std.testing.expectEqualDeep(inputs, roundtrip.records[0..2].*);
    service.replay_mode = true;
    var bad = inputs[0];
    bad.payload.admission.content_hash[0] ^= 1;
    try std.testing.expectError(error.ReplayMismatch, service.prepareVisibilityReplay(bad));
    try service.prepareVisibilityReplay(inputs[0]);
    try std.testing.expectError(error.ReplayMismatch, service.prepareVisibilityReplay(inputs[0]));
    try service.prepareVisibilityReplay(inputs[1]);
    try std.testing.expectError(error.IncompleteTrace, service.verifyReplayComplete());
    service.beginRenderGate(1, 0);
    const first = (try service.admitReplayPublication(1, 0, 0)).?;
    try std.testing.expectEqualDeep(inputs[0].payload.admission, first);
    try std.testing.expectError(error.ReplayMismatch, service.admitReplayPublication(1, 0, 0));
    const second = (try service.admitReplayPublication(1, 0, 1)).?;
    try std.testing.expectEqualDeep(inputs[1].payload.admission, second);
    try std.testing.expectError(error.DrainPending, service.close(handle));
    for (inputs) |input| {
        const admission = input.payload.admission;
        var release: trace.replay.GateRelease = .{ .position = input.position, .batch_id = admission.batch_id, .kind = admission.kind, .gate = admission.gate, .frame = admission.frame, .gate_order = admission.gate_order };
        release.position.input_order += 1;
        try std.testing.expectError(error.ReplayMismatch, service.observedVisibility(release));
        release.position.input_order -= 1;
        const actual = try service.observedVisibility(release);
        try std.testing.expectEqual(trace.schema.AdmissionDisposition.admitted, actual.disposition);
        _ = service.pollVisibility().?;
    }
    try service.verifyReplayComplete();
    try std.testing.expectError(error.ResourceNotPrepared, service.prepareVisibilityReplay(inputs[0]));
    try service.close(handle);
    try service.detachRuntimeQuiescent();
}

test "replay historical IO failure remains an external fact with a now healthy source" {
    var index = try indexer.build(a, fixtures.cases[0].encoded, .{});
    defer index.deinit();
    var source: Memory = .{ .bytes = fixtures.cases[0].encoded };
    var media = asset(&source, &index);
    var recorded: trace.Input = undefined;
    for (0..2) |variant| {
        const service = try streaming.Service.create(a, profile());
        defer service.destroy() catch unreachable;
        const handle = try service.open(&media, options());
        source.fail = variant == 0;
        _ = try service.request(handle);
        _ = try service.workerOne();
        if (variant == 0) {
            recorded = (try service.acceptCompleted(position(1))).?.input;
            try std.testing.expectEqual(trace.schema.Readiness.failed, recorded.payload.worker.state);
        } else {
            service.replay_mode = true;
            try service.inject(recorded);
            try std.testing.expectEqual(streaming.stream.Failure.io, try service.failure(handle));
            try service.verifyReplayComplete();
        }
        try service.close(handle);
    }
}

// Terminal supply and tiny-window bugs independently reproduced before fix.
test "production failed or cancelled streams cannot promise future PCM from past throughput" {
    var index = try indexer.build(a, fixtures.cases[0].encoded, .{});
    defer index.deinit();
    var input: Memory = .{ .bytes = fixtures.cases[0].encoded };
    var media = asset(&input, &index);
    const service = try streaming.Service.create(a, profile());
    defer service.destroy() catch unreachable;
    const good = try service.open(&media, options());
    _ = try service.request(good);
    _ = try service.workerOne();
    _ = try service.acceptCompleted(position(1));
    try std.testing.expect(service.throughput.frames_per_second != null);
    try service.cancel(good);
    const already_accepted = try service.readiness(good, position(1), 1, 1);
    try std.testing.expect(already_accepted.payload.readiness_snapshot.expected.ready);
    try service.close(good);
    input.fail = true;
    const failed = try service.open(&media, options());
    _ = try service.request(failed);
    _ = try service.workerOne();
    _ = try service.acceptCompleted(position(2));
    try std.testing.expectEqual(streaming.stream.Failure.io, try service.failure(failed));
    const fact = try service.readiness(failed, position(3), 1, 1);
    const failed_estimate = fact.payload.readiness_snapshot.expected.estimated_ready_frame;
    try std.testing.expectError(error.InvalidState, service.request(failed));
    try service.close(failed);
    input.fail = false;
    const cancelled = try service.open(&media, options());
    try service.cancel(cancelled);
    const cancelled_fact = try service.readiness(cancelled, position(4), 1, 1);
    const cancelled_estimate = cancelled_fact.payload.readiness_snapshot.expected.estimated_ready_frame;
    try service.close(cancelled);
    std.debug.print("independent terminal estimates failed={any} cancelled={any} measured_rate={any}\n", .{ failed_estimate, cancelled_estimate, service.throughput.frames_per_second });
    try std.testing.expectEqual(@as(?u64, null), failed_estimate);
    try std.testing.expectEqual(@as(?u64, null), cancelled_estimate);
}

test "production cancelled worker replay preserves terminal readiness and stopped source rejects queries" {
    var index = try indexer.build(a, fixtures.cases[0].encoded, .{});
    defer index.deinit();
    var input: Memory = .{ .bytes = fixtures.cases[0].encoded };
    var media = asset(&input, &index);
    var worker_fact: trace.Input = undefined;
    var readiness_fact: trace.Input = undefined;
    for (0..2) |variant| {
        const service = try streaming.Service.create(a, profile());
        defer service.destroy() catch unreachable;
        const first = try service.open(&media, options());
        _ = try service.request(first);
        _ = try service.workerOne();
        _ = try service.acceptCompleted(position(1));
        try std.testing.expect(service.throughput.frames_per_second != null);
        try service.close(first);
        const h = try service.open(&media, options());
        _ = try service.request(h);
        if (variant == 0) try service.cancel(h);
        _ = try service.workerOne();
        var projection: trace.schema.readiness.Projection = undefined;
        if (variant == 0) {
            worker_fact = (try service.acceptCompleted(position(2))).?.input;
            readiness_fact = try service.readiness(h, position(3), 1, 1);
            projection = readiness_fact.payload.readiness_snapshot.expected;
        } else {
            service.replay_mode = true;
            try service.inject(worker_fact);
            projection = try service.recomputeReadiness(readiness_fact.position, readiness_fact.payload.readiness_snapshot.facts);
            (try service.ringFor(h)).stopped.store(true, .release);
            try std.testing.expectError(error.InvalidState, service.readiness(h, readiness_fact.position, 1, 1));
        }
        try service.close(h);
        try std.testing.expectEqual(@as(?u64, null), projection.estimated_ready_frame);
        try std.testing.expect(!projection.ready);
        service.replay_mode = false;
        const stopped = try service.open(&media, options());
        (try service.ringFor(stopped)).stopped.store(true, .release);
        const query = service.readiness(stopped, position(4), 1, 1);
        try service.close(stopped);
        try std.testing.expectError(error.InvalidState, query);
    }
}

test "production tiny ring midspan refills preserve completed frontier PCM" {
    var index = try indexer.build(a, fixtures.cases[0].encoded, .{});
    defer index.deinit();
    var input: Memory = .{ .bytes = fixtures.cases[0].encoded };
    var media = asset(&input, &index);
    var p = profile();
    p.ring_frames = 64;
    p.decode_chunk_frames = 8;
    p.critical_frames = 4;
    p.low_frames = 16;
    p.high_frames = 48;
    const service = try streaming.Service.create(a, p);
    defer service.destroy() catch unreachable;
    const control = try runtime.ControlRuntime.create(a);
    defer a.destroy(control);
    var sink: runtime.StreamingInputRing = .{};
    try control.attachStreaming(service, &sink);
    const tested = try service.open(&media, options());
    var anchor_options = options();
    anchor_options.layer = 9;
    const anchor = try service.open(&media, anchor_options);
    for ([_]streaming.Handle{ tested, anchor }) |h| {
        for (0..6) |_| {
            _ = try service.request(h);
            _ = try service.workerOne();
            try controlTick(control);
        }
    }
    var owners = [_]runtime.SampleOwner{ runtime.SampleOwner.initStreamToken(), runtime.SampleOwner.initStreamToken() };
    var groups: [2]runtime.GroupHandle = undefined;
    for ([_]streaming.Handle{ tested, anchor }, 0..) |h, i| groups[i] = try control.prepareMusicGroup(.{ .segment = 11 + i, .generation = 1, .layout = channels_layout.mono, .layers = &.{.{ .owner = &owners[i], .layout = channels_layout.mono, .generation = 1, .stream = try service.renderSource(h) }} }, channels_layout.mono, 48000);
    const commands = [_]runtime.ScheduledCommand{ .{ .identity = commandIdentity(0, 1, 0), .payload = .{ .group_start = .{ .group = groups[0] } } }, .{ .identity = commandIdentity(1, 2, 0), .payload = .{ .group_start = .{ .group = groups[1] } } }, .{ .identity = commandIdentity(2, 3, 64), .payload = .{ .group_stop = .{ .group = groups[0], .release_frames = 0 } } }, .{ .identity = commandIdentity(3, 4, 64), .payload = .{ .group_stop = .{ .group = groups[1], .release_frames = 0 } } } };
    const block = try control.prepareSchedule(0, 256, &commands);
    try control.submitSchedule(block);
    try controlTick(control);
    const renderer = try a.create(runtime.RuntimeRenderer);
    defer a.destroy(renderer);
    renderer.* = try runtime.RuntimeRenderer.initWithLayout(control, 48000, channels_layout.mono);
    var gate: VisibilitySampleGate = .{ .ordinal = 32 };
    const anchor_ring = try service.ringFor(anchor);
    anchor_ring.test_peek_hook = .{ .context = &gate, .call = VisibilitySampleGate.hook };
    var run: VisibilityRenderRun = .{ .renderer = renderer };
    const thread = try std.Thread.spawn(.{ .stack_size = 512 * 1024 }, VisibilityRenderRun.run, .{&run});
    while (!gate.reached.load(.acquire)) std.Thread.yield() catch {};
    var refills: u32 = 0;
    while (try service.prefetch(tested, 0) != null) {
        _ = try service.workerOne();
        try controlTick(control);
        refills += 1;
    }
    _ = try control.streamReadiness(tested, 1, 1);
    var observed: ?trace.schema.readiness.Facts = null;
    while (sink.pop()) |fact| if (fact.payload == .readiness_snapshot) {
        observed = fact.payload.readiness_snapshot.facts;
    };
    const tested_ring = try service.ringFor(tested);
    const produced = tested_ring.produced.load(.acquire);
    std.debug.print("independent tiny ring frame={d} consumed={d} control_consumed={d} produced={d} capacity={d} observed_available={d} refills={d}\n", .{ renderer.renderFrame(), tested_ring.consumed.load(.acquire), tested_ring.control_consumed.load(.acquire), produced, p.ring_frames, observed.?.available_frames, refills });
    gate.proceed.store(true, .release);
    thread.join();
    anchor_ring.test_peek_hook = null;
    _ = try control.scheduleResult(block);
    try control.releaseSchedule(block);
    try controlTick(control);
    for (groups) |g| try control.releaseMusicGroup(g);
    try service.close(tested);
    try service.close(anchor);
    try control.destroy();
    for (&owners) |*owner| {
        owner.retire();
        try std.testing.expect(owner.canDestroy());
    }
    try std.testing.expectEqual(@as(u32, 0), refills);
    try std.testing.expectEqual(@as(u64, 48), observed.?.available_frames);
    try std.testing.expect(produced <= p.ring_frames);
}

test "production stream admission binds fixed decode rate and canonical source speakers" {
    for (fixtures.cases) |fixture| {
        var index = try indexer.build(a, fixture.encoded, .{});
        defer index.deinit();
        var memory: Memory = .{ .bytes = fixture.encoded };
        var media = asset(&memory, &index);
        const service = try streaming.Service.create(a, profile());
        defer service.destroy() catch unreachable;
        const control = try runtime.ControlRuntime.create(a);
        defer a.destroy(control);
        const handle = try service.open(&media, options());
        const source = try service.renderSource(handle);
        const canonical = try channels_layout.ChannelLayout.fromCount(index.info.channels);
        var token = runtime.SampleOwner.initStreamToken();

        // Equal caller layer/group rates cannot relabel actual 48 kHz PCM.
        try std.testing.expectError(error.InvalidArgument, control.prepareMusicGroup(.{ .segment = 1, .generation = 1, .layout = canonical, .layers = &.{.{ .owner = &token, .layout = canonical, .sample_rate = 44100, .generation = 1, .stream = source }} }, canonical, 44100));
        const wrong_mask: u32 = switch (canonical.count) {
            1 => 0x1,
            2 => 0x30,
            6 => 0x23e,
            8 => 0x67e,
            else => unreachable,
        };
        const different = try channels_layout.ChannelLayout.init(.explicit_mask, canonical.count, wrong_mask);
        try std.testing.expectError(error.InvalidArgument, control.prepareMusicGroup(.{ .segment = 1, .generation = 1, .layout = different, .layers = &.{.{ .owner = &token, .layout = different, .generation = 1, .stream = source }} }, different, 48000));
        try std.testing.expect(source.validate());
        try std.testing.expectEqual(@as(u32, 1), token.referenceCount());
        try std.testing.expectEqual(@as(u32, 0), source.ring.references.load(.acquire));

        // Explicit syntax with the actual canonical speakers is still valid.
        const explicit = try channels_layout.ChannelLayout.init(.explicit_mask, canonical.count, canonical.mask);
        const group = try control.prepareMusicGroup(.{ .segment = 1, .generation = 1, .layout = explicit, .layers = &.{.{ .owner = &token, .layout = explicit, .generation = 1, .stream = source }} }, canonical, 48000);
        try control.releaseMusicGroup(group);
        try service.close(handle);
        token.retire();
        try std.testing.expect(token.canDestroy());

        // This restriction applies only to the actual canonical Opus source.
        const resident_pcm: [16]f32 = @splat(0.125);
        var resident = try runtime.SampleOwner.init(resident_pcm[0 .. @as(usize, canonical.count) * 2]);
        const resident_group = try control.prepareMusicGroup(.{ .segment = 2, .generation = 1, .layout = different, .layers = &.{.{ .owner = &resident, .layout = different, .sample_rate = 44100, .generation = 1 }} }, different, 44100);
        try control.releaseMusicGroup(resident_group);
        resident.retire();
        try std.testing.expect(resident.canDestroy());
        try control.destroy();
    }
}

test {
    _ = @import("service_exclusion_test.zig");
    _ = @import("stream_consumed_test.zig");
}

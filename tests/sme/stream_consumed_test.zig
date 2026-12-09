const std = @import("std");
const streaming = @import("sme-streaming");
const stream = streaming.stream;
const t = std.testing;

const Probe = struct {
    ranges: stream.ConsumedRanges = .{},
    ring: ?*streaming.Ring = null,
    points: [16]stream.ConsumedCheckpoint = undefined,
    point_count: usize = 0,
    values: [16]stream.Consumed = undefined,
    count: usize = 0,
    failed: bool = false,
    fn emit(raw: *anyopaque, value: stream.Consumed) void {
        const self: *Probe = @ptrCast(@alignCast(raw));
        self.values[self.count] = value;
        self.count += 1;
        self.ranges.append(value) catch {
            self.failed = true;
        };
    }
    fn checkpoint(raw: *anyopaque, point: stream.ConsumedCheckpoint) void {
        const self: *Probe = @ptrCast(@alignCast(raw));
        if (point.site != .stream_consumed_release) {
            self.failed = true;
            return;
        }
        self.points[self.point_count] = point;
        self.point_count += 1;
        if (self.ring) |observed_ring| {
            const expected = point.value - @as(u64, @intFromBool(point.edge == .before));
            if (observed_ring.consumed.load(.acquire) != expected) self.failed = true;
        }
    }
};
fn ring(pcm: []f32, generation: u64) streaming.Ring {
    return .{ .generation = generation, .pcm = pcm, .channels = 1, .capacity_frames = @intCast(pcm.len), .start_cursor = 0, .start_loop_epoch = 0, .frames = 100, .loop = null };
}

test "consumed range capture copies actual release operands and preserves interleaved rings" {
    var pcm_a: [8]f32 = @splat(0);
    var pcm_b: [8]f32 = @splat(0);
    var a = ring(&pcm_a, 7);
    var b = ring(&pcm_b, 9);
    try a.publish(&.{ 1, 2, 3 });
    try b.publish(&.{ 4, 5 });
    var probe: Probe = .{};
    probe.ranges.begin(64);
    a.consume_observer = .{ .context = &probe, .index = 2, .generation = 7, .emit = Probe.emit, .checkpoint = Probe.checkpoint };
    b.consume_observer = .{ .context = &probe, .index = 0, .generation = 9, .emit = Probe.emit, .checkpoint = Probe.checkpoint };
    probe.ring = &a;
    a.consume();
    probe.ring = &b;
    b.consume();
    probe.ring = &a;
    a.consume();
    try t.expect(!probe.failed);
    try t.expectEqual(@as(usize, 6), probe.point_count);
    try t.expectEqualSlices(u16, &.{ 2, 0, 2 }, &.{ probe.values[0].index, probe.values[1].index, probe.values[2].index });
    try t.expectEqualDeep(stream.ConsumedRange{ .index = 2, .generation = 7, .first = 1, .last = 2, .count = 2 }, probe.ranges.entries[2].?);
    try t.expectEqualDeep(stream.ConsumedRange{ .index = 0, .generation = 9, .first = 1, .last = 1, .count = 1 }, probe.ranges.entries[0].?);
    try t.expectEqual(@as(u16, 2), probe.ranges.ranges);
    try t.expectEqual(@as(u32, 3), probe.ranges.publications);
    const Edge = @FieldType(stream.ConsumedCheckpoint, "edge");
    for (probe.points[0..6], 0..) |point, i| {
        try t.expectEqual(if (i % 2 == 0) Edge.before else Edge.after, point.edge);
        try t.expectEqual(probe.values[i / 2].value, point.value);
        try t.expectEqual(probe.values[i / 2].generation, point.generation);
    }
    probe.ranges.begin(64);
    try t.expectEqual(@as(u16, 0), probe.ranges.ranges);
    try t.expectEqual(@as(u32, 0), probe.ranges.publications);
    a.consume();
    try t.expectEqual(@as(u64, 3), probe.ranges.entries[2].?.first);
    try t.expectEqual(@as(u32, 1), probe.ranges.entries[2].?.count);
    a.consume_observer = null;
    b.consume_observer = null;
    b.consume();
    try t.expectEqual(@as(usize, 4), probe.count);
    try t.expectEqual(@as(u64, 2), b.consumed.load(.acquire));
}

test "consumed ranges reject identity changes gaps overflow and remain failed across calls" {
    for (0..8) |mutation| {
        var ranges: stream.ConsumedRanges = .{};
        ranges.begin(64);
        try ranges.append(.{ .index = 0, .generation = 1, .value = 1 });
        var next: stream.Consumed = .{ .index = 0, .generation = 1, .value = 2 };
        switch (mutation) {
            0 => next.generation = 2,
            1 => next.value = 3,
            2 => next.value = 1,
            3 => next.index = 48,
            4 => next.generation = 0,
            5 => next.value = 0,
            6 => ranges.publications = std.math.maxInt(u32),
            7 => ranges.entries[0].?.last = std.math.maxInt(u64),
            else => unreachable,
        }
        try t.expectError(error.InvalidEvidence, ranges.append(next));
        try t.expect(ranges.failed);
        ranges.begin(64);
        try t.expectError(error.InvalidEvidence, ranges.append(.{ .index = 0, .generation = 1, .value = 1 }));
    }
    var ranges: stream.ConsumedRanges = .{};
    ranges.begin(64);
    for (1..65) |value| try ranges.append(.{ .index = 47, .generation = 1, .value = value });
    try t.expectEqual(@as(u32, 64), ranges.entries[47].?.count);
    try t.expectError(error.InvalidEvidence, ranges.append(.{ .index = 47, .generation = 1, .value = 65 }));
}

const opus = @import("sme-opus");
const indexer = @import("sme-stream-index");
const fixtures = @import("sme-opus-fixtures");
const Memory = struct {
    bytes: []const u8,
    fn read(raw: *anyopaque, offset: u64, destination: []u8) opus.Error!void {
        const self: *Memory = @ptrCast(@alignCast(raw));
        if (offset > self.bytes.len or destination.len > self.bytes.len - offset) return error.TruncatedContainer;
        @memcpy(destination, self.bytes[@intCast(offset)..][0..destination.len]);
    }
};
const ServiceProbe = struct {
    ranges: stream.ConsumedRanges = .{},
    emitted: u32 = 0,
    test_points: u32 = 0,
    offline_points: u32 = 0,
    failed: bool = false,
    fn emit(raw: *anyopaque, value: stream.Consumed) void {
        const self: *ServiceProbe = @ptrCast(@alignCast(raw));
        self.emitted += 1;
        self.ranges.append(value) catch {
            self.failed = true;
        };
    }
    fn testPoint(raw: *anyopaque, point: stream.OfflineCheckpoint) void {
        const self: *ServiceProbe = @ptrCast(@alignCast(raw));
        if (point.site == .stream_consumed_release) self.test_points += 1;
    }
    fn offlinePoint(raw: *anyopaque, point: stream.OfflineCheckpoint) void {
        const self: *ServiceProbe = @ptrCast(@alignCast(raw));
        if (point.site == .stream_consumed_release) self.offline_points += 1;
    }
    fn clock(_: *anyopaque, _: stream.WorkerClockStage, _: u64) stream.OfflineClockSample {
        return .{ .value = 0, .available = false };
    }
};

test "Service fixes consumed identity before source publication and removes capture after real close" {
    var index = try indexer.build(t.allocator, fixtures.cases[0].encoded, .{ .interval_frames = 4800, .target_chunk_bytes = 1024, .max_chunk_bytes = 65536 });
    defer index.deinit();
    var memory: Memory = .{ .bytes = fixtures.cases[0].encoded };
    const profile: streaming.StreamCapacityProfile = .{ .max_streams = 2, .job_capacity = 2, .completion_capacity = 2, .ring_frames = 1024, .decode_chunk_frames = 128, .critical_frames = 64, .low_frames = 256, .high_frames = 768, .max_encoded_chunk_bytes = 65536 };
    const service = try streaming.Service.create(t.allocator, profile);
    defer service.destroy() catch unreachable;
    var asset = try service.prepareAsset(.{
        .sound_index = 0,
        .sound = .{ .key = .{ .id = 11 }, .storage = .streaming, .layout = index.info.layout, .channels = index.info.channels, .channel_mask = index.info.channel_mask, .frames = index.info.audible_frames, .blob_length = memory.bytes.len, .audio_hash = index.encoded_hash, .chunks = .{ .count = @intCast(index.chunks.len) }, .seeks = .{ .count = @intCast(index.seeks.len) } },
        .codec = index.info.codec(@splat(1)),
        .chunks = index.chunks,
        .seeks = index.seeks,
        .source = .{ .context = &memory, .length = memory.bytes.len, .read_at = Memory.read },
    });
    var probe: ServiceProbe = .{};
    service.public_causal_consumed_sink = .{ .context = &probe, .emit = ServiceProbe.emit };
    service.test_consumed_hook = .{ .context = &probe, .call = ServiceProbe.testPoint };
    defer {
        service.detachConsumedObserverQuiescent();
        service.offline_causal_replay = null;
        service.test_consumed_hook = null;
    }
    var previous_generation: u64 = 0;
    for (0..2) |call| {
        probe.ranges.begin(64);
        const handle = try service.open(&asset, .{ .generation = 1, .transport_epoch = 1, .group = 21, .layer = 31 });
        try t.expect(handle.generation > previous_generation);
        previous_generation = handle.generation;
        _ = (try service.request(handle)).?;
        _ = (try service.workerOne()).?;
        _ = (try service.acceptCompleted(.{ .accepted_control_frame = 0, .control_tick = call + 1, .input_order = 0 })).?;
        const source = try service.renderSource(handle);
        try t.expectEqual(handle.index, source.ring.consume_observer.?.index);
        try t.expectEqual(handle.generation, source.ring.consume_observer.?.generation);
        source.ring.consume();
        try t.expectEqual(handle.generation, probe.ranges.entries[handle.index].?.generation);
        try t.expectEqual(@as(u64, 1), probe.ranges.entries[handle.index].?.first);
        if (call == 0) {
            service.offline_causal_replay = .{ .context = &probe, .checkpoint = ServiceProbe.offlinePoint, .clock = ServiceProbe.clock };
            source.ring.consume();
            try t.expectEqual(@as(u32, 2), probe.test_points);
            try t.expectEqual(@as(u32, 2), probe.offline_points);
            service.offline_causal_replay = null;
        }
        try service.close(handle);
        try t.expect(source.ring.consume_observer == null);
    }
    try t.expect(!probe.failed);
    try t.expectEqual(@as(u32, 3), probe.emitted);
    try t.expectEqual(@as(u32, 4), probe.test_points);
    service.detachConsumedObserverQuiescent();
    try t.expect(service.public_causal_consumed_sink == null);
    const ordinary = try service.open(&asset, .{ .generation = 1, .transport_epoch = 1, .group = 21, .layer = 31 });
    try t.expect((try service.renderSource(ordinary)).ring.consume_observer == null);
    try service.close(ordinary);
    asset.retire();
    try t.expect(asset.canDestroy());
}

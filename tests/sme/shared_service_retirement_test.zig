//! Exact detached cancellation acceptance using genuine Opus Worker jobs.
const std = @import("std");
const streaming = @import("sme-streaming");
const opus = @import("sme-opus");
const indexer = @import("sme-stream-index");
const fixtures = @import("sme-opus-fixtures");
const trace = @import("sme-trace");
const t = std.testing;
const a = t.allocator;
const profile: streaming.StreamCapacityProfile = .{ .max_streams = 4, .job_capacity = 4, .completion_capacity = 4, .ring_frames = 1024, .decode_chunk_frames = 128, .critical_frames = 64, .low_frames = 256, .high_frames = 768, .max_encoded_chunk_bytes = 65536 };
const Memory = struct {
    bytes: []const u8,
    reads: usize = 0,
    fn read(raw: *anyopaque, offset: u64, destination: []u8) opus.Error!void {
        const self: *@This() = @ptrCast(@alignCast(raw));
        self.reads += 1;
        if (offset > self.bytes.len or destination.len > self.bytes.len - offset) return error.TruncatedContainer;
        @memcpy(destination, self.bytes[@intCast(offset)..][0..destination.len]);
    }
    fn source(self: *@This()) opus.ByteSource { return .{ .context = self, .length = self.bytes.len, .read_at = read }; }
};
fn asset(memory: *Memory, index: *const indexer.Index) streaming.Asset {
    return .{ .sound_index = 0, .sound = .{ .key = .{ .id = 11 }, .storage = .streaming, .layout = index.info.layout, .channels = index.info.channels, .channel_mask = index.info.channel_mask, .frames = index.info.audible_frames, .blob_length = memory.bytes.len, .audio_hash = index.encoded_hash, .chunks = .{ .count = @intCast(index.chunks.len) }, .seeks = .{ .count = @intCast(index.seeks.len) } }, .codec = index.info.codec(@splat(1)), .info = index.info, .chunks = index.chunks, .seeks = index.seeks, .source = memory.source() };
}
fn options(generation: u64) streaming.stream.Open { return .{ .generation = generation, .transport_epoch = 1, .group = 21, .layer = 31, .deadline_frame = 2400 }; }
fn position(order: u64) trace.schema.Position { return .{ .accepted_control_frame = 64, .control_tick = 1, .input_order = order }; }

test "R16 shared retirement accepts only exact cancelled generation and leaves unrelated ready PCM pending" {
    var index = try indexer.build(a, fixtures.cases[0].encoded, .{}); defer index.deinit();
    var source: Memory = .{ .bytes = fixtures.cases[0].encoded };
    var media = asset(&source, &index);
    const service = try streaming.Service.create(a, profile); defer service.destroy() catch unreachable;
    const old = try service.open(&media, options(26));
    const other = try service.open(&media, options(27));
    _ = try service.request(old); _ = try service.request(other);
    try t.expect((try service.workerOne()) != null); try t.expect((try service.workerOne()) != null);
    const old_job = service.slots[old.index].pending_job.?;
    const other_job = service.slots[other.index].pending_job.?;
    try t.expectEqual(.completed, service.jobs[old_job].state.load(.acquire));
    try t.expectEqual(.ready, service.jobs[other_job].outcome);
    try service.cancel(old);
    try t.expectError(error.StaleStream, service.acceptCancelledCompletion(old, 27, position(0)));
    try t.expectError(error.InvalidState, service.acceptCancelledCompletion(other, 27, position(1)));
    try t.expectEqual(@as(u64, 0), service.accepted_count);
    const accepted = (try service.acceptCancelledCompletion(old, 26, position(2))).?;
    try t.expectEqual(old, accepted.handle);
    try t.expectEqual(@as(u64, 26), accepted.input.payload.worker.generation);
    try t.expectEqual(.cancelled, accepted.input.payload.worker.state);
    try t.expectEqual(@as(u64, 0), (try service.ringFor(old)).available());
    try t.expectEqual(.completed, service.jobs[other_job].state.load(.acquire));
    try t.expectEqual(@as(?u16, other_job), service.slots[other.index].pending_job);
    try t.expectEqual(@as(u64, 0), (try service.ringFor(other)).available());
    try t.expect((try service.acceptCancelledCompletion(old, 26, position(3))) == null);
    try service.close(old);
    const ready = (try service.acceptCompleted(position(4))).?;
    try t.expectEqual(other, ready.handle); try t.expectEqual(.ready, ready.input.payload.worker.state);
    try t.expect((try service.ringFor(other)).available() > 0);
    try service.close(other);
    try t.expectEqual(@as(u32, 1), media.references.load(.acquire));
}

test "R16 shared retirement never manufactures queued Worker completion" {
    var index = try indexer.build(a, fixtures.cases[0].encoded, .{}); defer index.deinit();
    var source: Memory = .{ .bytes = fixtures.cases[0].encoded };
    var media = asset(&source, &index);
    const service = try streaming.Service.create(a, profile); defer service.destroy() catch unreachable;
    const handle = try service.open(&media, options(38));
    _ = try service.request(handle); try service.cancel(handle);
    const job = service.slots[handle.index].pending_job.?;
    try t.expect((try service.acceptCancelledCompletion(handle, 38, position(0))) == null);
    try t.expectEqual(.queued, service.jobs[job].state.load(.acquire));
    try t.expectError(error.DrainPending, service.close(handle));
    const reads = source.reads;
    try t.expect((try service.workerOne()) != null);
    try t.expectEqual(reads, source.reads);
    try t.expectEqual(.cancelled, (try service.acceptCancelledCompletion(handle, 38, position(1))).?.input.payload.worker.state);
    try service.close(handle); try t.expectEqual(@as(u64, 1), service.accepted_count);
}

test "R16 shared retirement rejects recycled stream incarnation without touching the new job" {
    var index = try indexer.build(a, fixtures.cases[0].encoded, .{}); defer index.deinit();
    var source: Memory = .{ .bytes = fixtures.cases[0].encoded };
    var media = asset(&source, &index);
    const service = try streaming.Service.create(a, profile); defer service.destroy() catch unreachable;
    const first = try service.open(&media, options(40));
    try service.cancel(first); try service.close(first);
    const second = try service.open(&media, options(41));
    try t.expectEqual(first.index, second.index); try t.expect(first.generation != second.generation);
    _ = try service.request(second); try service.cancel(second); try t.expect((try service.workerOne()) != null);
    const job = service.slots[second.index].pending_job.?;
    try t.expectError(error.StaleStream, service.acceptCancelledCompletion(first, 40, position(0)));
    try t.expectError(error.StaleStream, service.acceptCancelledCompletion(second, 40, position(1)));
    try t.expectEqual(.completed, service.jobs[job].state.load(.acquire));
    try t.expectEqual(@as(u64, 0), service.accepted_count);
    _ = (try service.acceptCancelledCompletion(second, 41, position(2))).?;
    try service.close(second);
}

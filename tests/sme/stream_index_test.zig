const std = @import("std");
const producer = @import("sme-stream-index");
const opus = @import("sme-opus");
const fixtures = @import("sme-opus-fixtures");
const a = std.testing.allocator;
const Memory = struct {
    bytes: []const u8,
    max_read: usize = 0,
    calls: usize = 0,
    fn read(ctx: *anyopaque, offset: u64, destination: []u8) opus.Error!void {
        const self: *Memory = @ptrCast(@alignCast(ctx));
        if (offset > self.bytes.len or destination.len > self.bytes.len - offset) return error.TruncatedContainer;
        self.max_read = @max(self.max_read, destination.len);
        self.calls += 1;
        @memcpy(destination, self.bytes[@intCast(offset)..][0..destination.len]);
    }
    fn source(self: *Memory) opus.ByteSource {
        return .{ .context = self, .length = self.bytes.len, .read_at = read };
    }
};
fn continuousPcm(encoded: []const u8) ![]f32 {
    var scan = try opus.inspect(a, encoded);
    defer scan.deinit();
    var decoder = try opus.Decoder.prepare(a, scan.info, opus.scanReader(&scan), scan.packets[2].byte_offset);
    defer decoder.deinit();
    const pcm = try a.alloc(f32, @intCast(scan.info.audible_frames * scan.info.channels));
    errdefer a.free(pcm);
    const result = try decoder.decode(pcm);
    try std.testing.expectEqual(scan.info.audible_frames, result.frames);
    try std.testing.expect(result.eos);
    return pcm;
}
test "actual Ogg index is repeatable contiguous hashed and packet-exact" {
    for (fixtures.cases) |f| {
        var index = try producer.build(a, f.encoded, .{ .sound = 17, .interval_frames = 4800, .target_chunk_bytes = 1200 });
        defer index.deinit();
        var again = try producer.build(a, f.encoded, .{ .sound = 17, .interval_frames = 4800, .target_chunk_bytes = 1200 });
        defer again.deinit();
        try std.testing.expectEqualDeep(index.info, again.info);
        try std.testing.expectEqualDeep(index.chunks, again.chunks);
        try std.testing.expectEqualDeep(index.seeks, again.seeks);
        var offset: u64 = 0;
        var frame: u64 = 0;
        for (index.chunks) |chunk| {
            try std.testing.expectEqual(@as(u32, 17), chunk.sound);
            try std.testing.expectEqual(offset, chunk.byte_offset);
            try std.testing.expectEqual(frame, chunk.first_frame);
            var digest: [32]u8 = undefined;
            std.crypto.hash.sha2.Sha256.hash(f.encoded[@intCast(offset)..][0..@intCast(chunk.byte_length)], &digest, .{});
            try std.testing.expectEqualSlices(u8, &digest, &chunk.hash);
            offset += chunk.byte_length;
            frame += chunk.frame_count;
        }
        try std.testing.expectEqual(f.encoded.len, offset);
        try std.testing.expectEqual(f.frames, frame);
        var scan = try opus.inspect(a, f.encoded);
        defer scan.deinit();
        for (index.seeks) |entry| {
            const actual = try producer.recovery(entry, index.info);
            const expected = try opus.recoveryFor(scan, entry.logical_frame);
            try std.testing.expectEqualDeep(expected, actual);
            try std.testing.expect(entry.packet_byte_offset >= entry.recovery_byte_offset);
            try std.testing.expect(entry.granule_position <= index.info.final_granule);
        }
        try std.testing.expectEqual(@as(u32, index.info.pre_skip), index.seeks[0].discard_frames);
        try std.testing.expectEqual(@as(u32, 0), index.seeks[0].preroll_frames);
    }
}
test "index recovery drives bounded actual demux decoder without retained scan inventory" {
    for (fixtures.cases) |f| {
        var index = try producer.build(a, f.encoded, .{ .interval_frames = 4800 });
        defer index.deinit();
        // This complete decode is the test oracle only; its scan/decoder are
        // destroyed before the bounded runtime path begins.
        const continuous = try continuousPcm(f.encoded);
        defer a.free(continuous);
        var memory: Memory = .{ .bytes = f.encoded };
        var packets = try opus.BoundedPacketSource.prepare(a, memory.source(), index.info);
        defer packets.deinit();
        try packets.positionAt(index.seeks[0].page_byte_offset, index.seeks[0].recovery_byte_offset);
        var decoder = try opus.Decoder.prepare(a, index.info, packets.reader(), index.seeks[0].recovery_byte_offset);
        defer decoder.deinit();
        var pcm: [137 * 8]f32 = undefined;
        for (index.seeks) |entry| {
            const position = try producer.recovery(entry, index.info);
            try packets.positionAt(position.page_byte_offset, position.packet_byte_offset);
            try decoder.seek(position, entry.logical_frame);
            const frames: usize = @intCast(@min(137, index.info.audible_frames - entry.logical_frame));
            const result = try decoder.decode(pcm[0 .. frames * f.channels]);
            try std.testing.expectEqual(frames, result.frames);
            for (pcm[0 .. frames * f.channels], 0..) |sample, i| {
                const expected = continuous[@as(usize, @intCast(entry.logical_frame)) * f.channels + i];
                try std.testing.expectApproxEqAbs(expected, sample, 0.0002);
            }
        }
        try std.testing.expect(memory.calls > 0);
        try std.testing.expect(memory.max_read <= opus.max_page_bytes);
    }
}
test "index policies invalid recovery and damaged actual input fail explicitly" {
    const f = fixtures.cases[0];
    try std.testing.expectError(error.InvalidSeekIndex, producer.build(a, f.encoded, .{ .interval_frames = 0 }));
    try std.testing.expectError(error.InvalidSeekIndex, producer.build(a, f.encoded, .{ .interval_frames = 48001 }));
    try std.testing.expectError(error.ResourceLimitExceeded, producer.build(a, f.encoded, .{ .max_records = 1, .interval_frames = 1 }));
    try std.testing.expectError(error.ResourceLimitExceeded, producer.build(a, f.encoded, .{ .target_chunk_bytes = 16, .max_chunk_bytes = 16 }));
    const bad = try a.dupe(u8, f.encoded);
    defer a.free(bad);
    bad[bad.len - 1] ^= 1;
    try std.testing.expectError(error.ContainerCrcMismatch, producer.build(a, bad, .{}));
    var index = try producer.build(a, f.encoded, .{});
    defer index.deinit();
    var entry = index.seeks[0];
    entry.discard_frames = std.math.maxInt(u32);
    try std.testing.expectError(error.InvalidSeekIndex, producer.recovery(entry, index.info));
    entry = index.seeks[0];
    entry.stream_serial +%= 1;
    try std.testing.expectError(error.InvalidSeekIndex, producer.recovery(entry, index.info));
    entry = index.seeks[0];
    entry.recovery_byte_offset = entry.page_byte_offset;
    try std.testing.expectError(error.InvalidSeekIndex, producer.recovery(entry, index.info));
}
fn allocationExercise(allocator: std.mem.Allocator) !void {
    var index = try producer.build(allocator, fixtures.cases[0].encoded, .{ .interval_frames = 4800, .target_chunk_bytes = 1200 });
    defer index.deinit();
}
test "index construction releases every partial allocation on failure" {
    try std.testing.checkAllAllocationFailures(a, allocationExercise, .{});
}

fn appendPage(out: *std.ArrayList(u8), original: []const u8, sequence: u32, flags: u8, granule: u64, laces: []const u8, body: []const u8) !void {
    const begin = out.items.len;
    try out.appendSlice(a, original[0..27]);
    out.items[begin + 5] = flags;
    std.mem.writeInt(u64, out.items[begin + 6 ..][0..8], granule, .little);
    std.mem.writeInt(u32, out.items[begin + 18 ..][0..4], sequence, .little);
    out.items[begin + 26] = @intCast(laces.len);
    try out.appendSlice(a, laces);
    try out.appendSlice(a, body);
    std.mem.writeInt(u32, out.items[begin + 22 ..][0..4], opus.container.pageCrc(out.items[begin..]), .little);
}
test "continued target packet index retains distinct recovery-start and completion pages" {
    const f = fixtures.cases[1];
    var scan = try opus.inspect(a, f.encoded);
    defer scan.deinit();
    try std.testing.expectEqual(@as(usize, 3), scan.pages.len);
    const page = scan.pages[2];
    const original = f.encoded[@intCast(page.byte_offset)..];
    const count = original[26];
    const laces = original[27..][0..count];
    try std.testing.expectEqual(@as(u8, 255), laces[0]);
    const body = original[27 + @as(usize, count) ..];
    var bytes: std.ArrayList(u8) = .empty;
    defer bytes.deinit(a);
    try bytes.appendSlice(a, f.encoded[0..@intCast(page.byte_offset)]);
    try appendPage(&bytes, original, 2, 0, std.math.maxInt(u64), &.{255}, body[0..255]);
    const completion_page = bytes.items.len;
    try appendPage(&bytes, original, 3, 5, scan.info.final_granule, laces[1..], body[255..]);
    var index = try producer.build(a, bytes.items, .{ .interval_frames = 4800, .target_chunk_bytes = 256 });
    defer index.deinit();
    const first = index.seeks[0];
    try std.testing.expect(first.page_byte_offset < completion_page);
    try std.testing.expect(first.recovery_byte_offset < completion_page);
    try std.testing.expectEqual(index.info.final_granule, first.granule_position);
    var memory: Memory = .{ .bytes = bytes.items };
    var packets = try opus.BoundedPacketSource.prepare(a, memory.source(), index.info);
    defer packets.deinit();
    try packets.positionAt(first.page_byte_offset, first.recovery_byte_offset);
    var decoder = try opus.Decoder.prepare(a, index.info, packets.reader(), first.recovery_byte_offset);
    defer decoder.deinit();
    const expected = try continuousPcm(f.encoded);
    defer a.free(expected);
    const actual = try a.alloc(f32, expected.len);
    defer a.free(actual);
    const result = try decoder.decode(actual);
    try std.testing.expect(result.eos);
    try std.testing.expectEqualSlices(f32, expected, actual);
}

test "generated long multichannel index seeks use nonzero recovery and trim exact EOS" {
    for ([_]u8{ 1, 2, 6, 8 }) |channels| {
        const frames: usize = 48_017;
        const source = try a.alloc(f32, frames * channels);
        defer a.free(source);
        for (0..frames) |frame| for (0..channels) |channel| {
            const period: usize = 137 + channel * 17;
            const phase: f32 = @as(f32, @floatFromInt(frame % period)) / @as(f32, @floatFromInt(period));
            source[frame * channels + channel] = (phase - 0.5) * 0.1;
        };
        var encoder = try opus.Encoder.prepare(a, try opus.types.layoutFor(channels));
        defer encoder.deinit();
        try encoder.encode(source);
        var encoded = try encoder.finalize();
        defer encoded.deinit();
        const continuous = try continuousPcm(encoded.bytes);
        defer a.free(continuous);
        var index = try producer.build(a, encoded.bytes, .{ .interval_frames = 6000, .target_chunk_bytes = 1000 });
        defer index.deinit();
        try std.testing.expectEqual(frames, index.info.audible_frames);
        var memory: Memory = .{ .bytes = encoded.bytes };
        var packets = try opus.BoundedPacketSource.prepare(a, memory.source(), index.info);
        defer packets.deinit();
        const first = index.seeks[0];
        try packets.positionAt(first.page_byte_offset, first.recovery_byte_offset);
        var decoder = try opus.Decoder.prepare(a, index.info, packets.reader(), first.recovery_byte_offset);
        defer decoder.deinit();
        var actual: [137 * 8]f32 = undefined;
        var used_nonzero_recovery = false;
        for (index.seeks) |entry| {
            const position = try producer.recovery(entry, index.info);
            used_nonzero_recovery = used_nonzero_recovery or position.raw_frame != 0;
            const irregular = entry.logical_frame + @min(333, frames - entry.logical_frame - 1);
            for ([_]u64{ entry.logical_frame, irregular }) |target| {
                try packets.positionAt(position.page_byte_offset, position.packet_byte_offset);
                try decoder.seek(position, target);
                const count: usize = @intCast(@min(137, frames - target));
                const result = try decoder.decode(actual[0 .. count * channels]);
                try std.testing.expectEqual(count, result.frames);
                try std.testing.expectEqual(target + count == frames, result.eos);
                for (actual[0 .. count * channels], 0..) |sample, i| {
                    try std.testing.expectApproxEqAbs(continuous[@as(usize, @intCast(target)) * channels + i], sample, 0.0002);
                }
            }
        }
        try std.testing.expect(used_nonzero_recovery);
    }
}

test "nonzero Ogg granule origin never shifts audible index or reconstructed raw recovery" {
    const original = fixtures.cases[0].encoded;
    const bytes = try a.dupe(u8, original);
    defer a.free(bytes);
    const origin: u64 = 96_000;
    var offset: usize = 0;
    var page_index: usize = 0;
    while (offset < bytes.len) : (page_index += 1) {
        const count: usize = bytes[offset + 26];
        var size: usize = 27 + count;
        for (bytes[offset + 27 ..][0..count]) |lace| size += lace;
        const page = bytes[offset..][0..size];
        if (page_index >= 2) {
            const granule = std.mem.readInt(u64, page[6..14], .little);
            try std.testing.expect(granule != std.math.maxInt(u64));
            std.mem.writeInt(u64, page[6..14], granule + origin, .little);
            std.mem.writeInt(u32, page[22..26], opus.container.pageCrc(page), .little);
        }
        offset += size;
    }
    var base = try producer.build(a, original, .{ .interval_frames = 4800 });
    defer base.deinit();
    var shifted = try producer.build(a, bytes, .{ .interval_frames = 4800 });
    defer shifted.deinit();
    try std.testing.expectEqual(origin, shifted.info.granule_origin);
    try std.testing.expectEqual(base.info.audible_frames, shifted.info.audible_frames);
    for (base.seeks, shifted.seeks) |x, y| {
        try std.testing.expectEqual(x.logical_frame, y.logical_frame);
        try std.testing.expectEqual(x.granule_position + origin, y.granule_position);
        try std.testing.expectEqualDeep(try producer.recovery(x, base.info), try producer.recovery(y, shifted.info));
    }
    const x = try continuousPcm(original);
    defer a.free(x);
    const y = try continuousPcm(bytes);
    defer a.free(y);
    try std.testing.expectEqualSlices(f32, x, y);
}

test "large preskip near BOS index anchors bounded prepare reset and seek at true stream beginning" {
    const original = fixtures.cases[0].encoded;
    const bytes = try a.dupe(u8, original);
    defer a.free(bytes);
    var scan = try opus.inspect(a, original);
    defer scan.deinit();
    const header: usize = @intCast(scan.pages[0].body_offset);
    std.mem.writeInt(u16, bytes[header + 10 ..][0..2], 65_535, .little);
    const head_page = bytes[0..scan.pages[0].byte_length];
    std.mem.writeInt(u32, head_page[22..26], opus.container.pageCrc(head_page), .little);
    var index = try producer.build(a, bytes, .{ .interval_frames = 4800 });
    defer index.deinit();
    const first = index.seeks[0];
    try std.testing.expectEqual(scan.packets[2].byte_offset, first.recovery_byte_offset);
    try std.testing.expectEqual(@as(u32, 65_535), first.discard_frames);
    try std.testing.expectEqual(@as(u32, 0), first.preroll_frames);
    for (index.seeks) |entry| {
        if (entry.logical_frame >= opus.preroll_frames) break;
        const position = try producer.recovery(entry, index.info);
        try std.testing.expectEqual(@as(u64, 0), position.raw_frame);
        try std.testing.expectEqual(first.recovery_byte_offset, position.packet_byte_offset);
    }
    const expected = try continuousPcm(bytes);
    defer a.free(expected);
    var memory: Memory = .{ .bytes = bytes };
    var packets = try opus.BoundedPacketSource.prepare(a, memory.source(), index.info);
    defer packets.deinit();
    try packets.positionAt(first.page_byte_offset, first.recovery_byte_offset);
    var decoder = try opus.Decoder.prepare(a, index.info, packets.reader(), first.recovery_byte_offset);
    defer decoder.deinit();
    var actual: [137]f32 = undefined;
    const initial = try decoder.decode(&actual);
    try std.testing.expectEqual(@as(usize, 137), initial.frames);
    try std.testing.expectEqualSlices(f32, expected[0..137], &actual);
    try packets.positionAt(first.page_byte_offset, first.recovery_byte_offset);
    try decoder.reset();
    _ = try decoder.decode(&actual);
    try std.testing.expectEqualSlices(f32, expected[0..137], &actual);
    for (index.seeks) |entry| {
        const position = try producer.recovery(entry, index.info);
        try packets.positionAt(position.page_byte_offset, position.packet_byte_offset);
        try decoder.seek(position, entry.logical_frame);
        const count: usize = @intCast(@min(137, index.info.audible_frames - entry.logical_frame));
        const result = try decoder.decode(actual[0..count]);
        try std.testing.expectEqual(count, result.frames);
        for (actual[0..count], 0..) |sample, i| try std.testing.expectApproxEqAbs(expected[@as(usize, @intCast(entry.logical_frame)) + i], sample, 0.0002);
    }
}

const std = @import("std");
const opus = @import("sme-opus");
const fixtures = @import("sme-opus-fixtures");
const a = std.testing.allocator;
fn floatAt(bytes: []const u8, index: usize) f32 {
    return @bitCast(std.mem.readInt(u32, bytes[index * 4 ..][0..4], .little));
}
fn sourcePcm(f: fixtures.Fixture) ![]f32 {
    const samples = try a.alloc(f32, f.source.len / 4);
    for (samples, 0..) |*v, i| v.* = floatAt(f.source, i);
    return samples;
}
fn decodeAll(scan: *const opus.Scan) ![]f32 {
    var decoder = try opus.Decoder.prepare(a, scan.info, opus.scanReader(scan), scan.packets[2].byte_offset);
    defer decoder.deinit();
    const samples = try a.alloc(f32, @intCast(scan.info.audible_frames * scan.info.channels));
    errdefer a.free(samples);
    var frame: usize = 0;
    while (frame < scan.info.audible_frames) {
        const n: usize = @min(137, scan.info.audible_frames - frame);
        const result = try decoder.decode(samples[frame * scan.info.channels ..][0 .. n * scan.info.channels]);
        try std.testing.expectEqual(n, result.frames);
        frame += n;
        try std.testing.expectEqual(frame == scan.info.audible_frames, result.eos);
    }
    var tail: [8]f32 = undefined;
    try std.testing.expectEqualDeep(opus.DecodeResult{ .frames = 0, .eos = true }, try decoder.decode(tail[0..scan.info.channels]));
    try decoder.validatePayloadToEnd();
    return samples;
}
test "real independent Opus mono stereo 5.1 7.1 header trim and continuous PCM oracle" {
    for (fixtures.cases) |f| {
        var scan = try opus.inspect(a, f.encoded);
        defer scan.deinit();
        try std.testing.expectEqual(f.channels, scan.info.channels);
        try std.testing.expectEqual(f.frames, scan.info.audible_frames);
        try std.testing.expectEqual(@as(u16, 312), scan.info.pre_skip);
        try std.testing.expectEqual(scan.info.raw_frames, scan.info.audible_frames + scan.info.pre_skip + scan.info.end_trim);
        const samples = try decodeAll(&scan);
        defer a.free(samples);
        var max_error: f32 = 0;
        for (samples, 0..) |v, i| max_error = @max(max_error, @abs(v - floatAt(f.oracle, i)));
        if (max_error > 0.0002) std.debug.print("{s} independent decoder max error {d}\n", .{ f.name, max_error });
        try std.testing.expect(max_error <= 0.0002);
        // Per-speaker independent reference prevents matching permutations in
        // our own encoder and decoder from hiding channel-order mistakes.
        for (0..f.channels) |ch| {
            var dot: f64 = 0;
            var energy: f64 = 0;
            for (0..@as(usize, @intCast(f.frames))) |frame| {
                const expected = floatAt(f.oracle, frame * f.channels + ch);
                dot += @as(f64, expected) * samples[frame * f.channels + ch];
                energy += @as(f64, expected) * expected;
            }
            try std.testing.expect(dot / energy > 0.999);
        }
    }
}
test "fixed24 deterministic real encoder libogg mux repeat chunk-independent bytes and roundtrip" {
    for (fixtures.cases) |f| {
        const pcm = try sourcePcm(f);
        defer a.free(pcm);
        const layout = try opus.types.layoutFor(f.channels);
        var first = try opus.Encoder.prepare(a, layout);
        defer first.deinit();
        try first.encode(pcm);
        var encoded = try first.finalize();
        defer encoded.deinit();
        var second = try opus.Encoder.prepare(a, layout);
        defer second.deinit();
        var frame: usize = 0;
        while (frame < f.frames) {
            const n: usize = @min(113, f.frames - frame);
            try second.encode(pcm[frame * f.channels ..][0 .. n * f.channels]);
            frame += n;
        }
        var again = try second.finalize();
        defer again.deinit();
        try std.testing.expectEqualSlices(u8, encoded.bytes, again.bytes);
        var encoded_hash: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(encoded.bytes, &encoded_hash, .{});
        const golden_hashes = [_][]const u8{
            "a7fc934296eca204a6b5c2900beb22a8cedabf04fd95518d2c473f6d293a2660",
            "1f823c51f1c98405e8de1f1431feadb19756271093a6d7bcf3930ceac532cd70",
            "3ebc4782e40ee89dd4efc04e03dcf974cafdf4357bb06509d02f293d37dba36c",
            "64bcff906566f170ab613516374e8e598883da9d2fc831570d5df998bffff1ba",
        };
        const golden_index: usize = switch (f.channels) {
            1 => 0,
            2 => 1,
            6 => 2,
            8 => 3,
            else => unreachable,
        };
        var expected_hash: [32]u8 = undefined;
        _ = try std.fmt.hexToBytes(&expected_hash, golden_hashes[golden_index]);
        try std.testing.expectEqualSlices(u8, &expected_hash, &encoded_hash);
        var scan = try opus.inspect(a, encoded.bytes);
        defer scan.deinit();
        try std.testing.expectEqualDeep(encoded.info, scan.info);
        const decoded = try decodeAll(&scan);
        defer a.free(decoded);
        try std.testing.expectEqual(pcm.len, decoded.len);
        for (0..f.channels) |ch| {
            var dot: f64 = 0;
            var energy: f64 = 0;
            for (0..@as(usize, @intCast(f.frames))) |i| {
                const expected = pcm[i * f.channels + ch];
                dot += @as(f64, expected) * decoded[i * f.channels + ch];
                energy += @as(f64, expected) * expected;
            }
            try std.testing.expect(dot / energy > 0.92);
        }
        try std.testing.expectError(error.InvalidState, first.encode(pcm));
        try std.testing.expectError(error.InvalidState, first.finalize());
    }
}
test "indexed random seek loop boundaries preroll and EOS match continuous decoder" {
    for (fixtures.cases) |f| {
        var scan = try opus.inspect(a, f.encoded);
        defer scan.deinit();
        const continuous = try decodeAll(&scan);
        defer a.free(continuous);
        var decoder = try opus.Decoder.prepare(a, scan.info, opus.scanReader(&scan), scan.packets[2].byte_offset);
        defer decoder.deinit();
        var output: [257 * 8]f32 = undefined;
        var rng = std.Random.DefaultPrng.init(0x534d45303130);
        for (0..30) |i| {
            const target: u64 = if (i == 0) 0 else if (i == 1) f.frames else if (i == 2) f.frames - 1 else if (i == 3) 960 - 312 else if (i == 4) 48000 else rng.random().uintLessThan(u64, f.frames);
            if (target > f.frames) continue;
            const recovery = try opus.recoveryFor(scan, target);
            if (target > 2 * opus.preroll_frames) try std.testing.expect(recovery.raw_frame > 0);
            try decoder.seek(recovery, target);
            try std.testing.expectEqual(target, decoder.position());
            const result = try decoder.decode(output[0 .. 257 * @as(usize, f.channels)]);
            try std.testing.expectEqual(@min(257, f.frames - target), result.frames);
            var max_error: f32 = 0;
            for (output[0 .. result.frames * f.channels], 0..) |v, j| max_error = @max(max_error, @abs(v - continuous[@as(usize, @intCast(target)) * f.channels + j]));
            if (max_error > 0.0002) std.debug.print("seek {s} target {d} recovery {d} max {d}\n", .{ f.name, target, recovery.raw_frame, max_error });
            try std.testing.expect(max_error <= 0.0002);
        }
        try decoder.reset();
        try std.testing.expectEqual(@as(u64, 0), decoder.position());
        _ = try decoder.decode(output[0 .. 257 * @as(usize, f.channels)]);
        try std.testing.expectEqualSlices(f32, continuous[0 .. 257 * @as(usize, f.channels)], output[0 .. 257 * @as(usize, f.channels)]);
        try std.testing.expectError(error.SeekOutOfRange, decoder.seek(.{ .packet_byte_offset = scan.packets[2].byte_offset, .raw_frame = 0 }, f.frames + 1));
    }
}
fn repairPage(bytes: []u8, page: opus.container.Page) void {
    const start: usize = @intCast(page.byte_offset);
    std.mem.writeInt(u32, bytes[start + 22 ..][0..4], opus.container.pageCrc(bytes[start..][0..page.byte_length]), .little);
}
test "container corruption truncation sequence gaps unsupported mapping chained and granule errors are distinct" {
    const original = fixtures.cases[1].encoded;
    var scan = try opus.inspect(a, original);
    defer scan.deinit();
    const bytes = try a.dupe(u8, original);
    defer a.free(bytes);
    bytes[bytes.len - 1] ^= 1;
    try std.testing.expectError(error.ContainerCrcMismatch, opus.inspect(a, bytes));
    @memcpy(bytes, original);
    bytes[scan.packets[0].byte_offset + 18] = 2;
    repairPage(bytes, scan.pages[0]);
    try std.testing.expectError(error.UnsupportedChannelMapping, opus.inspect(a, bytes));
    @memcpy(bytes, original);
    bytes[scan.packets[0].byte_offset + 9] = 3;
    repairPage(bytes, scan.pages[0]);
    try std.testing.expectError(error.UnsupportedChannels, opus.inspect(a, bytes));
    @memcpy(bytes, original);
    bytes[scan.pages[2].byte_offset + 18] ^= 1;
    repairPage(bytes, scan.pages[2]);
    try std.testing.expectError(error.ContainerSequenceGap, opus.inspect(a, bytes));
    @memcpy(bytes, original);
    bytes[scan.pages[2].byte_offset + 5] |= 1;
    repairPage(bytes, scan.pages[2]);
    try std.testing.expectError(error.PartialPacket, opus.inspect(a, bytes));
    @memcpy(bytes, original);
    std.mem.writeInt(u64, bytes[@as(usize, @intCast(scan.pages[scan.pages.len - 1].byte_offset)) + 6 ..][0..8], 1, .little);
    repairPage(bytes, scan.pages[scan.pages.len - 1]);
    try std.testing.expectError(error.InvalidGranule, opus.inspect(a, bytes));
    const chain = try std.mem.concat(a, u8, &.{ original, original });
    defer a.free(chain);
    try std.testing.expectError(error.ChainedStreamUnsupported, opus.inspect(a, chain));
    for (scan.pages) |page| {
        const start: usize = @intCast(page.byte_offset);
        for ([_]usize{ start, start + 1, start + 26, start + @as(usize, page.byte_length) - 1 }) |end| {
            if (opus.inspect(a, original[0..end])) |valid| {
                var s = valid;
                s.deinit();
                return error.TestUnexpectedResult;
            } else |_| {}
        }
    }
}
test "normalized PCM endpoint rounding and encoder invalid input cannot silently clip" {
    try std.testing.expectEqual(@as(i32, 8388607), try opus.profile.toInt24(1));
    try std.testing.expectEqual(@as(i32, -8388608), try opus.profile.toInt24(-1));
    try std.testing.expectEqual(@as(i32, 0), try opus.profile.toInt24(0.5 / 8388608.0));
    try std.testing.expectEqual(@as(i32, 2), try opus.profile.toInt24(1.5 / 8388608.0));
    try std.testing.expectEqual(@as(i32, 0), try opus.profile.toInt24(-0.5 / 8388608.0));
    try std.testing.expectError(error.InvalidPcm, opus.profile.toInt24(std.math.nan(f32)));
    try std.testing.expectError(error.InvalidPcm, opus.profile.toInt24(std.math.inf(f32)));
    try std.testing.expectError(error.InvalidPcm, opus.profile.toInt24(1.001));
    var encoder = try opus.Encoder.prepare(a, .stereo);
    defer encoder.deinit();
    try std.testing.expectError(error.InvalidPcm, encoder.finalize());
    try std.testing.expectError(error.InvalidPcm, encoder.encode(&.{0}));
    try std.testing.expectError(error.InvalidPcm, encoder.encode(&.{ 0, std.math.nan(f32) }));
    try std.testing.expectError(error.UnsupportedChannels, opus.Encoder.prepare(a, .explicit_mask));
}

const MemoryBytes = struct {
    bytes: []const u8,
    maximum_read: usize = 0,
    reads: usize = 0,
    fn readAt(ctx: *anyopaque, offset: u64, destination: []u8) opus.Error!void {
        const self: *MemoryBytes = @ptrCast(@alignCast(ctx));
        if (offset > self.bytes.len or destination.len > self.bytes.len - offset) return error.TruncatedContainer;
        self.maximum_read = @max(self.maximum_read, destination.len);
        self.reads += 1;
        @memcpy(destination, self.bytes[@intCast(offset)..][0..destination.len]);
    }
    fn source(self: *MemoryBytes) opus.ByteSource {
        return .{ .context = self, .length = self.bytes.len, .read_at = readAt };
    }
};
fn appendPage(output: *std.ArrayList(u8), serial: u32, sequence: u32, flags: u8, granule: u64, laces: []const u8, body: []const u8) !void {
    const offset = output.items.len;
    try output.appendNTimes(a, 0, 27 + laces.len);
    @memcpy(output.items[offset..][0..4], "OggS");
    output.items[offset + 5] = flags;
    std.mem.writeInt(u64, output.items[offset + 6 ..][0..8], granule, .little);
    std.mem.writeInt(u32, output.items[offset + 14 ..][0..4], serial, .little);
    std.mem.writeInt(u32, output.items[offset + 18 ..][0..4], sequence, .little);
    output.items[offset + 26] = @intCast(laces.len);
    @memcpy(output.items[offset + 27 ..][0..laces.len], laces);
    try output.appendSlice(a, body);
    const crc = opus.container.pageCrc(output.items[offset..]);
    std.mem.writeInt(u32, output.items[offset + 22 ..][0..4], crc, .little);
}
fn repageWithContinuation(scan: opus.Scan) ![]u8 {
    var output: std.ArrayList(u8) = .empty;
    errdefer output.deinit(a);
    var sequence: u32 = 0;
    for (scan.packets, 0..) |packet, i| {
        const payload = scan.payload(packet);
        var pos: usize = 0;
        while (payload.len - pos >= 255) {
            try appendPage(&output, scan.info.stream_serial, sequence, if (pos == 0) 0 else 1, std.math.maxInt(u64), &.{255}, payload[pos..][0..255]);
            sequence += 1;
            pos += 255;
        }
        const final = i == scan.packets.len - 1;
        const flags: u8 = (if (i == 0) @as(u8, 2) else 0) | (if (pos > 0) @as(u8, 1) else 0) | (if (final) @as(u8, 4) else 0);
        const gp: u64 = if (i < 2) 0 else if (final) scan.info.final_granule else packet.raw_frame + packet.frames;
        const lace: u8 = @intCast(payload.len - pos);
        try appendPage(&output, scan.info.stream_serial, sequence, flags, gp, &.{lace}, payload[pos..]);
        sequence += 1;
    }
    return output.toOwnedSlice(a);
}
test "bounded actual Ogg page fetch reassembles continued packets and seeks without whole-file retention" {
    var source_scan = try opus.inspect(a, fixtures.cases[1].encoded);
    defer source_scan.deinit();
    const bytes = try repageWithContinuation(source_scan);
    defer a.free(bytes);
    var scan = try opus.inspect(a, bytes);
    defer scan.deinit();
    try std.testing.expect(scan.packets[2].start_page != scan.packets[2].end_page);
    const continuous = try decodeAll(&scan);
    defer a.free(continuous);
    var memory: MemoryBytes = .{ .bytes = bytes };
    var source = try opus.BoundedPacketSource.prepare(a, memory.source(), scan.info);
    defer source.deinit();
    try source.positionAt(scan.pages[scan.packets[2].start_page].byte_offset, scan.packets[2].byte_offset);
    var decoder = try opus.Decoder.prepare(a, scan.info, source.reader(), scan.packets[2].byte_offset);
    defer decoder.deinit();
    var output: [257 * 2]f32 = undefined;
    var frame: usize = 0;
    while (frame < scan.info.audible_frames) {
        const result = try decoder.decode(&output);
        try std.testing.expectEqualSlices(f32, continuous[frame * 2 ..][0 .. result.frames * 2], output[0 .. result.frames * 2]);
        frame += result.frames;
    }
    for ([_]u64{ 0, 648, 1000, 14000, scan.info.audible_frames }) |target| {
        const recovery = try opus.recoveryFor(scan, target);
        try source.positionAt(recovery.page_byte_offset, recovery.packet_byte_offset);
        try decoder.seek(recovery, target);
        const result = try decoder.decode(&output);
        for (output[0 .. result.frames * 2], 0..) |v, i| try std.testing.expectApproxEqAbs(continuous[@as(usize, @intCast(target)) * 2 + i], v, 0.0002);
    }
    try std.testing.expect(memory.reads > scan.pages.len);
    try std.testing.expect(memory.maximum_read <= opus.max_page_bytes);
    const broken = try a.dupe(u8, bytes);
    defer a.free(broken);
    broken[scan.pages[scan.packets[2].start_page].byte_offset + 22] ^= 1;
    memory.bytes = broken;
    try std.testing.expectError(error.ContainerCrcMismatch, source.positionAt(scan.pages[scan.packets[2].start_page].byte_offset, scan.packets[2].byte_offset));
}
test "long per-channel tone noise impulse seek convergence and exact frame positioning" {
    for ([_]u8{ 1, 2, 6, 8 }) |channels| {
        const frames: usize = 3 * 48000 + 17;
        const pcm = try a.alloc(f32, frames * channels);
        defer a.free(pcm);
        var rng = std.Random.DefaultPrng.init(0x1a4b);
        for (0..frames) |frame| for (0..channels) |channel| {
            const phase = @as(f64, @floatFromInt(frame)) * 2 * std.math.pi * (if (channel == 3) @as(f64, 61) else 177 + @as(f64, @floatFromInt(channel)) * 139) / 48000;
            const noise = (@as(f32, @floatFromInt(rng.random().int(i16))) / 32768) * 0.03;
            pcm[frame * channels + channel] = @as(f32, @floatCast(0.1 * @sin(phase))) + noise + (if (frame % 7907 == channel * 173) @as(f32, 0.3) else 0);
        };
        var encoder = try opus.Encoder.prepare(a, try opus.types.layoutFor(channels));
        defer encoder.deinit();
        try encoder.encode(pcm);
        var encoded = try encoder.finalize();
        defer encoded.deinit();
        var scan = try opus.inspect(a, encoded.bytes);
        defer scan.deinit();
        const continuous = try decodeAll(&scan);
        defer a.free(continuous);
        var memory: MemoryBytes = .{ .bytes = encoded.bytes };
        var source = try opus.BoundedPacketSource.prepare(a, memory.source(), scan.info);
        defer source.deinit();
        try source.positionAt(scan.pages[scan.packets[2].start_page].byte_offset, scan.packets[2].byte_offset);
        var decoder = try opus.Decoder.prepare(a, scan.info, source.reader(), scan.packets[2].byte_offset);
        defer decoder.deinit();
        var output: [513 * 8]f32 = undefined;
        for (0..25) |i| {
            const target: u64 = if (i == 0) frames - 1 else if (i == 1) 960 * 51 - 312 else rng.random().uintLessThan(u64, frames);
            const recovery = try opus.recoveryFor(scan, target);
            try source.positionAt(recovery.page_byte_offset, recovery.packet_byte_offset);
            try decoder.seek(recovery, target);
            const result = try decoder.decode(output[0 .. 513 * @as(usize, channels)]);
            try std.testing.expectEqual(@min(513, frames - target), result.frames);
            var max_error: f32 = 0;
            for (output[0 .. result.frames * channels], 0..) |v, j| max_error = @max(max_error, @abs(v - continuous[@as(usize, @intCast(target)) * channels + j]));
            if (max_error > 0.0002) std.debug.print("mixed channels {d} target {d} maxerror {d}\n", .{ channels, target, max_error });
            try std.testing.expect(max_error <= 0.0002);
        }
    }
}

fn allocationScan(allocator: std.mem.Allocator) !void {
    var scan = try opus.inspect(allocator, fixtures.cases[1].encoded);
    defer scan.deinit();
}
fn allocationEncoder(allocator: std.mem.Allocator) !void {
    var encoder = try opus.Encoder.prepare(allocator, .mono);
    defer encoder.deinit();
    try encoder.encode(&.{ 0, 0.1, 0.05, 0, -0.1 });
    var encoded = try encoder.finalize();
    defer encoded.deinit();
}
fn allocationDecoder(allocator: std.mem.Allocator, scan: *const opus.Scan) !void {
    var decoder = try opus.Decoder.prepare(allocator, scan.info, opus.scanReader(scan), scan.packets[2].byte_offset);
    defer decoder.deinit();
    var pcm: [256 * 2]f32 = undefined;
    _ = try decoder.decode(&pcm);
}
test "all Zig allocation failures clean ownership and seeded malformed streams never panic" {
    try std.testing.checkAllAllocationFailures(a, allocationScan, .{});
    try std.testing.checkAllAllocationFailures(a, allocationEncoder, .{});
    var scan = try opus.inspect(a, fixtures.cases[1].encoded);
    defer scan.deinit();
    try std.testing.checkAllAllocationFailures(a, allocationDecoder, .{&scan});
    const original = fixtures.cases[1].encoded;
    const mutated = try a.dupe(u8, original);
    defer a.free(mutated);
    var rng = std.Random.DefaultPrng.init(431103);
    for (0..150) |_| {
        @memcpy(mutated, original);
        mutated[rng.random().uintLessThan(usize, mutated.len)] ^= 1;
        if (opus.inspect(a, mutated)) |valid| {
            var result = valid;
            result.deinit();
        } else |_| {}
    }
    var invalid = scan.info;
    invalid.audible_frames = std.math.maxInt(u64);
    try std.testing.expectError(error.InvalidHeader, opus.Decoder.prepare(a, invalid, opus.scanReader(&scan), scan.packets[2].byte_offset));
}

test "TASK003 independently verified media fixture decodes with its exact typed metadata" {
    var scan = try opus.inspect(a, fixtures.bank_silence);
    defer scan.deinit();
    try std.testing.expectEqual(@as(usize, 476), fixtures.bank_silence.len);
    try std.testing.expectEqual(@as(u32, 0x534d4501), scan.info.stream_serial);
    try std.testing.expectEqual(@as(u64, 960), scan.info.audible_frames);
    try std.testing.expectEqual(@as(u64, 1920), scan.info.raw_frames);
    try std.testing.expectEqual(@as(u64, 1272), scan.info.final_granule);
    try std.testing.expectEqual(@as(u32, 648), scan.info.end_trim);
    try std.testing.expectEqual(@as(u64, 156), scan.packets[2].byte_offset);
    try std.testing.expectEqual(@as(u64, 316), scan.packets[3].byte_offset);
    const pcm = try decodeAll(&scan);
    defer a.free(pcm);
    for (pcm) |v| try std.testing.expectApproxEqAbs(@as(f32, 0), v, 0.000001);
    const codec = scan.info.codec(opus.profile.hash);
    try std.testing.expectEqual(@as(u32, 312), codec.pre_skip);
    try std.testing.expectEqual(@as(u32, 648), codec.end_trim);
    try std.testing.expectEqual(.ogg_opus, codec.kind);
}
test "input sample-rate hint is metadata only and mandatory output gain is applied" {
    const f = fixtures.cases[0];
    var scan = try opus.inspect(a, f.encoded);
    defer scan.deinit();
    const base = try decodeAll(&scan);
    defer a.free(base);
    const bytes = try a.dupe(u8, f.encoded);
    defer a.free(bytes);
    const head: usize = @intCast(scan.packets[0].byte_offset);
    std.mem.writeInt(u32, bytes[head + 12 ..][0..4], 44100, .little);
    std.mem.writeInt(i16, bytes[head + 16 ..][0..2], 6 * 256, .little);
    repairPage(bytes, scan.pages[0]);
    var modified = try opus.inspect(a, bytes);
    defer modified.deinit();
    try std.testing.expectEqual(@as(u32, 44100), modified.info.input_rate_hint);
    try std.testing.expectEqual(@as(u32, 48000), modified.info.sample_rate_hz);
    try std.testing.expectEqual(scan.info.audible_frames, modified.info.audible_frames);
    const gained = try decodeAll(&modified);
    defer a.free(gained);
    for (base, gained) |b, g| try std.testing.expectApproxEqAbs(b * 1.9952623, g, 0.00002);
}

test "gain workaround handles signed extreme Q8 multichannel unclipped reset and seek" {
    for (fixtures.cases) |f| {
        var scan = try opus.inspect(a, f.encoded);
        defer scan.deinit();
        const baseline = try decodeAll(&scan);
        defer a.free(baseline);
        const bytes = try a.dupe(u8, f.encoded);
        defer a.free(bytes);
        for ([_]i16{ -32768, -1536, 1536, 32767 }) |gain| {
            const head: usize = @intCast(scan.packets[0].byte_offset);
            std.mem.writeInt(i16, bytes[head + 16 ..][0..2], gain, .little);
            repairPage(bytes, scan.pages[0]);
            var gained = try opus.inspect(a, bytes);
            defer gained.deinit();
            var decoder = try opus.Decoder.prepare(a, gained.info, opus.scanReader(&gained), gained.packets[2].byte_offset);
            defer decoder.deinit();
            const factor = std.math.pow(f64, 10, @as(f64, @floatFromInt(gain)) / 5120);
            var out: [257 * 8]f32 = undefined;
            const result = try decoder.decode(out[0 .. 257 * @as(usize, f.channels)]);
            var peak: f32 = 0;
            for (out[0 .. result.frames * f.channels], 0..) |v, i| {
                const expected: f32 = @floatCast(@as(f64, baseline[i]) * factor);
                try std.testing.expectEqual(expected, v);
                peak = @max(peak, @abs(v));
            }
            if (gain == 32767) try std.testing.expect(peak > 1);
            try decoder.reset();
            _ = try decoder.decode(out[0 .. 257 * @as(usize, f.channels)]);
            for (out[0 .. 257 * @as(usize, f.channels)], 0..) |v, i| try std.testing.expectEqual(@as(f32, @floatCast(@as(f64, baseline[i]) * factor)), v);
            const target = f.frames - 300;
            try decoder.seek(try opus.recoveryFor(gained, target), target);
            _ = try decoder.decode(out[0 .. 257 * @as(usize, f.channels)]);
            for (out[0 .. 257 * @as(usize, f.channels)], 0..) |v, i| {
                const expected: f32 = @floatCast(@as(f64, baseline[@as(usize, @intCast(target)) * f.channels + i]) * factor);
                try std.testing.expectApproxEqAbs(expected, v, @as(f32, @floatCast(0.0002 * factor)));
            }
        }
    }
}

test "malformed tags mapping entries and invalid codec payload fail before PCM is accepted" {
    const fixture = fixtures.cases[2];
    var scan = try opus.inspect(a, fixture.encoded);
    defer scan.deinit();
    const bytes = try a.dupe(u8, fixture.encoded);
    defer a.free(bytes);
    bytes[scan.packets[0].byte_offset + 21] = 254;
    repairPage(bytes, scan.pages[0]);
    try std.testing.expectError(error.UnsupportedChannelMapping, opus.inspect(a, bytes));
    @memcpy(bytes, fixture.encoded);
    std.mem.writeInt(u32, bytes[@as(usize, @intCast(scan.packets[1].byte_offset)) + 8 ..][0..4], std.math.maxInt(u32), .little);
    repairPage(bytes, scan.pages[scan.packets[1].end_page]);
    try std.testing.expectError(error.InvalidHeader, opus.inspect(a, bytes));
    const BadReader = struct {
        fn read(_: *anyopaque, _: u64, destination: []u8) opus.Error!opus.ReadResult {
            destination[0] = 3;
            destination[1] = 0; // Code3 packet with zero frames.
            return .{ .bytes = 2, .next_byte_offset = 0 };
        }
    };
    var context: u8 = 0;
    var decoder = try opus.Decoder.prepare(a, scan.info, .{ .context = &context, .read = BadReader.read }, scan.packets[2].byte_offset);
    defer decoder.deinit();
    var pcm: [8 * 100]f32 = undefined;
    try std.testing.expectError(error.DecodeFailure, decoder.decode(pcm[0 .. 100 * 6]));
    try std.testing.expectError(error.BufferTooSmall, decoder.decode(pcm[0..7]));
    var invalid = scan.info;
    invalid.stream_count = 255;
    invalid.coupled_count = 0;
    try std.testing.expectError(error.ResourceLimitExceeded, opus.Decoder.prepare(a, invalid, opus.scanReader(&scan), scan.packets[2].byte_offset));
}

test "committed codec fixture hashes bind provenance manifests and native encoder goldens" {
    const Manifest = struct { files: []const struct { file: []const u8, sha256: []const u8, bytes: usize } };
    const manifest = try std.json.parseFromSlice(Manifest, a, fixtures.manifest_json, .{ .ignore_unknown_fields = true });
    defer manifest.deinit();
    try std.testing.expectEqual(@as(usize, 12), manifest.value.files.len);
    for (fixtures.cases) |fixture| {
        const names = [_][]const u8{ ".opus", ".source.f32le", ".decoded.f32le" };
        const values = [_][]const u8{ fixture.encoded, fixture.source, fixture.oracle };
        for (names, values) |suffix, bytes| {
            const filename = try std.fmt.allocPrint(a, "{s}{s}", .{ fixture.name, suffix });
            defer a.free(filename);
            var found = false;
            for (manifest.value.files) |record| {
                if (!std.mem.eql(u8, filename, record.file)) continue;
                try std.testing.expect(!found);
                found = true;
                try std.testing.expectEqual(bytes.len, record.bytes);
                var actual: [32]u8 = undefined;
                var expected: [32]u8 = undefined;
                std.crypto.hash.sha2.Sha256.hash(bytes, &actual, .{});
                _ = try std.fmt.hexToBytes(&expected, record.sha256);
                try std.testing.expectEqualSlices(u8, &expected, &actual);
            }
            try std.testing.expect(found);
        }
    }
    const Goldens = struct { profile: []const u8, indexed_seek_preroll_frames: u32, indexed_seek_max_abs_fs: f32 };
    const goldens = try std.json.parseFromSlice(Goldens, a, fixtures.profile_goldens_json, .{ .ignore_unknown_fields = true });
    defer goldens.deinit();
    try std.testing.expectEqualStrings(opus.profile.id, goldens.value.profile);
    try std.testing.expectEqual(opus.preroll_frames, goldens.value.indexed_seek_preroll_frames);
    try std.testing.expectEqual(@as(f32, 0.0002), goldens.value.indexed_seek_max_abs_fs);
}

test "RFC7845 first EOS audio page infers positive origin before pre-skip and trim" {
    var original = try opus.inspect(a, fixtures.cases[1].encoded);
    defer original.deinit();
    try std.testing.expectEqual(@as(usize, 3), original.pages.len);
    const bytes = try a.dupe(u8, fixtures.cases[1].encoded);
    defer a.free(bytes);
    const last = original.pages[2];
    const granule_bytes = bytes[@as(usize, @intCast(last.byte_offset)) + 6 ..][0..8];
    // Decode all original packets with no end trim to obtain a PCM reference
    // independent of the newly inferred absolute granule origin.
    std.mem.writeInt(u64, granule_bytes, original.info.raw_frames, .little);
    repairPage(bytes, last);
    var untrimmed = try opus.inspect(a, bytes);
    defer untrimmed.deinit();
    const expected = try decodeAll(&untrimmed);
    defer a.free(expected);
    for ([_]u64{ 1, 96000, @as(u64, std.math.maxInt(i64)) - original.info.raw_frames }) |origin| {
        std.mem.writeInt(u64, granule_bytes, original.info.raw_frames + origin, .little);
        repairPage(bytes, last);
        var shifted = try opus.inspect(a, bytes);
        defer shifted.deinit();
        try std.testing.expectEqual(origin, shifted.info.granule_origin);
        try std.testing.expectEqual(@as(u32, 0), shifted.info.end_trim);
        try std.testing.expectEqual(@as(u64, 15048), shifted.info.audible_frames);
        const actual = try decodeAll(&shifted);
        defer a.free(actual);
        try std.testing.expectEqualSlices(f32, expected, actual);
        var memory: MemoryBytes = .{ .bytes = bytes };
        var source = try opus.BoundedPacketSource.prepare(a, memory.source(), shifted.info);
        defer source.deinit();
        const first = try opus.recoveryFor(shifted, 0);
        try source.positionAt(first.page_byte_offset, first.packet_byte_offset);
        var decoder = try opus.Decoder.prepare(a, shifted.info, source.reader(), first.packet_byte_offset);
        defer decoder.deinit();
        var output: [137 * 2]f32 = undefined;
        const result = try decoder.decode(&output);
        try std.testing.expectEqual(@as(usize, 137), result.frames);
        try std.testing.expectEqualSlices(f32, expected[0..output.len], &output);
    }
    // Smaller EOS GP still means zero origin plus trim; pre-skip validity stays
    // strict, including near the unsigned/signed granule boundary.
    std.mem.writeInt(u64, granule_bytes, original.info.pre_skip - 1, .little);
    repairPage(bytes, last);
    try std.testing.expectError(error.InvalidGranule, opus.inspect(a, bytes));
    std.mem.writeInt(u64, granule_bytes, @as(u64, std.math.maxInt(i64)) + 1, .little);
    repairPage(bytes, last);
    try std.testing.expectError(error.InvalidGranule, opus.inspect(a, bytes));
}

test "large pre-skip keeps logical near-BOS prepare reset and indexed seek anchored at BOS" {
    var original = try opus.inspect(a, fixtures.cases[0].encoded);
    defer original.deinit();
    const bytes = try a.dupe(u8, fixtures.cases[0].encoded);
    defer a.free(bytes);
    const head: usize = @intCast(original.packets[0].byte_offset);
    std.mem.writeInt(u16, bytes[head + 10 ..][0..2], 65535, .little);
    repairPage(bytes, original.pages[0]);
    var scan = try opus.inspect(a, bytes);
    defer scan.deinit();
    const expected = try decodeAll(&scan);
    defer a.free(expected);
    const first = try opus.recoveryFor(scan, 0);
    try std.testing.expectEqual(@as(u64, 0), first.raw_frame);
    try std.testing.expectEqual(scan.packets[2].byte_offset, first.packet_byte_offset);
    var memory: MemoryBytes = .{ .bytes = bytes };
    var source = try opus.BoundedPacketSource.prepare(a, memory.source(), scan.info);
    defer source.deinit();
    try source.positionAt(first.page_byte_offset, first.packet_byte_offset);
    var decoder = try opus.Decoder.prepare(a, scan.info, source.reader(), first.packet_byte_offset);
    defer decoder.deinit();
    var output: [137]f32 = undefined;
    _ = try decoder.decode(&output);
    try std.testing.expectEqualSlices(f32, expected[0..output.len], &output);
    for ([_]u64{ 0, 1, 3840, opus.preroll_frames - 1, opus.preroll_frames, 48000, scan.info.audible_frames }) |target| {
        const recovery = try opus.recoveryFor(scan, target);
        if (target < opus.preroll_frames) {
            try std.testing.expectEqual(@as(u64, 0), recovery.raw_frame);
            try std.testing.expectEqual(first.packet_byte_offset, recovery.packet_byte_offset);
        } else try std.testing.expect(recovery.raw_frame > 0);
        try source.positionAt(recovery.page_byte_offset, recovery.packet_byte_offset);
        try decoder.seek(recovery, target);
        const result = try decoder.decode(&output);
        try std.testing.expectEqual(@min(137, scan.info.audible_frames - target), result.frames);
        for (output[0..result.frames], 0..) |v, i| try std.testing.expectApproxEqAbs(expected[@as(usize, @intCast(target)) + i], v, 0.0002);
    }
    try source.positionAt(first.page_byte_offset, first.packet_byte_offset);
    try decoder.reset();
    _ = try decoder.decode(&output);
    try std.testing.expectEqualSlices(f32, expected[0..output.len], &output);
    // A direct caller cannot bypass the logical near-BOS guard with a raw
    // recovery point that merely happens to be far behind a large pre-skip.
    const bad = scan.packets[58];
    try std.testing.expect(bad.raw_frame < scan.info.pre_skip - opus.preroll_frames);
    try std.testing.expectError(error.SeekOutOfRange, decoder.seek(.{ .packet_byte_offset = bad.byte_offset, .raw_frame = bad.raw_frame }, 0));
}

test "native allocation failure classification preserves allocator and music budget errors" {
    // OPUS_ALLOC_FAIL is -7 in the pinned public header. This executes the
    // shared mapper used by both native create paths, not libc fault injection.
    try std.testing.expectEqual(error.OutOfMemory, opus.nativeFailure(.decoder, -7));
    try std.testing.expectEqual(error.OutOfMemory, opus.nativeFailure(.encoder, -7));
    try std.testing.expectEqual(error.DecodeFailure, opus.nativeFailure(.decoder, -1));
    try std.testing.expectEqual(error.EncodeFailure, opus.nativeFailure(.encoder, -3));
    try std.testing.expectEqual(error.VoiceBudgetExceeded, opus.musicError(opus.nativeFailure(.decoder, -7)));
}

test "compiler payload acceptance validates fully trimmed tail through bounded decoder" {
    var original = try opus.inspect(a, fixtures.cases[1].encoded);
    defer original.deinit();
    const bytes = try a.dupe(u8, fixtures.cases[1].encoded);
    defer a.free(bytes);
    const last = original.pages[original.pages.len - 1];
    const tail = original.packets[original.packets.len - 1];
    // Trim two entire packets. Audible EOS is intentionally reached before
    // these packets, but valid compiler acceptance must still consume both.
    std.mem.writeInt(u64, bytes[@as(usize, @intCast(last.byte_offset)) + 6 ..][0..8], original.info.raw_frames - 2 * tail.frames, .little);
    repairPage(bytes, last);
    for ([_]bool{ false, true }) |malformed| {
        if (malformed) {
            const fixture = try fixtures.malformedFullyTrimmedTail(a);
            defer a.free(fixture);
            try std.testing.expectEqual(bytes.len, fixture.len);
            @memcpy(bytes, fixture);
        }
        var scan = try opus.inspect(a, bytes);
        defer scan.deinit();
        try std.testing.expectEqual(@as(u32, 1920), scan.info.end_trim);
        var memory: MemoryBytes = .{ .bytes = bytes };
        var source = try opus.BoundedPacketSource.prepare(a, memory.source(), scan.info);
        defer source.deinit();
        const first = try opus.recoveryFor(scan, 0);
        try source.positionAt(first.page_byte_offset, first.packet_byte_offset);
        var decoder = try opus.Decoder.prepare(a, scan.info, source.reader(), first.packet_byte_offset);
        defer decoder.deinit();
        try std.testing.expectError(error.InvalidState, decoder.validatePayloadToEnd());
        var output: [137 * 2]f32 = undefined;
        while (!(try decoder.decode(&output)).eos) {}
        const audible_position = decoder.position();
        if (malformed) {
            try std.testing.expectError(error.DecodeFailure, decoder.validatePayloadToEnd());
            try std.testing.expectError(error.InvalidState, decoder.validatePayloadToEnd());
        } else {
            try decoder.validatePayloadToEnd();
            try decoder.validatePayloadToEnd();
        }
        try std.testing.expectEqual(audible_position, decoder.position());
        try std.testing.expectEqualDeep(opus.DecodeResult{ .frames = 0, .eos = true }, try decoder.decode(&output));
    }
}

test "payload acceptance rejects skipped recovery history and reset restores eligibility" {
    var scan = try opus.inspect(a, fixtures.cases[0].encoded);
    defer scan.deinit();
    var decoder = try opus.Decoder.prepare(a, scan.info, opus.scanReader(&scan), scan.packets[2].byte_offset);
    defer decoder.deinit();
    const recovery = try opus.recoveryFor(scan, scan.info.audible_frames);
    try std.testing.expect(recovery.raw_frame > 0);
    try decoder.seek(recovery, scan.info.audible_frames);
    try std.testing.expectError(error.InvalidState, decoder.validatePayloadToEnd());
    try decoder.reset();
    var output: [1024]f32 = undefined;
    while (!(try decoder.decode(&output)).eos) {}
    try decoder.validatePayloadToEnd();
    try std.testing.expectEqual(scan.info.audible_frames, decoder.position());
}

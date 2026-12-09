const std = @import("std");
const imp = @import("sme-import");
const fixtures = @import("sme-import-fixtures");
const opus = @import("sme-opus");
const opus_fixtures = @import("sme-opus-fixtures");
const a = std.testing.allocator;

const waveform_rates = [_]u32{ 8000, 8001, 11025, 16000, 16001, 22050, 32000, 44100, 44101, 47999, 48001, 48007, 65521, 88200, 95999, 96000, 96001, 191999, 192000 };
const Interior = struct { first: usize, end: usize };
fn supportMargin(rate: u32) usize {
    if (rate == 48000) return 0; // No filter exists on the bit-preserving bypass.
    const lower = @min(rate, 48000);
    return @intCast((@as(u64, 128) * 48000 + lower - 1) / lower);
}
fn analyticInterior(rate: u32, frames: usize) ?Interior {
    const margin = supportMargin(rate);
    if (frames <= 2 * margin) return null;
    return .{ .first = margin, .end = frames - margin };
}

fn layout(channels: u8) imp.Layout {
    return opus.types.layoutFor(channels) catch unreachable;
}
fn f32At(bytes: []const u8, pos: usize) f32 {
    return @bitCast(std.mem.readInt(u32, bytes[pos..][0..4], .little));
}
fn hash(bytes: []const u8) [32]u8 {
    var h: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &h, .{});
    return h;
}
fn expectHexHash(bytes: []const u8, expected: []const u8) !void {
    var parsed: [32]u8 = undefined;
    _ = try std.fmt.hexToBytes(&parsed, expected);
    try std.testing.expectEqual(parsed, hash(bytes));
}
fn constant(frames: usize, channels: usize, value: f32) ![]f32 {
    const s = try a.alloc(f32, frames * channels);
    @memset(s, value);
    return s;
}
fn makeWav(rate: u32, channels: u16, bits: u16, tag: u16, mask: ?u32, payload: []const u8) ![]u8 {
    const fmt_len: usize = if (mask != null) 40 else 16;
    const result = try a.alloc(u8, 28 + fmt_len + payload.len + (payload.len & 1));
    @memset(result, 0);
    @memcpy(result[0..4], "RIFF");
    std.mem.writeInt(u32, result[4..8], @intCast(result.len - 8), .little);
    @memcpy(result[8..16], "WAVEfmt ");
    std.mem.writeInt(u32, result[16..20], @intCast(fmt_len), .little);
    std.mem.writeInt(u16, result[20..22], if (mask != null) 0xfffe else tag, .little);
    std.mem.writeInt(u16, result[22..24], channels, .little);
    std.mem.writeInt(u32, result[24..28], rate, .little);
    std.mem.writeInt(u32, result[28..32], rate * channels * (bits / 8), .little);
    std.mem.writeInt(u16, result[32..34], channels * (bits / 8), .little);
    std.mem.writeInt(u16, result[34..36], bits, .little);
    if (mask) |m| {
        std.mem.writeInt(u16, result[36..38], 22, .little);
        std.mem.writeInt(u16, result[38..40], bits, .little);
        std.mem.writeInt(u32, result[40..44], m, .little);
        std.mem.writeInt(u16, result[44..46], tag, .little);
        @memcpy(result[46..60], &[_]u8{ 0, 0, 0, 0, 0x10, 0, 0x80, 0, 0, 0xaa, 0, 0x38, 0x9b, 0x71 });
    }
    const p = 20 + fmt_len;
    @memcpy(result[p..][0..4], "data");
    std.mem.writeInt(u32, result[p + 4 ..][0..4], @intCast(payload.len), .little);
    @memcpy(result[p + 8 ..][0..payload.len], payload);
    return result;
}
fn appendChunk(bytes: []const u8, tag: *const [4]u8, payload: []const u8) ![]u8 {
    const out = try a.alloc(u8, bytes.len + 8 + payload.len + (payload.len & 1));
    @memset(out, 0);
    @memcpy(out[0..bytes.len], bytes);
    @memcpy(out[bytes.len..][0..4], tag);
    std.mem.writeInt(u32, out[bytes.len + 4 ..][0..4], @intCast(payload.len), .little);
    @memcpy(out[bytes.len + 8 ..][0..payload.len], payload);
    std.mem.writeInt(u32, out[4..8], @intCast(out.len - 8), .little);
    return out;
}

test "WAV 44.1 48 96 kHz all layouts preserve source order length hashes repeated bytes" {
    for (fixtures.cases) |f| {
        try expectHexHash(f.bytes, f.sha256);
        var got = try imp.importWav(a, f.bytes, .{});
        defer got.deinit();
        var again = try imp.importWav(a, f.bytes, .{});
        defer again.deinit();
        try std.testing.expectEqual(f.target_frames, got.frames);
        try std.testing.expectEqual(f.source_frames, got.report.source_frames);
        try std.testing.expectEqual(f.channels, got.channels);
        try std.testing.expectEqual(layout(f.channels), got.layout);
        try std.testing.expectEqual(try imp.channelMask(got.layout), got.report.channel_mask);
        try std.testing.expectEqualDeep(got.report, again.report);
        try std.testing.expectEqualSlices(u8, std.mem.sliceAsBytes(got.samples), std.mem.sliceAsBytes(again.samples));
        try std.testing.expectEqual(hash(f.bytes), got.report.source_hash);
        try std.testing.expectEqual(imp.pcmHash(got.samples), got.report.normalized_hash);
        var golden: [32]u8 = undefined;
        _ = try std.fmt.hexToBytes(&golden, f.normalized_sha256);
        try std.testing.expectEqual(golden, got.report.normalized_hash);
        if (f.rate == 48000) {
            try std.testing.expect(got.report.bypass);
            for (got.samples, 0..) |v, i| try std.testing.expectEqual(@as(u32, @bitCast(f32At(f.bytes, 68 + 4 * i))), @as(u32, @bitCast(v)));
        }
        // Analytic tone per WAVE speaker independently catches channel collapse/permutation.
        const interior = analyticInterior(f.rate, @intCast(got.frames)) orelse return error.NoAnalyticInterior;
        for (interior.first..interior.end) |n| for (0..f.channels) |ch| {
            const expected = 0.2 * @sin(2 * std.math.pi * @as(f64, @floatFromInt(300 + 137 * ch)) * @as(f64, @floatFromInt(n)) / 48000) + 0.002 * @as(f64, @floatFromInt(ch + 1));
            try std.testing.expectApproxEqAbs(expected, @as(f64, got.samples[n * f.channels + ch]), 2e-5);
        };
    }
}

test "48k bypass preserves signed zero subnormal and all f32 bits" {
    const source = [_]f32{ @bitCast(@as(u32, 0x80000000)), @bitCast(@as(u32, 1)), -0.25, 0.25, -1, 1 };
    var got = try imp.normalizePcm(a, .{ .samples = &source, .rate_hz = 48000, .layout = .stereo }, .{});
    defer got.deinit();
    try std.testing.expectEqualSlices(u8, std.mem.sliceAsBytes(&source), std.mem.sliceAsBytes(got.samples));
}

test "source origin ties-even exact overflow and remapped empty loops" {
    try std.testing.expectEqual(@as(u64, 0), try imp.remapFrame(1, 96000));
    try std.testing.expectEqual(@as(u64, 2), try imp.remapFrame(3, 96000));
    try std.testing.expectEqual(@as(u64, 2), try imp.remapFrame(5, 96000));
    try std.testing.expectEqual(@as(u64, 48000), try imp.remapFrame(44100, 44100));
    try std.testing.expectEqual(@as(u64, 160), try imp.remapFrame(147, 44100));
    try std.testing.expectError(error.ArithmeticOverflow, imp.remapFrame(std.math.maxInt(u64), 8000));
    const samples = [_]f32{ 0, 0, 0, 0 };
    try std.testing.expectError(error.EmptyRemappedLoop, imp.normalizePcm(a, .{ .samples = &samples, .rate_hz = 96000, .layout = .mono }, .{ .loop = .{ .start = 0, .end = 1 } }));
    try std.testing.expectError(error.InvalidLoop, imp.normalizePcm(a, .{ .samples = &samples, .rate_hz = 96000, .layout = .mono }, .{ .loop = .{ .start = 2, .end = 2 } }));
    try std.testing.expectError(error.InvalidLoop, imp.normalizePcm(a, .{ .samples = &samples, .rate_hz = 96000, .layout = .mono }, .{ .loop = .{ .start = 0, .end = 5 } }));
    const anchors = [_]imp.Marker{ .{ .id = 1, .kind = .anchor, .frame = 0 }, .{ .id = 2, .kind = .anchor, .frame = 1 } };
    try std.testing.expectError(error.InvalidMarker, imp.normalizePcm(a, .{ .samples = &samples, .rate_hz = 96000, .layout = .mono }, .{ .markers = &anchors }));
}

test "different-rate stems remap cues loop anchors from common original origin" {
    const s1 = try constant(4410, 2, 0.1);
    defer a.free(s1);
    const s2 = try constant(9600, 2, 0.2);
    defer a.free(s2);
    const m1 = [_]imp.Marker{ .{ .id = 1, .kind = .anchor, .frame = 0 }, .{ .id = 2, .kind = .cue, .frame = 441 }, .{ .id = 3, .kind = .anchor, .frame = 4410 } };
    const m2 = [_]imp.Marker{ .{ .id = 1, .kind = .anchor, .frame = 0 }, .{ .id = 2, .kind = .cue, .frame = 960 }, .{ .id = 3, .kind = .anchor, .frame = 9600 } };
    var one = try imp.normalizePcm(a, .{ .samples = s1, .rate_hz = 44100, .layout = .stereo }, .{ .markers = &m1, .loop = .{ .start = 441, .end = 4410 } });
    defer one.deinit();
    var two = try imp.normalizePcm(a, .{ .samples = s2, .rate_hz = 96000, .layout = .stereo }, .{ .markers = &m2, .loop = .{ .start = 960, .end = 9600 } });
    defer two.deinit();
    try imp.validateAlignment(&.{ &one, &two });
    try std.testing.expectEqual(@as(u64, 480), one.markers[1].target_frame);
    try std.testing.expectEqual(@as(u64, 4800), one.loop.?.end);
    two.markers[1].target_frame += 1;
    try std.testing.expectError(error.MisalignedAudio, imp.validateAlignment(&.{ &one, &two }));
    try std.testing.expectError(error.MisalignedAudio, imp.validateAlignment(&.{}));
}

fn idealKernel(x_: f64) f64 {
    const x = @abs(x_);
    if (x >= 128) return 0;
    if (x == 0) return 0.94;
    return @sin(std.math.pi * 0.94 * x) / (std.math.pi * x) * (0.42 + 0.5 * @cos(std.math.pi * x / 128) + 0.08 * @cos(2 * std.math.pi * x / 128));
}
fn idealImpulse(rate: u32, source_frame: usize, output_frame: usize) f64 {
    const t = @as(f64, @floatFromInt(output_frame)) * @as(f64, @floatFromInt(rate)) / 48000;
    const scale = @min(@as(f64, 1), 48000 / @as(f64, @floatFromInt(rate)));
    const first: i64 = @intFromFloat(@ceil(t - 128 / scale));
    const last: i64 = @intFromFloat(@floor(t + 128 / scale));
    var sum: f64 = 0;
    var n = first;
    while (n <= last) : (n += 1) sum += idealKernel((@as(f64, @floatFromInt(n)) - t) * scale);
    return 0.5 * idealKernel((@as(f64, @floatFromInt(source_frame)) - t) * scale) / sum;
}
test "centered impulse has zero delay and fractional phases match independent closed form" {
    for ([_]u32{ 44100, 48001, 96000, 192000 }) |rate| {
        const samples = try constant(3072, 1, 0);
        defer a.free(samples);
        samples[1536] = 0.5;
        var got = try imp.normalizePcm(a, .{ .samples = samples, .rate_hz = rate, .layout = .mono }, .{});
        defer got.deinit();
        const center: usize = @intCast(try imp.remapFrame(1536, rate));
        var peak: usize = 0;
        for (got.samples, 0..) |v, i| if (@abs(v) > @abs(got.samples[peak])) {
            peak = i;
        };
        try std.testing.expectEqual(center, peak);
        // Includes all160 rational phases at44.1k and near-half-table phases at48001.
        const first = center - 150;
        const last = @min(got.samples.len, center + 150);
        for (first..last) |m| try std.testing.expectApproxEqAbs(idealImpulse(rate, 1536, m), @as(f64, got.samples[m]), 2e-7);
    }
}

test "SRC passband analytic sine residual and gain meet frozen thresholds on support-derived interior" {
    for (waveform_rates) |rate| {
        const lower = @min(rate, 48000);
        for ([_]f64{ 80, 1000, 0.425 * @as(f64, @floatFromInt(lower)) }) |frequency| {
            for ([_]f64{ 0, 0.37, std.math.pi / 2.0 }) |phase| {
                const frames: usize = rate / 20;
                const source = try a.alloc(f32, frames);
                defer a.free(source);
                for (source, 0..) |*v, n| v.* = @floatCast(0.5 * @sin(2 * std.math.pi * frequency * @as(f64, @floatFromInt(n)) / @as(f64, @floatFromInt(rate)) + phase));
                var got = try imp.normalizePcm(a, .{ .samples = source, .rate_hz = rate, .layout = .mono }, .{});
                defer got.deinit();
                const interior = analyticInterior(rate, got.samples.len) orelse return error.NoAnalyticInterior;
                var dot: f64 = 0;
                var energy: f64 = 0;
                var maximum: f64 = 0;
                for (interior.first..interior.end) |m| {
                    const expected = 0.5 * @sin(2 * std.math.pi * frequency * @as(f64, @floatFromInt(m)) / 48000 + phase);
                    maximum = @max(maximum, @abs(@as(f64, got.samples[m]) - expected));
                    dot += expected * got.samples[m];
                    energy += expected * expected;
                }
                const db = @abs(20 * std.math.log10(@abs(dot / energy)));
                if (maximum > 2e-5 or db > 0.002) std.debug.print("pass rate{d} f{d} phase{d}: error{d} db{d}\n", .{ rate, frequency, phase, maximum, db });
                try std.testing.expect(maximum <= 2e-5);
                try std.testing.expect(db <= 0.002);
            }
        }
    }
}

test "SRC stopband alias rejection at onset and high input frequencies exceeds80dB" {
    for ([_]u32{ 48001, 48120, 88200, 96000, 192000 }) |rate| {
        const frequencies = [_]f64{ 24000, @min(26000, 12000 + @as(f64, @floatFromInt(rate)) * 0.25), 2400 + @as(f64, @floatFromInt(rate)) * 0.45, @as(f64, @floatFromInt(rate)) * 0.5 };
        for (frequencies) |frequency| {
            const frames: usize = rate / 10;
            const source = try a.alloc(f32, frames);
            defer a.free(source);
            for (source, 0..) |*v, n| v.* = @floatCast(0.5 * @cos(2 * std.math.pi * frequency * @as(f64, @floatFromInt(n)) / @as(f64, @floatFromInt(rate))));
            var got = try imp.normalizePcm(a, .{ .samples = source, .rate_hz = rate, .layout = .mono }, .{});
            defer got.deinit();
            var maximum: f64 = 0;
            const interior = analyticInterior(rate, got.samples.len) orelse return error.NoAnalyticInterior;
            for (got.samples[interior.first..interior.end]) |v| maximum = @max(maximum, @abs(@as(f64, v)));
            if (maximum > 5e-5) std.debug.print("stop rate{d} f{d}: max{d}\n", .{ rate, frequency, maximum });
            try std.testing.expect(maximum <= 5e-5);
        }
    }
}

test "rate bounds intermediates and endpoint extension preserve DC at every output frame" {
    const source = try constant(257, 2, 0.25);
    defer a.free(source);
    for ([_]u32{ 8000, 11025, 22050, 32000, 44100, 47999, 48000, 48001, 88200, 96000, 192000 }) |rate| {
        var got = try imp.normalizePcm(a, .{ .samples = source, .rate_hz = rate, .layout = .stereo }, .{});
        defer got.deinit();
        try std.testing.expectEqual(try imp.remapFrame(257, rate), got.frames);
        for (got.samples) |v| try std.testing.expectApproxEqAbs(@as(f32, 0.25), v, 1e-7);
    }
    for ([_]u32{ 0, 7999, 192001, std.math.maxInt(u32) }) |rate| try std.testing.expectError(error.InvalidSampleRate, imp.normalizePcm(a, .{ .samples = source, .rate_hz = rate, .layout = .stereo }, .{}));
}

test "PCM nonfinite range invalid layout and resource bounds reject before allocation" {
    for ([_]f32{ std.math.nan(f32), std.math.inf(f32), -std.math.inf(f32) }) |v| try std.testing.expectError(error.InvalidSample, imp.normalizePcm(a, .{ .samples = &.{v}, .rate_hz = 48000, .layout = .mono }, .{}));
    for ([_]f32{ 1.0001, -1.0001 }) |v| try std.testing.expectError(error.SampleOutOfRange, imp.normalizePcm(a, .{ .samples = &.{v}, .rate_hz = 48000, .layout = .mono }, .{}));
    try std.testing.expectError(error.UnsupportedLayout, imp.normalizePcm(a, .{ .samples = &.{0}, .rate_hz = 48000, .layout = .explicit_mask }, .{}));
    try std.testing.expectError(error.InvalidPcm, imp.normalizePcm(a, .{ .samples = &.{0}, .rate_hz = 48000, .layout = .stereo }, .{}));
    try std.testing.expectError(error.InvalidPcm, imp.normalizePcm(a, .{ .samples = &.{}, .rate_hz = 48000, .layout = .mono }, .{}));
    try std.testing.expectError(error.ResourceLimitExceeded, imp.normalizePcm(a, .{ .samples = &.{ 0, 0 }, .rate_hz = 48000, .layout = .mono }, .{ .limits = .{ .decoded_samples = 1 } }));
    try std.testing.expectError(error.ResourceLimitExceeded, imp.normalizePcm(a, .{ .samples = &.{ 0, 0 }, .rate_hz = 8000, .layout = .mono }, .{ .limits = .{ .normalized_samples = 1 } }));
    try std.testing.expectError(error.InvalidMarker, imp.normalizePcm(a, .{ .samples = &.{ 0, 0 }, .rate_hz = 48000, .layout = .mono }, .{ .markers = &.{.{ .id = 0, .kind = .cue, .frame = 3 }} }));
    // A full-scale discontinuity creates a legitimate sinc overshoot. Never silently clip.
    const step = try constant(2048, 1, -1);
    defer a.free(step);
    @memset(step[1024..], 1);
    try std.testing.expectError(error.SampleOutOfRange, imp.normalizePcm(a, .{ .samples = step, .rate_hz = 44100, .layout = .mono }, .{}));
}

test "integer WAV8 16 24 32 and extensible valid bits plus IEEE64 are decoded explicitly" {
    for ([_]u16{ 8, 16, 24, 32 }) |bits| {
        var raw: [20]u8 = @splat(0);
        const width = bits / 8;
        const max: u64 = (@as(u64, 1) << @as(u6, @intCast(bits))) - 1;
        const signed = if (bits == 8) [_]u64{ 0, 64, 128, 192, 255 } else [_]u64{ @as(u64, 1) << @as(u6, @intCast(bits - 1)), (max + 1) - (@as(u64, 1) << @as(u6, @intCast(bits - 2))), 0, @as(u64, 1) << @as(u6, @intCast(bits - 2)), (@as(u64, 1) << @as(u6, @intCast(bits - 1))) - 1 };
        for (signed, 0..) |v, i| for (0..width) |j| {
            raw[i * width + j] = @truncate(v >> @as(u6, @intCast(j * 8)));
        };
        const wav = try makeWav(48000, 1, bits, 1, null, raw[0 .. 5 * width]);
        defer a.free(wav);
        var got = try imp.importWav(a, wav, .{});
        defer got.deinit();
        try std.testing.expectEqualSlices(f32, &.{ -1, -0.5, 0, 0.5 }, got.samples[0..4]);
        try std.testing.expect(got.samples[4] > 0.99 and got.samples[4] <= 1);
    }
    const raw24 = [_]u8{ 0, 0, 0x40, 0, 0, 0xc0 };
    const ext = try makeWav(48000, 1, 24, 1, 4, &raw24);
    defer a.free(ext);
    std.mem.writeInt(u16, ext[38..40], 20, .little);
    var valid = try imp.importWav(a, ext, .{});
    defer valid.deinit();
    try std.testing.expectEqualSlices(f32, &.{ 0.5, -0.5 }, valid.samples);
    ext[68] = 1;
    try std.testing.expectError(error.InvalidWav, imp.importWav(a, ext, .{}));
    var raw64: [16]u8 = undefined;
    std.mem.writeInt(u64, raw64[0..8], @bitCast(@as(f64, 0.25)), .little);
    std.mem.writeInt(u64, raw64[8..16], @bitCast(@as(f64, -0.75)), .little);
    const fl = try makeWav(48000, 1, 64, 3, null, &raw64);
    defer a.free(fl);
    var f = try imp.importWav(a, fl, .{});
    defer f.deinit();
    try std.testing.expectEqualSlices(f32, &.{ 0.25, -0.75 }, f.samples);
    std.mem.writeInt(u64, fl[44..52], @bitCast(std.math.nan(f64)), .little);
    try std.testing.expectError(error.InvalidSample, imp.importWav(a, fl, .{}));
    std.mem.writeInt(u64, fl[44..52], @bitCast(@as(f64, 1.00000000001)), .little);
    try std.testing.expectError(error.SampleOutOfRange, imp.importWav(a, fl, .{}));
}

test "WAV truncated corrupt duplicate malformed unknown-layout and resource errors are bounded" {
    const original = fixtures.cases[0].bytes;
    for (0..80) |n| try std.testing.expectError(error.InvalidWav, imp.importWav(a, original[0..n], .{}));
    const bytes = try a.dupe(u8, original);
    defer a.free(bytes);
    // Bit 18 is reserved. One-channel FL (mask 1) is a legal explicit layout.
    std.mem.writeInt(u32, bytes[40..44], 0x40000, .little);
    try std.testing.expectError(error.UnsupportedLayout, imp.importWav(a, bytes, .{}));
    @memcpy(bytes, original);
    std.mem.writeInt(u32, bytes[24..28], 0, .little);
    try std.testing.expectError(error.InvalidSampleRate, imp.importWav(a, bytes, .{}));
    @memcpy(bytes, original);
    std.mem.writeInt(u32, bytes[64..68], std.math.maxInt(u32), .little);
    try std.testing.expectError(error.InvalidWav, imp.importWav(a, bytes, .{}));
    @memcpy(bytes, original);
    bytes[32] = 3;
    try std.testing.expectError(error.InvalidWav, imp.importWav(a, bytes, .{}));
    @memcpy(bytes, original);
    bytes[44] = 7;
    try std.testing.expectError(error.UnsupportedWavFormat, imp.importWav(a, bytes, .{}));
    const duplicate = try appendChunk(original, "data", &.{ 0, 0, 0, 0 });
    defer a.free(duplicate);
    try std.testing.expectError(error.InvalidWav, imp.importWav(a, duplicate, .{}));
    const junk = try appendChunk(original, "JUNK", &.{ 1, 2, 3 });
    defer a.free(junk);
    var okay = try imp.importWav(a, junk, .{});
    defer okay.deinit();
    try std.testing.expectError(error.ResourceLimitExceeded, imp.importWav(a, original, .{ .limits = .{ .encoded_bytes = 32 } }));
    try std.testing.expectError(error.ResourceLimitExceeded, imp.importWav(a, original, .{ .limits = .{ .wav_chunks = 1 } }));
    const ambiguous = try makeWav(48000, 6, 16, 1, null, &([_]u8{0} ** 12));
    defer a.free(ambiguous);
    try std.testing.expectError(error.UnsupportedLayout, imp.importWav(a, ambiguous, .{}));
}

fn withMetadata(base: []const u8) ![]u8 {
    var cue: [28]u8 = @splat(0);
    std.mem.writeInt(u32, cue[0..4], 1, .little);
    std.mem.writeInt(u32, cue[4..8], 7, .little);
    @memcpy(cue[12..16], "data");
    std.mem.writeInt(u32, cue[24..28], 441, .little);
    const c = try appendChunk(base, "cue ", &cue);
    defer a.free(c);
    var smpl: [60]u8 = @splat(0);
    std.mem.writeInt(u32, smpl[28..32], 1, .little);
    std.mem.writeInt(u32, smpl[36..40], 7, .little);
    std.mem.writeInt(u32, smpl[44..48], 441, .little);
    std.mem.writeInt(u32, smpl[48..52], 4409, .little);
    std.mem.writeInt(u32, smpl[56..60], 3, .little);
    return appendChunk(c, "smpl", &smpl);
}
test "WAV cue sample offsets and inclusive forward smpl loops preserve metadata and reject conflicts" {
    const wav = try withMetadata(fixtures.cases[0].bytes);
    defer a.free(wav);
    var got = try imp.importWav(a, wav, .{});
    defer got.deinit();
    try std.testing.expectEqual(@as(u64, 480), got.markers[0].target_frame);
    try std.testing.expectEqual(@as(u64, 4800), got.loop.?.end);
    try std.testing.expectEqual(@as(u32, 3), got.loop.?.play_count);
    var same = try imp.importWav(a, wav, .{ .markers = &.{.{ .id = 7, .kind = .cue, .frame = 441 }}, .loop = .{ .start = 441, .end = 4410, .play_count = 3 } });
    defer same.deinit();
    try std.testing.expectEqual(@as(usize, 1), same.markers.len);
    try std.testing.expectError(error.ConflictingMetadata, imp.importWav(a, wav, .{ .markers = &.{.{ .id = 7, .kind = .cue, .frame = 442 }} }));
    try std.testing.expectError(error.ConflictingMetadata, imp.importWav(a, wav, .{ .loop = .{ .start = 0, .end = 4410 } }));
    // Backward/ping-pong/fractional loops cannot be approximated by a forward loop.
    std.mem.writeInt(u32, wav[wav.len - 20 ..][0..4], 1, .little);
    try std.testing.expectError(error.UnsupportedWavMetadata, imp.importWav(a, wav, .{}));
}

test "actual pinned Opus import uses48k audible domain ignores input hint and preserves speaker order" {
    for (opus_fixtures.cases) |f| {
        const bytes = try a.dupe(u8, f.encoded);
        defer a.free(bytes);
        // First page has one OpusHead packet; update its informational hint and CRC.
        const head: usize = 27 + bytes[26];
        std.mem.writeInt(u32, bytes[head + 12 ..][0..4], 44100, .little);
        var page_end = head;
        for (bytes[27..head]) |l| page_end += l;
        std.mem.writeInt(u32, bytes[22..26], opus.container.pageCrc(bytes[0..page_end]), .little);
        var got = try imp.importOpus(a, bytes, .{ .markers = &.{.{ .id = 1, .kind = .cue, .frame = 480 }}, .loop = .{ .start = 480, .end = 4800 } });
        defer got.deinit();
        try std.testing.expectEqual(f.frames, got.frames);
        try std.testing.expectEqual(@as(u32, 48000), got.report.source_rate_hz);
        try std.testing.expectEqual(@as(?u32, 44100), got.report.opus_input_rate_hint);
        try std.testing.expect(got.report.bypass);
        try std.testing.expectEqual(@as(u64, 480), got.markers[0].target_frame);
        try std.testing.expectEqual(hash(bytes), got.report.source_hash);
        try std.testing.expectEqual(layout(f.channels), got.layout);
        // The independent decoder fixture remains the speaker/order oracle.
        for (got.samples, 0..) |sample, i| try std.testing.expectApproxEqAbs(f32At(f.oracle, i * 4), sample, 0.0002);
        var scan = try opus.inspect(a, bytes);
        defer scan.deinit();
        var decoder = try opus.Decoder.prepare(a, scan.info, opus.scanReader(&scan), scan.packets[2].byte_offset);
        defer decoder.deinit();
        const direct = try a.alloc(f32, got.samples.len);
        defer a.free(direct);
        const decoded = try decoder.decode(direct);
        try std.testing.expect(decoded.eos);
        try std.testing.expectEqualSlices(u8, std.mem.sliceAsBytes(direct), std.mem.sliceAsBytes(got.samples));
        try std.testing.expectError(error.ResourceLimitExceeded, imp.importOpus(a, bytes, .{ .limits = .{ .decoded_samples = 1 } }));
    }
}

test "frozen production coefficients retain reviewed exact f64LE SHA256" {
    try std.testing.expect(imp.verifyFrozenKernel());
}

fn importAllocationCase(allocator: std.mem.Allocator, bytes: []const u8) !void {
    var result = try imp.importWav(allocator, bytes, .{});
    defer result.deinit();
}
test "WAV import allocation failures clean up all owned PCM and metadata" {
    const bytes = try withMetadata(fixtures.cases[0].bytes);
    defer a.free(bytes);
    try std.testing.checkAllAllocationFailures(a, importAllocationCase, .{bytes});
}

test "WAV format must precede data and present fact count must agree" {
    const base = fixtures.cases[0].bytes;
    var fact: [4]u8 = undefined;
    std.mem.writeInt(u32, &fact, @intCast(fixtures.cases[0].source_frames), .little);
    const matching = try appendChunk(base, "fact", &fact);
    defer a.free(matching);
    var got = try imp.importWav(a, matching, .{});
    defer got.deinit();
    matching[matching.len - 4] ^= 1;
    try std.testing.expectError(error.InvalidWav, imp.importWav(a, matching, .{}));
    const truncated = try appendChunk(base, "fact", &.{ 1, 2, 3 });
    defer a.free(truncated);
    try std.testing.expectError(error.InvalidWav, imp.importWav(a, truncated, .{}));
    const reordered = try a.dupe(u8, base);
    defer a.free(reordered);
    @memcpy(reordered[12..][0 .. base.len - 60], base[60..]);
    @memcpy(reordered[base.len - 48 ..], base[12..60]);
    try std.testing.expectError(error.InvalidWav, imp.importWav(a, reordered, .{}));
}

fn idealFinite(source: []const f32, rate: u32, output: usize) f64 {
    if (rate == 48000) return source[output];
    const center = @as(f64, @floatFromInt(output)) * @as(f64, @floatFromInt(rate)) / 48000;
    const scale = @min(@as(f64, 1), 48000 / @as(f64, @floatFromInt(rate)));
    var n: i64 = @intFromFloat(@floor(center - 128 / scale) - 1);
    const last: i64 = @intFromFloat(@ceil(center + 128 / scale) + 1);
    var sum: f64 = 0;
    var weights: f64 = 0;
    while (n <= last) : (n += 1) {
        const h = idealKernel((@as(f64, @floatFromInt(n)) - center) * scale);
        const index: usize = @intCast(@max(0, @min(n, @as(i64, @intCast(source.len)) - 1)));
        sum += @as(f64, source[index]) * h;
        weights += h;
    }
    return sum / weights;
}

test "SRC finite endpoint replication is qualified separately including short clips and final fractional phases" {
    for ([_]u32{ 8000, 8001, 11025, 16001, 22050, 32000, 44100, 47999, 48000, 48001, 48007, 65521, 88200, 96000, 96001, 191999, 192000 }) |rate| {
        for ([_]usize{ 1, 2, 3, 7, 33, 257 }) |frames| {
            for (0..4) |pattern| {
                const source = try a.alloc(f32, frames);
                defer a.free(source);
                for (source, 0..) |*v, n| v.* = switch (pattern) {
                    0 => if (n == 0) 0.5 else 0,
                    1 => if (n == frames - 1) -0.5 else 0,
                    2 => @floatCast(0.3 * (2 * @as(f64, @floatFromInt(n)) / @as(f64, @floatFromInt(@max(1, frames - 1))) - 1)),
                    3 => @floatCast(0.13 * @cos(@as(f64, @floatFromInt(n)) * 0.37) + 0.04 * @sin(@as(f64, @floatFromInt(n)) * 1.7)),
                    else => unreachable,
                };
                const expected_frames = try imp.remapFrame(frames, rate);
                if (expected_frames == 0) {
                    try std.testing.expectError(error.SampleRateConversionFailed, imp.normalizePcm(a, .{ .samples = source, .rate_hz = rate, .layout = .mono }, .{}));
                    continue;
                }
                var got = try imp.normalizePcm(a, .{ .samples = source, .rate_hz = rate, .layout = .mono }, .{});
                defer got.deinit();
                try std.testing.expectEqual(expected_frames, got.frames);
                const interior = analyticInterior(rate, got.samples.len);
                if (got.samples.len <= 2 * supportMargin(rate)) try std.testing.expect(interior == null);
                for (got.samples, 0..) |value, m| {
                    // The no-interior case is entirely measured as finite-source boundary PCM.
                    if (interior) |inside| if (m >= inside.first and m < inside.end) continue;
                    try std.testing.expectApproxEqAbs(idealFinite(source, rate, m), @as(f64, value), 2e-7);
                }
                if (rate == 48000) try std.testing.expectEqualSlices(u8, std.mem.sliceAsBytes(source), std.mem.sliceAsBytes(got.samples));
            }
        }
    }
}

test "SRC support arithmetic covers every admitted integer rate independently of sampled waveform evidence" {
    try std.testing.expectEqual(@as(usize, 0), supportMargin(48000));
    try std.testing.expectEqual(@as(usize, 768), supportMargin(8000));
    try std.testing.expectEqual(@as(usize, 558), supportMargin(11025));
    try std.testing.expect(analyticInterior(8000, 1536) == null);
    try std.testing.expect(analyticInterior(8000, 1537) != null);
    var checked: usize = 0;
    for (8000..192001) |r| {
        const rate: u64 = r;
        const denominator = @max(rate, 48000);
        const support: u64 = if (rate == 48000) 0 else 128 * denominator;
        const margin: u64 = supportMargin(@intCast(rate));
        try std.testing.expect(margin * rate >= support);
        for ([_]u64{ 1, 2, 3, 5, 7, 128, 257, 4097, 16777216 }) |frames| {
            const total = try imp.remapFrame(frames, @intCast(rate));
            if (total > 2 * margin) {
                const last = total - margin - 1;
                try std.testing.expect(last * rate + support <= frames * 48000);
            } else try std.testing.expect(analyticInterior(@intCast(rate), @intCast(total)) == null);
        }
        if (support != 0) for ([_]u64{ 0, 1, denominator / 2, denominator - 1, support - 1 }) |distance| {
            const p = distance * 1024;
            try std.testing.expect(p / denominator < 131072);
            try std.testing.expect(p / denominator + 1 <= 131072);
            try std.testing.expect(p % denominator < denominator);
        };
        const max_center = @as(u128, 16777215) * rate;
        try std.testing.expect(max_center + support + 48000 < std.math.maxInt(i64));
        checked += 1;
    }
    try std.testing.expectEqual(@as(usize, 184001), checked);
}

test "Opus import validates malformed fully trimmed packet suffix before accepting audible PCM" {
    const bytes = try opus_fixtures.malformedFullyTrimmedTail(a);
    defer a.free(bytes);
    try expectHexHash(bytes, "aafc0d57f7bdb68b8df8e0f4e723020d9a3edd3889760bdb741d7efd3bf37199");
    var scan = try opus.inspect(a, bytes);
    defer scan.deinit();
    var decoder = try opus.Decoder.prepare(a, scan.info, opus.scanReader(&scan), scan.packets[2].byte_offset);
    defer decoder.deinit();
    const audible = try a.alloc(f32, @intCast(scan.info.audible_frames * scan.info.channels));
    defer a.free(audible);
    const decoded = try decoder.decode(audible);
    try std.testing.expect(decoded.eos);
    try std.testing.expectEqual(scan.info.audible_frames, decoded.frames);
    try std.testing.expect(scan.info.end_trim >= 2 * 960);
    try std.testing.expectError(error.DecodeFailure, decoder.validatePayloadToEnd());
    try std.testing.expectError(error.DecodeFailure, imp.importOpus(a, bytes, .{}));
}

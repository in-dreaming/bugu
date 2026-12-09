//! Original generated mathematical PCM, no recordings or external fixture assets.
//! RIFF bytes are constructed here with explicit WAVEFORMATEXTENSIBLE metadata.
const std = @import("std");
const imp = @import("sme-import");
const channels = @import("sme-channels");
const opus = @import("sme-opus");
const a = std.testing.allocator;

fn put(comptime T: type, bytes: []u8, offset: usize, value: T) void {
    std.mem.writeInt(T, bytes[offset..][0..@sizeOf(T)], value, .little);
}
fn wav(rate: u32, count: u16, bits: u16, valid: u16, tag: u16, mask: ?u32, payload: []const u8) ![]u8 {
    const fmt_len: usize = if (mask != null) 40 else 16;
    const out = try a.alloc(u8, 28 + fmt_len + payload.len + (payload.len & 1));
    @memset(out, 0);
    @memcpy(out[0..4], "RIFF");
    put(u32, out, 4, @intCast(out.len - 8));
    @memcpy(out[8..16], "WAVEfmt ");
    put(u32, out, 16, @intCast(fmt_len));
    put(u16, out, 20, if (mask != null) 0xfffe else tag);
    put(u16, out, 22, count);
    put(u32, out, 24, rate);
    put(u32, out, 28, rate * count * (bits / 8));
    put(u16, out, 32, count * (bits / 8));
    put(u16, out, 34, bits);
    if (mask) |m| {
        put(u16, out, 36, 22);
        put(u16, out, 38, valid);
        put(u32, out, 40, m);
        put(u16, out, 44, tag);
        @memcpy(out[46..60], &[_]u8{ 0, 0, 0, 0, 0x10, 0, 0x80, 0, 0, 0xaa, 0, 0x38, 0x9b, 0x71 });
    }
    const p = 20 + fmt_len;
    @memcpy(out[p..][0..4], "data");
    put(u32, out, p + 4, @intCast(payload.len));
    @memcpy(out[p + 8 ..][0..payload.len], payload);
    return out;
}
fn floatWav(rate: u32, mask: u32, bits: u16, samples: []const f32) ![]u8 {
    const width: usize = bits / 8;
    const payload = try a.alloc(u8, samples.len * width);
    defer a.free(payload);
    for (samples, 0..) |sample, i| {
        if (bits == 32) put(u32, payload, i * width, @bitCast(sample)) else put(u64, payload, i * width, @bitCast(@as(f64, sample)));
    }
    return wav(rate, @popCount(mask), bits, bits, 3, mask, payload);
}
fn chunk(base: []const u8, tag: *const [4]u8, payload: []const u8) ![]u8 {
    const out = try a.alloc(u8, base.len + 8 + payload.len + (payload.len & 1));
    @memset(out, 0);
    @memcpy(out[0..base.len], base);
    @memcpy(out[base.len..][0..4], tag);
    put(u32, out, base.len + 4, @intCast(payload.len));
    @memcpy(out[base.len + 8 ..][0..payload.len], payload);
    put(u32, out, 4, @intCast(out.len - 8));
    return out;
}
fn hash(bytes: []const u8) imp.Hash {
    var result: imp.Hash = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &result, .{});
    return result;
}
fn assertLayout(result: imp.NormalizedAudio, mask: u32, kind: imp.Layout) !void {
    try std.testing.expectEqual(@as(u8, @popCount(mask)), result.channels);
    try std.testing.expectEqual(mask, result.channel_mask);
    try std.testing.expectEqual(mask, result.report.channel_mask);
    try std.testing.expectEqual(kind, result.layout);
    try std.testing.expectEqual(kind, result.report.layout);
}

test "explicit WAV all channel counts preserve distinguishable float32 and float64 speaker slots" {
    // One FL, FLC/FRC, LCR, quad, 5.0, side-5.1, 6.1, six bed + two height.
    const masks = [_]u32{ 0x1, 0xc0, 0x7, 0x33, 0x37, 0x60f, 0x13f, 0x3003f };
    for (masks) |mask| {
        const count: usize = @popCount(mask);
        var samples: [24]f32 = undefined;
        for (samples[0 .. 3 * count], 0..) |*sample, i| sample.* = @as(f32, @floatFromInt(@as(i32, @intCast(i)) - 12)) / 32;
        for ([_]u16{ 32, 64 }) |bits| {
            const bytes = try floatWav(48000, mask, bits, samples[0 .. 3 * count]);
            defer a.free(bytes);
            var result = try imp.importWav(a, bytes, .{});
            defer result.deinit();
            try assertLayout(result, mask, .explicit_mask);
            try std.testing.expectEqual(@as(u64, 3), result.frames);
            try std.testing.expect(result.report.bypass);
            try std.testing.expectEqualSlices(f32, samples[0 .. 3 * count], result.samples);
            try std.testing.expectEqual(hash(bytes), result.report.source_hash);
            try std.testing.expectEqual(imp.pcmHash(samples[0 .. 3 * count]), result.report.normalized_hash);
            try std.testing.expectEqual(imp.SourceFormat.wav_float, result.report.source_format);
            const layout = try channels.ChannelLayout.init(result.layout, result.channels, result.channel_mask);
            var previous: u32 = 0;
            for (layout.order[0..count]) |speaker| {
                try std.testing.expect(@intFromEnum(speaker) > previous);
                previous = @intFromEnum(speaker);
            }
        }
    }
}

test "all eighteen WAVE speaker bits are accepted individually without canonical count inference" {
    for (0..18) |bit| {
        const mask = @as(u32, 1) << @as(u5, @intCast(bit));
        const bytes = try floatWav(48000, mask, 32, &.{ -0.125, 0.25 });
        defer a.free(bytes);
        var result = try imp.importWav(a, bytes, .{});
        defer result.deinit();
        try assertLayout(result, mask, if (mask == 4) .mono else .explicit_mask);
        try std.testing.expectEqualSlices(f32, &.{ -0.125, 0.25 }, result.samples);
    }
}

test "canonical explicit masks preserve named identity and default PCM callers" {
    for (channels.canonical_layouts) |layout| {
        var samples: [16]f32 = undefined;
        for (samples[0 .. 2 * layout.count], 0..) |*s, i| s.* = @as(f32, @floatFromInt(i)) / 32;
        const source = samples[0 .. 2 * layout.count];
        var original = try imp.normalizePcm(a, .{ .samples = source, .rate_hz = 48000, .layout = layout.kind }, .{});
        defer original.deinit();
        var explicit = try imp.normalizePcm(a, .{ .samples = source, .rate_hz = 48000, .layout = .explicit_mask, .channel_mask = layout.mask }, .{});
        defer explicit.deinit();
        var declared = try imp.normalizePcm(a, .{ .samples = source, .rate_hz = 48000, .layout = layout.kind, .channel_mask = layout.mask }, .{});
        defer declared.deinit();
        const bytes = try floatWav(48000, layout.mask, 32, source);
        defer a.free(bytes);
        var imported = try imp.importWav(a, bytes, .{});
        defer imported.deinit();
        for ([_]imp.NormalizedAudio{ original, explicit, declared, imported }) |result| {
            try assertLayout(result, layout.mask, layout.kind);
            try std.testing.expectEqualSlices(f32, source, result.samples);
        }
        try std.testing.expectEqualDeep(original.report, explicit.report);
        try std.testing.expectEqualDeep(original.report, declared.report);
    }
}

test "non48k explicit WAV and PCM preserve independent speaker signals through unchanged SRC" {
    for ([_]u32{ 8000, 44100, 48001, 96000 }) |rate| {
        for ([_]u32{ 0x7, 0x33, 0x37, 0x13f, 0x3003f }) |mask| {
            const count: usize = @popCount(mask);
            const frames = 257;
            const source = try a.alloc(f32, frames * count);
            defer a.free(source);
            for (0..frames) |frame| for (0..count) |c| {
                const position = @as(f64, @floatFromInt(frame));
                source[frame * count + c] = @floatCast(0.03 * @as(f64, @floatFromInt(c + 1)) + 0.04 * @sin(position * @as(f64, @floatFromInt(c + 1)) * 0.05));
            };
            const bytes = try floatWav(rate, mask, 32, source);
            defer a.free(bytes);
            var result = try imp.importWav(a, bytes, .{});
            defer result.deinit();
            var raw = try imp.normalizePcm(a, .{ .samples = source, .rate_hz = rate, .layout = .explicit_mask, .channel_mask = mask }, .{});
            defer raw.deinit();
            try assertLayout(result, mask, .explicit_mask);
            try std.testing.expectEqual(try imp.remapFrame(frames, rate), result.frames);
            try std.testing.expect(!result.report.bypass);
            try std.testing.expectEqualSlices(u8, std.mem.sliceAsBytes(result.samples), std.mem.sliceAsBytes(raw.samples));
            var mono: [frames]f32 = undefined;
            for (0..count) |c| {
                for (&mono, 0..) |*s, frame| s.* = source[frame * count + c];
                var reference = try imp.normalizePcm(a, .{ .samples = &mono, .rate_hz = rate, .layout = .mono }, .{});
                defer reference.deinit();
                for (reference.samples, 0..) |s, frame| try std.testing.expectEqual(@as(u32, @bitCast(s)), @as(u32, @bitCast(result.samples[frame * count + c])));
            }
        }
    }
}

test "explicit PCM mask validation rejects missing unknown over8 and named-option mismatches" {
    const source = [_]f32{ 0.125, -0.25, 0.5 };
    for ([_]u32{ 0, 0x40000, 0x80000000, 0x40007, 0x1ff, 0x3ffff }) |mask| {
        try std.testing.expectError(error.UnsupportedLayout, imp.normalizePcm(a, .{ .samples = &source, .rate_hz = 48000, .layout = .explicit_mask, .channel_mask = mask }, .{}));
    }
    for (channels.canonical_layouts) |layout| {
        const wrong = layout.mask ^ 0x1;
        try std.testing.expectError(error.UnsupportedLayout, imp.normalizePcm(a, .{ .samples = &source, .rate_hz = 48000, .layout = layout.kind, .channel_mask = wrong }, .{}));
    }
    try std.testing.expectError(error.InvalidPcm, imp.normalizePcm(a, .{ .samples = source[0..2], .rate_hz = 48000, .layout = .explicit_mask, .channel_mask = 7 }, .{}));
    try std.testing.expectError(error.InvalidPcm, imp.normalizePcm(a, .{ .samples = &.{}, .rate_hz = 48000, .layout = .explicit_mask, .channel_mask = 7 }, .{}));
    try std.testing.expectError(error.InvalidSample, imp.normalizePcm(a, .{ .samples = &.{ std.math.nan(f32), 0, 0 }, .rate_hz = 48000, .layout = .explicit_mask, .channel_mask = 7 }, .{}));
    try std.testing.expectError(error.UnsupportedLayout, imp.channelCount(.explicit_mask));
    try std.testing.expectError(error.UnsupportedLayout, imp.channelMask(.explicit_mask));
}

test "WAV mask population reserved bits zero over8 and unadorned multichannel fail before allocation" {
    const payload = [_]u8{0} ** 72;
    for ([_]struct { count: u16, mask: u32 }{
        .{ .count = 3, .mask = 0 },       .{ .count = 3, .mask = 3 },          .{ .count = 3, .mask = 0xf },
        .{ .count = 3, .mask = 0x40003 }, .{ .count = 3, .mask = 0x80000003 }, .{ .count = 0, .mask = 0 },
        .{ .count = 9, .mask = 0x1ff },   .{ .count = 8, .mask = 0x3ffff },
    }) |case| {
        const bytes = try wav(48000, case.count, 16, 16, 1, case.mask, &payload);
        defer a.free(bytes);
        var failing: std.testing.FailingAllocator = .init(a, .{ .fail_index = 0 });
        try std.testing.expectError(error.UnsupportedLayout, imp.importWav(failing.allocator(), bytes, .{}));
        try std.testing.expectEqual(@as(usize, 0), failing.alloc_index);
    }
    for (3..9) |count| {
        const bytes = try wav(48000, @intCast(count), 16, 16, 1, null, payload[0 .. 2 * count]);
        defer a.free(bytes);
        try std.testing.expectError(error.UnsupportedLayout, imp.importWav(a, bytes, .{}));
    }
}

test "explicit integer valid bits remain left aligned with strict zero padding" {
    for ([_]u16{ 8, 16, 24, 32 }) |bits| {
        const width: usize = bits / 8;
        var payload: [12]u8 = @splat(0);
        const raw = if (bits == 8) [_]u32{ 160, 64, 224 } else [_]u32{ @as(u32, 1) << @as(u5, @intCast(bits - 3)), @as(u32, 3) << @as(u5, @intCast(bits - 2)), @as(u32, 3) << @as(u5, @intCast(bits - 3)) };
        for (raw, 0..) |value, c| for (0..width) |b| {
            payload[c * width + b] = @truncate(value >> @as(u5, @intCast(b * 8)));
        };
        const bytes = try wav(48000, 3, bits, bits - 4, 1, 7, payload[0 .. 3 * width]);
        defer a.free(bytes);
        var result = try imp.importWav(a, bytes, .{});
        defer result.deinit();
        try assertLayout(result, 7, .explicit_mask);
        try std.testing.expectEqual(imp.SourceFormat.wav_integer, result.report.source_format);
        try std.testing.expectEqualSlices(f32, &.{ 0.25, -0.5, 0.75 }, result.samples);
        bytes[68] |= 1;
        try std.testing.expectError(error.InvalidWav, imp.importWav(a, bytes, .{}));
        bytes[68] &= 0xfe;
        put(u16, bytes, 38, 0);
        try std.testing.expectError(error.UnsupportedWavFormat, imp.importWav(a, bytes, .{}));
        put(u16, bytes, 38, bits + 1);
        try std.testing.expectError(error.UnsupportedWavFormat, imp.importWav(a, bytes, .{}));
    }
}

test "explicit WAV validates extensible GUID validbits alignment fact and odd chunk padding" {
    const bytes = try floatWav(48000, 7, 32, &.{ 0.25, -0.5, 0.75 });
    defer a.free(bytes);
    put(u16, bytes, 36, 21);
    try std.testing.expectError(error.InvalidWav, imp.importWav(a, bytes, .{}));
    put(u16, bytes, 36, 22);
    put(u16, bytes, 38, 24);
    try std.testing.expectError(error.UnsupportedWavFormat, imp.importWav(a, bytes, .{}));
    put(u16, bytes, 38, 32);
    bytes[59] ^= 1;
    try std.testing.expectError(error.UnsupportedWavFormat, imp.importWav(a, bytes, .{}));
    bytes[59] ^= 1;
    put(u16, bytes, 32, 8);
    try std.testing.expectError(error.InvalidWav, imp.importWav(a, bytes, .{}));
    put(u16, bytes, 32, 12);
    put(u32, bytes, 28, 384000);
    try std.testing.expectError(error.InvalidWav, imp.importWav(a, bytes, .{}));
    put(u32, bytes, 28, 576000);
    const fact = try chunk(bytes, "fact", &.{ 1, 0, 0, 0 });
    defer a.free(fact);
    const junk = try chunk(fact, "JUNK", &.{ 0xab, 0xcd, 0xef });
    defer a.free(junk);
    var result = try imp.importWav(a, junk, .{});
    defer result.deinit();
    try std.testing.expectEqualSlices(f32, &.{ 0.25, -0.5, 0.75 }, result.samples);
    put(u32, fact, bytes.len + 8, 2);
    try std.testing.expectError(error.InvalidWav, imp.importWav(a, fact, .{}));
    const missing_pad = try a.dupe(u8, junk[0 .. junk.len - 1]);
    defer a.free(missing_pad);
    put(u32, missing_pad, 4, @intCast(missing_pad.len - 8));
    try std.testing.expectError(error.InvalidWav, imp.importWav(a, missing_pad, .{}));
}

fn withMetadata(base: []const u8) ![]u8 {
    var cue: [28]u8 = @splat(0);
    put(u32, &cue, 0, 1);
    put(u32, &cue, 4, 7);
    @memcpy(cue[12..16], "data");
    put(u32, &cue, 24, 147);
    const first = try chunk(base, "cue ", &cue);
    defer a.free(first);
    var sampler: [60]u8 = @splat(0);
    put(u32, &sampler, 28, 1);
    put(u32, &sampler, 44, 147);
    put(u32, &sampler, 48, 293);
    put(u32, &sampler, 56, 5);
    return chunk(first, "smpl", &sampler);
}
const authored = [_]imp.Marker{ .{ .id = 1, .kind = .anchor, .frame = 0 }, .{ .id = 7, .kind = .cue, .frame = 147 }, .{ .id = 2, .kind = .anchor, .frame = 441 } };

test "explicit WAV preserves embedded authored cues loops and mask-sensitive alignment" {
    var source: [441 * 3]f32 = undefined;
    for (&source, 0..) |*s, i| s.* = @as(f32, @floatFromInt(i % 3)) / 8;
    const base = try floatWav(44100, 7, 32, &source);
    defer a.free(base);
    const bytes = try withMetadata(base);
    defer a.free(bytes);
    var result = try imp.importWav(a, bytes, .{ .markers = &authored });
    defer result.deinit();
    var again = try imp.importWav(a, bytes, .{ .markers = &authored, .loop = .{ .start = 147, .end = 294, .play_count = 5 } });
    defer again.deinit();
    try assertLayout(result, 7, .explicit_mask);
    try std.testing.expectEqual(@as(u64, 480), result.frames);
    try std.testing.expectEqual(@as(usize, 3), result.markers.len);
    try std.testing.expectEqual(@as(u64, 147), result.markers[1].source_frame);
    try std.testing.expectEqual(@as(u64, 160), result.markers[1].target_frame);
    try std.testing.expectEqual(@as(u64, 480), result.markers[2].target_frame);
    try std.testing.expectEqualDeep(imp.FrameLoop{ .start = 160, .end = 320, .play_count = 5 }, result.loop.?);
    try std.testing.expectEqualDeep(imp.FrameLoop{ .start = 147, .end = 294, .play_count = 5 }, result.report.source_loop.?);
    try std.testing.expectEqualDeep(result.report, again.report);
    try std.testing.expectEqualSlices(f32, result.samples, again.samples);
    try imp.validateAlignment(&.{ &result, &again });
    var other = try imp.normalizePcm(a, .{ .samples = &source, .rate_hz = 44100, .layout = .explicit_mask, .channel_mask = 0x103 }, .{ .markers = &authored, .loop = .{ .start = 147, .end = 294, .play_count = 5 } });
    defer other.deinit();
    try std.testing.expectError(error.MisalignedAudio, imp.validateAlignment(&.{ &result, &other }));
    try std.testing.expectError(error.ConflictingMetadata, imp.importWav(a, bytes, .{ .loop = .{ .start = 148, .end = 294, .play_count = 5 } }));
    try std.testing.expectError(error.ConflictingMetadata, imp.importWav(a, bytes, .{ .markers = &.{.{ .id = 7, .kind = .cue, .frame = 148 }} }));
}

fn allocationCase(allocator: std.mem.Allocator, bytes: []const u8) !void {
    var result = try imp.importWav(allocator, bytes, .{ .markers = &authored });
    defer result.deinit();
    try std.testing.expectEqual(@as(u32, 7), result.channel_mask);
}
fn pcmAllocationCase(allocator: std.mem.Allocator) !void {
    var result = try imp.normalizePcm(allocator, .{ .samples = &([_]f32{ 0.125, -0.25, 0.5 } ** 441), .rate_hz = 44100, .layout = .explicit_mask, .channel_mask = 7 }, .{ .markers = &authored, .loop = .{ .start = 147, .end = 294 } });
    defer result.deinit();
    try std.testing.expectEqual(@as(u32, 7), result.channel_mask);
}
test "explicit WAV and PCM allocation failures release every owned allocation" {
    const source = [_]f32{ 0.125, -0.25, 0.5 } ** 441;
    for ([_]u32{ 44100, 48000 }) |rate| {
        const base = try floatWav(rate, 7, 32, &source);
        defer a.free(base);
        const bytes = try withMetadata(base);
        defer a.free(bytes);
        try std.testing.checkAllAllocationFailures(a, allocationCase, .{bytes});
    }
    try std.testing.checkAllAllocationFailures(a, pcmAllocationCase, .{});
}

test "imported explicit layouts never acquire an unsupported Opus family1 mapping" {
    for ([_]u32{ 1, 0xc0, 7, 0x33, 0x37, 0x60f, 0x13f, 0x3003f }) |mask| {
        const count: usize = @popCount(mask);
        const bytes = try floatWav(48000, mask, 32, (&([_]f32{0.125} ** 8))[0..count]);
        defer a.free(bytes);
        var result = try imp.importWav(a, bytes, .{});
        defer result.deinit();
        try std.testing.expectError(error.UnsupportedChannels, opus.Encoder.prepare(a, result.layout));
    }
}

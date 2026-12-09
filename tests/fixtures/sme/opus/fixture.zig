pub const Fixture = struct { name: []const u8, channels: u8, frames: u64, encoded: []const u8, source: []const u8, oracle: []const u8 };
pub const cases = [_]Fixture{
    .{ .name = "mono", .channels = 1, .frames = 120017, .encoded = @embedFile("mono.opus"), .source = @embedFile("mono.source.f32le"), .oracle = @embedFile("mono.decoded.f32le") },
    .{ .name = "stereo", .channels = 2, .frames = 14413, .encoded = @embedFile("stereo.opus"), .source = @embedFile("stereo.source.f32le"), .oracle = @embedFile("stereo.decoded.f32le") },
    .{ .name = "surround51", .channels = 6, .frames = 14413, .encoded = @embedFile("surround51.opus"), .source = @embedFile("surround51.source.f32le"), .oracle = @embedFile("surround51.decoded.f32le") },
    .{ .name = "surround71", .channels = 8, .frames = 14413, .encoded = @embedFile("surround71.opus"), .source = @embedFile("surround71.source.f32le"), .oracle = @embedFile("surround71.decoded.f32le") },
};
pub const bank_silence = @embedFile("bank-silence-mono.opus");
pub const manifest_json = @embedFile("manifest.json");
pub const profile_goldens_json = @embedFile("profile-goldens.json");

/// Reproducible malformed-payload fixture for compiler acceptance tests.
/// The licensed stereo source has one EOS audio page and sixteen 20ms packets.
/// Its final two packets are fully trimmed; the last keeps a valid duration
/// TOC but has impossible code3 padding. Ogg CRC remains valid.
pub fn malformedFullyTrimmedTail(allocator: @import("std").mem.Allocator) ![]u8 {
    const std = @import("std");
    const bytes = try allocator.dupe(u8, cases[1].encoded);
    errdefer allocator.free(bytes);
    var page_offset: usize = 0;
    var final_page: usize = 0;
    var packet_start: usize = 0;
    var packet_length: usize = 0;
    var last_packet_start: usize = 0;
    var last_packet_length: usize = 0;
    while (page_offset < bytes.len) {
        const segments: usize = bytes[page_offset + 26];
        var body = page_offset + 27 + segments;
        for (bytes[page_offset + 27 ..][0..segments]) |lace| {
            if (packet_length == 0) packet_start = body;
            packet_length += lace;
            body += lace;
            if (lace < 255) {
                last_packet_start = packet_start;
                last_packet_length = packet_length;
                packet_length = 0;
            }
        }
        final_page = page_offset;
        page_offset = body;
    }
    if (last_packet_length < 3 or bytes[final_page + 5] & 4 == 0) return error.InvalidFixture;
    const payload = bytes[last_packet_start..][0..last_packet_length];
    payload[0] = (payload[0] & 0xfc) | 3;
    payload[1] = 0x41;
    @memset(payload[2..], 255);
    std.mem.writeInt(u64, bytes[final_page + 6 ..][0..8], 15360 - 1920, .little);
    @memset(bytes[final_page + 22 ..][0..4], 0);
    var crc: u32 = 0;
    for (bytes[final_page..]) |value| {
        crc ^= @as(u32, value) << 24;
        for (0..8) |_| crc = (crc << 1) ^ (if (crc & 0x80000000 != 0) @as(u32, 0x04c11db7) else 0);
    }
    std.mem.writeInt(u32, bytes[final_page + 22 ..][0..4], crc, .little);
    return bytes;
}

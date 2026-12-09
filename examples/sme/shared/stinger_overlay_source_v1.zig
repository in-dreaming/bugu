//! SOURCE-ONLY candidate: typed author metadata for one V3 resident overlay.
//! Embed under the project author_metadata record; the enclosing project hash
//! binds this definition. Do not embed a self-referential project digest here.
//! This parser does not grant runtime capability or silently upgrade V3 banks.
//! IO, project revision/history and runtime execution remain caller obligations.
const std = @import("std");
pub const schema = "bugu.sme.stinger-overlay-author/v1";
pub const max_document_bytes = 4096;
pub const max_frames = 48_000;
pub const Digest = [32]u8;
pub const Sync = enum { immediate, next_beat, next_bar };
pub const Definition = struct {
    stinger_id: u64,
    path_bytes: [256]u8 = @splat(0),
    path_len: u16,
    audio_sha256: Digest,
    frames: u32,
    sync: Sync,
    pub fn path(self: *const Definition) []const u8 {
        return self.path_bytes[0..self.path_len];
    }
};
pub fn hash(bytes: []const u8) Digest {
    var result: Digest = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &result, .{});
    return result;
}
fn string(v: std.json.Value) ![]const u8 {
    if (v != .string) return error.InvalidOverlayField;
    return v.string;
}
fn get(v: std.json.Value, key: []const u8) !std.json.Value {
    return v.object.get(key) orelse error.MissingOverlayField;
}
fn digest(v: std.json.Value) !Digest {
    const text = try string(v);
    if (text.len != 64) return error.InvalidOverlayHash;
    for (text) |c| if (!(c >= '0' and c <= '9') and !(c >= 'a' and c <= 'f')) return error.InvalidOverlayHash;
    var result: Digest = undefined;
    _ = try std.fmt.hexToBytes(&result, text);
    return result;
}
fn positive(v: std.json.Value) !u32 {
    if (v != .number_string or v.number_string.len == 0) return error.InvalidOverlayFrames;
    for (v.number_string) |c| if (c < '0' or c > '9') return error.InvalidOverlayFrames;
    const value = std.fmt.parseInt(u32, v.number_string, 10) catch return error.InvalidOverlayFrames;
    if (value == 0 or value > max_frames) return error.InvalidOverlayFrames;
    return value;
}
pub fn validPath(path: []const u8) bool {
    if (path.len == 0 or path.len > 255 or path[0] == '/' or !std.mem.endsWith(u8, path, ".wav")) return false;
    for (path) |c| if (c < 0x20 or c >= 0x7f or c == '\\' or c == ':') return false;
    var parts = std.mem.splitScalar(u8, path, '/');
    while (parts.next()) |part| if (part.len == 0 or std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..")) return false;
    return true;
}
pub fn parse(a: std.mem.Allocator, bytes: []const u8) !Definition {
    if (bytes.len == 0 or bytes.len > max_document_bytes) return error.InvalidOverlayDocument;
    var parsed = try std.json.parseFromSlice(std.json.Value, a, bytes, .{ .allocate = .alloc_always, .duplicate_field_behavior = .@"error", .parse_numbers = false });
    defer parsed.deinit();
    const root = parsed.value;
    if (root != .object) return error.InvalidOverlayDocument;
    const fields = [_][]const u8{ "schema", "stinger_id", "source_path", "audio_sha256", "frames", "sync" };
    if (root.object.count() != fields.len) return error.InvalidOverlayField;
    for (fields) |field| _ = try get(root, field);
    if (!std.mem.eql(u8, try string(try get(root, "schema")), schema)) return error.UnsupportedOverlayVersion;
    const id_text = try string(try get(root, "stinger_id"));
    if (id_text.len != 16) return error.InvalidOverlayId;
    for (id_text) |c| if (!(c >= '0' and c <= '9') and !(c >= 'a' and c <= 'f')) return error.InvalidOverlayId;
    const id = std.fmt.parseInt(u64, id_text, 16) catch return error.InvalidOverlayId;
    if (id == 0) return error.InvalidOverlayId;
    const path = try string(try get(root, "source_path"));
    if (!validPath(path)) return error.InvalidOverlayPath;
    const sync = std.meta.stringToEnum(Sync, try string(try get(root, "sync"))) orelse return error.UnsupportedOverlaySync;
    var result: Definition = .{ .stinger_id = id, .path_len = @intCast(path.len), .audio_sha256 = try digest(try get(root, "audio_sha256")), .frames = try positive(try get(root, "frames")), .sync = sync };
    @memcpy(result.path_bytes[0..path.len], path);
    return result;
}
/// First profile deliberately admits only canonical 44-byte-header PCM16 mono
/// 48 kHz WAV. Other valid WAV layouts are unsupported, not silently normalized.
/// The exact file hash is checked before decoding. Returned PCM is allocator-owned.
pub fn decode(a: std.mem.Allocator, definition: *const Definition, wav: []const u8) ![]f32 {
    const expected_bytes: usize = 44 + @as(usize, definition.frames) * 2;
    if (definition.frames == 0 or definition.frames > max_frames or wav.len != expected_bytes) return error.InvalidOverlayWave;
    if (!std.mem.eql(u8, &hash(wav), &definition.audio_sha256)) return error.OverlayAudioHashMismatch;
    if (!std.mem.eql(u8, wav[0..4], "RIFF") or !std.mem.eql(u8, wav[8..16], "WAVEfmt ") or !std.mem.eql(u8, wav[36..40], "data")) return error.UnsupportedOverlayWave;
    if (std.mem.readInt(u32, wav[4..8], .little) != wav.len - 8 or std.mem.readInt(u32, wav[16..20], .little) != 16 or std.mem.readInt(u16, wav[20..22], .little) != 1 or std.mem.readInt(u16, wav[22..24], .little) != 1 or std.mem.readInt(u32, wav[24..28], .little) != 48_000 or std.mem.readInt(u32, wav[28..32], .little) != 96_000 or std.mem.readInt(u16, wav[32..34], .little) != 2 or std.mem.readInt(u16, wav[34..36], .little) != 16 or std.mem.readInt(u32, wav[40..44], .little) != definition.frames * 2) return error.UnsupportedOverlayWave;
    const pcm = try a.alloc(f32, definition.frames);
    for (pcm, 0..) |*sample, i| sample.* = @as(f32, @floatFromInt(std.mem.readInt(i16, wav[44 + i * 2 ..][0..2], .little))) / 32768.0;
    return pcm;
}

test "overlay paths are project-relative and bounded" {
    try std.testing.expect(validPath("audio/stinger.wav"));
    for ([_][]const u8{ "../s.wav", "/s.wav", "audio//s.wav", "audio/./s.wav", "audio/../s.wav", "C:/s.wav", "s.ogg", "audio\\s.wav" }) |path| try std.testing.expect(!validPath(path));
}
test "canonical resident overlay PCM is exact and hash bound" {
    var wav: [48]u8 = @splat(0);
    @memcpy(wav[0..4], "RIFF");
    std.mem.writeInt(u32, wav[4..8], 40, .little);
    @memcpy(wav[8..16], "WAVEfmt ");
    std.mem.writeInt(u32, wav[16..20], 16, .little);
    std.mem.writeInt(u16, wav[20..22], 1, .little);
    std.mem.writeInt(u16, wav[22..24], 1, .little);
    std.mem.writeInt(u32, wav[24..28], 48_000, .little);
    std.mem.writeInt(u32, wav[28..32], 96_000, .little);
    std.mem.writeInt(u16, wav[32..34], 2, .little);
    std.mem.writeInt(u16, wav[34..36], 16, .little);
    @memcpy(wav[36..40], "data");
    std.mem.writeInt(u32, wav[40..44], 4, .little);
    std.mem.writeInt(i16, wav[44..46], -32768, .little);
    std.mem.writeInt(i16, wav[46..48], 16384, .little);
    const d: Definition = .{ .stinger_id = 1, .path_len = 0, .audio_sha256 = hash(&wav), .frames = 2, .sync = .next_beat };
    const pcm = try decode(std.testing.allocator, &d, &wav);
    defer std.testing.allocator.free(pcm);
    try std.testing.expectEqualSlices(f32, &.{ -1, 0.5 }, pcm);
    wav[44] ^= 1;
    try std.testing.expectError(error.OverlayAudioHashMismatch, decode(std.testing.allocator, &d, &wav));
}
const fixture = "{\"schema\":\"bugu.sme.stinger-overlay-author/v1\",\"stinger_id\":\"0000000000000001\",\"source_path\":\"audio/stinger.wav\",\"audio_sha256\":\"" ++ ("03" ** 32) ++ "\",\"frames\":48000,\"sync\":\"next_beat\"}";
test "overlay author metadata owns fields after parser destruction" {
    const value = try parse(std.testing.allocator, fixture);
    try std.testing.expectEqualStrings("audio/stinger.wav", value.path());
    try std.testing.expectEqual(@as(u32, 48000), value.frames);
    try std.testing.expectEqual(Sync.next_beat, value.sync);
}
test "overlay source rejects unknown fields and traversal before IO" {
    const extra = fixture[0 .. fixture.len - 1] ++ ",\"duck\":true}";
    try std.testing.expectError(error.InvalidOverlayField, parse(std.testing.allocator, extra));
    const a = std.testing.allocator;
    const bad_path = try std.mem.replaceOwned(u8, a, fixture, "audio/stinger.wav", "../stinger.wav");
    defer a.free(bad_path);
    try std.testing.expectError(error.InvalidOverlayPath, parse(a, bad_path));
    const too_long = try std.mem.replaceOwned(u8, a, fixture, "48000", "48001");
    defer a.free(too_long);
    try std.testing.expectError(error.InvalidOverlayFrames, parse(a, too_long));
    const unsupported = try std.mem.replaceOwned(u8, a, fixture, "next_beat", "next_cue");
    defer a.free(unsupported);
    try std.testing.expectError(error.UnsupportedOverlaySync, parse(a, unsupported));
}

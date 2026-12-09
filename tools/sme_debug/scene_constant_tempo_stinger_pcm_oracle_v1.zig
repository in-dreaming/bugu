//! Independent, explicitly selected constant-tempo overlay wire and timing.
//! No runtime clocks, transport helpers or production profile imports.
const std = @import("std");
const fixed = @import("scene_stinger_pcm_oracle_v1.zig");
pub const Manifest = struct {
    schema: []const u8,
    profile: []const u8,
    bpm: u32,
    project: fixed.Payload,
    overlay: fixed.Payload,
    audio: fixed.Payload,
    scene_manifest: fixed.Payload,
    trigger_at_frame: u64,
    max_real_voices: u16,
    max_groups: u16,
    max_stingers: u16,
};
pub fn barFrames(bpm: u32) !u64 {
    return switch (bpm) {
        120 => 96000,
        125 => 92160,
        128 => 90000,
        144 => 80000,
        150 => 76800,
        else => error.UnsupportedOracleTempo,
    };
}
pub fn onset(bpm: u32, origin: u64, accepted: u64, sync: []const u8) !u64 {
    const bar = try barFrames(bpm);
    if (accepted < origin) return error.OverlayBeforeSceneStart;
    const minimum = try std.math.add(u64, accepted, 128);
    if (std.mem.eql(u8, sync, "immediate")) return minimum;
    const period = if (std.mem.eql(u8, sync, "next_beat")) bar / 4 else if (std.mem.eql(u8, sync, "next_bar")) bar else return error.UnsupportedOverlaySync;
    return std.math.add(u64, origin, try std.math.mul(u64, try std.math.divCeil(u64, minimum - origin, period), period));
}
test "all five independent grids and exact scheduler frontier" {
    for ([_]u32{ 120, 125, 128, 144, 150 }, [_]u64{ 96000, 92160, 90000, 80000, 76800 }) |bpm, bar| {
        try std.testing.expectEqual(bar, try barFrames(bpm));
        try std.testing.expectEqual(@as(u64, 1152), try onset(bpm, 128, 1024, "immediate"));
        try std.testing.expectEqual(128 + bar / 4, try onset(bpm, 128, 1024, "next_beat"));
        try std.testing.expectEqual(128 + bar, try onset(bpm, 128, 1024, "next_bar"));
        try std.testing.expectEqual(128 + bar, try onset(bpm, 128, bar, "next_bar"));
        try std.testing.expectEqual(128 + bar * 2, try onset(bpm, 128, bar + 1, "next_bar"));
    }
    try std.testing.expectError(error.UnsupportedOracleTempo, onset(126, 128, 1024, "immediate"));
    try std.testing.expectError(error.UnsupportedOverlaySync, onset(128, 128, 1024, "next_cue"));
    try std.testing.expectError(error.OverlayBeforeSceneStart, onset(128, 128, 0, "next_bar"));
    try std.testing.expectError(error.Overflow, onset(128, 128, std.math.maxInt(u64), "immediate"));
}

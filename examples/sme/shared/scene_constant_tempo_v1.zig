//! Explicit ordinary-only authoring timing. Not an implicit legacy admission.
const std = @import("std");
const clock = @import("sme-clock");
pub const profile = "bounded-directed-constant-tempo/v1";
pub const generator = "bugu.sme.graph-constant-tempo-preview/v1";
pub const bundle_profile = "bounded_directed_constant_tempo_v1";
pub const Facts = struct {
    schema: []const u8 = "bugu.sme.constant-tempo/v1",
    bpm: u32,
    sample_rate: u32 = 48000,
    ppq: u32 = 960,
    meter_numerator: u32 = 4,
    meter_denominator: u32 = 4,
    bar_ticks: u64 = 3840,
    loop_ticks: u64 = 15360,
    bar_frames: u64,
    loop_frames: u64,
    fade_ticks: u64,
    fade_frames: u64 = 6000,
};
pub fn validateBpm(bpm: u32) !void {
    switch (bpm) {
        120, 125, 128, 144, 150 => {},
        else => return error.UnsupportedConstantTempo,
    }
}
pub fn frameAtTick(bpm: u32, tick: u64) !u64 {
    try validateBpm(bpm);
    if (tick > 15360) return error.ConstantTempoTickOutOfRange;
    return clock.roundRational(@as(u512, tick) * 48000 * 60, @as(u512, bpm) * 960);
}
pub fn facts(bpm: u32) !Facts {
    try validateBpm(bpm);
    return .{ .bpm = bpm, .bar_frames = try frameAtTick(bpm, 3840), .loop_frames = try frameAtTick(bpm, 15360), .fade_ticks = @as(u64, bpm) * 2 };
}
pub fn validateFacts(value: Facts) !void {
    const expected = try facts(value.bpm);
    inline for (std.meta.fields(Facts)) |field| {
        if (comptime field.type == []const u8) {
            if (!std.mem.eql(u8, @field(value, field.name), @field(expected, field.name))) return error.InvalidConstantTempoFacts;
        } else if (@field(value, field.name) != @field(expected, field.name)) return error.InvalidConstantTempoFacts;
    }
}

pub fn validateWav(bytes: []const u8, frames: u64) !void {
    switch (frames) {
        384000, 368640, 360000, 320000, 307200 => {},
        else => return error.InvalidConstantTempoWav,
    }
    if (bytes.len != frames * 2 + 44) return error.InvalidConstantTempoWav;
    if (!std.mem.eql(u8, bytes[0..4], "RIFF") or !std.mem.eql(u8, bytes[8..16], "WAVEfmt ") or !std.mem.eql(u8, bytes[36..40], "data")) return error.InvalidConstantTempoWav;
    if (std.mem.readInt(u32, bytes[4..8], .little) != frames * 2 + 36 or std.mem.readInt(u32, bytes[16..20], .little) != 16 or std.mem.readInt(u16, bytes[20..22], .little) != 1 or std.mem.readInt(u16, bytes[22..24], .little) != 1 or std.mem.readInt(u32, bytes[24..28], .little) != 48000 or std.mem.readInt(u32, bytes[28..32], .little) != 96000 or std.mem.readInt(u16, bytes[32..34], .little) != 2 or std.mem.readInt(u16, bytes[34..36], .little) != 16 or std.mem.readInt(u32, bytes[40..44], .little) != frames * 2) return error.InvalidConstantTempoWav;
}

// A separate wire contract. Legacy Facts/validateFacts/validateWav remain strict.
pub const fixed_meter_profile = "bounded-directed-fixed-meter/v1";
pub const fixed_meter_generator = "bugu.sme.graph-fixed-meter-preview/v1";
pub const fixed_meter_bundle_profile = "bounded_directed_fixed_meter_v1";
pub const FixedMeterFacts = struct {
    schema: []const u8 = "bugu.sme.fixed-meter/v1",
    bpm: u32 = 120,
    bpm_unit: []const u8 = "quarter",
    sample_rate: u32 = 48000,
    ppq: u32 = 960,
    meter_numerator: u32 = 6,
    meter_denominator: u32 = 8,
    beat_groups: [2]u32 = .{ 3, 3 },
    bar_ticks: u64 = 2880,
    loop_ticks: u64 = 11520,
    bar_frames: u64 = 72000,
    loop_frames: u64 = 288000,
    fade_ticks: u64 = 240,
    fade_frames: u64 = 6000,
};
pub fn fixedMeterFacts() FixedMeterFacts {
    return .{};
}
pub fn validateFixedMeterFacts(value: FixedMeterFacts) !void {
    const expected = fixedMeterFacts();
    inline for (std.meta.fields(FixedMeterFacts)) |field| {
        if (comptime field.type == []const u8) {
            if (!std.mem.eql(u8, @field(value, field.name), @field(expected, field.name))) return error.InvalidFixedMeterFacts;
        } else if (!std.meta.eql(@field(value, field.name), @field(expected, field.name))) return error.InvalidFixedMeterFacts;
    }
}
/// Internal arithmetic only; never serialize this as legacy constant_tempo facts.
pub fn fixedMeterTiming() Facts {
    return .{ .bpm = 120, .meter_numerator = 6, .meter_denominator = 8, .bar_ticks = 2880, .loop_ticks = 11520, .bar_frames = 72000, .loop_frames = 288000, .fade_ticks = 240 };
}
pub fn validateFixedMeterWav(bytes: []const u8, frames: u64) !void {
    if (frames != 288000) return error.InvalidFixedMeterWav;
    try validateCanonicalWav(bytes, frames);
}
fn validateCanonicalWav(bytes: []const u8, frames: u64) !void {
    if (bytes.len != frames * 2 + 44) return error.InvalidConstantTempoWav;
    if (!std.mem.eql(u8, bytes[0..4], "RIFF") or !std.mem.eql(u8, bytes[8..16], "WAVEfmt ") or !std.mem.eql(u8, bytes[36..40], "data")) return error.InvalidConstantTempoWav;
    if (std.mem.readInt(u32, bytes[4..8], .little) != frames * 2 + 36 or std.mem.readInt(u32, bytes[16..20], .little) != 16 or std.mem.readInt(u16, bytes[20..22], .little) != 1 or std.mem.readInt(u16, bytes[22..24], .little) != 1 or std.mem.readInt(u32, bytes[24..28], .little) != 48000 or std.mem.readInt(u32, bytes[28..32], .little) != 96000 or std.mem.readInt(u16, bytes[32..34], .little) != 2 or std.mem.readInt(u16, bytes[34..36], .little) != 16 or std.mem.readInt(u32, bytes[40..44], .little) != frames * 2) return error.InvalidConstantTempoWav;
}

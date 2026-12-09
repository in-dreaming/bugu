//! Original source files staged as a normal author project. The runtime fixture
//! contributes authored text and an independent full-file decoder oracle only;
//! its in-memory compiler and runtime Files harness are deliberately not used.
const std = @import("std");
const author = @import("sme-author-pipeline");
const project = @import("sme-author-project");
pub const runtime = @import("runtime_stream_crossfade_fixture.zig");
pub const Curve = runtime.Curve;
pub const Options = runtime.Options;
pub const asset_names = [_][]const u8{ "calm-a.wav", "calm-b.wav", "active-a.wav", "active-b.wav", "sfx.wav" };
pub const frame_count: u32 = 8192;
pub const transition_name = "early-to-active";
pub const target_name = "early-active";

pub fn source(allocator: std.mem.Allocator, options: Options) ![]u8 {
    const authored = try runtime.sourceText(options);
    defer runtime.a.free(authored);
    var text = try allocator.dupe(u8, authored);
    errdefer allocator.free(text);
    for (asset_names) |name| {
        const old = try std.fmt.allocPrint(allocator, "source=\"{s}\"", .{name});
        defer allocator.free(old);
        const new = try std.fmt.allocPrint(allocator, "source=\"audio/{s}\"", .{name});
        defer allocator.free(new);
        if (std.mem.count(u8, text, old) != 1) return error.InvalidFixtureSource;
        const changed = try std.mem.replaceOwned(u8, allocator, text, old, new);
        allocator.free(text);
        text = changed;
    }
    return text;
}
fn put(comptime T: type, bytes: []u8, offset: usize, value: T) void {
    std.mem.writeInt(T, bytes[offset..][0..@sizeOf(T)], value, .little);
}
/// The same deterministic CC0 pulse definitions as early_public, freshly
/// synthesized as original mono PCM16 WAV media, never as bank/codec payloads.
pub fn wav(allocator: std.mem.Allocator, pulse: runtime.source.Pulse) ![]u8 {
    const frames: usize = @intCast(runtime.source.segment_frames);
    const bytes = try allocator.alloc(u8, 44 + frames * 2);
    @memset(bytes, 0);
    @memcpy(bytes[0..4], "RIFF");
    put(u32, bytes, 4, @intCast(bytes.len - 8));
    @memcpy(bytes[8..16], "WAVEfmt ");
    put(u32, bytes, 16, 16);
    put(u16, bytes, 20, 1);
    put(u16, bytes, 22, 1);
    put(u32, bytes, 24, runtime.source.sample_rate);
    put(u32, bytes, 28, runtime.source.sample_rate * 2);
    put(u16, bytes, 32, 2);
    put(u16, bytes, 34, 16);
    @memcpy(bytes[36..40], "data");
    put(u32, bytes, 40, @intCast(frames * 2));
    for (0..frames) |frame| {
        const phase = frame % pulse.period;
        const sample: i16 = if (phase < pulse.onset or phase >= pulse.onset + 2 * runtime.source.pulse_half_width)
            0
        else if (phase < pulse.onset + runtime.source.pulse_half_width)
            pulse.amplitude
        else
            -pulse.amplitude;
        put(i16, bytes, 44 + frame * 2, sample);
    }
    return bytes;
}
pub fn setup(allocator: std.mem.Allocator, io: std.Io, dir: std.Io.Dir, options: Options) !void {
    const text = try source(allocator, options);
    defer allocator.free(text);
    try dir.createDir(io, "audio", .default_dir);
    try dir.createDir(io, "markers", .default_dir);
    try dir.writeFile(io, .{ .sub_path = "project.toml", .data = text });
    for (asset_names, runtime.source.pulses) |name, pulse| {
        const bytes = try wav(allocator, pulse);
        defer allocator.free(bytes);
        const path = try std.fmt.allocPrint(allocator, "audio/{s}", .{name});
        defer allocator.free(path);
        try dir.writeFile(io, .{ .sub_path = path, .data = bytes });
    }
}
pub fn build(allocator: std.mem.Allocator, io: std.Io, dir: std.Io.Dir) !author.Product {
    var input = try project.read(allocator, io, dir);
    defer input.deinit();
    var resolver: author.media.DirectoryResolver = .{ .io = io, .dir = dir };
    var failure: author.Failure = .{};
    return author.build(allocator, &input, resolver.resolver(), .{}, &failure);
}

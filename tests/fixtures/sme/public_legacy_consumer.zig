//! Legacy compatibility only: real WAV import -> old Bank -> Engine/EventRuntime.
//! Never binds this legacy Engine to the production MusicRuntime renderer.
const std = @import("std");
const audio = @import("bugu_audio");
fn require(ok: bool) !void {
    if (!ok) return error.LegacyConsumerContractFailed;
}
fn put(comptime T: type, out: []u8, at: usize, value: T) void {
    std.mem.writeInt(T, out[at..][0..@sizeOf(T)], value, .little);
}
fn peak(samples: []const f32) !f32 {
    var p: f32 = 0;
    for (samples) |v| {
        try require(std.math.isFinite(v));
        p = @max(p, @abs(v));
    }
    return p;
}
pub fn main(init: std.process.Init) !void {
    const a = init.gpa;
    // Original 512-frame PCM16 square wave, not user audio or a golden rewrite.
    var wav: [44 + 512 * 2]u8 = @splat(0);
    @memcpy(wav[0..4], "RIFF");
    put(u32, &wav, 4, wav.len - 8);
    @memcpy(wav[8..16], "WAVEfmt ");
    put(u32, &wav, 16, 16);
    put(u16, &wav, 20, 1);
    put(u16, &wav, 22, 1);
    put(u32, &wav, 24, 48000);
    put(u32, &wav, 28, 96000);
    put(u16, &wav, 32, 2);
    put(u16, &wav, 34, 16);
    @memcpy(wav[36..40], "data");
    put(u32, &wav, 40, 1024);
    for (0..512) |i| put(i16, &wav, 44 + i * 2, if (i % 32 < 16) 4096 else -4096);
    const file = try std.Io.Dir.cwd().createFile(init.io, "legacy-original.wav", .{});
    try file.writeStreamingAll(init.io, &wav);
    file.close(init.io);
    const imported = try audio.importToBank(init.io, a, &.{.{ .id = "legacy-tone", .path = "legacy-original.wav" }}, "legacy-bank.json", "legacy-bank.pcm");
    try require(imported.source_count == 1 and imported.total_frames == 512 and imported.peak > 0);
    var bank = try audio.loadBank(init.io, a, "legacy-bank.json", "legacy-bank.pcm");
    defer bank.deinit();
    const sound = bank.find("legacy-tone") orelse return error.MissingLegacySound;
    try require(sound.frames == 512 and sound.sample_rate == 48000);
    // Heap placement avoids depending on the native thread's stack size.
    const engine = try a.create(audio.Engine);
    defer a.destroy(engine);
    engine.* = try audio.Engine.init(.{});
    const choices = [_]audio.SoundRef{.{ .id = "legacy-tone", .samples = sound.samples, .gain = 0.25 }};
    const events = [_]audio.EventEntry{
        .{ .id = 1, .action = .{ .play = .{ .variants = &choices, .loop = true } } },
        .{ .id = 2, .action = .{ .stop_all = 64 } },
    };
    var adapter = audio.EventRuntime.init(&events);
    const posted = try adapter.postEvent(engine, 1);
    try require(posted.resolved_event == 1 and posted.voices_requested == 1 and posted.voice_handle != null);
    var backend = audio.OfflineBackend.init(engine);
    const playing = try backend.renderFrames(a, 256);
    defer a.free(playing);
    try require(try peak(playing) > 0.001 and engine.telemetrySnapshot().active_voices == 1);
    const stopped = try adapter.postEvent(engine, 2);
    try require(stopped.resolved_event == 2 and stopped.voice_handle == null);
    const ramp = try backend.renderFrames(a, 256);
    a.free(ramp);
    const silent = try backend.renderFrames(a, 256);
    defer a.free(silent);
    try require(try peak(silent) == 0 and engine.telemetrySnapshot().active_voices == 0);
    if (adapter.postEvent(engine, 999)) |_| return error.UnknownLegacyEventAccepted else |err| try require(err == error.EventNotFound);
    std.debug.print("R23_LEGACY_CONSUMER_OK\n", .{});
}

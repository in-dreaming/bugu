//! Public owner failure atomicity for a valid authored graph-bearing bank.
const std = @import("std");
const audio = @import("bugu_audio");
const bank = @import("sme-bank");
const fixture = @import("sme-bus-bank-fixture");
const a = std.testing.allocator;

test "public resident owner rejects authored DSP before mutating runtime context" {
    const caps = try std.mem.replaceOwned(u8, a, fixture.source, "\"transitions\",\"bus\"", "\"transitions\",\"bus\",\"bus_graph\"");
    defer a.free(caps);
    const source = try std.mem.concat(a, u8, &.{
        caps,
        \\
        \\[[graph_configs]]
        \\id="one-bus-zero-gain"
        \\platform="early-resident"
        \\output_bus="early-mono"
        \\music_bus="early-mono"
        \\max_state_bytes=1048576
        \\max_latency_frames=64
        \\[[graph_nodes]]
        \\id="music-node"
        \\bus="early-mono"
        \\effects={first=0,count=1}
        \\[[graph_effects]]
        \\id="zero-gain"
        \\kind="gain"
        \\gain=0
        \\
    });
    defer a.free(source);
    const bytes = try fixture.buildSource(a, source);
    defer a.free(bytes);
    var loaded = try bank.MusicBank.load(a, bytes);
    defer loaded.deinit();
    try std.testing.expectEqual(@as(usize, 1), loaded.tables.buses.len);
    try std.testing.expect(loaded.bus_graph != null);
    try std.testing.expectEqual(@as(f32, 0), loaded.tables.buses[0].gain_db);
    try std.testing.expectEqual(@as(f32, 0), loaded.tables.graph_effects[0].gain);
    const control = try audio.ControlRuntime.create(a);
    defer a.destroy(control);
    const renderer = try a.create(audio.RuntimeRenderer);
    defer a.destroy(renderer);
    renderer.* = audio.RuntimeRenderer.init(control, 48000);
    const previous_generation = control.scheduled.asset_generation;
    try std.testing.expectError(error.UnsupportedCapability, audio.music.MusicRuntime.create(a, control, renderer, bytes, .{ .context = 2601, .seed = 91, .quantum_frames = 256 }));
    try std.testing.expect(control.music_runtime == null);
    try std.testing.expectEqual(previous_generation, control.scheduled.asset_generation);
    try std.testing.expect(renderer.music_trace == null);
    try std.testing.expectEqual(@as(u64, 0), control.scheduled.context_id);
    try std.testing.expectEqual(@as(u32, 0), control.telemetry().live_instances);
    try std.testing.expectEqual(@as(u32, 0), control.telemetry().render_pins);
    try std.testing.expectEqual(@as(u32, 0), control.telemetry().snapshot_pins);
    try std.testing.expect(renderer.bus_graph == null);
    try control.destroy();
}

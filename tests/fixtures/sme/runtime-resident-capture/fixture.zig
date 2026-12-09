//! Authored repeated-occurrence route using the ordinary compiler/media path.
const std = @import("std");
const fills = @import("sme-runtime-resident-fills-fixture");
const compiler = @import("sme-compiler");
const media = @import("sme-media-pipeline");
const a = std.testing.allocator;
const Sources = struct {
    fn read(_: *anyopaque, allocator: std.mem.Allocator, input: compiler.SoundSource, limit: usize) media.Error![]u8 {
        if (!std.mem.eql(u8, input.path, "mono.wav") or fills.wav.len > limit) return error.SourceReadFailed;
        return allocator.dupe(u8, fills.wav);
    }
};
pub fn repeated() !*fills.Run {
    const original = try fills.sourceText(a, .{});
    defer a.free(original);
    const text = try std.mem.replaceOwned(u8, a, original, "id=\"b-step\"\nsegment=\"fill-b\"\nentry=\"fill-b-entry\"\nexit=\"fill-b-exit\"", "id=\"b-step\"\nsegment=\"fill-a\"\nentry=\"fill-a-entry\"\nexit=\"fill-a-exit\"");
    defer a.free(text);
    return loadText(text);
}
/// Two authored bar lines, with the first bar serving as a nonrepeating intro.
pub fn nonzeroLoop() !*fills.Run {
    const original = try fills.sourceText(a, .{});
    defer a.free(original);
    const loop = try std.mem.replaceOwned(u8, a, original, "loop_start_tick=0", "loop_start_tick=240");
    defer a.free(loop);
    const meter = try std.mem.replaceOwned(u8, a, loop, "denominator=8", "denominator=16");
    defer a.free(meter);
    const text = try std.mem.replaceOwned(u8, a, meter, "storage=\"resident\"", "storage=\"resident\"\nloop_start=1200\nloop_end=2400");
    defer a.free(text);
    return loadText(text);
}
fn loadText(text: []const u8) !*fills.Run {
    var context: Sources = .{};
    var pipeline: media.Pipeline = .{ .resolver = .{ .context = &context, .read = Sources.read } };
    var registry: compiler.Registry = .{};
    try registry.registerMediaProviderContext(pipeline.provider());
    try @import("sme-tempo").install(&registry);
    try @import("sme-selection-compiler").install(&registry);
    try @import("sme-transition-compiler").install(&registry);
    try @import("sme-bus-compiler").install(&registry);
    var compiled = try registry.buildSource(a, text);
    defer compiled.deinit();
    const run = try fills.Run.create(.{ .kind = .offline, .quantum_frames = 32, .control_driver = .integrated });
    errdefer run.finish() catch unreachable;
    const load = try run.owner.loadBank(compiled.bytes);
    _ = try run.owner.workerOneV1();
    const loaded = try run.owner.pollLoad(load);
    if (loaded != .ready) return error.InvalidFixture;
    run.bank = loaded.ready.bank;
    try run.owner.acknowledgeLoad(load);
    return run;
}

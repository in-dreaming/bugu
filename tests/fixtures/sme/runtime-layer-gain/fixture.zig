//! Genuine source/curve/media pipeline plus the public MusicRuntime fixture.
const std = @import("std");
const bank = @import("sme-bank");
const compiler = @import("sme-compiler");
const media = @import("sme-media-pipeline");
const curves = @import("sme-layer-curve-fixture");
pub const runtime = @import("sme-runtime-v1-fixture");
pub const music = runtime.music;
pub const a = std.testing.allocator;
pub const parameter = music.MusicParameterId.fromName("gain-driver") catch unreachable;
pub const state = music.MusicStateId.fromName("idle") catch unreachable;
pub const layer_ids = [_]music.LayerId{
    music.LayerId.fromName("layer") catch unreachable,
    music.LayerId.fromName("layer2") catch unreachable,
    music.LayerId.fromName("layer3") catch unreachable,
    music.LayerId.fromName("layer4") catch unreachable,
};
pub fn bindings(ramp: u64) [4]music.MusicLayerGainBindingV1 {
    var result: [4]music.MusicLayerGainBindingV1 = undefined;
    for (&result, layer_ids) |*binding, id| binding.* = .{ .layer = id, .parameter = parameter, .ramps = .{ .attack = .{ .frames = ramp }, .release = .{ .frames = ramp } } };
    return result;
}
/// Existing logic capability requires these real authored tables even though
/// this gain fixture's true predicate/context do not drive music selection.
pub const logic_source =
    \\[[contexts]]
    \\id="gain-context"
    \\kind="boolean"
    \\[[logic]]
    \\id="gain-true"
    \\instructions={first=0,count=1}
    \\stack_limit=64
    \\[[instructions]]
    \\id="gain-push-true"
    \\op="push_bool"
    \\integer=1
    \\
;
pub fn build(smoothing: u32) ![]u8 {
    const declared = try std.mem.replaceOwned(u8, a, curves.project, "\"bus\",\"curves\"", "\"bus\",\"curves\",\"logic\"");
    defer a.free(declared);
    const expanded = try std.mem.replaceOwned(u8, a, declared, "layers={first=0,count=1}", "layers={first=0,count=4}");
    defer a.free(expanded);
    const text = try std.fmt.allocPrint(a, "{s}\n[[parameters]]\nid=\"gain-driver\"\nminimum=0\nmaximum=1\ninitial=1\nattack_frames={d}\nrelease_frames={d}\n", .{ expanded, smoothing, smoothing });
    defer a.free(text);
    var all: std.Io.Writer.Allocating = .init(a);
    defer all.deinit();
    try all.writer.writeAll(text);
    try all.writer.writeAll(logic_source);
    for (2..5) |index| try all.writer.print("\n[[layers]]\nid=\"layer{d}\"\nsegment=\"segment\"\nsound=\"stem\"\nbus=\"master\"\ngain_curve=\"gain-db\"\n", .{index});
    var ast = try compiler.parse(a, all.written());
    defer ast.deinit();
    // Explicit source authoring before the real passes: gain values are linear
    // amplitudes. The old fixture's name does not convert or guess their unit.
    @constCast(ast.tables.curve_points)[0].value = 0;
    @constCast(ast.tables.curve_points)[1].value = 0.125;
    @constCast(ast.tables.curve_points)[2].value = 0.25;
    for (@constCast(ast.tables.layers)) |*layer| layer.gain_db = -6;
    var sources: curves.Sources = .{};
    var pipeline: media.Pipeline = .{ .resolver = .{ .context = &sources, .read = curves.Sources.read } };
    var registry = try curves.registry(&pipeline);
    try @import("sme-logic-compiler").install(&registry);
    var produced = try registry.compileAST(a, &ast);
    defer produced.deinit();
    return bank.build(a, produced.ir);
}
pub fn create(bytes: []const u8, list: []const music.MusicLayerGainBindingV1) !*runtime.Run {
    const run = try runtime.Run.create(.{ .control_driver = .integrated, .quantum_frames = 64, .layer_gain = .{ .bindings = list } });
    errdefer finish(run);
    try load(run, bytes);
    return run;
}
pub fn load(run: *runtime.Run, bytes: []const u8) !void {
    const ticket = try run.owner.loadBank(bytes);
    try std.testing.expect(try run.owner.workerOneV1());
    const loaded = try run.owner.pollLoad(ticket);
    try std.testing.expect(loaded == .ready);
    run.bank = loaded.ready.bank;
    try run.owner.acknowledgeLoad(ticket);
}
pub fn finish(run: *runtime.Run) void {
    run.finish() catch |err| std.debug.print("gain-owner cleanup: {s}\n", .{@errorName(err)});
}
pub fn start(run: *runtime.Run) !void {
    const ticket = try run.owner.start(run.bank.?, state);
    try run.pump();
    const pcm = try run.render(256);
    defer a.free(pcm);
    // The submitted initial entry uses the actual minimum128-frame frontier.
    for (pcm[0 .. 128 * 2]) |value| try std.testing.expectEqual(@as(f32, 0), value);
    try std.testing.expect(runtime.peak(pcm[128 * 2 ..]) > 0.001);
    try run.pump();
    var executed = false;
    while (try run.owner.pollReceiptV1()) |receipt| if (std.meta.eql(receipt.ticket, ticket) and receipt.event == .terminal) {
        try std.testing.expect(receipt.event.terminal == .executed);
        executed = true;
    };
    try std.testing.expect(executed);
}
pub fn advance(run: *runtime.Run, frames: u32) !void {
    const pcm = try run.render(frames);
    a.free(pcm);
}

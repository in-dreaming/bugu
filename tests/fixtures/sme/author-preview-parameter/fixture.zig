//! Two independently named authored gain projects and original source audio.
//! Each build uses the ordinary on-disk authoring compiler and media producers.
const std = @import("std");
const author = @import("sme-author-pipeline");
const project = @import("sme-author-project");
const fixture = @import("sme-author-pipeline-fixture");
const media = @import("sme-media-pipeline-fixtures");
pub const Case = struct {
    parameter: []const u8,
    layer: []const u8,
    middle: f32,
};
pub const cases = [_]Case{
    .{ .parameter = "preview-intensity", .layer = "preview-percussion", .middle = 0.5 },
    .{ .parameter = "scene-tension", .layer = "scene-texture", .middle = 0.125 },
};
const logic_source =
    \\[[contexts]]
    \\id="parameter-context"
    \\kind="boolean"
    \\[[logic]]
    \\id="parameter-true"
    \\instructions={first=0,count=1}
    \\stack_limit=64
    \\[[instructions]]
    \\id="parameter-push-true"
    \\op="push_bool"
    \\integer=1
    \\
;
fn replace(a: std.mem.Allocator, owned: *[]u8, needle: []const u8, value: []const u8) !void {
    const next = try std.mem.replaceOwned(u8, a, owned.*, needle, value);
    a.free(owned.*);
    owned.* = next;
}
pub fn source(a: std.mem.Allocator, case: Case) ![]u8 {
    var text = try fixture.source(a, 1, 1, "mono", 4);
    defer a.free(text);
    try replace(a, &text, "\"multichannel\"]", "\"multichannel\",\"curves\",\"logic\",\"streaming\"]");
    try replace(a, &text, "layers={first=0,count=1}", "layers={first=0,count=2}");
    const mapped = try std.fmt.allocPrint(a, "id=\"{s}\"", .{case.layer});
    defer a.free(mapped);
    try replace(a, &text, "id=\"layer\"", mapped);
    try replace(a, &text, "bus=\"master\"\n[[buses]]", "bus=\"master\"\ngain_curve=\"parameter-gain\"\n[[buses]]");
    const tail = try std.fmt.allocPrint(a,
        "\n{s}\n[[sounds]]\nid=\"alignment-stem\"\nsource=\"audio/alignment.wav\"\n" ++
            "[[layers]]\nid=\"alignment-layer\"\nsegment=\"loop\"\nsound=\"alignment-stem\"\nbus=\"master\"\n" ++
            "[[parameters]]\nid=\"{s}\"\nminimum=0\nmaximum=1\ninitial=1\n" ++
            "[[parameters]]\nid=\"declared-unbound\"\nminimum=0\nmaximum=1\ninitial=0\n" ++
            "[[curves]]\nid=\"parameter-gain\"\npoints={{first=0,count=3}}\n" ++
            "[[curve_points]]\nid=\"gain-zero\"\nposition=0\nvalue=0\n" ++
            "[[curve_points]]\nid=\"gain-middle\"\nposition=0.5\nvalue={d}\n" ++
            "[[curve_points]]\nid=\"gain-one\"\nposition=1\nvalue=1\n",
        .{ logic_source, case.parameter, case.middle },
    );
    defer a.free(tail);
    return std.mem.concat(a, u8, &.{ text, tail });
}

/// The second original PCM16 source has different frequencies and phase from
/// the first CC0 fixture, so even a one-sample alignment change alters the mix.
fn alignmentWav(a: std.mem.Allocator) ![]u8 {
    const bytes = try a.dupe(u8, media.mono);
    for (0..2400) |frame| {
        const time = @as(f64, @floatFromInt(frame)) / 48_000;
        const value: i16 = @intFromFloat(@round(32768 * (0.11 * @sin(2 * std.math.pi * 700 * time + 0.3) + 0.03 * @sin(2 * std.math.pi * 1300 * time))));
        std.mem.writeInt(i16, bytes[44 + frame * 2 ..][0..2], value, .little);
    }
    return bytes;
}

pub fn setup(a: std.mem.Allocator, io: std.Io, dir: std.Io.Dir, case: Case) !void {
    const text = try source(a, case);
    defer a.free(text);
    const alignment = try alignmentWav(a);
    defer a.free(alignment);
    try dir.createDir(io, "audio", .default_dir);
    try dir.createDir(io, "markers", .default_dir);
    try dir.writeFile(io, .{ .sub_path = "project.toml", .data = text });
    try dir.writeFile(io, .{ .sub_path = "audio/private-recording.wav", .data = media.mono });
    try dir.writeFile(io, .{ .sub_path = "audio/alignment.wav", .data = alignment });
}

pub fn build(a: std.mem.Allocator, io: std.Io, dir: std.Io.Dir, case: Case) !author.Product {
    try setup(a, io, dir, case);
    var input = try project.read(a, io, dir);
    defer input.deinit();
    var resolver: author.media.DirectoryResolver = .{ .io = io, .dir = dir };
    var failure: author.Failure = .{};
    return author.build(a, &input, resolver.resolver(), .{}, &failure);
}

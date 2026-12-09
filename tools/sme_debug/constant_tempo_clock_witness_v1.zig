//! All coordinates are queried from the real compiler-produced Clock.Map.
const std = @import("std");
const tempo = @import("sme-tempo");
pub fn main(init: std.process.Init) !void {
    var buffer: [8192]u8 = undefined;
    var output = std.Io.File.stdout().writer(init.io, &buffer);
    const writer = &output.interface;
    try writer.writeAll("{\"profiles\":[");
    for ([_]u32{ 120, 125, 128, 144, 150 }, 0..) |bpm, i| {
        var compiled = try tempo.compile(init.gpa, .{ .header = .{ .ppq = 960, .loop_present = 1, .loop_end_tick = 15360 }, .regions = &.{.{ .end_tick = 15360, .start_milli_bpm = bpm * 1000, .end_milli_bpm = bpm * 1000 }} }, .{});
        defer compiled.deinit();
        const map = try compiled.map();
        try writer.print("{s}{{\"bpm\":{d},\"frames\":[", .{ if (i == 0) @as([]const u8, "") else ",", bpm });
        for (0..15361) |tick| try writer.print("{s}{d}", .{ if (tick == 0) @as([]const u8, "") else ",", try map.frameAtTick(tick) });
        try writer.writeAll("]}");
    }
    try writer.writeAll("]}\n");
    try writer.flush();
}

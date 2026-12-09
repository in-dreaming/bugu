//! A real compiler export; redirect stdout to a CSV. Diagnostics stay on stderr.
const std = @import("std");
const tempo = @import("sme-tempo");
pub fn main(init: std.process.Init) !void {
    var result = try tempo.compile(init.gpa, .{ .regions = &.{.{ .start_tick = 0, .end_tick = 3840, .start_milli_bpm = 60000, .end_milli_bpm = 120000, .curve = .linear_seconds }} }, .{});
    defer result.deinit();
    var buffer: [4096]u8 = undefined;
    var output = std.Io.File.stdout().writer(init.io, &buffer);
    const writer = &output.interface;
    try writer.writeAll("kind,tick,frame,ordinal\n");
    for (result.tables.beats) |entry| try writer.print("beat,{d},{d},{d}\n", .{ entry.tick, entry.frame, entry.ordinal });
    for (result.tables.bars) |entry| try writer.print("bar,{d},{d},{d}\n", .{ entry.tick, entry.frame, entry.ordinal });
    try writer.flush();
}

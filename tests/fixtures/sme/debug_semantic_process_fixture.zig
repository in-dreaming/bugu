//! Harmless child transport fixture ONLY. Never executes audio or claims replay.
const std = @import("std");
pub fn main(init: std.process.Init) !void {
    var args = try init.minimal.args.iterateAllocator(init.gpa);
    defer args.deinit();
    _ = args.next();
    const mode = args.next() orelse return error.MissingMode;
    const io = init.io;
    var out = std.Io.File.stdout().writerStreaming(io, &.{});
    if (std.mem.eql(u8, mode, "hang")) {
        while (true) try std.Io.sleep(io, .fromSeconds(1), .awake);
    }
    if (std.mem.eql(u8, mode, "closed_hang")) {
        std.Io.File.stdout().close(io);
        std.Io.File.stderr().close(io);
        while (true) try std.Io.sleep(io, .fromSeconds(1), .awake);
    }
    if (std.mem.eql(u8, mode, "oversize")) {
        var bytes: [8192]u8 = @splat('x');
        try out.interface.writeAll(&bytes);
    } else if (std.mem.eql(u8, mode, "partial")) {
        try out.interface.writeAll("{\"schema_version\":1");
    } else if (std.mem.eql(u8, mode, "malformed")) {
        try out.interface.writeAll("not a report\n");
    } else {
        const Report = struct {
            schema_version: u16 = 1,
            executable_sha256: [32]u8,
            mode: []const u8 = "replay",
            admission: []const u8 = "joint_service_reads",
            pacing: []const u8 = "notified_v1",
            wire_version: u16 = 6,
            verdict: []const u8 = "replayed",
            cleanup: []const u8 = "joined_destroyed",
            failure: []const u8 = "none",
        };
        const report: Report = .{ .executable_sha256 = @splat(if (std.mem.eql(u8, mode, "stale")) 8 else 7) };
        try std.json.Stringify.value(report, .{}, &out.interface);
        try out.interface.writeByte('\n');
    }
    try out.interface.flush();
    if (std.mem.eql(u8, mode, "nonzero")) std.process.exit(3);
}

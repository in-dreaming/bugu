const std = @import("std");
const fixture = @import("sme-channel-fixture");
pub fn main(init: std.process.Init) !void {
    const bytes = try std.json.Stringify.valueAlloc(init.gpa, fixture.create(), .{ .whitespace = .indent_2 });
    defer init.gpa.free(bytes);
    const file = try std.Io.Dir.cwd().createFile(init.io, "tests/fixtures/sme/channel-layout-v1/routing.json", .{ .truncate = true });
    defer file.close(init.io);
    try file.writeStreamingAll(init.io, bytes);
}

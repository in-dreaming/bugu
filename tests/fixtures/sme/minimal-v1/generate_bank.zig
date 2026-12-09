//! Explicit current-layout IR golden generator; immutable TASK003 assets are never overwritten.
const std = @import("std");
const bank = @import("sme-bank");
const fixture = @import("sme-bank-fixture");
pub fn main(init: std.process.Init) !void {
    var f = try fixture.create(init.gpa);
    defer f.deinit();
    const bytes = try bank.build(init.gpa, f.ir);
    defer init.gpa.free(bytes);
    const hex = try init.gpa.alloc(u8, bytes.len * 2);
    defer init.gpa.free(hex);
    const digits = "0123456789abcdef";
    for (bytes, 0..) |byte, i| {
        hex[i * 2] = digits[byte >> 4];
        hex[i * 2 + 1] = digits[byte & 15];
    }
    const file = try std.Io.Dir.cwd().createFile(init.io, "tests/fixtures/sme/minimal-v1/minimal-major1-minor1-50tables.hex", .{});
    defer file.close(init.io);
    try file.writeStreamingAll(init.io, hex);
}

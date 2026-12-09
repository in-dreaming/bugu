//! Synthetic QA bank only; actual compiler/media producers, no runtime results.
const std = @import("std");
const fixture = @import("sme-early-bank-fixture");
pub fn main(init: std.process.Init) !void {
    const bytes = try fixture.build(init.gpa);
    defer init.gpa.free(bytes);
    const hex = try init.gpa.alloc(u8, bytes.len * 2);
    defer init.gpa.free(hex);
    const digits = "0123456789abcdef";
    for (bytes, 0..) |byte, i| {
        hex[2 * i] = digits[byte >> 4];
        hex[2 * i + 1] = digits[byte & 15];
    }
    const file = try std.Io.Dir.cwd().createFile(init.io, "tests/fixtures/sme/public-runtime/bank.hex", .{});
    defer file.close(init.io);
    try file.writeStreamingAll(init.io, hex);
}

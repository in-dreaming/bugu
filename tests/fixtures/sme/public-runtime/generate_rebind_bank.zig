//! Synthetic QA bank only; actual compiler/media producers, no runtime results.
const std = @import("std");
const fixture = @import("sme-early-bank-fixture");
pub fn main(init: std.process.Init) !void {
    const renamed = try std.mem.replaceOwned(u8, init.gpa, fixture.source, "early-", "next-");
    defer init.gpa.free(renamed);
    if (std.mem.count(u8, renamed, "generation=26") != 1) return error.UnexpectedFixture;
    const generation = try std.mem.replaceOwned(u8, init.gpa, renamed, "generation=26", "generation=27");
    defer init.gpa.free(generation);
    if (std.mem.count(u8, generation, "bus=\"next-mono\"\n") != 5) return error.UnexpectedFixture;
    const gained = try std.mem.replaceOwned(u8, init.gpa, generation, "bus=\"next-mono\"\n", "bus=\"next-mono\"\ngain_db=-6\n");
    defer init.gpa.free(gained);
    const bytes = try fixture.buildSource(init.gpa, gained);
    defer init.gpa.free(bytes);
    const hex = try init.gpa.alloc(u8, bytes.len * 2);
    defer init.gpa.free(hex);
    const digits = "0123456789abcdef";
    for (bytes, 0..) |byte, i| {
        hex[2 * i] = digits[byte >> 4];
        hex[2 * i + 1] = digits[byte & 15];
    }
    const file = try std.Io.Dir.cwd().createFile(init.io, "tests/fixtures/sme/public-runtime/rebind-bank.hex", .{});
    defer file.close(init.io);
    try file.writeStreamingAll(init.io, hex);
}

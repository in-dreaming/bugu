//! Host-only synthetic QA producer. Never imported by the installed consumer.
//! Both new outputs are exclusive. A failed second create/write intentionally
//! leaves partial artifacts for inspection; it never reports success or deletes.
const std = @import("std");
const fixture = @import("sme-optional-resident-owner-fixture");
pub fn main(init: std.process.Init) !void {
    var args = try std.process.Args.Iterator.initAllocator(init.minimal.args, init.gpa);
    defer args.deinit();
    _ = args.next();
    if (args.next() != null) return error.UnexpectedArgument;
    var built = try fixture.build(init.gpa);
    defer built.deinit();
    var sha: [32]u8 = undefined;
    // Hash actual decoded bank bytes, NOT their hexadecimal representation.
    std.crypto.hash.sha2.Sha256.hash(built.bytes, &sha, .{});
    const hex = try init.gpa.alloc(u8, try std.math.mul(usize, built.bytes.len, 2));
    defer init.gpa.free(hex);
    const digits = "0123456789abcdef";
    for (built.bytes, 0..) |byte, i| {
        hex[2 * i] = digits[byte >> 4];
        hex[2 * i + 1] = digits[byte & 15];
    }
    var json: std.Io.Writer.Allocating = .init(init.gpa);
    defer json.deinit();
    try std.json.Stringify.value(.{
        .schema = @as(u32, 1),
        .bank_sha256 = sha,
        .content_hash = built.content_hash,
        .platform = built.platform,
        .profile = built.profile,
    }, .{ .whitespace = .indent_2 }, &json.writer);
    try json.writer.writeByte('\n');
    const bank_file = try std.Io.Dir.cwd().createFile(init.io, "tests/fixtures/sme/public-runtime/optional-bank.hex", .{ .exclusive = true });
    defer bank_file.close(init.io);
    const contract_file = try std.Io.Dir.cwd().createFile(init.io, "tests/fixtures/sme/public-runtime/optional-contract.json", .{ .exclusive = true });
    defer contract_file.close(init.io);
    try bank_file.writeStreamingAll(init.io, hex);
    try contract_file.writeStreamingAll(init.io, json.written());
    std.debug.print("sme-public-optional-bank-generate: PASS\n", .{});
}

//! Host-only real authored fixture producer; never imported by the installed consumer.
//! Source commit is a caller claim, not self-authentication. The lead binds Git,
//! source, ELF and output artifacts externally. Existing seven assets are read-only.
const std = @import("std");
const fixture = @import("sme-optional-resident-owner-fixture");
const Contract = struct {
    schema: u32,
    bank_sha256: [32]u8,
    content_hash: [32]u8,
    platform: @FieldType(fixture.Built, "platform"),
    profile: @FieldType(fixture.Built, "profile"),
};
fn require(ok: bool) !void {
    if (!ok) return error.StageAssetContractMismatch;
}
fn validHex(value: []const u8, length: usize) !void {
    try require(value.len == length);
    for (value) |c| try require((c >= '0' and c <= '9') or (c >= 'a' and c <= 'f'));
}
fn sha(bytes: []const u8) [32]u8 {
    var result: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &result, .{});
    return result;
}
pub fn main(init: std.process.Init) !void {
    const a = init.gpa;
    var args = try std.process.Args.Iterator.initAllocator(init.minimal.args, a);
    defer args.deinit();
    _ = args.next();
    var commit: ?[]const u8 = null;
    var fixture_hash: ?[]const u8 = null;
    while (args.next()) |flag| {
        const value = args.next() orelse return error.MissingArgumentValue;
        if (std.mem.eql(u8, flag, "--source-commit")) {
            if (commit != null) return error.DuplicateArgument;
            try validHex(value, 40);
            commit = value;
        } else if (std.mem.eql(u8, flag, "--fixture-sha256")) {
            if (fixture_hash != null) return error.DuplicateArgument;
            try validHex(value, 64);
            fixture_hash = value;
        } else return error.UnexpectedArgument;
    }
    const source_commit_claim = commit orelse return error.MissingSourceCommit;
    const fixture_claim = fixture_hash orelse return error.MissingFixtureHash;
    const source = try std.Io.Dir.cwd().readFileAlloc(init.io, "tests/fixtures/sme/optional-resident-owner/fixture.zig", a, .limited(1024 * 1024));
    defer a.free(source);
    var claimed_sha: [32]u8 = undefined;
    _ = try std.fmt.hexToBytes(&claimed_sha, fixture_claim);
    try require(std.meta.eql(claimed_sha, sha(source)));
    const existing_hex = try std.Io.Dir.cwd().readFileAlloc(init.io, "tests/fixtures/sme/public-runtime/optional-bank.hex", a, .limited(8 * 1024 * 1024));
    defer a.free(existing_hex);
    try require(existing_hex.len % 2 == 0);
    const existing = try a.alloc(u8, existing_hex.len / 2);
    defer a.free(existing);
    _ = try std.fmt.hexToBytes(existing, existing_hex);
    const contract_bytes = try std.Io.Dir.cwd().readFileAlloc(init.io, "tests/fixtures/sme/public-runtime/optional-contract.json", a, .limited(64 * 1024));
    defer a.free(contract_bytes);
    const parsed = try std.json.parseFromSlice(Contract, a, contract_bytes, .{ .ignore_unknown_fields = false });
    defer parsed.deinit();
    const contract = parsed.value;
    var optional = try fixture.build(a);
    defer optional.deinit();
    var plain = try fixture.buildPlain(a);
    defer plain.deinit();
    // Exact bytes, not merely a matching label; no old asset is rewritten.
    try require(std.mem.eql(u8, existing, optional.bytes));
    try require(contract.schema == 1 and std.meta.eql(contract.bank_sha256, sha(optional.bytes)));
    try require(std.meta.eql(contract.content_hash, optional.content_hash));
    try require(std.meta.eql(contract.platform, optional.platform) and std.meta.eql(contract.profile, optional.profile));
    try require(std.meta.eql(plain.platform, optional.platform) and std.meta.eql(plain.profile, optional.profile));
    try require(!std.meta.eql(plain.content_hash, optional.content_hash));
    if (plain.bytes.len > 4 * 1024 * 1024) return error.BankTooLarge;
    const hex = try a.alloc(u8, try std.math.mul(usize, plain.bytes.len, 2));
    defer a.free(hex);
    const digits = "0123456789abcdef";
    for (plain.bytes, 0..) |byte, i| {
        hex[2 * i] = digits[byte >> 4];
        hex[2 * i + 1] = digits[byte & 15];
    }
    var json: std.Io.Writer.Allocating = .init(a);
    defer json.deinit();
    try std.json.Stringify.value(.{
        .schema = @as(u32, 1),
        .source_commit_claim = source_commit_claim,
        .fixture_sha256 = fixture_claim,
        .plain_bank_sha256 = sha(plain.bytes),
        .optional_bank_sha256 = sha(optional.bytes),
        .plain_content_hash = plain.content_hash,
        .optional_content_hash = optional.content_hash,
    }, .{ .whitespace = .indent_2 }, &json.writer);
    try json.writer.writeByte('\n');
    // Exclusive creation. Partial new artifacts remain on any later error;
    // failure never erases evidence or reports success.
    const bank_file = try std.Io.Dir.cwd().createFile(init.io, "tests/fixtures/sme/public-runtime/stage-plain-bank.hex", .{ .exclusive = true });
    defer bank_file.close(init.io);
    const provenance_file = try std.Io.Dir.cwd().createFile(init.io, "tests/fixtures/sme/public-runtime/STAGE-PROVENANCE.json", .{ .exclusive = true });
    defer provenance_file.close(init.io);
    try bank_file.writeStreamingAll(init.io, hex);
    try provenance_file.writeStreamingAll(init.io, json.written());
    std.debug.print("sme-public-resident-stage-bank-generate: PASS\n", .{});
}

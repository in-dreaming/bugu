//! Host-only genuine compiler fixture. Installed consumer imports neither it nor fixtures.
//! Git/source/ELF provenance is externally bound by the integrator. Commit is a caller claim.
//! Only four new graph-stage assets are exclusively created; original eight examples stay intact.
const std = @import("std");
const fixture = @import("sme-resident-graph-stage-fixture");
fn require(ok: bool) !void {
    if (!ok) return error.GraphStageAssetContractMismatch;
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
fn encodeHex(a: std.mem.Allocator, bytes: []const u8) ![]u8 {
    if (bytes.len == 0 or bytes.len > 4 * 1024 * 1024) return error.BankSizeOutOfRange;
    const result = try a.alloc(u8, try std.math.mul(usize, bytes.len, 2));
    const digits = "0123456789abcdef";
    for (bytes, 0..) |byte, i| {
        result[2 * i] = digits[byte >> 4];
        result[2 * i + 1] = digits[byte & 15];
    }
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
    const source = try std.Io.Dir.cwd().readFileAlloc(init.io, "tests/fixtures/sme/resident-graph-stage/fixture.zig", a, .limited(1024 * 1024));
    defer a.free(source);
    var claimed_sha: [32]u8 = undefined;
    _ = try std.fmt.hexToBytes(&claimed_sha, fixture_claim);
    try require(std.meta.eql(claimed_sha, sha(source)));

    var plain = try fixture.buildPlain(a);
    defer plain.deinit();
    var graph = try fixture.buildGraph(a, false); // Fixed zero attack/hold/release; not a new preset.
    defer graph.deinit();
    try require(plain.source_reads >= 5 and graph.source_reads >= 5);
    try require(plain.graph_profile == null and graph.graph_profile != null);
    try require(std.meta.eql(plain.platform, graph.platform) and std.meta.eql(plain.profile, graph.profile));
    try require(!std.meta.eql(plain.content_hash, graph.content_hash));
    try require(!std.mem.eql(u8, plain.bytes, graph.bytes));
    try graph.graph_profile.?.validate();
    // Each fixture build already performs real admitWithPlatform and full bank
    // decode/capability validation. These sidecar fields never bypass that path.
    const max_stingers: u16 = 4;
    const plain_hex = try encodeHex(a, plain.bytes);
    defer a.free(plain_hex);
    const graph_hex = try encodeHex(a, graph.bytes);
    defer a.free(graph_hex);
    var contract: std.Io.Writer.Allocating = .init(a);
    defer contract.deinit();
    try std.json.Stringify.value(.{
        .schema = @as(u32, 1),
        .plain_bank_sha256 = sha(plain.bytes),
        .graph_bank_sha256 = sha(graph.bytes),
        .plain_content_hash = plain.content_hash,
        .graph_content_hash = graph.content_hash,
        .platform = plain.platform,
        .profile = plain.profile,
        .graph_profile = graph.graph_profile.?,
        .max_stingers = max_stingers,
    }, .{ .whitespace = .indent_2 }, &contract.writer);
    try contract.writer.writeByte('\n');
    var provenance: std.Io.Writer.Allocating = .init(a);
    defer provenance.deinit();
    try std.json.Stringify.value(.{
        .schema = @as(u32, 1),
        .source_commit_claim = source_commit_claim,
        .fixture_sha256 = fixture_claim,
        .plain_bank_sha256 = sha(plain.bytes),
        .graph_bank_sha256 = sha(graph.bytes),
        .plain_content_hash = plain.content_hash,
        .graph_content_hash = graph.content_hash,
    }, .{ .whitespace = .indent_2 }, &provenance.writer);
    try provenance.writer.writeByte('\n');

    // Later failures leave partial NEW artifacts as evidence. No replacement,
    // deletion, success marker or rewriting original assets on any failure.
    const plain_file = try std.Io.Dir.cwd().createFile(init.io, "tests/fixtures/sme/public-runtime/graph-stage-plain-bank.hex", .{ .exclusive = true });
    defer plain_file.close(init.io);
    const graph_file = try std.Io.Dir.cwd().createFile(init.io, "tests/fixtures/sme/public-runtime/graph-stage-bank.hex", .{ .exclusive = true });
    defer graph_file.close(init.io);
    const contract_file = try std.Io.Dir.cwd().createFile(init.io, "tests/fixtures/sme/public-runtime/graph-stage-contract.json", .{ .exclusive = true });
    defer contract_file.close(init.io);
    const provenance_file = try std.Io.Dir.cwd().createFile(init.io, "tests/fixtures/sme/public-runtime/GRAPH-STAGE-PROVENANCE.json", .{ .exclusive = true });
    defer provenance_file.close(init.io);
    try plain_file.writeStreamingAll(init.io, plain_hex);
    try graph_file.writeStreamingAll(init.io, graph_hex);
    try contract_file.writeStreamingAll(init.io, contract.written());
    try provenance_file.writeStreamingAll(init.io, provenance.written());
    std.debug.print("sme-public-resident-graph-stage-bank-generate: PASS\n", .{});
}

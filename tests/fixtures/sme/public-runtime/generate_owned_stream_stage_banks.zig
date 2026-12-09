//! Host-only genuine compiler/codec producer. Never constructs or executes a
//! runtime SourceProvider, Service, Worker, facade or renderer. No asset exists until run.
//! Commit/tree claims require external git/ELF custody verification; local source
//! hashes are checked here. Exactly four NEW outputs, no replacement or cleanup.
const std = @import("std");
const fixture = @import("sme-owned-stream-stage-fixture");
const bank = @import("sme-bank");
const generator_path = "tests/fixtures/sme/public-runtime/generate_owned_stream_stage_banks.zig";
const fixture_path = "tests/fixtures/sme/owned_stream_stage/fixture.zig";
const oracle_frames: usize = 8192;
fn require(ok: bool) !void {
    if (!ok) return error.OwnedStreamStageAssetContractMismatch;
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
    if (bytes.len == 0 or bytes.len > 16 * 1024 * 1024) return error.BankSizeOutOfRange;
    const result = try a.alloc(u8, try std.math.mul(usize, bytes.len, 2));
    const digits = "0123456789abcdef";
    for (bytes, 0..) |byte, i| {
        result[2 * i] = digits[byte >> 4];
        result[2 * i + 1] = digits[byte & 15];
    }
    return result;
}
fn checkSource(init: std.process.Init, path: []const u8, claimed: []const u8) !void {
    const source = try std.Io.Dir.cwd().readFileAlloc(init.io, path, init.gpa, .limited(1024 * 1024));
    defer init.gpa.free(source);
    var claimed_sha: [32]u8 = undefined;
    _ = try std.fmt.hexToBytes(&claimed_sha, claimed);
    try require(std.meta.eql(claimed_sha, sha(source)));
}
pub fn main(init: std.process.Init) !void {
    const a = init.gpa;
    var args = try std.process.Args.Iterator.initAllocator(init.minimal.args, a);
    defer args.deinit();
    _ = args.next();
    var commit: ?[]const u8 = null;
    var tree: ?[]const u8 = null;
    var fixture_hash: ?[]const u8 = null;
    var generator_hash: ?[]const u8 = null;
    while (args.next()) |flag| {
        const value = args.next() orelse return error.MissingArgumentValue;
        if (std.mem.eql(u8, flag, "--source-commit")) {
            if (commit != null) return error.DuplicateArgument;
            try validHex(value, 40);
            commit = value;
        } else if (std.mem.eql(u8, flag, "--source-tree")) {
            if (tree != null) return error.DuplicateArgument;
            try validHex(value, 40);
            tree = value;
        } else if (std.mem.eql(u8, flag, "--fixture-sha256")) {
            if (fixture_hash != null) return error.DuplicateArgument;
            try validHex(value, 64);
            fixture_hash = value;
        } else if (std.mem.eql(u8, flag, "--generator-sha256")) {
            if (generator_hash != null) return error.DuplicateArgument;
            try validHex(value, 64);
            generator_hash = value;
        } else return error.UnexpectedArgument;
    }
    const source_commit_claim = commit orelse return error.MissingSourceCommit;
    const source_tree_claim = tree orelse return error.MissingSourceTree;
    const fixture_claim = fixture_hash orelse return error.MissingFixtureHash;
    const generator_claim = generator_hash orelse return error.MissingGeneratorHash;
    try checkSource(init, fixture_path, fixture_claim);
    try checkSource(init, generator_path, generator_claim);

    const plain = try fixture.buildPlain(a);
    defer a.free(plain);
    const stream = try fixture.buildStream(a);
    defer a.free(stream);
    var plain_bank = try bank.MusicBank.load(a, plain);
    defer plain_bank.deinit();
    var stream_bank = try bank.MusicBank.load(a, stream);
    defer stream_bank.deinit();
    const plain_admission = try fixture.admissionFromBank(a, plain);
    const stream_admission = try fixture.admissionFromBank(a, stream);
    try require(std.meta.eql(plain_admission, stream_admission));
    try require(!std.meta.eql(plain_bank.content_hash, stream_bank.content_hash));
    try require(!std.mem.eql(u8, plain, stream));
    // Fixture builds validate the exact authored four direct required tracks,
    // no optional/graph, platform and real encoding. Check identity again here
    // before projecting fields consumed by a public-only downstream program.
    try require(fixture.source_frames == 384000 and fixture.sample_rate == 48000 and fixture.stem_count == 4);
    for ([_]*const bank.MusicBank{ &plain_bank, &stream_bank }) |loaded| {
        try require(loaded.tables.states.len == 1 and loaded.tables.segments.len == 1);
        try require(loaded.tables.sounds.len == 4 and loaded.tables.layers.len == 4);
        try require(loaded.tables.states[0].key.id == (bank.schema.music.hashName("owned-stream-state") catch unreachable));
        try require(loaded.tables.segments[0].key.id == fixture.segment_id);
        for (loaded.tables.sounds, 0..) |sound, i| try require(sound.key.id == fixture.sound_ids[i]);
    }
    // Decode full genuine encoded sources independently of runtime rendering;
    // export only bounded mono windows. No rendered output becomes an oracle.
    var plain_oracle = try fixture.Oracle.init(a, plain);
    defer plain_oracle.deinit();
    var stream_oracle = try fixture.Oracle.init(a, stream);
    defer stream_oracle.deinit();
    var plain_stems: [4][]const f32 = undefined;
    var stream_stems: [4][]const f32 = undefined;
    for (0..4) |i| {
        try require(plain_oracle.samples[i].len >= oracle_frames and stream_oracle.samples[i].len >= oracle_frames);
        plain_stems[i] = plain_oracle.samples[i][0..oracle_frames];
        stream_stems[i] = stream_oracle.samples[i][0..oracle_frames];
    }
    const plain_hex = try encodeHex(a, plain);
    defer a.free(plain_hex);
    const stream_hex = try encodeHex(a, stream);
    defer a.free(stream_hex);
    var contract: std.Io.Writer.Allocating = .init(a);
    defer contract.deinit();
    try std.json.Stringify.value(.{
        .schema = @as(u32, 1),
        .plain_bank_sha256 = sha(plain),
        .stream_bank_sha256 = sha(stream),
        .plain_content_hash = plain_bank.content_hash,
        .stream_content_hash = stream_bank.content_hash,
        .platform = plain_admission.platform,
        .profile = plain_admission.voice,
        .oracle_start_frame = @as(u64, 0),
        .oracle_frames = oracle_frames,
        .plain_stems = plain_stems,
        .stream_stems = stream_stems,
        .source_frames = fixture.source_frames,
        .sample_rate = fixture.sample_rate,
        .stem_count = fixture.stem_count,
        .quantum = @as(u32, 256),
        .state_id = bank.schema.music.hashName("owned-stream-state") catch unreachable,
        .segment_id = fixture.segment_id,
        .sound_ids = fixture.sound_ids,
        .event_id = @as(u64, 17),
        .sfx_frames = @as(u32, 127),
        .pcm_tolerance = @as(f32, 0.00002),
    }, .{ .whitespace = .indent_2 }, &contract.writer);
    try contract.writer.writeByte('\n');
    var provenance: std.Io.Writer.Allocating = .init(a);
    defer provenance.deinit();
    try std.json.Stringify.value(.{
        .schema = @as(u32, 1),
        .source_commit_claim = source_commit_claim,
        .source_tree_claim = source_tree_claim,
        .fixture_sha256 = fixture_claim,
        .generator_sha256 = generator_claim,
        .plain_bank_sha256 = sha(plain),
        .stream_bank_sha256 = sha(stream),
        .plain_content_hash = plain_bank.content_hash,
        .stream_content_hash = stream_bank.content_hash,
        .contract_sha256 = sha(contract.written()),
    }, .{ .whitespace = .indent_2 }, &provenance.writer);
    try provenance.writer.writeByte('\n');
    // Any create/write failure leaves partial NEW evidence, never deletes,
    // replaces or emits success. Existing nine profiles' assets are untouched.
    const plain_file = try std.Io.Dir.cwd().createFile(init.io, "tests/fixtures/sme/public-runtime/owned-stream-stage-plain-bank.hex", .{ .exclusive = true });
    defer plain_file.close(init.io);
    const stream_file = try std.Io.Dir.cwd().createFile(init.io, "tests/fixtures/sme/public-runtime/owned-stream-stage-stream-bank.hex", .{ .exclusive = true });
    defer stream_file.close(init.io);
    const contract_file = try std.Io.Dir.cwd().createFile(init.io, "tests/fixtures/sme/public-runtime/owned-stream-stage-contract.json", .{ .exclusive = true });
    defer contract_file.close(init.io);
    const provenance_file = try std.Io.Dir.cwd().createFile(init.io, "tests/fixtures/sme/public-runtime/OWNED-STREAM-STAGE-PROVENANCE.json", .{ .exclusive = true });
    defer provenance_file.close(init.io);
    try plain_file.writeStreamingAll(init.io, plain_hex);
    try stream_file.writeStreamingAll(init.io, stream_hex);
    try contract_file.writeStreamingAll(init.io, contract.written());
    try provenance_file.writeStreamingAll(init.io, provenance.written());
    std.debug.print("sme-public-owned-stream-stage-bank-generate: PASS\n", .{});
}

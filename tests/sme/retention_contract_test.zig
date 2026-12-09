const std = @import("std");
const music = @import("music");
const r = @import("sme-reload-contract").retention;
const profile = r.GenerationRetentionProfile{ .history_capacity = 3, .rollback_retention = 2, .max_retained_bytes = 10000, .max_retained_leases = 20 };
fn generation(id: u64) music.AssetGeneration { return @enumFromInt(id); }
fn facts(id: u64, bytes: u64) r.GenerationFacts {
    var hash: [32]u8 = @splat(0);
    std.mem.writeInt(u64, hash[0..8], id, .little);
    return .{ .generation = generation(id), .build_id = id, .content_hash = hash, .retained_bytes = bytes };
}
fn rehash(bytes: []u8) void {
    @memset(bytes[48..80], 0);
    var hash: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &hash, .{});
    @memcpy(bytes[48..80], &hash);
}
const golden_hex = "4255475552455431010000005000000003000000020000001027000000000000140000000000000001000000000000005ca1da246c1b5dc6e17ab7a03aba23c13aac9d907a524cd3e59bbb54ac0018c9";

test "GenerationRetentionProfile pins exact endian wire and independent SHA256 golden" {
    var golden: [80]u8 = undefined;
    _ = try std.fmt.hexToBytes(&golden, golden_hex);
    const bytes = try profile.encode();
    try std.testing.expectEqualSlices(u8, &golden, &bytes);
    try std.testing.expectEqualDeep(profile, try r.GenerationRetentionProfile.decode(&bytes));
    try std.testing.expectEqualSlices(u8, golden[48..80], &(try profile.contentHash()));
    var other = profile;
    other.max_retained_leases += 1;
    try std.testing.expect(!std.mem.eql(u8, &(try profile.contentHash()), &(try other.contentHash())));
}

test "GenerationRetentionProfile rejects unsupported versions policy capacities and malformed bytes" {
    var p = profile; p.schema_version = 2;
    try std.testing.expectError(error.UnknownVersion, p.validate());
    p = profile; p.history_capacity = 65;
    try std.testing.expectError(error.InvalidProfile, p.validate());
    p = profile; p.rollback_retention = 4;
    try std.testing.expectError(error.InvalidProfile, p.validate());
    p = profile; p.eviction_order = @enumFromInt(2);
    try std.testing.expectError(error.InvalidProfile, p.validate());
    inline for (.{ "max_retained_bytes", "max_retained_leases" }) |field| {
        p = profile; @field(p, field) = 0;
        try std.testing.expectError(error.InvalidProfile, p.validate());
    }
    var bytes = try profile.encode();
    bytes[40] = 2; rehash(&bytes);
    try std.testing.expectError(error.InvalidProfile, r.GenerationRetentionProfile.decode(&bytes));
    bytes = try profile.encode(); bytes[10] = 1; rehash(&bytes);
    try std.testing.expectError(error.NonCanonicalEncoding, r.GenerationRetentionProfile.decode(&bytes));
    bytes = try profile.encode(); bytes[42] = 1; rehash(&bytes);
    try std.testing.expectError(error.NonCanonicalEncoding, r.GenerationRetentionProfile.decode(&bytes));
    bytes = try profile.encode(); bytes[24] ^= 1;
    try std.testing.expectError(error.HashMismatch, r.GenerationRetentionProfile.decode(&bytes));
    bytes = try profile.encode();
    for (0..80) |len| try std.testing.expectError(error.InvalidLength, r.GenerationRetentionProfile.decode(bytes[0..len]));
    var trailing: [81]u8 = @splat(0); @memcpy(trailing[0..80], &bytes);
    try std.testing.expectError(error.InvalidLength, r.GenerationRetentionProfile.decode(&trailing));
}

test "retention counts active candidate and all ten lease owner categories exactly once" {
    var active = facts(2, 200);
    inline for (@typeInfo(r.LeaseCounts).@"struct".fields) |field| @field(active.leases, field.name) = 1;
    var candidate = facts(3, 300);
    candidate.leases = .{ .control_plan = 1, .voice = 2 };
    var old = facts(1, 100); old.leases.stream_job = 1;
    const result = try r.plan(profile, .{ .active_generation = generation(2), .generations = &.{ active, old } }, candidate);
    try std.testing.expectEqual(r.Totals{ .generations = 3, .history = 2, .bytes = 600, .leases = 14 }, result.totals);
    try std.testing.expectEqual(@as(usize, 0), result.eviction_count);
    try std.testing.expectEqual(generation(3), result.candidate_generation.?);
    try std.testing.expectEqual(@as(u64, 10), try active.leases.total());
}

test "retention oldest first eviction is independent of input order and protects rollback reserve" {
    var p = profile; p.history_capacity = 2;
    const ordered = [_]r.GenerationFacts{facts(1,100),facts(2,200),facts(3,300),facts(4,400)};
    const shuffled = [_]r.GenerationFacts{ordered[2],ordered[0],ordered[3],ordered[1]};
    const first = try r.plan(p, .{ .active_generation = generation(4), .generations = &ordered }, facts(5,500));
    const second = try r.plan(p, .{ .active_generation = generation(4), .generations = &shuffled }, facts(5,500));
    try std.testing.expectEqualDeep(first, second);
    try std.testing.expectEqualSlices(music.AssetGeneration, &.{generation(1),generation(2)}, first.evictionSlice());
    try std.testing.expectEqual(r.Totals{ .generations = 3, .history = 2, .bytes = 1200, .leases = 0 }, first.totals);
    // Capacity already fits: unleased histories are not opportunistically freed.
    p.history_capacity = 4;
    const keep = try r.plan(p, .{ .active_generation = generation(4), .generations = &ordered }, facts(5,500));
    try std.testing.expectEqual(@as(usize, 0), keep.eviction_count);
}

test "retention evicts for bytes and never invents time based expiry" {
    var p = profile; p.rollback_retention = 1; p.max_retained_bytes = 700;
    const input = [_]r.GenerationFacts{facts(1,500),facts(2,200),facts(3,300)};
    const result = try r.plan(p, .{ .active_generation = generation(3), .generations = &input }, facts(4,400));
    try std.testing.expectEqualSlices(music.AssetGeneration, &.{generation(1),generation(2)}, result.evictionSlice());
    try std.testing.expectEqual(@as(u64, 700), result.totals.bytes);
}

test "retention rejects insufficient history bytes and leases before any caller fact changes" {
    var entries = [_]r.GenerationFacts{facts(1,100),facts(2,200)};
    entries[0].leases.voice = 1;
    const before = entries;
    var p = profile; p.history_capacity = 1; p.rollback_retention = 1;
    const snapshot = r.Snapshot{ .active_generation = generation(2), .generations = &entries };
    try std.testing.expectError(error.HistoryCapacityExceeded, r.plan(p, snapshot, facts(3,300)));
    p = profile; p.max_retained_bytes = 599;
    try std.testing.expectError(error.ByteCapacityExceeded, r.plan(p, snapshot, facts(3,300)));
    p = profile; p.max_retained_leases = 1;
    var candidate = facts(3,300); candidate.leases.acquired_snapshot_block = 1;
    try std.testing.expectError(error.LeaseCapacityExceeded, r.plan(p, snapshot, candidate));
    try std.testing.expectEqualDeep(before, entries);
}

test "retention every nonzero lease category prevents eviction" {
    var p = profile; p.history_capacity = 1; p.rollback_retention = 1;
    inline for (@typeInfo(r.LeaseCounts).@"struct".fields) |field| {
        var old = facts(1,100); @field(old.leases, field.name) = 1;
        const entries = [_]r.GenerationFacts{old,facts(2,200)};
        try std.testing.expectError(error.HistoryCapacityExceeded, r.plan(p, .{ .active_generation = generation(2), .generations = &entries }, facts(3,300)));
    }
}

test "retention skips leased oldest entries and never evicts prior active during prepare" {
    var p = profile; p.history_capacity = 2; p.rollback_retention = 1;
    var entries = [_]r.GenerationFacts{facts(1,100),facts(2,200),facts(3,300)};
    entries[0].leases.capture_restore = 1;
    const result = try r.plan(p, .{ .active_generation = generation(3), .generations = &entries }, facts(4,400));
    try std.testing.expectEqualSlices(music.AssetGeneration, &.{generation(2)}, result.evictionSlice());
    p.history_capacity = 0; p.rollback_retention = 0;
    try std.testing.expectError(error.HistoryCapacityExceeded, r.plan(p, .{ .active_generation = generation(3), .generations = entries[2..3] }, facts(4,400)));
}

test "retention rollback reserve is the newest generations including prior active" {
    var p = profile; p.max_retained_bytes = 899; p.history_capacity = 3; p.rollback_retention = 2;
    const entries = [_]r.GenerationFacts{facts(1,100),facts(2,200),facts(3,300)};
    try std.testing.expectError(error.ByteCapacityExceeded, r.plan(p, .{ .active_generation = generation(3), .generations = &entries }, facts(4,400)));
    p.max_retained_bytes = 900;
    const result = try r.plan(p, .{ .active_generation = generation(3), .generations = &entries }, facts(4,400));
    try std.testing.expectEqualSlices(music.AssetGeneration, &.{generation(1)}, result.evictionSlice());
}

test "retention rejects invalid duplicate future and missing active generation facts" {
    const active = facts(2,200);
    try std.testing.expectError(error.InvalidSnapshot, r.plan(profile, .{ .active_generation = generation(2), .generations = &.{} }, facts(3,300)));
    try std.testing.expectError(error.InvalidSnapshot, r.plan(profile, .{ .active_generation = .invalid, .generations = &.{active} }, facts(3,300)));
    try std.testing.expectError(error.InvalidSnapshot, r.plan(profile, .{ .active_generation = generation(2), .generations = &.{facts(1,100)} }, facts(3,300)));
    try std.testing.expectError(error.DuplicateGeneration, r.plan(profile, .{ .active_generation = generation(2), .generations = &.{active,active} }, facts(3,300)));
    try std.testing.expectError(error.NonMonotonicGeneration, r.plan(profile, .{ .active_generation = generation(2), .generations = &.{active,facts(3,100)} }, facts(4,300)));
    const snapshot = r.Snapshot{ .active_generation = generation(2), .generations = &.{active} };
    var candidate = facts(3,300); candidate.generation = generation(2);
    try std.testing.expectError(error.NonMonotonicGeneration, r.plan(profile, snapshot, candidate));
    candidate = facts(3,300); candidate.generation = .invalid;
    try std.testing.expectError(error.InvalidIdentity, r.plan(profile, snapshot, candidate));
    candidate = facts(3,300); candidate.build_id = 0;
    try std.testing.expectError(error.InvalidIdentity, r.plan(profile, snapshot, candidate));
    candidate = facts(3,300); candidate.content_hash = @splat(0);
    try std.testing.expectError(error.InvalidIdentity, r.plan(profile, snapshot, candidate));
    candidate = facts(3,300); candidate.retained_bytes = 0;
    try std.testing.expectError(error.InvalidIdentity, r.plan(profile, snapshot, candidate));
    const many = [_]r.GenerationFacts{active} ** (r.max_snapshot_generations + 1);
    try std.testing.expectError(error.InvalidSnapshot, r.plan(profile, .{ .active_generation = generation(2), .generations = &many }, facts(3,300)));
}

test "retention same content does not create generation reserve bytes or evict history" {
    var p = profile; p.history_capacity = 1; p.rollback_retention = 1; p.max_retained_bytes = 300; p.max_retained_leases = 1;
    var active = facts(2,200); active.leases.voice = 1;
    const snapshot = r.Snapshot{ .active_generation = generation(2), .generations = &.{facts(1,100),active} };
    var redundant = active; redundant.generation = generation(99); redundant.retained_bytes = 100000; redundant.leases.voice = 100;
    const result = try r.plan(p, snapshot, redundant);
    try std.testing.expectEqual(.same_content, result.outcome);
    try std.testing.expectEqual(@as(?music.AssetGeneration, null), result.candidate_generation);
    try std.testing.expectEqual(@as(usize, 0), result.eviction_count);
    try std.testing.expectEqual(r.Totals{ .generations = 2, .history = 1, .bytes = 300, .leases = 1 }, result.totals);
    p.max_retained_bytes = 299;
    try std.testing.expectError(error.ByteCapacityExceeded, r.plan(p, snapshot, redundant));
}

test "retention rollback reuses build content under a fresh monotonic identity only" {
    const old = facts(1,100);
    const snapshot = r.Snapshot{ .active_generation = generation(2), .generations = &.{old,facts(2,200)} };
    try std.testing.expectError(error.NonMonotonicGeneration, r.plan(profile, snapshot, old));
    var rollback = old; rollback.generation = generation(3); rollback.leases.control_plan = 1;
    const result = try r.plan(profile, snapshot, rollback);
    try std.testing.expectEqual(generation(3), result.candidate_generation.?);
    try std.testing.expectEqual(@as(u64, 400), result.totals.bytes);
    rollback.content_hash[31] = 1;
    try std.testing.expectError(error.InvalidIdentity, r.plan(profile, snapshot, rollback));
    rollback = old; rollback.generation = generation(3); rollback.build_id = 4;
    try std.testing.expectError(error.InvalidIdentity, r.plan(profile, snapshot, rollback));
}

test "retention catches per category aggregate snapshot and candidate addition overflow" {
    const max = std.math.maxInt(u64);
    var leases = r.LeaseCounts{ .voice = max, .stream_job = 1 };
    try std.testing.expectError(error.ArithmeticOverflow, leases.total());
    var p = profile; p.max_retained_bytes = max; p.max_retained_leases = max;
    const big = facts(2,max);
    try std.testing.expectError(error.ArithmeticOverflow, r.plan(p, .{ .active_generation = generation(2), .generations = &.{big} }, facts(3,1)));
    try std.testing.expectError(error.ArithmeticOverflow, r.plan(p, .{ .active_generation = generation(2), .generations = &.{facts(1,1),big} }, facts(3,1)));
    var active = facts(2,1); active.leases.voice = max;
    var candidate = facts(3,1); candidate.leases.stream_job = 1;
    try std.testing.expectError(error.ArithmeticOverflow, r.plan(p, .{ .active_generation = generation(2), .generations = &.{active} }, candidate));
    var old = facts(1,1); old.leases.stream_ring_cache = 1;
    try std.testing.expectError(error.ArithmeticOverflow, r.plan(p, .{ .active_generation = generation(2), .generations = &.{old,active} }, facts(3,1)));
}

test "retention hard history bound handles all slots with deterministic oldest eviction" {
    var entries: [r.max_snapshot_generations]r.GenerationFacts = undefined;
    for (&entries, 1..) |*entry,id| entry.* = facts(id,1);
    const p = r.GenerationRetentionProfile{ .history_capacity = 64, .rollback_retention = 1, .max_retained_bytes = 65, .max_retained_leases = 1 };
    const result = try r.plan(p, .{ .active_generation = generation(65), .generations = &entries }, facts(66,1));
    try std.testing.expectEqualSlices(music.AssetGeneration, &.{generation(1)}, result.evictionSlice());
    try std.testing.expectEqual(@as(usize,65), result.totals.generations);
}

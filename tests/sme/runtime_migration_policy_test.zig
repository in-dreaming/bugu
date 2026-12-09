const std = @import("std");
const music = @import("music");
const model = @import("sme-generation-admission");
const m = model.contracts.migration;
const p = model.policy;
const a = std.testing.allocator;
const Id = music.SegmentSelectorId;
fn id(n: u64) Id { return @enumFromInt(n); }
const from_ids = [_]Id{ id(5), id(6) };
const to_ids = [_]Id{ id(15), id(16) };
const source = [_]p.Selector{ .{ .id = id(5), .stochastic = true }, .{ .id = id(6), .stochastic = true } };
const target = [_]p.Selector{ .{ .id = id(15), .stochastic = true }, .{ .id = id(16), .stochastic = true } };
const catalogs = p.Catalogs{ .source = &source, .target = &target };
const context = m.ValidationContext{ .from_build_id = 101, .to_build_id = 202, .source = .{ .selectors = &from_ids }, .target = .{ .selectors = &to_ids }, .required = .{ .selectors = &from_ids } };
const mappings = [_]m.SelectorMapping{ .{ .from = id(5), .to = id(15) }, .{ .from = id(6), .to = id(16) } };
const entries = [_]p.Entry{ .{ .from = id(5), .to = id(15), .policy = .preserve_epoch }, .{ .from = id(6), .to = id(16), .policy = .reset_epoch } };
fn mapValue() !m.MigrationMapV1 { return m.MigrationMapV1.init(a, .{ .from_build_id = 101, .to_build_id = 202, .required_capabilities = 12, .history_policy = .remap_exact, .selectors = &mappings }, context); }
fn description(map: *const m.MigrationMapV1) p.Description { return .{ .from_build_id = 101, .to_build_id = 202, .map_hash = map.content_hash, .required_capabilities = 3, .entries = &entries }; }
fn expectInitError(err: anyerror, d: p.Description, map: *const m.MigrationMapV1, c: p.Catalogs) !void { try std.testing.expectError(err, p.RuntimeMigrationPolicyV1.init(a, d, map, context, c, null)); }
// Independent Python struct.pack/hashlib oracle for both bound map hash and all
// canonical policy bytes. This is a new extension; MigrationMapV1 is unchanged.
const golden_hex = "425547554550433101007000a000000003000000000000006500000000000000ca000000000000000d7c2e18ae67202065d70268f453ffa9a744396bc733667300a2cce25db9cee56a63f62c988fb54aceb11fc010e3cf5acb769b81a2d4d31a9b9d51a03eea3444020000000000000005000000000000000f000000000000000100000000000000060000000000000010000000000000000200000000000000";
fn golden() [160]u8 { var bytes: [160]u8 = undefined; _ = std.fmt.hexToBytes(&bytes, golden_hex) catch unreachable; return bytes; }
fn rehash(bytes: []u8) void { @memset(bytes[72..104], 0); var hash: [32]u8 = undefined; std.crypto.hash.sha2.Sha256.hash(bytes, &hash, .{}); @memcpy(bytes[72..104], &hash); }

test "R16-epoch extension owns canonical sorted entries and matches complete independent golden" {
    var map = try mapValue(); defer map.deinit();
    var input = [_]p.Entry{ entries[1], entries[0] };
    var d = description(&map); d.entries = &input;
    var policy = try p.RuntimeMigrationPolicyV1.init(a, d, &map, context, catalogs, null); defer policy.deinit();
    input[0].policy = .preserve_epoch;
    var bytes: [160]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 160), try policy.encode(&map, context, catalogs, &bytes));
    try std.testing.expectEqualSlices(u8, &golden(), &bytes);
    var decoded = try p.RuntimeMigrationPolicyV1.decode(a, &bytes, &map, context, catalogs, null); defer decoded.deinit();
    @memset(&bytes, 0);
    try std.testing.expectEqualSlices(u8, &policy.content_hash, &decoded.content_hash);
    try std.testing.expectEqual(@as(u64, 123), try decoded.epochFor(&map, context, catalogs, id(5), 123));
    try std.testing.expectEqual(@as(u64, 0), try decoded.epochFor(&map, context, catalogs, id(6), 123));
    // Seed + NEW stable ID + preserved count stays the selector architecture.
    // Preserve is not an old-ID random-identity alias.
    const algorithm = @import("sme-selector");
    var old = algorithm.randomFor(17, 5, 123);
    var renamed = algorithm.randomFor(17, 15, 123);
    try std.testing.expect(old.next() != renamed.next());
}

test "R16-epoch stochastic rename without caller policy has exact locatable diagnostic" {
    var map = try mapValue(); defer map.deinit();
    var d = description(&map); d.entries = &.{entries[0]};
    var diagnostic: p.Diagnostic = .{};
    try std.testing.expectError(error.MissingEpochPolicy, p.RuntimeMigrationPolicyV1.init(a, d, &map, context, catalogs, &diagnostic));
    try std.testing.expectEqual(id(6), diagnostic.from);
    try std.testing.expectEqual(id(16), diagnostic.to);
    try std.testing.expectEqual(@as(?usize, 1), diagnostic.source_index);
    try std.testing.expectEqual(@as(?usize, 1), diagnostic.target_index);
}

test "R16-epoch binds both exact build identities and original validated map hash" {
    var map = try mapValue(); defer map.deinit();
    inline for (.{ "from_build_id", "to_build_id" }) |field| {
        var d = description(&map); @field(d, field) += 1;
        try expectInitError(error.BuildIdMismatch, d, &map, catalogs);
    }
    var d = description(&map); d.map_hash[0] ^= 1;
    try expectInitError(error.HashMismatch, d, &map, catalogs);
    d = description(&map); map.content_hash[0] ^= 1;
    try expectInitError(error.HashMismatch, d, &map, catalogs);
}

test "R16-epoch rejects unknown schema capability and policy and missing declared capability" {
    var map = try mapValue(); defer map.deinit();
    var d = description(&map); d.schema_version += 1;
    try expectInitError(error.UnknownVersion, d, &map, catalogs);
    d = description(&map); d.required_capabilities |= 4;
    try expectInitError(error.UnsupportedCapability, d, &map, catalogs);
    d = description(&map); d.required_capabilities = 1;
    try expectInitError(error.MissingCapability, d, &map, catalogs);
    var bad = entries; bad[0].policy = @enumFromInt(99);
    d = description(&map); d.entries = &bad;
    try expectInitError(error.UnsupportedEpochPolicy, d, &map, catalogs);
}

test "R16-epoch unchanged IDs preserve existing count and reject an implicit reset override" {
    const ids = [_]Id{id(5)};
    const inventory = m.Inventory{ .selectors = &ids };
    const c = m.ValidationContext{ .from_build_id = 101, .to_build_id = 202, .source = inventory, .target = inventory, .required = inventory };
    var map = try m.MigrationMapV1.init(a, .{ .from_build_id = 101, .to_build_id = 202, .required_capabilities = 12, .history_policy = .remap_exact, .selectors = &.{.{ .from = id(5), .to = id(5) }} }, c); defer map.deinit();
    const values = [_]p.Selector{.{ .id = id(5), .stochastic = true }};
    const cat = p.Catalogs{ .source = &values, .target = &values };
    var d = p.Description{ .from_build_id = 101, .to_build_id = 202, .map_hash = map.content_hash, .required_capabilities = 0 };
    var policy = try p.RuntimeMigrationPolicyV1.init(a, d, &map, c, cat, null); defer policy.deinit();
    try std.testing.expectEqual(std.math.maxInt(u64), try policy.epochFor(&map, c, cat, id(5), std.math.maxInt(u64)));
    d.entries = &.{.{ .from = id(5), .to = id(5), .policy = .reset_epoch }}; d.required_capabilities = 2;
    try std.testing.expectError(error.UnexpectedEpochPolicy, p.RuntimeMigrationPolicyV1.init(a, d, &map, c, cat, null));
}

test "R16-epoch rejects duplicate and unrelated policies and inconsistent typed catalogs" {
    var map = try mapValue(); defer map.deinit();
    var d = description(&map); d.entries = &.{ entries[0], entries[0] };
    try expectInitError(error.DuplicateSource, d, &map, catalogs);
    d.entries = &.{ entries[0], .{ .from = id(6), .to = id(15), .policy = .reset_epoch } };
    try expectInitError(error.DuplicateTarget, d, &map, catalogs);
    d.entries = &.{ .{ .from = id(5), .to = id(16), .policy = .preserve_epoch }, .{ .from = id(6), .to = id(15), .policy = .reset_epoch } };
    try expectInitError(error.MissingRequiredMapping, d, &map, catalogs);
    try expectInitError(error.InvalidPolicyCatalog, description(&map), &map, .{ .source = source[0..1], .target = &target });
    const deterministic_source = [_]p.Selector{ .{ .id = id(5), .stochastic = false }, .{ .id = id(6), .stochastic = false } };
    const deterministic_target = [_]p.Selector{ .{ .id = id(15), .stochastic = false }, .{ .id = id(16), .stochastic = false } };
    const deterministic = p.Catalogs{ .source = &deterministic_source, .target = &deterministic_target };
    try expectInitError(error.UnexpectedEpochPolicy, description(&map), &map, deterministic);
    d = description(&map); d.entries = &.{}; d.required_capabilities = 0;
    var policy = try p.RuntimeMigrationPolicyV1.init(a, d, &map, context, deterministic, null); defer policy.deinit();
    try std.testing.expectEqual(@as(u64, 9), try policy.epochFor(&map, context, deterministic, id(5), 9));
}

test "R16-epoch decoder rejects malformed noncanonical and corrupted wire without fallback" {
    var map = try mapValue(); defer map.deinit();
    var bytes = golden();
    try std.testing.expectError(error.InvalidLength, p.RuntimeMigrationPolicyV1.decode(a, bytes[0..111], &map, context, catalogs, null));
    bytes[0] ^= 1;
    try std.testing.expectError(error.InvalidMagic, p.RuntimeMigrationPolicyV1.decode(a, &bytes, &map, context, catalogs, null));
    bytes = golden(); bytes[8] = 2;
    try std.testing.expectError(error.UnknownVersion, p.RuntimeMigrationPolicyV1.decode(a, &bytes, &map, context, catalogs, null));
    bytes = golden(); bytes[72] ^= 1;
    try std.testing.expectError(error.HashMismatch, p.RuntimeMigrationPolicyV1.decode(a, &bytes, &map, context, catalogs, null));
    bytes = golden(); bytes[130] = 1; rehash(&bytes);
    try std.testing.expectError(error.NonCanonicalEncoding, p.RuntimeMigrationPolicyV1.decode(a, &bytes, &map, context, catalogs, null));
    bytes = golden(); const row = bytes[112..136].*; @memcpy(bytes[112..136], bytes[136..160]); @memcpy(bytes[136..160], &row); rehash(&bytes);
    try std.testing.expectError(error.NonCanonicalEncoding, p.RuntimeMigrationPolicyV1.decode(a, &bytes, &map, context, catalogs, null));
    var policy = try p.RuntimeMigrationPolicyV1.init(a, description(&map), &map, context, catalogs, null); defer policy.deinit();
    var small: [159]u8 = @splat(0xa5);
    try std.testing.expectError(error.BufferTooSmall, policy.encode(&map, context, catalogs, &small));
    try std.testing.expect(std.mem.allEqual(u8, &small, 0xa5));
    @constCast(policy.description.entries)[0].policy = .reset_epoch;
    try std.testing.expectError(error.HashMismatch, policy.validateFor(&map, context, catalogs, null));
}

test "R16-epoch failed real array allocation leaves input map owned by caller" {
    var map = try mapValue(); defer map.deinit();
    var failing = std.testing.FailingAllocator.init(a, .{ .fail_index = 0 });
    try std.testing.expectError(error.OutOfMemory, p.RuntimeMigrationPolicyV1.init(failing.allocator(), description(&map), &map, context, catalogs, null));
    try map.validateFor(context);
    try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
}

test "R16-epoch maximal bounded rename catalog encodes and decodes all explicit policies" {
    const n = p.max_entries;
    const src = try a.alloc(Id, n); defer a.free(src);
    const dst = try a.alloc(Id, n); defer a.free(dst);
    const pairs = try a.alloc(m.SelectorMapping, n); defer a.free(pairs);
    const policies = try a.alloc(p.Entry, n); defer a.free(policies);
    const src_catalog = try a.alloc(p.Selector, n); defer a.free(src_catalog);
    const dst_catalog = try a.alloc(p.Selector, n); defer a.free(dst_catalog);
    for (0..n) |i| {
        src[i] = id(i + 1); dst[i] = id(n + i + 1);
        pairs[i] = .{ .from = src[i], .to = dst[i] };
        policies[i] = .{ .from = src[i], .to = dst[i], .policy = .preserve_epoch };
        src_catalog[i] = .{ .id = src[i], .stochastic = true }; dst_catalog[i] = .{ .id = dst[i], .stochastic = true };
    }
    const c = m.ValidationContext{ .from_build_id = 101, .to_build_id = 202, .source = .{ .selectors = src }, .target = .{ .selectors = dst }, .required = .{ .selectors = src } };
    const cat = p.Catalogs{ .source = src_catalog, .target = dst_catalog };
    var map = try m.MigrationMapV1.init(a, .{ .from_build_id = 101, .to_build_id = 202, .required_capabilities = 12, .history_policy = .remap_exact, .selectors = pairs }, c); defer map.deinit();
    var policy = try p.RuntimeMigrationPolicyV1.init(a, .{ .from_build_id = 101, .to_build_id = 202, .map_hash = map.content_hash, .required_capabilities = 1, .entries = policies }, &map, c, cat, null); defer policy.deinit();
    const bytes = try a.alloc(u8, p.max_encoded_bytes); defer a.free(bytes);
    try std.testing.expectEqual(p.max_encoded_bytes, try policy.encode(&map, c, cat, bytes));
    var decoded = try p.RuntimeMigrationPolicyV1.decode(a, bytes, &map, c, cat, null); defer decoded.deinit();
    try std.testing.expectEqual(n, decoded.description.entries.len);
    try std.testing.expectEqual(@as(u64, 97), try decoded.epochFor(&map, c, cat, src[n - 1], 97));
}

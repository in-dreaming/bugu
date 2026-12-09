const std = @import("std");
const music = @import("music");
const m = @import("sme-reload-contract").migration;
const a = std.testing.allocator;
const State = music.MusicStateId;
const Segment = music.SegmentId;
const Selector = music.SegmentSelectorId;
fn state(n: u64) State { return @enumFromInt(n); }
fn segment(n: u64) Segment { return @enumFromInt(n); }
fn selector(n: u64) Selector { return @enumFromInt(n); }
const context = m.ValidationContext{
    .from_build_id = 101, .to_build_id = 202,
    .source = .{ .states = &.{state(1), state(2)}, .segments = &.{segment(3), segment(4)}, .selectors = &.{selector(5)} },
    .target = .{ .states = &.{state(11), state(12)}, .segments = &.{segment(13), segment(14)}, .selectors = &.{selector(15)} },
    .required = .{ .states = &.{state(1), state(2)}, .selectors = &.{selector(5)} },
};
const description = m.Description{
    .from_build_id = 101, .to_build_id = 202, .required_capabilities = 15, .history_policy = .remap_exact,
    .states = &.{ .{ .from = state(2), .to = state(12) }, .{ .from = state(1), .to = state(11) } },
    .segments = &.{ .{ .from = segment(3), .to = segment(13) }, .{ .from = segment(4), .to = segment(14) } },
    .selectors = &.{.{ .from = selector(5), .to = selector(15) }},
};
// Independent Python struct.pack + hashlib oracle, frozen complete wire bytes.
const golden_hex = "425547554d49473101005000c40000000f000000000000006500000000000000ca0000000000000001000000000000004069e03ad61a4cfa9516c1bfdd97a8fa3337d7d18fe514bdb35af746364f0bc901001000200000000200000001000000000000000b0000000000000002000000000000000c0000000000000002001000200000000200000003000000000000000d0000000000000004000000000000000e0000000000000003001000100000000100000005000000000000000f00000000000000";
fn golden() [196]u8 { var bytes: [196]u8 = undefined; _ = std.fmt.hexToBytes(&bytes, golden_hex) catch unreachable; return bytes; }
fn rehash(bytes: []u8) void {
    @memset(bytes[48..80], 0);
    var hash: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &hash, .{});
    @memcpy(bytes[48..80], &hash);
}
fn expectInitError(expected: anyerror, d: m.Description, c: m.ValidationContext) !void {
    try std.testing.expectError(expected, m.MigrationMapV1.init(a, d, c));
}

test "MigrationMapV1 owns sorted arrays and pins complete canonical little endian golden" {
    var mutable = [_]m.StateMapping{ description.states[0], description.states[1] };
    var input = description;
    input.states = &mutable;
    var map = try m.MigrationMapV1.init(a, input, context);
    defer map.deinit();
    mutable[0].to = state(999);
    try std.testing.expectEqual(state(1), map.description.states[0].from);
    var bytes: [196]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 196), try map.encode(context, &bytes));
    try std.testing.expectEqualSlices(u8, &golden(), &bytes);
    var decoded = try m.MigrationMapV1.decode(a, &bytes, context);
    defer decoded.deinit();
    @memset(&bytes, 0);
    try std.testing.expectEqual(state(11), try decoded.mapState(context, state(1)));
    try std.testing.expectEqual(segment(14), try decoded.mapSegment(context, segment(4)));
    try std.testing.expectEqual(selector(15), try decoded.mapSelector(context, selector(5)));
    try std.testing.expectEqualSlices(u8, &map.content_hash, &decoded.content_hash);
    var reordered = description;
    reordered.states = &.{ description.states[1], description.states[0] };
    var same = try m.MigrationMapV1.init(a, reordered, context);
    defer same.deinit();
    try std.testing.expectEqualSlices(u8, &map.content_hash, &same.content_hash);
}

test "MigrationMapV1 requires exact nonzero from and to build IDs on creation decoding and use" {
    var d = description;
    d.from_build_id = 0;
    try expectInitError(error.InvalidBuildId, d, context);
    d = description;
    d.to_build_id = 0;
    try expectInitError(error.InvalidBuildId, d, context);
    var map = try m.MigrationMapV1.init(a, description, context);
    defer map.deinit();
    inline for (.{ "from_build_id", "to_build_id" }) |field| {
        var c = context;
        @field(c, field) += 1;
        try expectInitError(error.BuildIdMismatch, description, c);
        try std.testing.expectError(error.BuildIdMismatch, m.MigrationMapV1.decode(a, &golden(), c));
        try std.testing.expectError(error.BuildIdMismatch, map.mapState(c, state(1)));
    }
}

test "MigrationMapV1 rejects unknown versions capabilities and history policies without fallback" {
    var d = description;
    d.schema_version = 2;
    try expectInitError(error.UnknownVersion, d, context);
    d = description;
    d.required_capabilities |= @as(u64, 1) << 63;
    var permissive = context;
    permissive.available_capabilities = std.math.maxInt(u64);
    try expectInitError(error.UnsupportedCapability, d, permissive);
    var c = context;
    c.available_capabilities &= ~m.bit(.history_remap);
    try expectInitError(error.UnsupportedCapability, description, c);
    inline for (.{ m.Capability.state_map, .segment_map, .selector_map, .history_remap }) |capability| {
        d = description;
        d.required_capabilities &= ~m.bit(capability);
        try expectInitError(error.MissingCapability, d, context);
    }
    d = description;
    d.history_policy = @enumFromInt(99);
    try expectInitError(error.UnsupportedHistoryPolicy, d, context);
}

test "MigrationMapV1 rejects duplicate sources and targets in all typed domains" {
    inline for (.{ "states", "segments", "selectors" }) |field| {
        const T = std.meta.Elem(@TypeOf(@field(description, field)));
        const original = @field(description, field)[0];
        var pairs = [_]T{ original, original };
        var d = description;
        @field(d, field) = &pairs;
        try expectInitError(error.DuplicateSource, d, context);
        pairs[1].from = @enumFromInt(999);
        try expectInitError(error.DuplicateTarget, d, context);
    }
}

test "MigrationMapV1 rejects missing source target and required entries in all typed domains" {
    inline for (.{ "states", "segments", "selectors" }) |field| {
        const T = std.meta.Elem(@TypeOf(@field(description, field)));
        var one = [_]T{@field(description, field)[0]};
        var d = description;
        @field(d, field) = &one;
        one[0].from = @enumFromInt(999);
        try expectInitError(error.MissingSource, d, context);
        one[0] = @field(description, field)[0];
        one[0].to = @enumFromInt(999);
        try expectInitError(error.MissingTarget, d, context);
        d = description;
        @field(d, field) = &.{};
        var c = context;
        @field(c.required, field) = @field(context.source, field);
        try expectInitError(error.MissingRequiredMapping, d, c);
    }
}

test "MigrationMapV1 identity maps are explicit and cross category numeric IDs are unrelated" {
    const c = m.ValidationContext{
        .from_build_id = 11, .to_build_id = 12,
        .source = .{ .states = &.{state(1),state(2)}, .segments = &.{segment(1),segment(2)}, .selectors = &.{selector(1)} },
        .target = .{ .states = &.{state(1),state(2)}, .segments = &.{segment(1),segment(2)}, .selectors = &.{selector(1)} },
    };
    const d = m.Description{
        .from_build_id = 11, .to_build_id = 12, .required_capabilities = 15, .history_policy = .remap_exact,
        .states = &.{.{ .from = state(1), .to = state(2) }},
        .segments = &.{.{ .from = segment(2), .to = segment(1) }},
        .selectors = &.{.{ .from = selector(1), .to = selector(1) }},
    };
    var map = try m.MigrationMapV1.init(a, d, c);
    defer map.deinit();
    try std.testing.expectEqual(selector(1), try map.mapSelector(c, selector(1)));
    try std.testing.expectError(error.MissingRequiredMapping, map.mapState(c, state(2)));
}

test "MigrationMapV1 rejects nontrivial rename cycles per category but maps chains one hop" {
    inline for (.{ "states", "segments", "selectors" }) |field| {
        const Id = std.meta.Elem(@TypeOf(@field(context.source, field)));
        const Pair = std.meta.Elem(@TypeOf(@field(description, field)));
        const ids = [_]Id{@enumFromInt(1),@enumFromInt(2),@enumFromInt(3)};
        var c = m.ValidationContext{ .from_build_id = 1, .to_build_id = 2, .source = .{}, .target = .{} };
        @field(c.source, field) = &ids;
        @field(c.target, field) = &ids;
        var pairs = [_]Pair{ .{.from = ids[0], .to = ids[1]}, .{.from = ids[1], .to = ids[2]}, .{.from = ids[2], .to = ids[0]} };
        var d = m.Description{ .from_build_id = 1, .to_build_id = 2, .required_capabilities = 15, .history_policy = .remap_exact };
        @field(d, field) = &pairs;
        try expectInitError(error.MigrationCycle, d, c);
        @field(d, field) = pairs[0..2];
        var map = try m.MigrationMapV1.init(a, d, c);
        defer map.deinit();
        try std.testing.expectEqual(ids[1], @field(map.description, field)[0].to);
        pairs[1].to = ids[0];
        try expectInitError(error.MigrationCycle, d, c);
    }
}

test "MigrationMapV1 catalogs and domain IDs reject zero duplicates and oversize" {
    var c = context;
    c.source.states = &.{state(1), state(1)};
    try expectInitError(error.InvalidCatalog, description, c);
    c = context;
    c.target.states = &.{.invalid};
    try expectInitError(error.InvalidCatalog, description, c);
    var d = description;
    d.states = &.{.{ .from = .invalid, .to = state(11) }};
    try expectInitError(error.InvalidId, d, context);
    const too_many = [_]State{state(1)} ** (m.max_entries_per_category + 1);
    c = context;
    c.required.states = &too_many;
    try expectInitError(error.ResourceLimitExceeded, description, c);
}

test "MigrationMapV1 wire rejects length digest version reserved sections order and cardinality" {
    var bytes = golden();
    bytes[8] = 2;
    try std.testing.expectError(error.UnknownVersion, m.MigrationMapV1.decode(a, &bytes, context));
    bytes = golden(); bytes[0] = 0;
    try std.testing.expectError(error.InvalidMagic, m.MigrationMapV1.decode(a, &bytes, context));
    bytes = golden(); bytes[100] ^= 1;
    try std.testing.expectError(error.HashMismatch, m.MigrationMapV1.decode(a, &bytes, context));
    bytes = golden();
    try std.testing.expectError(error.InvalidLength, m.MigrationMapV1.decode(a, bytes[0..195], context));
    for (0..80) |length| try std.testing.expectError(error.InvalidLength, m.MigrationMapV1.decode(a, bytes[0..length], context));
    inline for (.{ @as(usize, 10), 42, 80, 82 }) |offset| {
        bytes = golden(); bytes[offset] ^= 1; rehash(&bytes);
        try std.testing.expectError(error.NonCanonicalEncoding, m.MigrationMapV1.decode(a, &bytes, context));
    }
    bytes = golden(); bytes[84] = 0; rehash(&bytes);
    try std.testing.expectError(error.InvalidLength, m.MigrationMapV1.decode(a, &bytes, context));
    bytes = golden(); std.mem.writeInt(u32, bytes[88..92], 1025, .little); rehash(&bytes);
    try std.testing.expectError(error.ResourceLimitExceeded, m.MigrationMapV1.decode(a, &bytes, context));
    bytes = golden();
    const first: [16]u8 = bytes[92..108].*;
    @memcpy(bytes[92..108], bytes[108..124]); @memcpy(bytes[108..124], &first); rehash(&bytes);
    try std.testing.expectError(error.NonCanonicalEncoding, m.MigrationMapV1.decode(a, &bytes, context));
    bytes = golden(); bytes[40] = 99; rehash(&bytes);
    try std.testing.expectError(error.UnsupportedHistoryPolicy, m.MigrationMapV1.decode(a, &bytes, context));
}

test "MigrationMapV1 history remaps ordered repeated stable IDs without inventing selector state" {
    var map = try m.MigrationMapV1.init(a, description, context);
    defer map.deinit();
    const history = [_]Segment{segment(4),segment(3),segment(4)};
    const result = try map.convertHistory(context, selector(5), &history, 3);
    try std.testing.expectEqual(selector(15), result.selector);
    try std.testing.expectEqual(m.HistoryPolicy.remap_exact, result.policy);
    try std.testing.expectEqualSlices(Segment, &.{segment(14),segment(13),segment(14)}, result.slice());
    try std.testing.expectError(error.HistoryCapacityExceeded, map.convertHistory(context, selector(5), &history, 2));
    try std.testing.expectError(error.MissingRequiredMapping, map.convertHistory(context, selector(6), &history, 3));
    try std.testing.expectError(error.MissingSource, map.convertHistory(context, selector(5), &.{segment(99)}, 3));
    try std.testing.expectError(error.ResourceLimitExceeded, map.convertHistory(context, selector(5), &history, 65));
    var d = description;
    d.segments = description.segments[0..1];
    var partial = try m.MigrationMapV1.init(a, d, context);
    defer partial.deinit();
    try std.testing.expectError(error.MissingRequiredMapping, partial.convertHistory(context, selector(5), &history, 3));
}

test "MigrationMapV1 history reset requires explicit policy capability and still validates sources" {
    var d = description;
    d.history_policy = .reset_explicit;
    try expectInitError(error.MissingCapability, d, context);
    d.required_capabilities = 23;
    d.segments = &.{};
    var map = try m.MigrationMapV1.init(a, d, context);
    defer map.deinit();
    const result = try map.convertHistory(context, selector(5), &.{segment(3)}, 0);
    try std.testing.expectEqual(@as(usize, 0), result.len);
    try std.testing.expectEqual(selector(15), result.selector);
    try std.testing.expectError(error.MissingSource, map.convertHistory(context, selector(5), &.{.invalid}, 0));
}

test "MigrationMapV1 encode failure leaves destination and validated map unchanged" {
    var map = try m.MigrationMapV1.init(a, description, context);
    defer map.deinit();
    var bytes: [195]u8 = @splat(0xaa);
    try std.testing.expectError(error.BufferTooSmall, map.encode(context, &bytes));
    try std.testing.expect(std.mem.allEqual(u8, &bytes, 0xaa));
    const hash = map.content_hash;
    map.content_hash[0] ^= 1;
    try std.testing.expectError(error.HashMismatch, map.encode(context, &bytes));
    try std.testing.expect(std.mem.allEqual(u8, &bytes, 0xaa));
    map.content_hash = hash;
    try map.validateFor(context);
}

fn allocationRoundtrip(allocator: std.mem.Allocator) !void {
    var map = try m.MigrationMapV1.init(allocator, description, context);
    defer map.deinit();
    var bytes: [196]u8 = undefined;
    _ = try map.encode(context, &bytes);
    var decoded = try m.MigrationMapV1.decode(allocator, &bytes, context);
    defer decoded.deinit();
}
test "MigrationMapV1 init and decode release every partial allocation on exhaustion" {
    try std.testing.checkAllAllocationFailures(a, allocationRoundtrip, .{});
}

test "MigrationMapV1 maximum three domain inventories encode and decode full bounded acyclic chains" {
    const n = m.max_entries_per_category;
    var states: [n]m.StateMapping = undefined;
    var segments: [n]m.SegmentMapping = undefined;
    var selectors: [n]m.SelectorMapping = undefined;
    var from_states: [n]State = undefined; var to_states: [n]State = undefined;
    var from_segments: [n]Segment = undefined; var to_segments: [n]Segment = undefined;
    var from_selectors: [n]Selector = undefined; var to_selectors: [n]Selector = undefined;
    for (0..n) |i| {
        from_states[i] = state(i + 1); to_states[i] = state(i + 2);
        from_segments[i] = segment(i + 1); to_segments[i] = segment(i + 2);
        from_selectors[i] = selector(i + 1); to_selectors[i] = selector(i + 2);
        states[i] = .{ .from = from_states[i], .to = to_states[i] };
        segments[i] = .{ .from = from_segments[i], .to = to_segments[i] };
        selectors[i] = .{ .from = from_selectors[i], .to = to_selectors[i] };
    }
    var c = m.ValidationContext{
        .from_build_id = 1, .to_build_id = 2,
        .source = .{ .states = &from_states, .segments = &from_segments, .selectors = &from_selectors },
        .target = .{ .states = &to_states, .segments = &to_segments, .selectors = &to_selectors },
    };
    c.required = c.source;
    var map = try m.MigrationMapV1.init(a, .{
        .from_build_id = 1, .to_build_id = 2, .required_capabilities = 15, .history_policy = .remap_exact,
        .states = &states, .segments = &segments, .selectors = &selectors,
    }, c);
    defer map.deinit();
    var bytes: [m.max_encoded_bytes]u8 = undefined;
    try std.testing.expectEqual(m.max_encoded_bytes, try map.encode(c, &bytes));
    var decoded = try m.MigrationMapV1.decode(a, &bytes, c);
    defer decoded.deinit();
    try std.testing.expectEqual(state(2), try decoded.mapState(c, state(1)));
    try std.testing.expectEqual(selector(n + 1), try decoded.mapSelector(c, selector(n)));
    try std.testing.expectEqualSlices(u8, &map.content_hash, &decoded.content_hash);
}

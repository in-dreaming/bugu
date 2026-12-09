const std = @import("std");
const core = @import("sme-scene-graph-v3");
const artifact = @import("sme-scene-graph-artifact-v3");
const t = std.testing;
const a = t.allocator;

fn graphFixture() !core.Graph {
    // A real four-edge cycle plus a branch ending at a sink. No edge is invented
    // to make the branch return to the cycle. All sixteen tracks remain present.
    return core.Graph.init(.{
        .initial_state_id = 1,
        .states = &.{
            .{ .id = 1, .segment_id = 101, .track_count = 3 },
            .{ .id = 2, .segment_id = 102, .track_count = 3 },
            .{ .id = 3, .segment_id = 103, .track_count = 3 },
            .{ .id = 4, .segment_id = 104, .track_count = 3 },
            .{ .id = 5, .segment_id = 105, .track_count = 2 },
            .{ .id = 6, .segment_id = 106, .track_count = 2 },
        },
        .edges = &.{
            .{ .id = 11, .from = 1, .to = 2 },
            .{ .id = 12, .from = 2, .to = 3 },
            .{ .id = 13, .from = 3, .to = 4 },
            .{ .id = 14, .from = 4, .to = 1 },
            .{ .id = 15, .from = 1, .to = 5 },
            .{ .id = 16, .from = 5, .to = 6 },
        },
    }, null);
}
fn policyFixture() !artifact.Policy {
    return artifact.Policy.parse(a, artifact.canonical_policy);
}
fn sourceHash() artifact.Digest {
    return artifact.exactBytesHash("current exact source project bytes");
}
fn expectedHashes(policy: *const artifact.Policy) artifact.ExpectedHashes {
    return .{ .source_sha256 = sourceHash(), .policy_sha256 = policy.hash() };
}
fn reject(result: anytype) !void {
    if (result) |_| return error.ExpectedRejection else |_| {}
}
fn changed(bytes: []const u8, old: []const u8, new: []const u8) ![]u8 {
    try t.expect(std.mem.indexOf(u8, bytes, old) != null);
    return std.mem.replaceOwned(u8, a, bytes, old, new);
}
fn rejectPolicyChange(old: []const u8, new: []const u8) !void {
    const bytes = try changed(artifact.canonical_policy, old, new);
    defer a.free(bytes);
    try reject(artifact.Policy.parse(a, bytes));
}

test "V3 policy is exact explicit version profile generator and route policy" {
    const policy = try policyFixture();
    try t.expectEqualStrings(artifact.canonical_policy, policy.bytes());
    try t.expectEqual(artifact.exactBytesHash(artifact.canonical_policy), policy.hash());
    try policy.validate(a);
    for ([_][]const u8{ "bugu.sme.scene-author/v1", "bugu.sme.scene-author/v2", "bugu.sme.scene-author/v4" }) |version|
        try rejectPolicyChange(artifact.policy_schema, version);
    try rejectPolicyChange(artifact.profile, "bounded-directed-scene/v2");
    try rejectPolicyChange(artifact.generator, "bugu.sme.graph-preview/v2");
    try rejectPolicyChange(artifact.default_route, "lowest-edge-id/v2");
    try rejectPolicyChange("\"schema\":", "\"extra\":0,\"schema\":");
    try rejectPolicyChange("\"schema\":", "\"schema\":\"bugu.sme.scene-author/v3\",\"schema\":");
    try rejectPolicyChange(",\"default_route\":\"lowest-edge-id/v1\"", "");
    try rejectPolicyChange("\"lowest-edge-id/v1\"", "1");
    try rejectPolicyChange("\"lowest-edge-id/v1\"", "null");
    try rejectPolicyChange("\"lowest-edge-id/v1\"", "true");
    try rejectPolicyChange("\"lowest-edge-id/v1\"", "[]");
    try rejectPolicyChange("\"lowest-edge-id/v1\"", "NaN");
}

test "V3 policy retains immutable exact bytes including whitespace and checks storage" {
    var input: [artifact.max_policy_bytes]u8 = @splat(' ');
    @memcpy(input[0..artifact.canonical_policy.len], artifact.canonical_policy);
    const full_hash = artifact.exactBytesHash(&input);
    var policy = try artifact.Policy.parse(a, &input);
    input[0] = '!';
    try policy.validate(a);
    try t.expectEqual(full_hash, policy.hash());
    try t.expect(!std.mem.eql(u8, &policy.sha256, &artifact.exactBytesHash(artifact.canonical_policy)));
    policy.sha256[0] ^= 1;
    try t.expectError(error.PolicyHashMismatch, policy.validate(a));
    policy.sha256[0] ^= 1;
    policy.len = artifact.max_policy_bytes + 1;
    try t.expectError(error.ByteBudgetExceeded, policy.validate(a));
}

test "all three V3 JSON boundaries enforce sixteen KiB and nonempty input" {
    const oversized: [artifact.max_policy_bytes + 1]u8 = @splat(' ');
    for ([_][]const u8{ "", &oversized }) |bytes| {
        try t.expectError(error.ByteBudgetExceeded, artifact.Policy.parse(a, bytes));
        try t.expectError(error.ByteBudgetExceeded, artifact.Script.parse(a, bytes));
        try t.expectError(error.ByteBudgetExceeded, artifact.Provenance.parse(a, bytes));
    }
}

test "independent raw-byte LE binding vector preserves high IDs and repeat order" {
    var source: artifact.Digest = undefined;
    var policy: artifact.Digest = undefined;
    for (0..32) |i| {
        source[i] = @intCast(i);
        policy[i] = @intCast(i + 32);
    }
    var route: core.Route = .{ .state_count = 3, .edge_count = 2 };
    route.state_ids[0..3].* = .{ 0x0020000000000001, 0xffffffffffffffff, 0x0020000000000001 };
    route.edge_ids[0..2].* = .{ 0xdeadbeefcafebabe, 0xfedcba9876543210 };
    // Independently computed with Python hashlib + struct.pack('<I'/'<Q').
    // 25 ASCII domain bytes + 64 digest bytes + 4+24+4+16 = 137 preimage
    // bytes exactly; no NUL terminator and no hex text hashing.
    const expected = "4a478a2658df193cba1a522938010dafcaf24bed5440888b2c5b0de9eea66b46";
    const actual = try artifact.routeBindingHash(source, policy, &route);
    try t.expectEqualStrings(expected, &std.fmt.bytesToHex(actual, .lower));
    route.state_ids[8] = 999; // Inactive capacity never participates.
    route.edge_ids[7] = 999;
    try t.expectEqual(actual, try artifact.routeBindingHash(source, policy, &route));
    std.mem.swap(u64, &route.edge_ids[0], &route.edge_ids[1]);
    try t.expect(!std.mem.eql(u8, &actual, &try artifact.routeBindingHash(source, policy, &route)));
}

test "default eight-hop script uses only actual cycle edges and not all graph coverage" {
    const graph = try graphFixture();
    const policy = try policyFixture();
    const output = try artifact.generateArtifact(a, &graph, null, &policy, sourceHash());
    try artifact.verifyArtifact(a, &graph, null, &policy, expectedHashes(&policy), output.script.bytes(), output.provenance.bytes());
    const script = try artifact.Script.parse(a, output.script.bytes());
    const claim = try artifact.Provenance.parse(a, output.provenance.bytes());
    try t.expectEqual(@as(usize, 10), script.count);
    try t.expectEqual(@as(usize, 8), claim.route.edge_count);
    try t.expectEqual(@as(usize, 4), claim.coverage.covered_edge_count);
    try t.expectEqual(@as(usize, 6), claim.coverage.graph_edge_count);
    try t.expect(!claim.coverage.covers_all_graph_edges);
    try t.expectEqualSlices(u64, &.{ 11, 12, 13, 14 }, claim.coverage.edges());
    try t.expectEqual(@as(u64, 0), script.storage[0].at_frame);
    try t.expectEqual(@as(u64, 16_384), script.storage[0].deadline_frame);
    for (script.actions()[1..9], 1..) |action, i| {
        const at: u64 = 49_152 + (i - 1) * 96_000;
        try t.expectEqual(at, action.at_frame);
        try t.expectEqual(at + 120_064, action.deadline_frame);
    }
    try t.expectEqual(@as(u64, 819_200), script.storage[9].at_frame);
    try t.expectEqual(@as(u64, 870_144), script.storage[9].deadline_frame);
    try t.expectEqual(@as(?u64, null), script.storage[9].state_id);
    for (script.actions()) |action| {
        try t.expectEqual(@as(u64, 0), action.at_frame % artifact.quantum_frames);
        try t.expectEqual(@as(u64, 0), action.deadline_frame % artifact.quantum_frames);
        try t.expect(action.deadline_frame <= artifact.max_frames);
    }
    try t.expectEqual(artifact.exactBytesHash(output.script.bytes()), claim.script_sha256);
}

test "explicit branch route ends at real sink with no synthetic closing edge" {
    const graph = try graphFixture();
    const policy = try policyFixture();
    const route = try graph.route(&.{ 1, 5, 6 }, null);
    const output = try artifact.generateArtifact(a, &graph, &route, &policy, sourceHash());
    const script = try artifact.Script.parse(a, output.script.bytes());
    const claim = try artifact.Provenance.parse(a, output.provenance.bytes());
    try t.expectEqual(@as(usize, 4), script.count);
    try t.expectEqualSlices(u64, &.{ 1, 5, 6 }, claim.route.states());
    try t.expectEqualSlices(u64, &.{ 15, 16 }, claim.route.edges());
    try t.expectEqualSlices(u64, &.{ 15, 16 }, claim.coverage.edges());
    try t.expectEqual(@as(?u64, 6), script.storage[2].state_id);
    try t.expectEqual(@as(u64, 243_200), script.storage[3].at_frame);
    try t.expectEqual(@as(u64, 294_144), script.storage[3].deadline_frame);
    try reject(artifact.verifyArtifact(a, &graph, null, &policy, expectedHashes(&policy), output.script.bytes(), output.provenance.bytes()));
}

test "zero-hop initial audition is legal and claims zero edge coverage" {
    const graph = try graphFixture();
    const policy = try policyFixture();
    const route = try graph.route(&.{1}, null);
    const output = try artifact.generateArtifact(a, &graph, &route, &policy, sourceHash());
    const script = try artifact.Script.parse(a, output.script.bytes());
    const claim = try artifact.Provenance.parse(a, output.provenance.bytes());
    try t.expectEqual(@as(usize, 2), script.count);
    try t.expectEqual(@as(u64, 51_200), script.storage[1].at_frame);
    try t.expectEqual(@as(u64, 102_144), script.storage[1].deadline_frame);
    try t.expectEqual(@as(usize, 0), claim.route.edge_count);
    try t.expectEqual(@as(usize, 0), claim.coverage.covered_edge_count);
    try t.expect(!claim.coverage.covers_all_graph_edges);
    try artifact.verifyArtifact(a, &graph, &route, &policy, expectedHashes(&policy), output.script.bytes(), output.provenance.bytes());
}

test "large stable IDs roundtrip as exact sixteen lowercase hex not JSON numbers" {
    const graph = try core.Graph.init(.{
        .initial_state_id = 0x0020000000000001,
        .states = &.{ .{ .id = 0x0020000000000001, .segment_id = 1, .track_count = 1 }, .{ .id = 0xffffffffffffffff, .segment_id = 2, .track_count = 1 } },
        .edges = &.{.{ .id = 0xfedcba9876543210, .from = 0x0020000000000001, .to = 0xffffffffffffffff }},
    }, null);
    const policy = try policyFixture();
    const output = try artifact.generateArtifact(a, &graph, null, &policy, sourceHash());
    const parsed = try artifact.Script.parse(a, output.script.bytes());
    try t.expectEqual(@as(?u64, 0x0020000000000001), parsed.storage[0].state_id);
    try t.expectEqual(@as(?u64, 0xffffffffffffffff), parsed.storage[1].state_id);
    try t.expect(std.mem.indexOf(u8, output.script.bytes(), "\"state_id\":\"0020000000000001\"") != null);
    const claim = try artifact.Provenance.parse(a, output.provenance.bytes());
    try t.expectEqual(@as(u64, 0xfedcba9876543210), claim.route.edge_ids[0]);
    for ([_][]const u8{ "\"FFFFFFFFFFFFFFFF\"", "18446744073709551615", "\"fffffffffffffff\"", "\"0000000000000000\"", "null" }) |replacement| {
        const bytes = try changed(output.script.bytes(), "\"ffffffffffffffff\"", replacement);
        defer a.free(bytes);
        try reject(artifact.Script.parse(a, bytes));
    }
}

test "strict script parser rejects extra missing duplicate wrong versions and numeric coercions" {
    const graph = try graphFixture();
    const policy = try policyFixture();
    const script = try artifact.generateScript(a, &graph, null, &policy);
    const cases = [_][2][]const u8{
        .{ "\"schema\":", "\"extra\":0,\"schema\":" },
        .{ "\"schema\":", "\"schema\":\"bugu.sme.scene-graph-script/v1\",\"schema\":" },
        .{ artifact.script_schema, "bugu.sme.scene-cycle-script/v1" },
        .{ artifact.script_schema, "bugu.sme.scene-graph-script/v2" },
        .{ "\"action_id\":1,", "" },
        .{ "\"action_id\":1,", "\"extra\":null,\"action_id\":1," },
        .{ "\"action_id\":1,", "\"action_id\":1,\"action_id\":1," },
        .{ "\"action_id\":1", "\"action_id\":\"1\"" },
        .{ "\"action_id\":1", "\"action_id\":1.0" },
        .{ "\"action_id\":1", "\"action_id\":1e0" },
        .{ "\"action_id\":1", "\"action_id\":NaN" },
        .{ "\"action_id\":1", "\"action_id\":true" },
        .{ "\"at_frame\":0", "\"at_frame\":-0" },
        .{ "\"deadline_frame\":16384", "\"deadline_frame\":16385" },
        .{ "\"deadline_frame\":16384", "\"deadline_frame\":1048832" },
        .{ "\"deadline_frame\":16384", "\"deadline_frame\":18446744073709551616" },
        .{ "\"action\":\"start\"", "\"action\":0" },
        .{ "\"action\":\"start\"", "\"action\":\"state\"" },
        .{ "\"state_id\":null", "\"state_id\":\"0000000000000001\"" },
    };
    for (cases) |case| {
        const bytes = try changed(script.bytes(), case[0], case[1]);
        defer a.free(bytes);
        try reject(artifact.Script.parse(a, bytes));
    }
    try reject(artifact.Script.parse(a, "{\"schema\":\"bugu.sme.scene-graph-script/v1\",\"actions\":[]}"));
}

test "valid-looking script cannot self certify altered schedule or route or whitespace" {
    const graph = try graphFixture();
    const policy = try policyFixture();
    const output = try artifact.generateArtifact(a, &graph, null, &policy, sourceHash());
    const altered = try changed(output.script.bytes(), "\"deadline_frame\":16384", "\"deadline_frame\":16640");
    defer a.free(altered);
    _ = try artifact.Script.parse(a, altered); // Structurally legal, not canonical.
    try t.expectError(error.ScriptMismatch, artifact.verifyScript(a, &graph, null, &policy, altered));
    const old_hash = std.fmt.bytesToHex(artifact.exactBytesHash(output.script.bytes()), .lower);
    const new_hash = std.fmt.bytesToHex(artifact.exactBytesHash(altered), .lower);
    const self_certified = try changed(output.provenance.bytes(), &old_hash, &new_hash);
    defer a.free(self_certified);
    try t.expectError(error.ScriptMismatch, artifact.verifyArtifact(a, &graph, null, &policy, expectedHashes(&policy), altered, self_certified));
    const whitespace = try std.fmt.allocPrint(a, "{s}\n", .{output.script.bytes()});
    defer a.free(whitespace);
    _ = try artifact.Script.parse(a, whitespace);
    try t.expectError(error.NonCanonicalScript, artifact.verifyScript(a, &graph, null, &policy, whitespace));
    const wrong_state = try changed(output.script.bytes(), "\"state_id\":\"0000000000000002\"", "\"state_id\":\"0000000000000005\"");
    defer a.free(wrong_state);
    _ = try artifact.Script.parse(a, wrong_state);
    try t.expectError(error.ScriptMismatch, artifact.verifyScript(a, &graph, null, &policy, wrong_state));
}

test "provenance uses caller expected source and exact policy hashes not self reports" {
    const graph = try graphFixture();
    const policy = try policyFixture();
    const output = try artifact.generateArtifact(a, &graph, null, &policy, sourceHash());
    var expected = expectedHashes(&policy);
    expected.source_sha256[0] ^= 1;
    try t.expectError(error.SourceHashMismatch, artifact.verifyArtifact(a, &graph, null, &policy, expected, output.script.bytes(), output.provenance.bytes()));
    expected = expectedHashes(&policy);
    expected.policy_sha256[0] ^= 1;
    try t.expectError(error.PolicyHashMismatch, artifact.verifyArtifact(a, &graph, null, &policy, expected, output.script.bytes(), output.provenance.bytes()));
    const padded = try std.fmt.allocPrint(a, "{s}\n", .{artifact.canonical_policy});
    defer a.free(padded);
    const other_policy = try artifact.Policy.parse(a, padded);
    try t.expectError(error.PolicyHashMismatch, artifact.verifyArtifact(a, &graph, null, &other_policy, expectedHashes(&other_policy), output.script.bytes(), output.provenance.bytes()));
}

test "untraversed graph changes invalidate old artifact through fresh caller source hash" {
    var graph = try graphFixture();
    const policy = try policyFixture();
    const output = try artifact.generateArtifact(a, &graph, null, &policy, sourceHash());
    const route = graph.defaultRoute().route;
    graph.edge_storage[5].id = 999; // The default route does not use this sink edge.
    try graph.validateBoundRoute(&route, null);
    const new_source = artifact.exactBytesHash("source changed only on an untraversed branch");
    try t.expectError(error.SourceHashMismatch, artifact.verifyArtifact(a, &graph, &route, &policy, .{ .source_sha256 = new_source, .policy_sha256 = policy.hash() }, output.script.bytes(), output.provenance.bytes()));
    const fresh = try artifact.generateArtifact(a, &graph, &route, &policy, new_source);
    try t.expectEqualStrings(output.script.bytes(), fresh.script.bytes());
    try t.expect(!std.mem.eql(u8, output.provenance.bytes(), fresh.provenance.bytes()));
}

test "provenance strictly rejects unknown missing duplicate fields coverage inflation and coercions" {
    const graph = try graphFixture();
    const policy = try policyFixture();
    const output = try artifact.generateArtifact(a, &graph, null, &policy, sourceHash());
    const cases = [_][2][]const u8{
        .{ "\"schema\":", "\"extra\":0,\"schema\":" },
        .{ "\"schema\":", "\"schema\":\"bugu.sme.graph-preview-provenance/v1\",\"schema\":" },
        .{ artifact.provenance_schema, "bugu.sme.scene-bundle/v1" },
        .{ artifact.provenance_schema, "bugu.sme.scene-bundle/v2" },
        .{ artifact.generator, "bugu.sme.graph-preview/v2" },
        .{ ",\"graph_edge_count\":6", "" },
        .{ "\"graph_edge_count\":6", "\"graph_edge_count\":\"6\"" },
        .{ "\"graph_edge_count\":6", "\"graph_edge_count\":6.0" },
        .{ "\"graph_edge_count\":6", "\"graph_edge_count\":9" },
        .{ "\"covers_all_graph_edges\":false", "\"covers_all_graph_edges\":true" },
        .{ "\"covers_all_graph_edges\":false", "\"covers_all_graph_edges\":\"false\"" },
        .{ "\"covered_edge_ids\":[\"000000000000000b\"", "\"covered_edge_ids\":[\"000000000000000b\",\"000000000000000b\"" },
        .{ "\"covered_edge_ids\":[\"000000000000000b\"", "\"covered_edge_ids\":[\"000000000000000f\"" },
    };
    for (cases) |case| {
        const bytes = try changed(output.provenance.bytes(), case[0], case[1]);
        defer a.free(bytes);
        try reject(artifact.Provenance.parse(a, bytes));
    }
}

test "provenance wrong binding script hash route and noncanonical bytes are rejected" {
    const graph = try graphFixture();
    const policy = try policyFixture();
    const output = try artifact.generateArtifact(a, &graph, null, &policy, sourceHash());
    const claim = try artifact.Provenance.parse(a, output.provenance.bytes());
    for ([_]artifact.Digest{ claim.script_sha256, claim.route_binding_sha256 }) |hash| {
        var wrong = hash;
        wrong[0] ^= 1;
        const bytes = try changed(output.provenance.bytes(), &std.fmt.bytesToHex(hash, .lower), &std.fmt.bytesToHex(wrong, .lower));
        defer a.free(bytes);
        try reject(artifact.verifyArtifact(a, &graph, null, &policy, expectedHashes(&policy), output.script.bytes(), bytes));
    }
    const route_change = try changed(output.provenance.bytes(), "\"route_state_ids\":[\"0000000000000001\",\"0000000000000002\"", "\"route_state_ids\":[\"0000000000000001\",\"0000000000000005\"");
    defer a.free(route_change);
    _ = try artifact.Provenance.parse(a, route_change);
    try t.expectError(error.ProvenanceMismatch, artifact.verifyArtifact(a, &graph, null, &policy, expectedHashes(&policy), output.script.bytes(), route_change));
    const whitespace = try std.fmt.allocPrint(a, " {s}", .{output.provenance.bytes()});
    defer a.free(whitespace);
    try t.expectError(error.ProvenanceMismatch, artifact.verifyArtifact(a, &graph, null, &policy, expectedHashes(&policy), output.script.bytes(), whitespace));
}

test "forged and stale routes and graph counts are checked before slices or schedule arithmetic" {
    var graph = try graphFixture();
    const policy = try policyFixture();
    var route = graph.defaultRoute().route;
    route.state_count = 10;
    try reject(artifact.generateScript(a, &graph, &route, &policy));
    try reject(artifact.routeBindingHash(sourceHash(), policy.hash(), &route));
    route = graph.defaultRoute().route;
    route.edge_count = std.math.maxInt(usize);
    try reject(artifact.generateScript(a, &graph, &route, &policy));
    route = graph.defaultRoute().route;
    route.edge_ids[0] = 99;
    try t.expectError(error.RouteEdgeIdMismatch, artifact.generateScript(a, &graph, &route, &policy));
    route = graph.defaultRoute().route;
    route.state_ids[1] = 6;
    try t.expectError(error.MissingRouteEdge, artifact.generateScript(a, &graph, &route, &policy));
    graph.state_count = std.math.maxInt(usize);
    try t.expectError(error.InvalidStateCount, artifact.generateScript(a, &graph, null, &policy));
    graph = try graphFixture();
    graph.edge_count = std.math.maxInt(usize);
    try t.expectError(error.InvalidEdgeCount, artifact.generateScript(a, &graph, null, &policy));
}

test "script and provenance accept exact byte budget but verification rejects padding" {
    const graph = try graphFixture();
    const policy = try policyFixture();
    const output = try artifact.generateArtifact(a, &graph, null, &policy, sourceHash());
    var script_bytes: [artifact.max_script_bytes]u8 = @splat(' ');
    var provenance_bytes: [artifact.max_provenance_bytes]u8 = @splat(' ');
    @memcpy(script_bytes[0..output.script.len], output.script.bytes());
    @memcpy(provenance_bytes[0..output.provenance.len], output.provenance.bytes());
    _ = try artifact.Script.parse(a, &script_bytes);
    _ = try artifact.Provenance.parse(a, &provenance_bytes);
    try t.expectError(error.NonCanonicalScript, artifact.verifyScript(a, &graph, null, &policy, &script_bytes));
    try t.expectError(error.ProvenanceMismatch, artifact.verifyArtifact(a, &graph, null, &policy, expectedHashes(&policy), output.script.bytes(), &provenance_bytes));
}

test "record hash claims must match authoritative current input and canonical lowercase spelling" {
    const graph = try graphFixture();
    const policy = try policyFixture();
    const output = try artifact.generateArtifact(a, &graph, null, &policy, sourceHash());
    const claim = try artifact.Provenance.parse(a, output.provenance.bytes());
    for ([_]artifact.Digest{ claim.source_sha256, claim.policy_sha256 }) |hash| {
        var wrong = hash;
        wrong[0] ^= 1;
        const bytes = try changed(output.provenance.bytes(), &std.fmt.bytesToHex(hash, .lower), &std.fmt.bytesToHex(wrong, .lower));
        defer a.free(bytes);
        _ = try artifact.Provenance.parse(a, bytes);
        try reject(artifact.verifyArtifact(a, &graph, null, &policy, expectedHashes(&policy), output.script.bytes(), bytes));
    }
    const source_hex = std.fmt.bytesToHex(claim.source_sha256, .lower);
    const upper_hex = std.fmt.bytesToHex(claim.source_sha256, .upper);
    const upper = try changed(output.provenance.bytes(), &source_hex, &upper_hex);
    defer a.free(upper);
    try t.expectError(error.InvalidHex, artifact.Provenance.parse(a, upper));
    const short = try changed(output.provenance.bytes(), &source_hex, source_hex[0..63]);
    defer a.free(short);
    try t.expectError(error.InvalidHex, artifact.Provenance.parse(a, short));
}

test "canonical artifact depends on semantics and exact source policy bytes not graph storage order" {
    const graph = try graphFixture();
    const policy = try policyFixture();
    const output = try artifact.generateArtifact(a, &graph, null, &policy, sourceHash());
    var shuffled = graph;
    std.mem.reverse(core.State, shuffled.state_storage[0..shuffled.state_count]);
    std.mem.reverse(core.DirectEdge, shuffled.edge_storage[0..shuffled.edge_count]);
    const repeated = try artifact.generateArtifact(a, &shuffled, null, &policy, sourceHash());
    try t.expectEqualStrings(output.script.bytes(), repeated.script.bytes());
    try t.expectEqualStrings(output.provenance.bytes(), repeated.provenance.bytes());
    var route = graph.defaultRoute().route;
    // Inactive capacity is not serialized or included in the binding digest.
    route = try graph.route(&.{ 1, 5, 6 }, null);
    const branch = try artifact.generateArtifact(a, &graph, &route, &policy, sourceHash());
    route.state_ids[8] = std.math.maxInt(u64);
    route.edge_ids[7] = std.math.maxInt(u64);
    const branch_repeated = try artifact.generateArtifact(a, &graph, &route, &policy, sourceHash());
    try t.expectEqualStrings(branch.script.bytes(), branch_repeated.script.bytes());
    try t.expectEqualStrings(branch.provenance.bytes(), branch_repeated.provenance.bytes());
}

test "script rejects more than ten actions before action validation" {
    const graph = try graphFixture();
    const policy = try policyFixture();
    const output = try artifact.generateScript(a, &graph, null, &policy);
    const too_many = try changed(output.bytes(), "\"actions\":[", "\"actions\":[{},");
    defer a.free(too_many);
    try t.expectError(error.InvalidActionCount, artifact.Script.parse(a, too_many));
    const route = try graph.route(&.{1}, null);
    const zero = try artifact.generateScript(a, &graph, &route, &policy);
    const stop_index = std.mem.indexOf(u8, zero.bytes(), ",{\"action_id\":2").?;
    const one_action = try std.fmt.allocPrint(a, "{s}]}}", .{zero.bytes()[0..stop_index]});
    defer a.free(one_action);
    try t.expectError(error.InvalidActionCount, artifact.Script.parse(a, one_action));
}

test "explicit Cue policy cannot enter fixed artifact APIs or masquerade as fixed policy" {
    const policy = try artifact.Policy.parseSupported(a, artifact.canonical_cue_policy);
    try t.expect(policy.cue_exit_timing);
    try reject(artifact.Policy.parse(a, artifact.canonical_cue_policy));
    const graph = try graphFixture();
    try t.expectError(error.ExplicitCueTimingRequired, artifact.generateArtifact(a, &graph, null, &policy, sourceHash()));
    var forged = policy;
    forged.cue_exit_timing = false;
    try t.expectError(error.PolicyModeMismatch, forged.validate(a));
    const mixed = try changed(artifact.canonical_cue_policy, artifact.cue_generator, artifact.generator);
    defer a.free(mixed);
    try reject(artifact.Policy.parseSupported(a, mixed));
}

test "source-bound Cue schedule requires exact state inventory and detects stale timing" {
    const graph = try graphFixture();
    const policy = try artifact.Policy.parseSupported(a, artifact.canonical_cue_policy);
    const route = try graph.route(&.{ 1, 5, 6 }, null);
    var states: [6]artifact.cue_timing.State = undefined;
    for (&states, 0..) |*state, i| state.* = .{ .state_id = i + 1, .exit_tick = 3001 + i * 100 };
    const result = try artifact.generateSupportedArtifact(a, &graph, &route, &policy, sourceHash(), &states);
    try artifact.verifySupportedArtifact(a, &graph, &route, &policy, expectedHashes(&policy), result.script.bytes(), result.provenance.bytes(), &states);
    try reject(artifact.Provenance.parse(a, result.provenance.bytes()));
    _ = try artifact.Provenance.parseForTiming(a, result.provenance.bytes(), true);
    states[0].exit_tick += 100;
    try reject(artifact.verifySupportedArtifact(a, &graph, &route, &policy, expectedHashes(&policy), result.script.bytes(), result.provenance.bytes(), &states));
    try t.expectError(error.CueTimingStateMismatch, artifact.generateSupportedArtifact(a, &graph, &route, &policy, sourceHash(), states[0..5]));
    states[0].state_id = 99;
    try t.expectError(error.CueTimingStateMismatch, artifact.generateSupportedArtifact(a, &graph, &route, &policy, sourceHash(), &states));
}

//! True shared source parser -> V3 projection -> artifact-only preview contract.
//! No compiler output, media read, runtime admission or PCM claim in this suite.
const std = @import("std");
const create = @import("sme-author-create-scene");
const project = @import("sme-author-project");
const edit = @import("sme-author-source-edit");
const preview = @import("sme-author-graph-preview-v3");
const a = std.testing.allocator;
const policy = "{\"schema\":\"bugu.sme.scene-author/v3\",\"profile\":\"bounded-directed-scene/v1\",\"generator\":\"bugu.sme.graph-preview/v1\",\"default_route\":\"lowest-edge-id/v1\"}";

fn initialSource() ![]u8 {
    const names = [_][]const u8{ "dawn", "pursuit", "siege", "aftermath" };
    const stems = [_][]const u8{ "harmony", "bass", "motif", "percussion" };
    var recipe: create.Recipe = .{
        .schema = "bugu.sme.scene-recipe/v1",
        .generation = 81,
        .project_name = "graph-fixture",
        .timing = .{ .sample_rate_hz = 48000, .channels = 1, .loop_start = 0, .loop_end = 384000, .entry_frame = 0, .exit_frame = 96000, .fade_frames = 6000, .render_quantum = 256 },
        .preview_preset = "two-cycles-v1",
        .scenes = undefined,
    };
    inline for (names, 0..) |name, i| {
        recipe.scenes[i] = .{ .name = name, .stems = undefined };
        inline for (stems, 0..) |stem, j| recipe.scenes[i].stems[j] = .{ .name = stem, .path = std.fmt.comptimePrint("input/{d}-{d}.wav", .{ i, j }), .license = "fixture only, no media read" };
    }
    return create.generateProject(a, &recipe);
}
fn replaceRecord(bytes: []const u8, record: edit.Record, old: []const u8, new: []const u8) ![]u8 {
    var parsed = try project.parse(a, bytes);
    defer parsed.deinit();
    const span = try edit.recordSpan(&parsed, record);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, bytes[span.start..span.end], old));
    const changed = try std.mem.replaceOwned(u8, a, bytes[span.start..span.end], old, new);
    defer a.free(changed);
    return std.mem.concat(a, u8, &.{ bytes[0..span.start], changed, bytes[span.end..] });
}
fn branchSource() ![]u8 {
    var bytes = try initialSource();
    errdefer a.free(bytes);
    // 0 -> 1 -> 2 and 0 -> 3 -> 2. State2 is a sink, not a disguised ring.
    const changes = [_]struct { record: edit.Record, old: []const u8, new: []const u8 }{
        .{ .record = .{ .table = .transitions, .id = "edge-2-siege" }, .old = "from=\"siege\"", .new = "from=\"dawn\"" },
        .{ .record = .{ .table = .transitions, .id = "edge-2-siege" }, .old = "source_exit=\"exit-2-siege\"", .new = "source_exit=\"exit-0-dawn\"" },
        .{ .record = .{ .table = .transition_paths, .id = "path-2-siege" }, .old = "source_exit=\"exit-2-siege\"", .new = "source_exit=\"exit-0-dawn\"" },
        .{ .record = .{ .table = .transitions, .id = "edge-3-aftermath" }, .old = "to=\"dawn\"", .new = "to=\"siege\"" },
        .{ .record = .{ .table = .transitions, .id = "edge-3-aftermath" }, .old = "selector=\"selector-0-dawn\"", .new = "selector=\"selector-2-siege\"" },
        .{ .record = .{ .table = .transitions, .id = "edge-3-aftermath" }, .old = "target_entry=\"entry-0-dawn\"", .new = "target_entry=\"entry-2-siege\"" },
        .{ .record = .{ .table = .transition_paths, .id = "path-3-aftermath" }, .old = "target_entry=\"entry-0-dawn\"", .new = "target_entry=\"entry-2-siege\"" },
    };
    for (changes) |change| {
        const next = try replaceRecord(bytes, change.record, change.old, change.new);
        a.free(bytes);
        bytes = next;
    }
    return bytes;
}
fn request(bytes: []const u8) preview.Request {
    return .{ .expected_source_sha256 = preview.digest(bytes), .expected_policy_sha256 = preview.digest(policy) };
}
fn stateId(parsed: *const project.Project, name: []const u8) u64 {
    const ast = parsed.sourceAST();
    return ast.tables.states[ast.lookup(.states, name).?].key.id;
}

test "V3 actual branched source generates and verifies two real edge routes without a project script" {
    const bytes = try branchSource();
    defer a.free(bytes);
    var parsed = try project.parse(a, bytes);
    defer parsed.deinit();
    const left = [_]u64{ stateId(&parsed, "dawn"), stateId(&parsed, "pursuit"), stateId(&parsed, "siege") };
    const right = [_]u64{ stateId(&parsed, "dawn"), stateId(&parsed, "aftermath"), stateId(&parsed, "siege") };
    var req = request(bytes);
    req.route_state_ids = &left;
    const first = try preview.prepare(a, &parsed, policy, req, null);
    try preview.verify(a, &parsed, policy, req, first.artifact.script.bytes(), first.artifact.provenance.bytes(), null);
    try std.testing.expectEqual(@as(usize, 4), first.projection.graph.state_count);
    req.route_state_ids = &right;
    const second = try preview.prepare(a, &parsed, policy, req, null);
    try preview.verify(a, &parsed, policy, req, second.artifact.script.bytes(), second.artifact.provenance.bytes(), null);
    try std.testing.expect(!std.mem.eql(u8, first.artifact.script.bytes(), second.artifact.script.bytes()));
    try std.testing.expect(!std.mem.eql(u8, first.artifact.provenance.bytes(), second.artifact.provenance.bytes()));
    try std.testing.expectEqualStrings(bytes, parsed.originalSource());
}

test "V3 source revision and immutable policy bytes gate artifacts even for unchanged default route" {
    const bytes = try branchSource();
    defer a.free(bytes);
    var parsed = try project.parse(a, bytes);
    defer parsed.deinit();
    const req = request(bytes);
    const first = try preview.prepare(a, &parsed, policy, req, null);
    try preview.verify(a, &parsed, policy, req, first.artifact.script.bytes(), first.artifact.provenance.bytes(), null);
    const commented = try std.mem.concat(a, u8, &.{ bytes, "\n# different exact source revision\n" });
    defer a.free(commented);
    var changed = try project.parse(a, commented);
    defer changed.deinit();
    try std.testing.expectError(error.StaleGraphSource, preview.prepare(a, &changed, policy, req, null));
    try std.testing.expectError(error.StaleGraphSource, preview.verify(a, &changed, policy, req, first.artifact.script.bytes(), first.artifact.provenance.bytes(), null));
    const spaced = policy ++ "\n";
    try std.testing.expectError(error.StaleGraphPolicy, preview.prepare(a, &parsed, spaced, req, null));
    // A new expected source hash is still not permission to reuse old provenance.
    const current = request(commented);
    if (preview.verify(a, &changed, policy, current, first.artifact.script.bytes(), first.artifact.provenance.bytes(), null)) |_| return error.ExpectedStaleArtifactRejection else |_| {}
}

test "V3 source route cannot skip a real edge or inherit V1 V2 policy capability" {
    const bytes = try branchSource();
    defer a.free(bytes);
    var parsed = try project.parse(a, bytes);
    defer parsed.deinit();
    var req = request(bytes);
    const skip = [_]u64{ stateId(&parsed, "dawn"), stateId(&parsed, "siege") };
    req.route_state_ids = &skip;
    try std.testing.expectError(error.MissingRouteEdge, preview.prepare(a, &parsed, policy, req, null));
    req.route_state_ids = null;
    for ([_][]const u8{ "v1", "v2", "v4" }) |version| {
        const bad = try std.mem.replaceOwned(u8, a, policy, "scene-author/v3", tryVersion(version));
        defer a.free(bad);
        req.expected_policy_sha256 = preview.digest(bad);
        if (preview.prepare(a, &parsed, bad, req, null)) |_| return error.ExpectedPolicyRejection else |_| {}
    }
}
fn tryVersion(version: []const u8) []const u8 {
    if (std.mem.eql(u8, version, "v1")) return "scene-author/v1";
    if (std.mem.eql(u8, version, "v2")) return "scene-author/v2";
    return "scene-author/v4";
}

test "V3 binds the actually hashed source bytes instead of a detached public Project AST" {
    const bytes_a = try initialSource();
    defer a.free(bytes_a);
    const bytes_b = try branchSource();
    defer a.free(bytes_b);
    var parsed_a = try project.parse(a, bytes_a);
    defer parsed_a.deinit();
    var parsed_b = try project.parse(a, bytes_b);
    defer parsed_b.deinit();
    // Deliberately borrowed shallow facade: no deinit, both owners live above.
    var forged = parsed_a;
    forged.ast = parsed_b.ast;
    const req = request(bytes_a);
    const honest = try preview.prepare(a, &parsed_a, policy, req, null);
    const repaired = try preview.prepare(a, &forged, policy, req, null);
    try std.testing.expectEqualStrings(honest.artifact.script.bytes(), repaired.artifact.script.bytes());
    try std.testing.expectEqualStrings(honest.artifact.provenance.bytes(), repaired.artifact.provenance.bytes());
    try preview.verify(a, &forged, policy, req, honest.artifact.script.bytes(), honest.artifact.provenance.bytes(), null);
    // The low-level artifact generator cannot know a supplied source hash's
    // authority. The source boundary must reject this valid B-graph/A-hash pair.
    const wire = @import("sme-scene-graph-artifact-v3");
    const projected_b = try @import("sme-author-graph-source-v3").profileV3(parsed_b.sourceAST(), null);
    const parsed_policy = try wire.Policy.parse(a, policy);
    const mislabeled = try wire.generateArtifact(a, &projected_b.graph, null, &parsed_policy, req.expected_source_sha256);
    if (preview.verify(a, &forged, policy, req, mislabeled.script.bytes(), mislabeled.provenance.bytes(), null)) |_| return error.ExpectedDetachedGraphRejection else |_| {}
}

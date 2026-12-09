const std = @import("std");
const initial = @import("sme-author-graph-initial-state-edit-v3");
const owner = @import("sme-author-graph-project-v3");
const cue = @import("sme-author-graph-cue-edit-v3");
const create = @import("sme-author-create-scene");
const work = @import("sme-author-workspace");
const project = @import("sme-author-project");
const graph = @import("sme-author-graph-source-v3");
const preview = @import("sme-author-graph-preview-v3");
const wire = @import("sme-scene-graph-artifact-v3");
const a = std.testing.allocator;
const t = std.testing;
fn source() ![]u8 {
    const names = [_][]const u8{ "dawn", "pursuit", "siege", "aftermath" };
    const stems = [_][]const u8{ "harmony", "bass", "motif", "percussion" };
    var recipe: create.Recipe = .{ .schema = "bugu.sme.scene-recipe/v2", .generation = 81, .project_name = "v3-canvas-edit", .timing = .{ .sample_rate_hz = 48000, .channels = 1, .loop_start = 0, .loop_end = 384000, .entry_frame = 0, .exit_frame = 96000, .fade_frames = 6000, .render_quantum = 256 }, .preview_preset = "two-cycles-v1", .scenes = undefined };
    inline for (names, 0..) |name, i| {
        recipe.scenes[i] = .{ .name = name, .stems = undefined };
        inline for (stems, 0..) |stem, j| recipe.scenes[i].stems[j] = .{ .name = stem, .path = std.fmt.comptimePrint("input/{d}-{d}.wav", .{ i, j }), .license = "fixture only; no media read" };
    }
    return create.generateProject(a, &recipe);
}

fn apply(doc: *work.Document, policy: []const u8, expected: []const u8, target: []const u8) !bool {
    return initial.apply(a, doc, doc.revision, policy, .{ .expected_source_sha256 = wire.exactBytesHash(doc.source()), .expected_policy_sha256 = wire.exactBytesHash(policy) }, .{ .expected_initial_state = expected, .initial_state = target }, doc.limits.source_bytes, null);
}
test "initial selection atomically binds all three references, arbitrary cycle starts and exact undo redo" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const original = try source();
    defer a.free(original);
    var doc = try work.Document.fromSource(a, tmp.dir, 1, .{}, original);
    defer doc.deinit();
    var prior: []const u8 = "dawn";
    for ([_][]const u8{ "siege", "aftermath", "pursuit", "dawn" }) |id| {
        const before = try a.dupe(u8, doc.source());
        defer a.free(before);
        try t.expect(try apply(&doc, wire.canonical_policy, prior, id));
        const edited = try a.dupe(u8, doc.source());
        defer a.free(edited);
        var parsed = try project.parse(a, edited);
        defer parsed.deinit();
        const ast = parsed.sourceAST();
        const projection = try graph.profileV3(ast, null);
        const selected = ast.lookup(.states, id).?;
        try t.expectEqual(selected, ast.metadata.initial_state);
        try t.expectEqual(projection.states[selected].segment_index, ast.tables.themes[0].initial_segment);
        try t.expectEqual(projection.states[selected].entry_cue_index, ast.tables.fills[0].target_entry);
        try t.expectEqual(@as(usize, 4), ast.tables.transitions.len);
        try t.expect(try doc.undo(doc.revision));
        try t.expectEqualStrings(before, doc.source());
        try t.expect(try doc.redo(doc.revision));
        try t.expectEqualStrings(edited, doc.source());
        prior = id;
    }
}
test "initial invalid, stale, no-op and history budget rejection preserve redo" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const original = try source();
    defer a.free(original);
    var doc = try work.Document.fromSource(a, tmp.dir, 1, .{}, original);
    defer doc.deinit();
    try t.expect(try apply(&doc, wire.canonical_policy, "dawn", "siege"));
    try t.expect(try doc.undo(doc.revision));
    const revision = doc.revision;
    try t.expectError(error.NoEditApplied, apply(&doc, wire.canonical_policy, "dawn", "dawn"));
    try t.expectError(error.UnexpectedInitialState, apply(&doc, wire.canonical_policy, "pursuit", "siege"));
    try t.expectError(error.UnknownRecord, apply(&doc, wire.canonical_policy, "dawn", "missing"));
    try t.expectError(error.InvalidAuthorId, apply(&doc, wire.canonical_policy, "dawn", ""));
    const request: initial.Request = .{ .expected_source_sha256 = wire.exactBytesHash(original), .expected_policy_sha256 = wire.exactBytesHash(wire.canonical_policy) };
    var stale = request;
    stale.expected_source_sha256[0] ^= 1;
    const action: initial.Action = .{ .expected_initial_state = "dawn", .initial_state = "siege" };
    try t.expectError(error.StaleGraphSource, initial.apply(a, &doc, revision, wire.canonical_policy, stale, action, doc.limits.source_bytes, null));
    stale = request;
    stale.expected_policy_sha256[0] ^= 1;
    try t.expectError(error.StaleGraphPolicy, initial.apply(a, &doc, revision, wire.canonical_policy, stale, action, doc.limits.source_bytes, null));
    try t.expectError(error.StaleRevision, initial.apply(a, &doc, revision - 1, wire.canonical_policy, request, action, doc.limits.source_bytes, null));
    const limits = doc.limits;
    doc.limits.history_bytes = original.len;
    try t.expectError(error.HistoryFull, apply(&doc, wire.canonical_policy, "dawn", "siege"));
    doc.limits = limits;
    try t.expectEqual(revision, doc.revision);
    try t.expectEqualStrings(original, doc.source());
    try t.expect(doc.canRedo());
}
test "initial selection retains explicit non-default Cue timing" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const original = try source();
    defer a.free(original);
    var doc = try work.Document.fromSource(a, tmp.dir, 1, .{}, original);
    defer doc.deinit();
    const policy = wire.canonical_cue_policy;
    try t.expect(try cue.apply(a, &doc, doc.revision, policy, .{ .expected_source_sha256 = wire.exactBytesHash(doc.source()), .expected_policy_sha256 = wire.exactBytesHash(policy) }, .{ .state = "dawn", .segment = "segment-0-dawn", .cue = "exit-0-dawn", .expected_tick = 3840, .tick = 3001 }, doc.limits.source_bytes, null));
    try t.expect(try apply(&doc, policy, "dawn", "pursuit"));
    var parsed = try project.parse(a, doc.source());
    defer parsed.deinit();
    const projection = try graph.profileWithCueTiming(parsed.sourceAST(), true, null);
    try t.expectEqual(@as(u64, 75025), projection.states[0].exit_frame);
    _ = try preview.prepare(a, &parsed, policy, .{ .expected_source_sha256 = wire.exactBytesHash(doc.source()), .expected_policy_sha256 = wire.exactBytesHash(policy) }, null);
}
test "initial unreachable start rejects without altering redo" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const original = try source();
    defer a.free(original);
    var doc = try work.Document.fromSource(a, tmp.dir, 1, .{}, original);
    defer doc.deinit();
    const policy = wire.canonical_policy;
    try t.expect(try owner.edge_edit.retarget(a, &doc, doc.revision, policy, .{ .expected_source_sha256 = wire.exactBytesHash(doc.source()), .expected_policy_sha256 = wire.exactBytesHash(policy) }, .{ .edge = "edge-3-aftermath", .expected_from = "aftermath", .expected_to = "dawn", .new_from = "aftermath", .new_to = "pursuit" }, doc.limits.source_bytes, null));
    const before = try a.dupe(u8, doc.source());
    defer a.free(before);
    const rev = doc.revision;
    if (apply(&doc, policy, "dawn", "siege")) |_| return error.ExpectedUnreachableRejection else |_| {}
    try t.expectEqualStrings(before, doc.source());
    try t.expectEqual(rev, doc.revision);
}
test "initial selection uses authored identities with nonmatching state storage order" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const original = try source();
    defer a.free(original);
    const edit = @import("sme-author-source-edit");
    var parsed = try project.parse(a, original);
    defer parsed.deinit();
    const first = try edit.recordSpan(&parsed, .{ .table = .states, .id = "dawn" });
    const last = try edit.recordSpan(&parsed, .{ .table = .states, .id = "aftermath" });
    var splices = [_]owner.edge_edit.Splice{ .{ .span = first, .text = original[last.start..last.end] }, .{ .span = last, .text = original[first.start..first.end] } };
    const reordered = try owner.edge_edit.spliceSource(a, original, &splices, original.len);
    defer a.free(reordered);
    var doc = try work.Document.fromSource(a, tmp.dir, 1, .{}, reordered);
    defer doc.deinit();
    try t.expect(try apply(&doc, wire.canonical_policy, "dawn", "aftermath"));
    var checked = try project.parse(a, doc.source());
    defer checked.deinit();
    try t.expectEqual(@as(u32, 0), checked.sourceAST().metadata.initial_state);
    const projection = try graph.profileV3(checked.sourceAST(), null);
    try t.expectEqual(@as(u32, 3), projection.states[0].segment_index);
}
fn allocationExercise(allocator: std.mem.Allocator, doc: *work.Document) !void {
    const before = try a.dupe(u8, doc.source());
    defer a.free(before);
    const revision = doc.revision;
    const undo_len = doc.undo_history.len;
    const redo_len = doc.redo_history.len;
    _ = initial.apply(allocator, doc, revision, wire.canonical_policy, .{ .expected_source_sha256 = wire.exactBytesHash(doc.source()), .expected_policy_sha256 = wire.exactBytesHash(wire.canonical_policy) }, .{ .expected_initial_state = "dawn", .initial_state = "siege" }, doc.limits.source_bytes, null) catch |err| {
        try t.expectEqualStrings(before, doc.source());
        try t.expectEqual(revision, doc.revision);
        try t.expectEqual(undo_len, doc.undo_history.len);
        try t.expectEqual(redo_len, doc.redo_history.len);
        return err;
    };
    try t.expect(try doc.undo(doc.revision));
}
test "initial scratch allocation failures leave exact source and history intact" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const original = try source();
    defer a.free(original);
    var doc = try work.Document.fromSource(a, tmp.dir, 1, .{}, original);
    defer doc.deinit();
    try t.expect(try apply(&doc, wire.canonical_policy, "dawn", "siege"));
    try t.expect(try doc.undo(doc.revision));
    try t.checkAllAllocationFailures(a, allocationExercise, .{&doc});
    try t.expect(doc.canRedo());
}

test "composed profiles are read-only for initial selection and final Document allocation is atomic" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const original = try source();
    defer a.free(original);
    for ([_][]const u8{ "bugu.stinger-overlay.v1", "bugu.fixed-sidechain.v1" }) |id| {
        const composed = try std.fmt.allocPrint(a, "{s}\n[[author_metadata]]\nid=\"{s}\"\noptional=true\nvalue='{{}}'\n", .{ original, id });
        defer a.free(composed);
        var doc = try work.Document.fromSource(a, tmp.dir, 1, .{}, composed);
        defer doc.deinit();
        var parsed = try project.parse(a, composed);
        defer parsed.deinit();
        try t.expect(!initial.supported(&parsed));
        try t.expectError(error.UnsupportedInitialStateProfile, apply(&doc, wire.canonical_policy, "dawn", "siege"));
        try t.expectEqualStrings(composed, doc.source());
        try t.expect(!doc.canUndo());
    }
    var doc = try work.Document.fromSource(a, tmp.dir, 1, .{}, original);
    defer doc.deinit();
    try t.expect(try apply(&doc, wire.canonical_policy, "dawn", "siege"));
    try t.expect(try doc.undo(doc.revision));
    const rev = doc.revision;
    var failing = t.FailingAllocator.init(a, .{ .fail_index = 0 });
    doc.allocator = failing.allocator();
    defer doc.allocator = a;
    try t.expectError(error.OutOfMemory, apply(&doc, wire.canonical_policy, "dawn", "siege"));
    try t.expect(failing.has_induced_failure);
    try t.expectEqual(rev, doc.revision);
    try t.expectEqualStrings(original, doc.source());
    try t.expect(doc.canRedo());
}

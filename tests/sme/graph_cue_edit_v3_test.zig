const std = @import("std");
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

fn action(bytes: []const u8, tick: u64) !cue.Action {
    var parsed = try project.parse(a, bytes);
    defer parsed.deinit();
    const projected = try graph.profileWithCueTiming(parsed.sourceAST(), true, null);
    const first = projected.states[0];
    // Fixture identities, independently checked against actual projection below.
    const id = for (parsed.sourceAST().authors) |author| {
        if (author.table == .cues and author.index == first.exit_cue_index) break author.id;
    } else return error.MissingCue;
    try t.expectEqualStrings("exit-0-dawn", id);
    return .{ .state = "dawn", .segment = "segment-0-dawn", .cue = "exit-0-dawn", .expected_tick = parsed.sourceAST().tables.cues[first.exit_cue_index].tick, .tick = tick };
}
fn apply(doc: *work.Document, selected_policy: []const u8, edit: cue.Action) !bool {
    return cue.apply(a, doc, doc.revision, selected_policy, .{ .expected_source_sha256 = wire.exactBytesHash(doc.source()), .expected_policy_sha256 = wire.exactBytesHash(selected_policy) }, edit, doc.limits.source_bytes, null);
}
test "exit Cue source transaction preserves all other fields and exact undo redo" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const original = try source();
    defer a.free(original);
    var doc = try work.Document.fromSource(a, tmp.dir, 1, .{}, original);
    defer doc.deinit();
    try t.expect(try apply(&doc, wire.canonical_cue_policy, try action(original, 3001)));
    try t.expectEqual(@as(u64, 2), doc.revision);
    try t.expectEqual(@as(usize, 1), doc.undo_history.len);
    const edited = try a.dupe(u8, doc.source());
    defer a.free(edited);
    var parsed = try project.parse(a, edited);
    defer parsed.deinit();
    const projection = try graph.profileWithCueTiming(parsed.sourceAST(), true, null);
    try t.expectEqual(@as(u64, 75025), projection.states[0].exit_frame);
    if (graph.profileV3(parsed.sourceAST(), null)) |_| return error.ExpectedFixedProfileRejection else |_| {}
    _ = try preview.prepare(a, &parsed, wire.canonical_cue_policy, .{ .expected_source_sha256 = wire.exactBytesHash(edited), .expected_policy_sha256 = wire.exactBytesHash(wire.canonical_cue_policy) }, null);
    try t.expect(try doc.undo(doc.revision));
    try t.expectEqualStrings(original, doc.source());
    try t.expect(try doc.redo(doc.revision));
    try t.expectEqualStrings(edited, doc.source());
    try t.expect(!try apply(&doc, wire.canonical_cue_policy, try action(edited, 3001)));
}
test "legacy policy and malformed Cue commands preserve redo and source" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const original = try source();
    defer a.free(original);
    var doc = try work.Document.fromSource(a, tmp.dir, 1, .{}, original);
    defer doc.deinit();
    const valid = try action(original, 4000);
    try t.expectError(error.ExplicitCueTimingRequired, apply(&doc, wire.canonical_policy, valid));
    try t.expect(try apply(&doc, wire.canonical_cue_policy, valid));
    try t.expect(try doc.undo(doc.revision));
    const revision = doc.revision;
    var invalid = valid;
    invalid.tick = 4609;
    try t.expectError(error.ExitCueTickOutOfRange, apply(&doc, wire.canonical_cue_policy, invalid));
    invalid = valid;
    invalid.expected_tick = 3000;
    try t.expectError(error.UnexpectedCueMembership, apply(&doc, wire.canonical_cue_policy, invalid));
    invalid = valid;
    invalid.state = "pursuit";
    try t.expectError(error.UnexpectedCueMembership, apply(&doc, wire.canonical_cue_policy, invalid));
    invalid = valid;
    invalid.cue = "missing";
    try t.expectError(error.UnknownRecord, apply(&doc, wire.canonical_cue_policy, invalid));
    try t.expectEqual(revision, doc.revision);
    try t.expectEqualStrings(original, doc.source());
    try t.expect(doc.canRedo());
    try t.expect(try doc.redo(doc.revision));
}

test "Cue stale hashes and history budget failures preserve an existing redo branch" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const original = try source();
    defer a.free(original);
    var doc = try work.Document.fromSource(a, tmp.dir, 1, .{}, original);
    defer doc.deinit();
    const valid = try action(original, 3001);
    try t.expect(try apply(&doc, wire.canonical_cue_policy, valid));
    try t.expect(try doc.undo(doc.revision));
    const revision = doc.revision;
    const request: cue.Request = .{ .expected_source_sha256 = wire.exactBytesHash(original), .expected_policy_sha256 = wire.exactBytesHash(wire.canonical_cue_policy) };
    var bad = request;
    bad.expected_source_sha256[0] ^= 1;
    try t.expectError(error.StaleGraphSource, cue.apply(a, &doc, revision, wire.canonical_cue_policy, bad, valid, doc.limits.source_bytes, null));
    bad = request;
    bad.expected_policy_sha256[0] ^= 1;
    try t.expectError(error.StaleGraphPolicy, cue.apply(a, &doc, revision, wire.canonical_cue_policy, bad, valid, doc.limits.source_bytes, null));
    const limits = doc.limits;
    doc.limits.history_bytes = original.len;
    try t.expectError(error.HistoryFull, apply(&doc, wire.canonical_cue_policy, valid));
    doc.limits = limits;
    var failing = std.testing.FailingAllocator.init(a, .{ .fail_index = 0 });
    try t.expectError(error.OutOfMemory, cue.apply(failing.allocator(), &doc, revision, wire.canonical_cue_policy, request, valid, doc.limits.source_bytes, null));
    try t.expectEqual(revision, doc.revision);
    try t.expectEqualStrings(original, doc.source());
    try t.expect(doc.canRedo());
    try t.expect(try doc.redo(doc.revision));
}

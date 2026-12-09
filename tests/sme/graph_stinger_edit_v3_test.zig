const std = @import("std");
const stinger = @import("sme-author-graph-stinger-edit-v3");
const create = @import("sme-author-create-scene");
const work = @import("sme-author-workspace");
const project = @import("sme-author-project");
const wire = @import("sme-scene-graph-artifact-v3");
const a = std.testing.allocator;
const t = std.testing;
const definition = "{\"schema\":\"bugu.sme.stinger-overlay-author/v1\",\"stinger_id\":\"0000000000000101\",\"source_path\":\"input/stinger.wav\",\"audio_sha256\":\"" ++ "0" ** 64 ++ "\",\"frames\":24000,\"sync\":\"next_beat\"}";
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

fn request(bytes: []const u8, policy: []const u8) stinger.Request {
    return .{ .expected_source_sha256 = wire.exactBytesHash(bytes), .expected_policy_sha256 = wire.exactBytesHash(policy) };
}
fn apply(doc: *work.Document, policy: []const u8, value: []const u8) !bool {
    return stinger.apply(a, doc, doc.revision, policy, request(doc.source(), policy), .{ .definition = value }, doc.limits.source_bytes, null);
}
test "overlay author edit preserves compiler source and exact undo redo reopen" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const original = try source();
    defer a.free(original);
    var doc = try work.Document.fromSource(a, tmp.dir, 1, .{}, original);
    defer doc.deinit();
    try t.expect(try apply(&doc, wire.canonical_policy, definition));
    const edited = try a.dupe(u8, doc.source());
    defer a.free(edited);
    var before = try project.parse(a, original);
    defer before.deinit();
    var after = try project.parse(a, edited);
    defer after.deinit();
    try t.expectEqualStrings(before.compilerSource(), after.compilerSource());
    const parsed = (try stinger.parse(a, &after)).?;
    try t.expectEqualStrings("input/stinger.wav", parsed.path());
    try t.expectEqual(stinger.overlay.Sync.next_beat, parsed.sync);
    try t.expectEqual(@as(u64, 2), doc.revision);
    try t.expect(try doc.undo(doc.revision));
    try t.expectEqualStrings(original, doc.source());
    try t.expect(try doc.redo(doc.revision));
    try t.expectEqualStrings(edited, doc.source());
    var reopened = try work.Document.fromSource(a, tmp.dir, 1, .{}, edited);
    defer reopened.deinit();
    var snapshot = try project.parse(a, reopened.source());
    defer snapshot.deinit();
    try t.expectEqualDeep(parsed, (try stinger.parse(a, &snapshot)).?);
    try t.expectError(error.UnchangedOverlayDefinition, apply(&doc, wire.canonical_policy, definition));
}
test "overlay bad definition stale guards and Cue profile preserve source and redo" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const original = try source();
    defer a.free(original);
    var doc = try work.Document.fromSource(a, tmp.dir, 1, .{}, original);
    defer doc.deinit();
    try t.expect(try apply(&doc, wire.canonical_policy, definition));
    try t.expect(try doc.undo(doc.revision));
    const revision = doc.revision;
    try t.expectError(error.InvalidOverlayField, apply(&doc, wire.canonical_policy, "{}"));
    try t.expectError(error.UnsupportedOverlayProfile, apply(&doc, wire.canonical_cue_policy, definition));
    try t.expectError(error.StaleRevision, stinger.apply(a, &doc, 0, wire.canonical_policy, request(original, wire.canonical_policy), .{ .definition = definition }, doc.limits.source_bytes, null));
    var stale = request(original, wire.canonical_policy);
    stale.expected_source_sha256[0] ^= 1;
    try t.expectError(error.StaleGraphSource, stinger.apply(a, &doc, revision, wire.canonical_policy, stale, .{ .definition = definition }, doc.limits.source_bytes, null));
    stale = request(original, wire.canonical_policy);
    stale.expected_policy_sha256[0] ^= 1;
    try t.expectError(error.StaleGraphPolicy, stinger.apply(a, &doc, revision, wire.canonical_policy, stale, .{ .definition = definition }, doc.limits.source_bytes, null));
    try t.expectEqualStrings(original, doc.source());
    try t.expectEqual(revision, doc.revision);
    try t.expect(doc.canRedo());
}

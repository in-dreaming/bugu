//! Default unit-test roots intentionally retain legacy admission. Positive
//! versioned executable replay is covered by constant_tempo_stinger_author_v1_process.py.
const std = @import("std");
const core = @import("sme-author-graph-project-v3");
const create = @import("sme-author-create-scene");
const timing = core.wire.constant_tempo;
const a = std.testing.allocator;
const definition = "{\"schema\":\"bugu.sme.stinger-overlay-author/v1\",\"stinger_id\":\"0000000000000101\",\"source_path\":\"input/stinger.wav\",\"audio_sha256\":\"" ++ "0" ** 64 ++ "\",\"frames\":24000,\"sync\":\"next_beat\"}";
fn recipe(bpm: u32) !create.Recipe {
    const t = try timing.facts(bpm);
    var result: create.Recipe = .{ .schema = create.constant_recipe_schema, .profile = timing.profile, .bpm = bpm, .generation = 1, .project_name = "tempo-test", .timing = .{ .sample_rate_hz = 48000, .channels = 1, .loop_start = 0, .loop_end = t.loop_frames, .entry_frame = 0, .exit_frame = t.bar_frames, .fade_frames = 6000, .render_quantum = 256 }, .preview_preset = "two-cycles-v1", .scenes = undefined };
    inline for ([_][]const u8{ "dawn", "pursuit", "siege", "aftermath" }, 0..) |name, i| {
        result.scenes[i] = .{ .name = name, .stems = undefined };
        inline for ([_][]const u8{ "harmony", "bass", "motif", "percussion" }, 0..) |stem, j| result.scenes[i].stems[j] = .{ .name = stem, .path = std.fmt.comptimePrint("input/{d}-{d}.wav", .{ i, j }), .license = "test declaration" };
    }
    return result;
}

fn actionFor(doc: *const core.work.Document, operation: core.Operation) core.Action {
    return .{ .operation = operation, .expected_revision = doc.revision, .expected_source_sha256 = core.Hash.of(doc.source()) };
}
test "ordinary native test roots retain all five constant tempo overlay guards" {
    try std.testing.expect(!core.constant_tempo_stinger_v1);
    for ([_]u32{ 120, 125, 128, 144, 150 }) |bpm| {
        const r = try recipe(bpm);
        const text = try create.generateProject(a, &r);
        defer a.free(text);
        const policy = try create.generateSpec(a, &r);
        defer a.free(policy);
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var doc = try core.work.Document.fromSource(a, tmp.dir, 1, .{}, text);
        defer doc.deinit();
        var action = actionFor(&doc, .set_stinger_overlay);
        action.set_stinger_overlay = .{ .definition = definition };
        try std.testing.expectError(error.UnsupportedConstantTempoOperation, core.applyAction(a, &doc, policy, action));
        const request: core.stinger_edit.Request = .{ .expected_source_sha256 = core.wire.exactBytesHash(text), .expected_policy_sha256 = core.wire.exactBytesHash(policy) };
        try std.testing.expectError(error.UnsupportedConstantTempoOperation, core.stinger_edit.apply(a, &doc, doc.revision, policy, request, .{ .definition = definition }, core.max_source_bytes, null));
        try std.testing.expectEqualStrings(text, doc.source());
        try std.testing.expectEqual(@as(u64, 1), doc.revision);
    }
}

test "ordinary author roots reject independent resident media replacement" {
    try std.testing.expect(!core.stinger_media_replace_v1);
    var state: core.State = undefined;
    var failure: core.producer.Failure = .{};
    try std.testing.expectError(error.UnsupportedStingerMediaReplacement, state.stingerMediaCheck(std.testing.io, "{}", "", &failure));
}

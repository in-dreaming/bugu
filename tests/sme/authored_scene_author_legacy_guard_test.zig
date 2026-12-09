//! Ordinary author roots never infer the authored timing role from JSON.
const std = @import("std");
const core = @import("sme-author-graph-project-v3");
test "ordinary author root rejects authored timing action before typed replay" {
    try std.testing.expect(!core.authored_scene_author_v1);
    const bytes =
        \\{"schema":"bugu.sme.scene-edit/v3","expected_project_sha256":"0000000000000000000000000000000000000000000000000000000000000000","expected_policy_sha256":"0000000000000000000000000000000000000000000000000000000000000000","expected_provenance_sha256":"0000000000000000000000000000000000000000000000000000000000000000","expected_revision":1,"actions":[{"operation":"set_authored_timing","expected_revision":1,"expected_source_sha256":"0000000000000000000000000000000000000000000000000000000000000000","set_authored_timing":{"tempo_id":"tempo","loop_end_tick":15360,"regions":[],"exit_cues":[],"transitions":[]}}]}
    ;
    try std.testing.expectError(error.UnsupportedAuthoredTimingOperation, core.parsePlan(std.testing.allocator, bytes));
}
test "ordinary action serialization does not acquire authored null payload" {
    const action: core.Action = .{ .operation = .undo, .expected_revision = 1, .expected_source_sha256 = core.Hash.of("source") };
    const bytes = try std.json.Stringify.valueAlloc(std.testing.allocator, action, .{ .emit_null_optional_fields = false });
    defer std.testing.allocator.free(bytes);
    try std.testing.expect(std.mem.indexOf(u8, bytes, "set_authored_timing") == null);
    try std.testing.expect(std.mem.indexOf(u8, bytes, "null") == null);
}

test "ordinary author root still requires markers before project admission" {
    try std.testing.expect(!core.authored_scene_author_v1);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(std.testing.io, "audio", .default_dir);
    try std.testing.expectError(error.MissingProjectDirectory, core.initialize(std.testing.allocator, std.testing.io, tmp.dir, "policy.json"));
}

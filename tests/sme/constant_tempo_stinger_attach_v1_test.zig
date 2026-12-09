//! Default test roots never gain initial attachment authority.
const std = @import("std");
const core = @import("sme-author-graph-project-v3");
test "ordinary roots reject both initial attachment entry points and candidate" {
    try std.testing.expect(!core.stinger_attach_v1 and !core.constant_tempo_stinger_v1);
    var state: core.State = undefined;
    var failure: core.producer.Failure = .{};
    var status: core.publication.PublicationStatus = .{};
    try std.testing.expectError(error.UnsupportedStingerAttachment, core.stingerAttachCheck(&state, std.testing.io, "{}", "", &failure));
    try std.testing.expectError(error.UnsupportedStingerAttachment, core.stingerAttach(&state, std.testing.io, "{}", "", undefined, "unused", .none, &status, &failure));
    var parsed: core.project.Project = undefined;
    try std.testing.expectError(error.UnsupportedStingerAttachment, core.stinger_edit.attachmentCandidate(std.testing.allocator, &parsed, "{}", 64000));
}

const request = "{\"schema\":\"bugu.sme.constant-tempo-stinger-attach-request/v1\",\"expected_project_sha256\":\"" ++ "0" ** 64 ++ "\",\"expected_policy_sha256\":\"" ++ "0" ** 64 ++ "\",\"expected_provenance_sha256\":\"" ++ "0" ** 64 ++ "\",\"expected_revision\":1,\"input_bytes\":46,\"input_sha256\":\"" ++ "0" ** 64 ++ "\",\"frames\":1,\"stinger_id\":\"ffffffffffffffff\",\"sync\":\"immediate\",\"acknowledge_history_reset\":true}";
test "attachment request preserves strict JSON integer bool and string tokens" {
    const a = std.testing.allocator;
    var good = try core.parseStingerAttachRequest(a, request);
    defer good.deinit();
    try std.testing.expectEqualStrings("ffffffffffffffff", good.value.stinger_id);
    const changes = .{
        .{ "\"expected_revision\":1", "\"expected_revision\":\"1\"" },
        .{ "\"expected_revision\":1", "\"expected_revision\":1.0" },
        .{ "\"expected_revision\":1", "\"expected_revision\":1e0" },
        .{ "\"expected_revision\":1", "\"expected_revision\":-1" },
        .{ "\"input_bytes\":46", "\"input_bytes\":\"46\"" },
        .{ "\"frames\":1", "\"frames\":\"1\"" },
        .{ "\"acknowledge_history_reset\":true", "\"acknowledge_history_reset\":\"true\"" },
        .{ "\"stinger_id\":\"ffffffffffffffff\"", "\"stinger_id\":18446744073709551615" },
        .{ "\"frames\":1", "\"frames\":1,\"frames\":1" },
        .{ "\"frames\":1", "\"frames\":1,\"unknown\":true" },
    };
    inline for (changes) |change| {
        const bad = try std.mem.replaceOwned(u8, a, request, change[0], change[1]);
        defer a.free(bad);
        if (core.parseStingerAttachRequest(a, bad)) |parsed| {
            parsed.deinit();
            return error.ExpectedStrictRejection;
        } else |_| {}
    }
}
test "attachment receipt ID encoding preserves full u64" {
    const a = std.testing.allocator;
    const text = try core.json(a, core.producer.shared.Id{ .value = std.math.maxInt(u64) });
    defer a.free(text);
    try std.testing.expectEqualStrings("\"ffffffffffffffff\"", text);
}

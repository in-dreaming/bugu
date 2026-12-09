//! Ordinary test-runner roots must not acquire the media replacement role.
const std = @import("std");
const core = @import("sme-author-graph-project-v3");
test "ordinary roots reject both replacement entry points and metadata candidate" {
    try std.testing.expect(!core.stinger_media_replace_v1);
    var state: core.State = undefined;
    var failure: core.producer.Failure = .{};
    var status: core.publication.PublicationStatus = .{};
    try std.testing.expectError(error.UnsupportedStingerMediaReplacement, state.stingerMediaCheck(std.testing.io, "{}", "", &failure));
    try std.testing.expectError(error.UnsupportedStingerMediaReplacement, state.stingerMediaReplace(std.testing.io, "{}", "", undefined, "unused", .none, &status, &failure));
    var parsed: core.project.Project = undefined;
    try std.testing.expectError(error.UnsupportedStingerMediaReplacement, core.stinger_edit.replacementCandidate(std.testing.allocator, &parsed, @splat(0), 1, 64000));
}

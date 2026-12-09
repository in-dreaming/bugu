//! Ordinary roots never gain the separate Stinger checkpoint capability.
const std = @import("std");
const core = @import("sme-author-graph-project-v3");
test "ordinary roots refuse both Stinger checkpoint modes before state access" {
    try std.testing.expect(!core.stinger_checkpoint_v1);
    var state: core.State = undefined;
    var failure: core.producer.Failure = .{};
    var status: core.publication.PublicationStatus = .{};
    try std.testing.expectError(error.UnsupportedStingerCheckpoint, state.stingerCheckpointCheck(std.testing.io, "{}", &failure));
    try std.testing.expectError(error.UnsupportedStingerCheckpoint, state.stingerCheckpoint(std.testing.io, "{}", undefined, "unused", .none, &status, &failure));
}

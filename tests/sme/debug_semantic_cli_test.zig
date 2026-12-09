const std = @import("std");
const entry = @import("sme-debug-semantic-cli");
test "semantic debugger profile is explicit before file IO and never inferred from tape" {
    const t = std.testing;
    try entry.validateProfile(&.{ "replay", "--bank", "bank with spaces", "--tape", "unopened", "--admission", "joint_service_reads", "--pacing", "notified_v1" });
    try entry.validateProfile(&.{ "record", "--admission", "joint_service_reads", "--pacing", "notified_v1" });
    try entry.validateProfile(&.{"--help"});
    try t.expectError(error.ExplicitDebuggerProfileRequired, entry.validateProfile(&.{ "replay", "--tape", "unopened" }));
    try t.expectError(error.UnsupportedDebuggerProfile, entry.validateProfile(&.{ "replay", "--admission", "native_attempt", "--pacing", "notified_v1" }));
    try t.expectError(error.UnsupportedDebuggerProfile, entry.validateProfile(&.{ "replay", "--admission", "joint_service_reads", "--pacing", "legacy_poll" }));
    try t.expectError(error.DuplicateArgument, entry.validateProfile(&.{ "replay", "--admission", "joint_service_reads", "--admission", "joint_service_reads" }));
    try t.expectError(error.MissingArgument, entry.validateProfile(&.{ "replay", "--bank" }));
    try t.expectError(error.ArgumentLimit, entry.validateProfile(&.{ "replay", "--bank", "bad\x00path" }));
    try t.expectError(error.InvalidMode, entry.validateProfile(&.{"repair"}));
}

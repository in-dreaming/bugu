//! Explicit compilation-root adapter; the existing suite stays in this module.
test "partitioned544 suite registration" {
    try @import("std").testing.expect(@import("music").CausalRecordingV1.format.compiled_resource_profile == .partitioned544);
    _ = @import("public_causal_validation_test.zig");
}

//! Explicit standalone approved-extension gate. Fails if header lookup accidentally
//! resolves the old pin; shared translation tests are actually executed below.
const platform = @import("sme-ui-platform");
const std = @import("std");
test "approved-extension gate requires actual v2 declarations" {
    try std.testing.expect(platform.native_v2_available);
}

test "approved-extension executes ownership and invalid event translation checks" {
    try std.testing.expect(platform.native_v2_available);
    try @import("platform-tests").translationChecks();
}

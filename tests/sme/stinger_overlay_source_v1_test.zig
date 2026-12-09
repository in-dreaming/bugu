//! Source-only candidate; compile/run qualification remains pending.
const std = @import("std");
const overlay = @import("sme-stinger-overlay-source-v1");
test {
    std.testing.refAllDecls(overlay);
}

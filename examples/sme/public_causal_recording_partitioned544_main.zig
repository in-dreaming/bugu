//! Explicit larger resource artifact; runtime selection still defaults to 256.
const std = @import("std");
comptime {
    if (@import("music").CausalRecordingV1.format.compiled_resource_profile != .partitioned544)
        @compileError("partitioned544 CLI requires its explicit resource module graph");
}
pub fn main(init: std.process.Init) void {
    @import("sme-public-causal-example").main(init);
}

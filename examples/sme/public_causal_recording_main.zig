//! CLI entry; shared implementation is also exercised by integration tests.
const std = @import("std");
pub fn main(init: std.process.Init) void {
    @import("sme-public-causal-example").main(init);
}

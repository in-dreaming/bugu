//! Explicit fixed-sidechain producer entry; no ordinary profile fallback.
const std = @import("std");
pub fn main(init: std.process.Init) void {
    @import("sme-sidechain-bundle-v1-cli").main(init);
}

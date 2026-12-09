//! Standalone wrapper keeps the oracle module independently testable.
const std = @import("std");
const oracle = @import("sme-scene-graph-oracle-v3");
pub fn main(init: std.process.Init) !void {
    try oracle.main(init);
}

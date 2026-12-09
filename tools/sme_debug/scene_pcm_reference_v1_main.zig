//! Independent pre-DSP PCM export for composition qualification.
const std = @import("std");
const oracle = @import("sme-scene-graph-oracle-v3");
pub fn main(init: std.process.Init) !void {
    return oracle.mainReferenceExport(init);
}

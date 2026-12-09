//! Independent constant-tempo pre-DSP export. Requires --expected-bpm.
const std = @import("std");
const oracle = @import("sme-scene-graph-oracle-v3");
pub fn main(init: std.process.Init) !void {
    return oracle.mainConstantTempoReferenceExport(init);
}

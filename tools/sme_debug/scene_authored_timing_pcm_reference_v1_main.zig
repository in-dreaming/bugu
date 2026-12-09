//! Independent authored timing pre-DSP reference; no production Clock or mixer.
const std = @import("std");
const oracle = @import("sme-scene-graph-oracle-v3");
pub fn main(init: std.process.Init) !void { return oracle.mainAuthoredTimingReferenceExport(init); }

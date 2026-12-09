//! Explicit constant-tempo mixed oracle; legacy entry stays fixed-only.
const std = @import("std");
const scene = @import("sme-scene-graph-oracle-v3");
pub const pcm = scene.tempo_overlay_math;
pub fn main(init: std.process.Init) !void {
    try scene.mainConstantTempoOverlay(init);
}

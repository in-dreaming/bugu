//! Explicit mixed oracle entry. Legacy scene-only verification is unchanged.
const std = @import("std");
const scene = @import("sme-scene-graph-oracle-v3");
pub const pcm = scene.overlay_pcm;
pub fn main(init: std.process.Init) !void {
    try scene.mainOverlay(init);
}

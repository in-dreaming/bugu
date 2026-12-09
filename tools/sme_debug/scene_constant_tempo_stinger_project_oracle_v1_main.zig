const std = @import("std");
const oracle = @import("sme-scene-constant-tempo-stinger-oracle-v1");
pub fn main(init: std.process.Init) !void {
    try oracle.main(init);
}

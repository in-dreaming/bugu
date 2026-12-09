const std = @import("std");
const oracle = @import("sme-scene-stinger-oracle-v1");
test {
    std.testing.refAllDecls(oracle);
    std.testing.refAllDecls(oracle.pcm);
}

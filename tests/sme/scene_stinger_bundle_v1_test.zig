const std = @import("std");
const bundle = @import("sme-scene-stinger-bundle-v1");
test {
    std.testing.refAllDecls(bundle);
}

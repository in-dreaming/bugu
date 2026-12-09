//! Positive authored-author tests only. The standard runner comes from the
//! same Zig toolchain selected by the build graph; no protocol is reimplemented.
const standard = @import("sme-standard-test-runner");
pub const authored_scene_author_v1 = true;
pub const main = standard.main;
pub const std_options = standard.std_options;

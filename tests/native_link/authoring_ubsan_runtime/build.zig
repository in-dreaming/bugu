const std = @import("std");
pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const mod = b.createModule(.{ .root_source_file = b.path("entry.zig"), .target = target, .optimize = optimize, .link_libc = true });
    mod.addCSourceFile(.{ .file = b.path("checked.c"), .flags = &.{"-fsanitize=undefined"} });
    const lib = b.addLibrary(.{ .name = "checked", .linkage = .static, .root_module = mod });
    lib.bundle_compiler_rt = true;
    lib.bundle_ubsan_rt = b.option(bool, "bundle-ubsan", "Bundle runtime") orelse false;
    b.installArtifact(lib);
}

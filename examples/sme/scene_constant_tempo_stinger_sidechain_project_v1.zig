//! Explicit fixed sidechain outer consumer. Legacy five-file bundles are not upgraded.
const std = @import("std");
const runner = @import("sme-scene-graph-bundle-runner-v3");
pub fn main(init: std.process.Init) void {
    var storage: [32 * 1024]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&storage);
    var args = std.process.Args.Iterator.initAllocator(init.minimal.args, fixed.allocator()) catch std.process.exit(2);
    defer args.deinit();
    _ = args.skip();
    var directory: ?[]const u8 = null;
    var output: ?[]const u8 = null;
    while (args.next()) |arg| {
        if (std.mem.eql(u8, arg, "--bundle") and directory == null) directory = args.next() orelse std.process.exit(2) else if (std.mem.eql(u8, arg, "--output-dir") and output == null) output = args.next() orelse std.process.exit(2) else std.process.exit(2);
    }
    if (directory == null or output == null) {
        std.debug.print("Usage: scene-constant-tempo-stinger-sidechain-project-v1 --bundle <bundle> --output-dir <fresh-directory>\n", .{});
        std.process.exit(2);
    }
    const result = runner.executeConstantTempoSidechain(init, .{ .bundle_dir = directory.?, .output = output.? }) catch |err| {
        std.debug.print("scene-constant-tempo-stinger-sidechain-project-v1: {s}; preserve partial artifacts\n", .{@errorName(err)});
        std.process.exit(1);
    };
    if (!result.passed) {
        std.debug.print("scene-constant-tempo-stinger-sidechain-project-v1: {s}; cleanup={s}\n", .{ result.error_name orelse "execution contract", result.cleanup_error orelse "none" });
        std.process.exit(1);
    }
    std.Io.File.stdout().writeStreamingAll(init.io, "scene-constant-tempo-stinger-sidechain-project-v1: PASS (runtime execution only; pcm_qualified=false)\n") catch std.process.exit(1);
}

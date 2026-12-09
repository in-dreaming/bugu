//! Explicit V3 consumer. Complete five-file bundle only; no fixture fallback.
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
    var hold_loop_boundary = false;
    while (args.next()) |arg| {
        if (std.mem.eql(u8, arg, "--bundle") and directory == null) directory = args.next() orelse std.process.exit(2) else if (std.mem.eql(u8, arg, "--output-dir") and output == null) output = args.next() orelse std.process.exit(2) else if (std.mem.eql(u8, arg, "--hold-loop-boundary") and !hold_loop_boundary) hold_loop_boundary = true else std.process.exit(2);
    }
    if (directory == null or output == null) {
        std.debug.print("Usage: scene-graph-project-v3 --bundle <bundle> --output-dir <fresh-directory> [--hold-loop-boundary]\n", .{});
        std.process.exit(2);
    }
    const result = runner.execute(init, .{ .bundle_dir = directory.?, .output = output.?, .hold_loop_boundary = hold_loop_boundary }) catch |err| {
        std.debug.print("scene-graph-project-v3: {s}; preserve partial artifacts\n", .{@errorName(err)});
        std.process.exit(1);
    };
    if (!result.passed) {
        std.debug.print("scene-graph-project-v3: {s}; cleanup={s}\n", .{ result.error_name orelse "execution contract", result.cleanup_error orelse "none" });
        std.process.exit(1);
    }
    std.Io.File.stdout().writeStreamingAll(init.io, "scene-graph-project-v3: PASS (bounded execution; independent PCM oracle still required)\n") catch std.process.exit(1);
}

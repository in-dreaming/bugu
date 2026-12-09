//! Thin downstream consumer: only the exported audio/scene module boundary.
//! No fixture names, generation, bank hashes, private tables or runtime handles.
const std = @import("std");
const bundle = @import("sme-scene-bundle");
const runner = @import("sme-scene-bundle-runner");

fn resolveProject(allocator: std.mem.Allocator, io: std.Io, bank_bytes: []const u8, script_bytes: []const u8, manifest_bytes: ?[]const u8, diagnostic: *bundle.Diagnostic) !bundle.Resolved {
    _ = io;
    return bundle.inspectVerified(allocator, manifest_bytes orelse return error.MissingBundleManifest, bank_bytes, script_bytes, diagnostic);
}

pub fn main(init: std.process.Init) void {
    var arguments = std.process.Args.Iterator.initAllocator(init.minimal.args, init.gpa) catch std.process.exit(2);
    defer arguments.deinit();
    _ = arguments.skip();
    var directory: ?[]const u8 = null;
    var output: ?[]const u8 = null;
    while (arguments.next()) |arg| {
        if (std.mem.eql(u8, arg, "--bundle") and directory == null) {
            directory = arguments.next() orelse std.process.exit(2);
        } else if (std.mem.eql(u8, arg, "--output-dir") and output == null) {
            output = arguments.next() orelse std.process.exit(2);
        } else {
            std.debug.print("Usage: scene-project --bundle <bundle> --output-dir <fresh-directory>\n", .{});
            std.process.exit(2);
        }
    }
    if (directory == null or output == null) {
        std.debug.print("Usage: scene-project --bundle <bundle> --output-dir <fresh-directory>\n", .{});
        std.process.exit(2);
    }
    // The shared runner traverses every component without following symlinks,
    // checks regular-file identity before/after reading, and enforces byte caps.
    const outcome = runner.execute(init, .{ .bundle_dir = directory.?, .output = output.? }, .{ .resolve = resolveProject }) catch |err| {
        std.debug.print("scene project failed: {s}; preserve partial artifacts\n", .{@errorName(err)});
        std.process.exit(1);
    };
    if (!outcome.passed) {
        std.debug.print("scene project failed: {s}; cleanup: {s}; inspect report\n", .{ outcome.error_name orelse "execution contract", outcome.cleanup_error orelse "none" });
        std.process.exit(1);
    }
    // execute returns only after the allocator owner has been released.
    std.Io.File.stdout().writeStreamingAll(init.io, "sme-scene-project: PASS (bounded execution; metrics are not an independent PCM oracle)\n") catch std.process.exit(1);
}

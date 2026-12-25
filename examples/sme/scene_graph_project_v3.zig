//! Explicit V3 consumer. Complete five-file bundle only; no fixture fallback.
const std = @import("std");
const runner = @import("sme-scene-graph-bundle-runner-v3");
const builtin = @import("builtin");
const root_module = @import("root");
const fault_probe = if (@hasDecl(root_module, "windows_host_fault_probe")) root_module.windows_host_fault_probe else false;
fn printTerminal(terminal: *const runner.WindowsResult) void {
    std.debug.print("windows_runtime={s} windows_custody={s} windows_publication={s} publication_attempted={} reason={s} container_retained={}\n", .{ @tagName(terminal.runtime), @tagName(terminal.custody), @tagName(terminal.publication.state), terminal.publication_attempted, terminal.publication.reason, terminal.publication.container_retained });
}
pub fn main(init: std.process.Init) void {
    var storage: [32 * 1024]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&storage);
    var args = std.process.Args.Iterator.initAllocator(init.minimal.args, fixed.allocator()) catch std.process.exit(2);
    defer args.deinit();
    _ = args.skip();
    var directory: ?[]const u8 = null;
    var output: ?[]const u8 = null;
    var hold_loop_boundary = false;
    var windows_private = false;
    var fault: ?runner.windows_writer.Fault = null;
    while (args.next()) |arg| {
        if (std.mem.eql(u8, arg, "--bundle") and directory == null) directory = args.next() orelse std.process.exit(2) else if (std.mem.eql(u8, arg, "--output-dir") and output == null) output = args.next() orelse std.process.exit(2) else if (std.mem.eql(u8, arg, "--hold-loop-boundary") and !hold_loop_boundary) hold_loop_boundary = true else if (std.mem.eql(u8, arg, "--windows-private-output") and !windows_private) {
            const value = args.next() orelse std.process.exit(2);
            if (!std.mem.eql(u8, value, "v1")) std.process.exit(2);
            windows_private = true;
        } else if (fault_probe and std.mem.eql(u8, arg, "--test-publication-fault") and fault == null) {
            fault = std.meta.stringToEnum(runner.windows_writer.Fault, args.next() orelse std.process.exit(2)) orelse std.process.exit(2);
        } else std.process.exit(2);
    }
    if (directory == null or output == null or (fault != null and !windows_private) or (windows_private and (builtin.os.tag != .windows or hold_loop_boundary))) {
        std.debug.print("Usage: scene-graph-project-v3 --bundle <bundle> --output-dir <fresh-directory> [--hold-loop-boundary] [--windows-private-output v1]\n", .{});
        std.process.exit(2);
    }
    var terminal: runner.WindowsResult = .{};
    const result = runner.execute(init, .{ .bundle_dir = directory.?, .output = output.?, .hold_loop_boundary = hold_loop_boundary, .windows_result = if (windows_private) &terminal else null, .windows_fault = fault orelse .none }) catch |err| {
        std.debug.print("scene-graph-project-v3: {s}; preserve partial artifacts\n", .{@errorName(err)});
        if (windows_private) printTerminal(&terminal);
        std.process.exit(1);
    };
    if (!result.passed or (windows_private and terminal.publication.state != .published)) {
        std.debug.print("scene-graph-project-v3: {s}; cleanup={s}\n", .{ result.error_name orelse if (windows_private and result.passed) "publication not confirmed" else "execution contract", result.cleanup_error orelse "none" });
        if (windows_private) printTerminal(&terminal);
        std.process.exit(1);
    }
    std.Io.File.stdout().writeStreamingAll(init.io, "scene-graph-project-v3: PASS (bounded execution; independent PCM oracle still required)\n") catch std.process.exit(1);
    if (windows_private) std.Io.File.stdout().writeStreamingAll(init.io, "windows_runtime=passed windows_custody=closed windows_publication=published\n") catch std.process.exit(1);
}

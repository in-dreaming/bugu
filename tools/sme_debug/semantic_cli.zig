//! Dedicated same-executable semantic record/replay process entry. This never
//! connects to or mutates another application's runtime and never starts a GPU.
const std = @import("std");
const process = @import("sme-debug-semantic-process");
pub const max_arguments = 33;
pub const max_argument_bytes = 64 * 1024;
/// The debugger product profile is explicit, never inferred from an untrusted
/// tape header. The existing CLI owns all remaining validation and identities.
pub fn validateProfile(args: []const []const u8) !void {
    if (args.len == 1 and std.mem.eql(u8, args[0], "--help")) return;
    if (args.len == 0 or args.len > max_arguments) return error.ArgumentLimit;
    var bytes: usize = 0;
    for (args) |arg| {
        bytes = std.math.add(usize, bytes, arg.len) catch return error.ArgumentLimit;
        if (bytes > max_argument_bytes or std.mem.indexOfScalar(u8, arg, 0) != null) return error.ArgumentLimit;
    }
    if (!std.mem.eql(u8, args[0], "record") and !std.mem.eql(u8, args[0], "replay")) return error.InvalidMode;
    var admission = false;
    var pacing = false;
    var i: usize = 1;
    while (i < args.len) : (i += 2) {
        if (i + 1 == args.len) return error.MissingArgument;
        if (std.mem.eql(u8, args[i], "--admission")) {
            if (admission) return error.DuplicateArgument;
            if (!std.mem.eql(u8, args[i + 1], "joint_service_reads")) return error.UnsupportedDebuggerProfile;
            admission = true;
        }
        if (std.mem.eql(u8, args[i], "--pacing")) {
            if (pacing) return error.DuplicateArgument;
            if (!std.mem.eql(u8, args[i + 1], "notified_v1")) return error.UnsupportedDebuggerProfile;
            pacing = true;
        }
    }
    if (!admission or !pacing) return error.ExplicitDebuggerProfileRequired;
}
/// A dedicated process ends here on every path. On a failure the existing CLI
/// may retain a running owner, so do not unwind its allocator/Io context. OS
/// process exit is not represented as a successful join or replay completion.
pub fn run(args: []const []const u8) noreturn {
    var heap: std.heap.DebugAllocator(.{ .thread_safe = true }) = .init;
    const allocator = heap.allocator();
    var threaded: std.Io.Threaded = .init(allocator, .{});
    const io = threaded.io();
    var stderr = std.Io.File.stderr().writerStreaming(io, &.{});
    var stdout = std.Io.File.stdout().writerStreaming(io, &.{});
    validateProfile(args) catch |err| {
        stderr.interface.print("semantic.{s}; explicit null48000/stereo/256, wire6, joint_service_reads/notified_v1 profile required\n", .{@errorName(err)}) catch {};
        stderr.interface.flush() catch {};
        std.process.exit(2);
    };
    if (args.len == 1 and std.mem.eql(u8, args[0], "--help")) {
        stdout.interface.writeAll("sme-debug --semantic record --bank FILE --state U64 --script JSON --out NEW_FILE --admission joint_service_reads --pacing notified_v1\nsme-debug --semantic replay --bank FILE --state U64 --tape FILE --admission joint_service_reads --pacing notified_v1\nWire6 only; same exact executable; null48000/stereo/256. Record is not replay verification.\n") catch std.process.exit(1);
        stdout.interface.flush() catch std.process.exit(1);
        threaded.deinit();
        _ = heap.deinit();
        std.process.exit(0);
    }
    const ok = process.runChild(allocator, io, args, &stdout.interface) catch |err| {
        stderr.interface.print("semantic.{s}; failed; no replay success or clean teardown inferred\n", .{@errorName(err)}) catch {};
        stderr.interface.flush() catch {};
        std.process.exit(1);
    };
    stdout.interface.flush() catch std.process.exit(1);
    if (!ok) std.process.exit(1);
    threaded.deinit();
    _ = heap.deinit();
    std.process.exit(0);
}

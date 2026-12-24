//! Correct the pinned Zig 0.16.0 Threaded Windows no-follow open metadata.
//! This does not change path, open, lock, cancellation or security options;
//! the caller still owns the actual handle returned by its I/O implementation.
const std = @import("std");
const builtin = @import("builtin");

comptime {
    if (builtin.os.tag == .windows and (builtin.zig_version.major != 0 or builtin.zig_version.minor != 16 or builtin.zig_version.patch != 0 or builtin.zig_version.pre != null))
        @compileError("Re-audit Threaded no-follow handle mode before changing the pinned Zig 0.16.0 toolchain");
}

/// Threaded.dirOpenFileWtf16 opens no-follow files with ASYNCHRONOUS
/// and OPEN_REPARSE_POINT, but incorrectly returns nonblocking=false.
/// Threaded positional reads need the actual mode to wait for APC completion.
/// Correct only the known native open implementation; custom Io vtables and
/// an already-adapted Threaded wrapper remain authoritative for their flags.
pub fn openFile(dir: std.Io.Dir, io: std.Io, path: []const u8, options: std.Io.Dir.OpenFileOptions) std.Io.File.OpenError!std.Io.File {
    var file = try dir.openFile(io, path, options);
    if (builtin.os.tag == .windows and !options.follow_symlinks) {
        // Only inspect the pinned native function pointer. No global I/O is
        // performed, and the original caller's userdata and vtable are used.
        const native_open = std.Io.Threaded.global_single_threaded.io().vtable.dirOpenFile;
        if (io.vtable.dirOpenFile == native_open) file.flags.nonblocking = true;
    }
    return file;
}

test "raw Threaded no-follow reads the full multi-block file and EOF; follow open remains synchronous" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const expected = try a.alloc(u8, 32 * 1024 + 13);
    defer a.free(expected);
    for (expected, 0..) |*value, i| value.* = @truncate(i *% 131 +% 57);
    try tmp.dir.writeFile(io, .{ .sub_path = "probe.bin", .data = expected });
    const actual = try a.alloc(u8, expected.len);
    defer a.free(actual);
    for (0..16) |_| {
        const file = try openFile(tmp.dir, io, "probe.bin", .{ .follow_symlinks = false, .resolve_beneath = true, .allow_directory = false });
        defer file.close(io);
        if (builtin.os.tag == .windows) try std.testing.expect(file.flags.nonblocking);
        var buffer: [4096]u8 = undefined;
        var reader = file.reader(io, &buffer);
        try reader.interface.readSliceAll(actual);
        try std.testing.expectEqualSlices(u8, expected, actual);
        try std.testing.expectError(error.EndOfStream, reader.interface.takeByte());
        try std.testing.expectEqual(@as(usize, 17), try file.readPositionalAll(io, actual[0..17], 4091));
        try std.testing.expectEqualSlices(u8, expected[4091..4108], actual[0..17]);
    }
    const follow = try openFile(tmp.dir, io, "probe.bin", .{});
    defer follow.close(io);
    try std.testing.expect(!follow.flags.nonblocking);
    try std.testing.expectError(error.FileNotFound, openFile(tmp.dir, io, "missing", .{ .follow_symlinks = false, .resolve_beneath = true, .allow_directory = false }));
}

test "custom I/O open metadata is not rewritten" {
    const Probe = struct {
        fn callback(_: ?*anyopaque, _: std.Io.Dir, _: []const u8, options: std.Io.Dir.OpenFileOptions) std.Io.File.OpenError!std.Io.File {
            // Deliberately model a synchronous custom implementation. This
            // fake handle is never read or closed.
            std.debug.assert(!options.follow_symlinks);
            std.debug.assert(options.resolve_beneath);
            return .{ .handle = undefined, .flags = .{ .nonblocking = false } };
        }
    };
    var vtable = std.testing.io.vtable.*;
    vtable.dirOpenFile = Probe.callback;
    const io: std.Io = .{ .userdata = std.testing.io.userdata, .vtable = &vtable };
    const file = try openFile(undefined, io, "probe", .{ .follow_symlinks = false, .resolve_beneath = true, .allow_directory = false });
    try std.testing.expect(!file.flags.nonblocking);
}

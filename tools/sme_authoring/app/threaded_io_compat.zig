//! Native-host adapter for pinned Zig 0.16 Threaded no-follow file metadata.
//! No handle is reopened, and no path/security/error option is changed.
const std = @import("std");
const builtin = @import("builtin");

comptime {
    if (builtin.os.tag == .windows and (builtin.zig_version.major != 0 or builtin.zig_version.minor != 16 or builtin.zig_version.patch != 0 or builtin.zig_version.pre != null))
        @compileError("Re-audit Threaded no-follow handle mode before changing the pinned Zig 0.16.0 toolchain");
}

pub const Adapter = struct {
    threaded: *std.Io.Threaded,
    vtable: std.Io.VTable,

    /// Both this adapter and Threaded must outlive every returned Io consumer.
    /// Do not move the adapter after calling io(); its vtable address is borrowed.
    pub fn init(threaded: *std.Io.Threaded) Adapter {
        var result: Adapter = .{ .threaded = threaded, .vtable = threaded.io().vtable.* };
        if (builtin.os.tag == .windows) result.vtable.dirOpenFile = openFile;
        return result;
    }

    pub fn io(self: *const Adapter) std.Io {
        return .{ .userdata = self.threaded, .vtable = &self.vtable };
    }

    fn openFile(userdata: ?*anyopaque, dir: std.Io.Dir, path: []const u8, options: std.Io.Dir.OpenFileOptions) std.Io.File.OpenError!std.Io.File {
        const threaded: *std.Io.Threaded = @ptrCast(@alignCast(userdata.?));
        var file = try threaded.io().vtable.dirOpenFile(userdata, dir, path, options);
        // Zig 0.16 dirOpenFileWtf16 uses ASYNCHRONOUS for no-follow opens,
        // but returns nonblocking=false. File.Flags requires true for that
        // native mode so Threaded waits for APC completion, including PENDING.
        // This trampoline only delegates to the exact Threaded implementation.
        if (builtin.os.tag == .windows and !options.follow_symlinks) file.flags.nonblocking = true;
        return file;
    }
};

test "adapter borrows original Threaded userdata and changes only Windows open" {
    var threaded: std.Io.Threaded = .init(std.testing.allocator, .{});
    defer threaded.deinit();
    var adapter = Adapter.init(&threaded);
    const original = threaded.io();
    const io = adapter.io();
    try std.testing.expectEqual(original.userdata, io.userdata);
    inline for (@typeInfo(std.Io.VTable).@"struct".fields) |field| {
        if (builtin.os.tag != .windows or !std.mem.eql(u8, field.name, "dirOpenFile"))
            try std.testing.expect(@field(original.vtable.*, field.name) == @field(io.vtable.*, field.name));
    }
}

test "no-follow ordinary file reads EOF and closes repeatedly with original error options" {
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    const t_io = std.testing.io;
    try temporary.dir.writeFile(t_io, .{ .sub_path = "project.toml", .data = "test payload\n" });
    var threaded: std.Io.Threaded = .init(std.testing.allocator, .{});
    defer threaded.deinit();
    var adapter = Adapter.init(&threaded);
    const io = adapter.io();
    for (0..64) |_| {
        const file = try temporary.dir.openFile(io, "project.toml", .{ .follow_symlinks = false, .resolve_beneath = true, .allow_directory = false });
        defer file.close(io);
        try std.testing.expectEqual(builtin.os.tag == .windows, file.flags.nonblocking);
        var buffer: [64]u8 = undefined;
        var reader = file.reader(io, &buffer);
        var bytes: [13]u8 = undefined;
        try reader.interface.readSliceAll(&bytes);
        try std.testing.expectEqualStrings("test payload\n", &bytes);
        try std.testing.expectError(error.EndOfStream, reader.interface.takeByte());
        var part: [7]u8 = undefined;
        try std.testing.expectEqual(@as(usize, 7), try file.readPositionalAll(io, &part, 5));
        try std.testing.expectEqualStrings("payload", &part);
        try std.testing.expectEqual(@as(usize, 0), try file.readPositionalAll(io, &part, 13));
    }
    try std.testing.expectError(error.FileNotFound, temporary.dir.openFile(io, "absent", .{ .follow_symlinks = false, .resolve_beneath = true, .allow_directory = false }));
    try std.testing.expectError(error.IsDir, temporary.dir.openFile(io, ".", .{ .follow_symlinks = false, .resolve_beneath = true, .allow_directory = false }));
    const sync_file = try temporary.dir.openFile(io, "project.toml", .{});
    defer sync_file.close(io);
    try std.testing.expect(!sync_file.flags.nonblocking);
}

test "adapter preserves POSIX no-follow symlink rejection" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    try temporary.dir.writeFile(std.testing.io, .{ .sub_path = "outside", .data = "must not read" });
    try temporary.dir.symLink(std.testing.io, "outside", "link", .{});
    var threaded: std.Io.Threaded = .init(std.testing.allocator, .{});
    defer threaded.deinit();
    var adapter = Adapter.init(&threaded);
    try std.testing.expectError(error.SymLinkLoop, temporary.dir.openFile(adapter.io(), "link", .{ .follow_symlinks = false, .resolve_beneath = true, .allow_directory = false }));
}

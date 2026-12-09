//! Safe relative, no-symlink roots and atomic no-replace explicit report sinks.
const std = @import("std");
const arguments = @import("arguments.zig");
pub const Opened = struct {
    dir: std.Io.Dir,
    owned: bool,
    pub fn deinit(self: *Opened, io: std.Io) void {
        if (self.owned) self.dir.close(io);
        self.* = undefined;
    }
};
pub fn openRoot(io: std.Io, base: std.Io.Dir, path: []const u8) !Opened {
    if (!arguments.safePath(path, true)) return error.InvalidCliPath;
    var current: Opened = .{ .dir = base, .owned = false };
    errdefer current.deinit(io);
    if (std.mem.eql(u8, path, ".")) return current;
    var parts = std.mem.splitScalar(u8, path, '/');
    while (parts.next()) |part| {
        const child = try current.dir.openDir(io, part, .{ .follow_symlinks = false });
        if (current.owned) current.dir.close(io);
        current = .{ .dir = child, .owned = true };
    }
    return current;
}
pub const Fault = enum { none, reserve, write, sync, publish };
pub const Sink = struct {
    parent: Opened,
    atomic: std.Io.File.Atomic,
    max_bytes: usize = 64 * 1024,
    pub fn reserve(io: std.Io, root: std.Io.Dir, path: []const u8, fault: Fault) !Sink {
        return reserveKind(io, root, path, ".json", 64 * 1024, fault);
    }
    pub fn reserveBank(io: std.Io, root: std.Io.Dir, path: []const u8, max_bytes: usize, fault: Fault) !Sink {
        return reserveKind(io, root, path, ".smebank", max_bytes, fault);
    }
    fn reserveKind(io: std.Io, root: std.Io.Dir, path: []const u8, extension: []const u8, max_bytes: usize, fault: Fault) !Sink {
        if (!arguments.safePath(path, false) or !std.mem.endsWith(u8, path, extension)) return error.InvalidCliPath;
        if (fault == .reserve) return error.InjectedOutputFailure;
        const slash = std.mem.lastIndexOfScalar(u8, path, '/');
        var parent = try openRoot(io, root, if (slash) |i| path[0..i] else ".");
        errdefer parent.deinit(io);
        const leaf = if (slash) |i| path[i + 1 ..] else path;
        if (parent.dir.statFile(io, leaf, .{ .follow_symlinks = false })) |_| {
            return error.PathAlreadyExists;
        } else |err| switch (err) {
            error.FileNotFound => {},
            else => return err,
        }

        return .{ .parent = parent, .atomic = try parent.dir.createFileAtomic(io, leaf, .{ .replace = false }), .max_bytes = max_bytes };
    }
    pub fn deinit(self: *Sink, io: std.Io) void {
        self.atomic.deinit(io);
        self.parent.deinit(io);
        self.* = undefined;
    }
    pub fn commit(self: *Sink, io: std.Io, bytes: []const u8, fault: Fault) !void {
        if (bytes.len > self.max_bytes) return error.DiagnosticsTooLarge;
        if (fault == .write) return error.InjectedOutputFailure;
        try self.atomic.file.writeStreamingAll(io, bytes);
        if (fault == .sync) return error.InjectedOutputFailure;
        try self.atomic.file.sync(io);
        if (fault == .publish) return error.InjectedOutputFailure;
        try self.atomic.link(io);
    }
};

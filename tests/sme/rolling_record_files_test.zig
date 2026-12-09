//! Narrow tests of the example's disk-backed immutable replay lease. These
//! exercise actual files and std.Io callbacks, without fabricating recordings
//! or substituting runtime/provider behavior.
const std = @import("std");
const files = @import("sme-rolling-record-files");
const t = std.testing;
const io = t.io;
const name = ".replay-private-copy";

fn privateDirectory(parent: std.Io.Dir) !std.Io.Dir {
    try parent.createDir(io, "private", .fromMode(0o700));
    return parent.openDir(io, "private", .{ .follow_symlinks = false });
}

fn published(parent: std.Io.Dir, bytes: []const u8) !std.Io.File {
    const file = try parent.createFile(io, "published", .{ .read = true, .exclusive = true });
    errdefer file.close(io);
    try file.writePositionalAll(io, bytes, 0);
    return file;
}

fn absent(dir: std.Io.Dir) !void {
    try t.expectError(error.FileNotFound, dir.statFile(io, name, .{ .follow_symlinks = false }));
}

const Failure = enum { none, read_short, read_error, read_tiny, write_partial_error, write_zero, readonly_open, unlink, unlinked_stat };
const Probe = struct {
    failure: Failure = .none,
    writer: ?std.Io.File.Handle = null,
    reader: ?std.Io.File.Handle = null,
    writer_closed: bool = false,
    reader_closed: bool = false,
    reader_readonly: bool = false,
    unlinked: bool = false,
    failed: bool = false,
    read_calls: usize = 0,
    write_calls: usize = 0,
    written_bytes: usize = 0,
    maximum_read: usize = 0,
};

// Tests are serialized. Every non-failing callback forwards to the real I/O
// backend with its original userdata; counters observe actual descriptor
// creation, read-only reopening, physical partial writes, unlink and close.
var active: ?*Probe = null;

fn create(userdata: ?*anyopaque, dir: std.Io.Dir, path: []const u8, options: std.Io.Dir.CreateFileOptions) std.Io.File.OpenError!std.Io.File {
    const file = try io.vtable.dirCreateFile(userdata, dir, path, options);
    if (std.mem.eql(u8, path, name)) active.?.writer = file.handle;
    return file;
}

fn open(userdata: ?*anyopaque, dir: std.Io.Dir, path: []const u8, options: std.Io.Dir.OpenFileOptions) std.Io.File.OpenError!std.Io.File {
    const probe = active.?;
    if (std.mem.eql(u8, path, name) and probe.failure == .readonly_open) {
        probe.failed = true;
        return error.AccessDenied;
    }
    const file = try io.vtable.dirOpenFile(userdata, dir, path, options);
    if (std.mem.eql(u8, path, name)) {
        probe.reader = file.handle;
        probe.reader_readonly = options.mode == .read_only;
    }
    return file;
}

fn read(userdata: ?*anyopaque, file: std.Io.File, data: []const []u8, offset: u64) std.Io.File.ReadPositionalError!usize {
    const probe = active.?;
    probe.read_calls += 1;
    var requested: usize = 0;
    for (data) |part| requested += part.len;
    probe.maximum_read = @max(probe.maximum_read, requested);
    if (probe.failure == .read_tiny) {
        if (data.len != 1 or data[0].len == 0) return error.Unexpected;
        probe.failed = true;
        return io.vtable.fileReadPositional(userdata, file, &.{data[0][0..1]}, offset);
    }
    if (probe.read_calls == 2) switch (probe.failure) {
        .read_short => {
            probe.failed = true;
            return 0;
        },
        .read_error => {
            probe.failed = true;
            return error.InputOutput;
        },
        else => {},
    };
    return io.vtable.fileReadPositional(userdata, file, data, offset);
}

fn write(userdata: ?*anyopaque, file: std.Io.File, header: []const u8, data: []const []const u8, splat: usize, offset: u64) std.Io.File.WritePositionalError!usize {
    const probe = active.?;
    probe.write_calls += 1;
    if (probe.failure == .write_zero and probe.write_calls == 2) {
        probe.failed = true;
        return 0;
    }
    if (probe.failure == .write_partial_error and probe.write_calls == 2) {
        if (header.len != 0 or data.len != 1 or splat != 1 or data[0].len < 7) return error.Unexpected;
        try file.writePositionalAll(io, data[0][0..7], offset);
        probe.written_bytes += 7;
        probe.failed = true;
        return error.InputOutput;
    }
    const count = try io.vtable.fileWritePositional(userdata, file, header, data, splat, offset);
    probe.written_bytes += count;
    return count;
}

fn unlink(userdata: ?*anyopaque, dir: std.Io.Dir, path: []const u8) std.Io.Dir.DeleteFileError!void {
    const probe = active.?;
    if (probe.failure == .unlink and !probe.failed) {
        probe.failed = true;
        return error.AccessDenied;
    }
    try io.vtable.dirDeleteFile(userdata, dir, path);
    if (std.mem.eql(u8, path, name)) probe.unlinked = true;
}

fn stat(userdata: ?*anyopaque, file: std.Io.File) std.Io.File.StatError!std.Io.File.Stat {
    const probe = active.?;
    if (probe.failure == .unlinked_stat and probe.unlinked and !probe.failed) {
        probe.failed = true;
        return error.Unexpected;
    }
    return io.vtable.fileStat(userdata, file);
}

fn close(userdata: ?*anyopaque, values: []const std.Io.File) void {
    const probe = active.?;
    for (values) |file| {
        if (probe.writer != null and probe.writer.? == file.handle) probe.writer_closed = true;
        if (probe.reader != null and probe.reader.? == file.handle) probe.reader_closed = true;
    }
    io.vtable.fileClose(userdata, values);
}

fn vtable() std.Io.VTable {
    var result = io.vtable.*;
    result.dirCreateFile = create;
    result.dirOpenFile = open;
    result.fileReadPositional = read;
    result.fileWritePositional = write;
    result.dirDeleteFile = unlink;
    result.fileStat = stat;
    result.fileClose = close;
    return result;
}

test "rolling replay private snapshot excludes mutable publication and retains only an unlinked readonly handle" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try privateDirectory(tmp.dir);
    defer dir.close(io);
    var bytes: [9001]u8 = undefined;
    for (&bytes, 0..) |*byte, i| byte.* = @truncate(i * 17 + 3);
    const original = try published(tmp.dir, &bytes);
    defer original.close(io);
    var probe: Probe = .{};
    active = &probe;
    defer active = null;
    var wrapped_vtable = vtable();
    const wrapped: std.Io = .{ .userdata = io.userdata, .vtable = &wrapped_vtable };
    var snapshot = try files.Snapshot.create(wrapped, dir, original, bytes.len, files.max_source_bytes);
    var snapshot_alive = true;
    defer if (snapshot_alive) snapshot.deinit();
    try t.expect(probe.writer != null and probe.writer_closed);
    try t.expect(probe.reader != null and probe.reader_readonly and !probe.reader_closed);
    try t.expect(probe.unlinked);
    try absent(dir);
    const private_stat = try snapshot.file.stat(io);
    try t.expectEqual(@as(std.Io.File.NLink, 0), private_stat.nlink);
    try t.expect(private_stat.permissions.readOnly());
    try t.expectEqual(@as(u64, 3), snapshot.copy_read_calls);
    try t.expectEqual(@as(u64, bytes.len), snapshot.copy_bytes);
    try t.expectEqual(@as(usize, files.read_scratch_bytes), probe.maximum_read);

    // The public pathname/inode may change after copying without invalidating
    // the leased private inode, even when size and offsets remain identical.
    const changed = [_]u8{0x55} ** bytes.len;
    try original.writePositionalAll(io, &changed, 0);
    const source = snapshot.source();
    var destination: [8192]u8 = @splat(0xaa);
    var position: usize = 0;
    while (position < bytes.len) {
        const count = try source.read_at(source.context, position, &destination);
        try t.expect(count > 0 and count <= files.read_scratch_bytes);
        try t.expectEqualSlices(u8, bytes[position..][0..count], destination[0..count]);
        position += count;
    }
    try t.expectEqual(@as(usize, 0), try source.read_at(source.context, bytes.len, &destination));
    try t.expectEqual(@as(usize, files.read_scratch_bytes), snapshot.max_read_bytes);
    try t.expectError(error.InvalidSource, source.read_at(source.context, bytes.len + 1, &destination));
    try t.expectError(error.InvalidSource, source.read_at(source.context, 0, destination[0..0]));
    snapshot.deinit();
    snapshot_alive = false;
    try t.expect(probe.reader_closed);
    // No test closes a descriptor out from under the helper or manufactures an
    // export receipt; these are lease semantics only, not replay acceptance.
}

test "rolling replay snapshot bounds reject before creating a private copy" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try privateDirectory(tmp.dir);
    defer dir.close(io);
    const original = try published(tmp.dir, "abc");
    defer original.close(io);
    try t.expectError(error.SourceTooLarge, files.Snapshot.create(io, dir, original, 0, files.max_source_bytes));
    try t.expectError(error.SourceTooLarge, files.Snapshot.create(io, dir, original, files.max_source_bytes + 1, std.math.maxInt(u64)));
    try t.expectError(error.SourceTooLarge, files.Snapshot.create(io, dir, original, 3, 2));
    try t.expectError(error.SourceLengthMismatch, files.Snapshot.create(io, dir, original, 2, files.max_source_bytes));
    try absent(dir);
}

test "rolling replay snapshot cleans partial physical copies and every writable handle after failures" {
    for ([_]Failure{ .read_short, .read_error, .read_tiny, .write_partial_error, .write_zero, .readonly_open, .unlink, .unlinked_stat }) |failure| {
        var tmp = t.tmpDir(.{});
        defer tmp.cleanup();
        const dir = try privateDirectory(tmp.dir);
        defer dir.close(io);
        const bytes = [_]u8{0x63} ** 9001;
        const original = try published(tmp.dir, &bytes);
        defer original.close(io);
        var probe: Probe = .{ .failure = failure };
        active = &probe;
        defer active = null;
        var wrapped_vtable = vtable();
        const wrapped: std.Io = .{ .userdata = io.userdata, .vtable = &wrapped_vtable };
        const expected = switch (failure) {
            .read_short => error.SourceLengthMismatch,
            .read_error, .write_partial_error => error.InputOutput,
            .read_tiny => error.CopyWorkLimit,
            .write_zero => error.InvalidWriteProgress,
            .unlinked_stat => error.Unexpected,
            .readonly_open, .unlink => error.AccessDenied,
            .none => unreachable,
        };
        try t.expectError(expected, files.Snapshot.create(wrapped, dir, original, bytes.len, files.max_source_bytes));
        try t.expect(probe.failed and probe.writer != null and probe.writer_closed);
        if (probe.reader != null) try t.expect(probe.reader_closed);
        if (failure == .read_tiny) {
            try t.expectEqual(@as(usize, 1027), probe.read_calls);
            try t.expectEqual(@as(usize, 1027), probe.written_bytes);
        } else try t.expect(probe.written_bytes >= files.read_scratch_bytes);
        if (failure == .write_partial_error) try t.expectEqual(@as(usize, files.read_scratch_bytes + 7), probe.written_bytes);
        try absent(dir);
        // An error did not remove or corrupt the original published source.
        var first: [16]u8 = undefined;
        try t.expectEqual(first.len, try original.readPositionalAll(io, &first, 0));
        try t.expectEqualSlices(u8, bytes[0..first.len], &first);
    }
}

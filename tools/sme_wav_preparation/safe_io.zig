//! Capability-relative no-follow bounded I/O and fresh publication, following
//! the shared DirectoryResolver/fresh_directory patterns, without deleting
//! partial evidence. Unsupported platforms fail closed.
const std = @import("std");
const builtin = @import("builtin");
const core = @import("sme-wav-preparation-v1");
pub fn component(name: []const u8) !void {
    if (name.len == 0 or name.len > 255 or core.same(name, ".") or core.same(name, "..") or std.mem.indexOfAny(u8, name, "/\\:\x00") != null) return error.UnsafePath;
    for (name) |c| if (c < 0x20 or c == 0x7f) return error.UnsafePath;
}
pub fn openDirectory(io: std.Io, path: []const u8) !std.Io.Dir {
    if (path.len == 0 or path.len > 4096 or path[0] != '/') return error.UnsafePath;
    var current = try std.Io.Dir.cwd().openDir(io, "/", .{ .follow_symlinks = false, .iterate = true });
    errdefer current.close(io);
    if (core.same(path, "/")) return current;
    var it = std.mem.splitScalar(u8, path[1..], '/');
    while (it.next()) |part| {
        try component(part);
        const next = try current.openDir(io, part, .{ .follow_symlinks = false, .iterate = true });
        current.close(io);
        current = next;
    }
    return current;
}
pub const Path = struct { parent: []const u8, leaf: []const u8 };
pub fn split(path: []const u8) !Path {
    if (path.len < 2 or path.len > 4096 or path[0] != '/') return error.UnsafePath;
    const pos = std.mem.lastIndexOfScalar(u8, path, '/').?;
    const leaf = path[pos + 1 ..];
    try component(leaf);
    return .{ .parent = if (pos == 0) "/" else path[0..pos], .leaf = leaf };
}
fn sameStat(a: std.Io.File.Stat, b: std.Io.File.Stat) bool {
    return a.inode == b.inode and a.size == b.size and a.nlink == b.nlink and a.kind == b.kind and std.meta.eql(a.mtime, b.mtime) and std.meta.eql(a.ctime, b.ctime);
}
fn regular(s: std.Io.File.Stat, cap: usize) !void {
    if (s.kind != .file or s.nlink != 1) return error.UnsafeFile;
    if (s.size > cap) return error.ResourceLimitExceeded;
}
fn openLeaf(io: std.Io, dir: std.Io.Dir, name: []const u8) !std.Io.File {
    if (builtin.os.tag == .windows) return dir.openFile(io, name, .{ .follow_symlinks = false, .resolve_beneath = true, .allow_directory = false });
    if (@hasField(std.posix.O, "NOFOLLOW") and @hasField(std.posix.O, "NONBLOCK")) {
        var flags: std.posix.O = .{ .ACCMODE = .RDONLY, .NOFOLLOW = true, .NONBLOCK = true };
        if (@hasField(std.posix.O, "CLOEXEC")) flags.CLOEXEC = true;
        if (@hasField(std.posix.O, "NOCTTY")) flags.NOCTTY = true;
        const fd = try std.posix.openat(dir.handle, name, flags, 0);
        return .{ .handle = fd, .flags = .{ .nonblocking = true } };
    }
    return error.OperationUnsupported;
}
pub fn read(a: std.mem.Allocator, io: std.Io, dir: std.Io.Dir, name: []const u8, cap: usize) ![]u8 {
    try component(name);
    const before = try dir.statFile(io, name, .{ .follow_symlinks = false });
    try regular(before, cap);
    const file = try openLeaf(io, dir, name);
    defer file.close(io);
    const opened = try file.stat(io);
    try regular(opened, cap);
    if (!sameStat(before, opened)) return error.InputChanged;
    const bytes = try a.alloc(u8, @intCast(opened.size));
    errdefer a.free(bytes);
    var buffer: [4096]u8 = undefined;
    var reader = file.reader(io, &buffer);
    reader.interface.readSliceAll(bytes) catch return error.InputChanged;
    if (reader.interface.takeByte()) |_| return error.InputChanged else |err| if (err != error.EndOfStream) return err;
    if (!sameStat(opened, try file.stat(io)) or !sameStat(opened, try dir.statFile(io, name, .{ .follow_symlinks = false }))) return error.InputChanged;
    return bytes;
}
pub fn inventory(io: std.Io, dir: std.Io.Dir, names: []const []const u8) !void {
    // A new descriptor avoids a stale directory-stream cursor on repeat checks.
    const scan = try dir.openDir(io, ".", .{ .follow_symlinks = false, .iterate = true });
    defer scan.close(io);
    var it = scan.iterate();
    var count: usize = 0;
    while (try it.next(io)) |entry| {
        var known = false;
        for (names) |name| if (core.same(name, entry.name)) {
            known = true;
            break;
        };
        if (!known) return error.UnexpectedInventory;
        const stat = try scan.statFile(io, entry.name, .{ .follow_symlinks = false });
        if (stat.kind != .file or stat.nlink != 1) return error.UnsafeFile;
        count += 1;
    }
    if (count != names.len) return error.UnexpectedInventory;
}
pub fn recheck(a: std.mem.Allocator, io: std.Io, dir: std.Io.Dir, name: []const u8, bytes: []const u8, cap: usize) !void {
    const current = try read(a, io, dir, name, cap);
    defer a.free(current);
    if (!core.same(bytes, current)) return error.InputChanged;
}
pub fn sameDirectory(io: std.Io, dir: std.Io.Dir, path: []const u8) !void {
    const current = try openDirectory(io, path);
    defer current.close(io);
    var ab: [4096]u8 = undefined;
    var bb: [4096]u8 = undefined;
    if ((try dir.stat(io)).inode != (try current.stat(io)).inode or !core.same(ab[0..try dir.realPath(io, &ab)], bb[0..try current.realPath(io, &bb)])) return error.InputChanged;
}
pub fn outside(io: std.Io, inputs: std.Io.Dir, parent: std.Io.Dir) !void {
    var ib: [4096]u8 = undefined;
    var pb: [4096]u8 = undefined;
    const ip = ib[0..try inputs.realPath(io, &ib)];
    const pp = pb[0..try parent.realPath(io, &pb)];
    if (core.same(ip, pp) or (pp.len > ip.len and std.mem.startsWith(u8, pp, ip) and pp[ip.len] == '/')) return error.OutputInsideInputs;
    // Conservative inode ancestry check also rejects alternate directory aliases.
    const inode = (try inputs.stat(io)).inode;
    var current = try parent.openDir(io, ".", .{ .follow_symlinks = false });
    defer current.close(io);
    for (0..256) |_| {
        if ((try current.stat(io)).inode == inode) return error.OutputInsideInputs;
        var b: [4096]u8 = undefined;
        if (core.same(b[0..try current.realPath(io, &b)], "/")) return;
        const next = try current.openDir(io, "..", .{ .follow_symlinks = false });
        current.close(io);
        current = next;
    }
    return error.UnsafePath;
}
pub fn checkOutput(a: std.mem.Allocator, io: std.Io, dir: std.Io.Dir, product: *const core.Product) !void {
    try inventory(io, dir, &.{ "prepared.wav", "manifest.json" });
    const wav = try read(a, io, dir, "prepared.wav", core.output_bytes);
    defer a.free(wav);
    if (!core.same(wav, product.wav)) return error.PreparedMismatch;
    const manifest = try read(a, io, dir, "manifest.json", core.max_json_bytes);
    defer a.free(manifest);
    if (!core.same(manifest, product.manifest)) return error.ManifestMismatch;
    try inventory(io, dir, &.{ "prepared.wav", "manifest.json" });
}
fn permissions(mode: u16) !std.Io.File.Permissions {
    if (comptime @hasDecl(std.Io.File.Permissions, "fromMode")) return std.Io.File.Permissions.fromMode(mode);
    return error.OperationUnsupported;
}
fn syncDirectory(io: std.Io, dir: std.Io.Dir) !void {
    if (builtin.os.tag != .linux) return error.OperationUnsupported;
    const file: std.Io.File = .{ .handle = dir.handle, .flags = .{ .nonblocking = false } };
    try file.sync(io);
}
fn write(io: std.Io, dir: std.Io.Dir, name: []const u8, bytes: []const u8) !void {
    const file = try dir.createFile(io, name, .{ .exclusive = true, .permissions = try permissions(0o600) });
    defer file.close(io);
    try file.writeStreamingAll(io, bytes);
    try file.sync(io);
    try regular(try file.stat(io), bytes.len);
}
pub const Inputs = struct {
    allocator: std.mem.Allocator,
    root: std.Io.Dir,
    path: []const u8,
    request: []u8,
    original: []u8,
    pub fn deinit(self: *Inputs, io: std.Io) void {
        self.allocator.free(self.request);
        self.allocator.free(self.original);
        self.root.close(io);
        self.* = undefined;
    }
    pub fn check(self: *const Inputs, io: std.Io) !void {
        try sameDirectory(io, self.root, self.path);
        try inventory(io, self.root, &.{ "request.json", "original.wav" });
        try recheck(self.allocator, io, self.root, "request.json", self.request, core.max_json_bytes);
        try recheck(self.allocator, io, self.root, "original.wav", self.original, core.max_original_bytes);
        try inventory(io, self.root, &.{ "request.json", "original.wav" });
    }
};
pub fn load(a: std.mem.Allocator, io: std.Io, path: []const u8) !Inputs {
    const parts = try split(path);
    if (!core.same(parts.leaf, "request.json")) return error.UnsafePath;
    const root = try openDirectory(io, parts.parent);
    errdefer root.close(io);
    try inventory(io, root, &.{ "request.json", "original.wav" });
    const request = try read(a, io, root, "request.json", core.max_json_bytes);
    errdefer a.free(request);
    // Reject malformed or over-limit declarations before reading original bytes.
    var parsed = try core.parseRequest(a, request);
    defer parsed.deinit();
    const original = try read(a, io, root, "original.wav", core.max_original_bytes);
    errdefer a.free(original);
    var result: Inputs = .{ .allocator = a, .root = root, .path = parts.parent, .request = request, .original = original };
    try result.check(io);
    return result;
}
/// No cleanup: partial private containers/payloads are deliberately retained.
/// Shared fresh_directory instead removes failed payloads, so it is not used.
pub fn publish(a: std.mem.Allocator, io: std.Io, inputs: *const Inputs, path: []const u8, product: *const core.Product) !void {
    const parts = try split(path);
    const parent = try openDirectory(io, parts.parent);
    defer parent.close(io);
    try outside(io, inputs.root, parent);
    if (parent.statFile(io, parts.leaf, .{ .follow_symlinks = false })) |_| return error.PathAlreadyExists else |err| if (err != error.FileNotFound) return err;
    var buffer: [80]u8 = undefined;
    var name: []const u8 = undefined;
    var created = false;
    for (0..16) |_| {
        var entropy: [16]u8 = undefined;
        io.random(&entropy);
        name = try std.fmt.bufPrint(&buffer, ".sme-wav-preparation-{s}", .{std.fmt.bytesToHex(entropy, .lower)});
        if (core.same(name, parts.leaf)) continue;
        parent.createDir(io, name, try permissions(0o700)) catch |err| switch (err) {
            error.PathAlreadyExists => continue,
            else => return err,
        };
        created = true;
        break;
    }
    if (!created) return error.PathAlreadyExists;
    const container = try parent.openDir(io, name, .{ .follow_symlinks = false, .iterate = true });
    defer container.close(io);
    if (comptime @hasDecl(std.Io.File.Permissions, "toMode")) {
        if ((try container.stat(io)).permissions.toMode() & 0o777 != 0o700) return error.AccessDenied;
    } else return error.OperationUnsupported;
    try container.createDir(io, "payload", try permissions(0o700));
    {
        const root = try container.openDir(io, "payload", .{ .follow_symlinks = false, .iterate = true });
        defer root.close(io);
        try write(io, root, "prepared.wav", product.wav);
        try write(io, root, "manifest.json", product.manifest);
        try checkOutput(a, io, root, product);
        try inputs.check(io);
        try syncDirectory(io, root);
    }
    try sameDirectory(io, parent, parts.parent);
    try outside(io, inputs.root, parent);
    try container.renamePreserve("payload", parent, parts.leaf, io);
    try syncDirectory(io, container);
    try syncDirectory(io, parent);
    const published = try openDirectory(io, path);
    defer published.close(io);
    try checkOutput(a, io, published, product);
    try inputs.check(io);
    try sameDirectory(io, published, path);
}

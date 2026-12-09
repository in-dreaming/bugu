//! Owned graphical resources. Installed paths never depend on cwd or argv[0].
const std = @import("std");
pub const Prefix = struct { development_repo: ?[]const u8 = null, consumed: usize = 0 };
pub fn parsePrefix(args: []const []const u8) !Prefix {
    if (args.len == 0 or !std.mem.eql(u8, args[0], "--development-repo")) return .{};
    if (args.len < 2) return error.ExpectedDevelopmentRepository;
    try absolute(args[1]);
    return .{ .development_repo = args[1], .consumed = 2 };
}
pub fn fullyQualifiedWindows(path: []const u8) bool {
    return switch (std.fs.path.getWin32PathType(u8, path)) {
        .drive_absolute => true,
        .unc_absolute => blk: {
            var parts = std.mem.tokenizeAny(u8, path, "/\\");
            _ = parts.next() orelse break :blk false;
            const share = parts.next() orelse break :blk false;
            break :blk share.len != 0;
        },
        // Drive-relative, current-drive rooted, and device namespaces are not
        // accepted as package/development roots by this tool contract.
        else => false,
    };
}
fn absolute(path: []const u8) !void {
    if (path.len == 0 or path.len >= std.fs.max_path_bytes or std.mem.indexOfScalar(u8, path, 0) != null or !(if (@import("builtin").os.tag == .windows) fullyQualifiedWindows(path) else std.fs.path.isAbsolute(path))) return error.InvalidResourceRoot;
}
pub const Paths = struct {
    allocator: std.mem.Allocator,
    font: [:0]u8,
    shader: [:0]u8,
    pub fn deinit(self: *Paths) void {
        self.allocator.free(self.font);
        self.allocator.free(self.shader);
        self.* = undefined;
    }
    /// No search/fallback. Check before starting the native GPU host. This is a
    /// deployment availability check, not a defense against concurrent tampering.
    pub fn validate(self: *const Paths, io: std.Io) !void {
        checkFile(io, self.font) catch return error.FontResourceUnavailable;
        checkFile(io, self.shader) catch return error.ShaderResourceUnavailable;
    }
};
fn checkFile(io: std.Io, path: []const u8) !void {
    const stat = try std.Io.Dir.cwd().statFile(io, path, .{ .follow_symlinks = false });
    if (stat.kind != .file or stat.size == 0) return error.InvalidResourceFile;
    const file = try std.Io.Dir.openFileAbsolute(io, path, .{});
    defer file.close(io);
}
fn joinedZ(a: std.mem.Allocator, parts: []const []const u8) ![:0]u8 {
    const path = try std.fs.path.join(a, parts);
    defer a.free(path);
    if (path.len >= std.fs.max_path_bytes) return error.ResourcePathTooLong;
    return a.dupeZ(u8, path);
}
/// Pure path resolution, also used by tests. The production caller supplies the
/// OS executablePath, never an untrusted argv[0]. A dev root must be explicit.
pub fn resolve(a: std.mem.Allocator, executable: []const u8, development_repo: ?[]const u8) !Paths {
    const base = if (development_repo) |repo| blk: {
        try absolute(repo);
        break :blk repo;
    } else blk: {
        try absolute(executable);
        const bin = std.fs.path.dirname(executable) orelse return error.InvalidPackageExecutable;
        if (!std.mem.eql(u8, std.fs.path.basename(bin), "bin")) return error.InvalidPackageExecutable;
        break :blk std.fs.path.dirname(bin) orelse return error.InvalidPackageExecutable;
    };
    const font = if (development_repo != null)
        try joinedZ(a, &.{ base, "third_party/noto_cjk/Sans/OTF/SimplifiedChinese/NotoSansCJKsc-Regular.otf" })
    else try joinedZ(a, &.{ base, "src/resources/sme/NotoSansCJKsc-Regular.otf" });
    errdefer a.free(font);
    const shader = if (development_repo != null)
        try joinedZ(a, &.{ base, "tools/sme_ui/glyph_draw.slang" })
    else try joinedZ(a, &.{ base, "src/resources/sme/glyph_draw.slang" });
    return .{ .allocator = a, .font = font, .shader = shader };
}
pub fn discover(a: std.mem.Allocator, io: std.Io, development_repo: ?[]const u8) !Paths {
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const n = try std.process.executablePath(io, &buffer);
    return resolve(a, buffer[0..n], development_repo);
}

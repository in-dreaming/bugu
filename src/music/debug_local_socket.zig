//! Explicit Linux abstract AF_UNIX addresses only: @name, never filesystem
//! paths, discovery, TCP or fallback. Host/tool thread, not Control or Render.
//! Unique fd owners; close once. Same-eUID credentials are checked at both ends.
const std = @import("std");
const builtin = @import("builtin");
const linux = std.os.linux;
const Peer = extern struct { pid: i32, uid: u32, gid: u32 };
const Address = struct { value: linux.sockaddr.un, length: linux.socklen_t };
fn address(name: []const u8) !Address {
    if (comptime builtin.os.tag != .linux) return error.UnsupportedPlatform;
    if (name.len < 2 or name.len > 108 or name[0] != '@' or std.mem.indexOfScalar(u8, name, 0) != null) return error.InvalidLocalAddress;
    var result: Address = .{ .value = .{ .path = @splat(0) }, .length = @intCast(@offsetOf(linux.sockaddr.un, "path") + name.len) };
    @memcpy(result.value.path[1..name.len], name[1..]);
    return result;
}
fn peerAuthorized(fd: i32) !void {
    var peer: Peer = undefined;
    var length: linux.socklen_t = @sizeOf(Peer);
    const result = linux.getsockopt(fd, linux.SOL.SOCKET, linux.SO.PEERCRED, std.mem.asBytes(&peer).ptr, &length);
    if (linux.errno(result) != .SUCCESS or length != @sizeOf(Peer)) return error.InvalidLocalSocket;
    if (peer.pid <= 0 or peer.uid != linux.geteuid()) return error.PeerNotAuthorized;
}
fn socket() !i32 {
    const result = linux.socket(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC | linux.SOCK.NONBLOCK, 0);
    switch (linux.errno(result)) {
        .SUCCESS => {},
        .PERM, .ACCES => return error.LocalSocketPermissionDenied,
        .MFILE, .NFILE => return error.LocalSocketLimitReached,
        .AFNOSUPPORT, .PROTONOSUPPORT => return error.LocalSocketUnsupported,
        else => return error.LocalSocketUnavailable,
    }
    return @intCast(result);
}
pub fn closeFd(fd: i32) void {
    if (comptime builtin.os.tag == .linux) _ = linux.close(fd);
}
/// Nonblocking connection attempt, not a retry loop. A saturated accept queue
/// reports ConnectionBusy; the host may schedule another explicitly bounded try.
/// Success transfers an exclusively owned connected descriptor to the caller.
pub fn connect(name: []const u8) !i32 {
    if (comptime builtin.os.tag != .linux) return error.UnsupportedPlatform;
    const addr = try address(name);
    const fd = try socket();
    errdefer closeFd(fd);
    switch (linux.errno(linux.connect(fd, &addr.value, addr.length))) {
        .SUCCESS => {},
        .AGAIN, .INPROGRESS, .INTR => return error.ConnectionBusy,
        .CONNREFUSED, .NOENT => return error.ConnectionRefused,
        .ACCES, .PERM => return error.PeerNotAuthorized,
        else => return error.LocalConnectFailed,
    }
    try peerAuthorized(fd);
    return fd;
}
pub const Listener = struct {
    fd: ?i32,
    pub fn open(name: []const u8) !Listener {
        if (comptime builtin.os.tag != .linux) return error.UnsupportedPlatform;
        const addr = try address(name);
        const fd = try socket();
        errdefer closeFd(fd);
        switch (linux.errno(linux.bind(fd, @ptrCast(&addr.value), addr.length))) {
            .SUCCESS => {},
            .ADDRINUSE => return error.AddressInUse,
            else => return error.LocalBindFailed,
        }
        if (linux.errno(linux.listen(fd, 1)) != .SUCCESS) return error.LocalListenFailed;
        return .{ .fd = fd };
    }
    /// At most one nonblocking accept. No accepted descriptor escapes on failed
    /// credential validation. Success transfers ownership to the caller, which
    /// may adopt it into the existing connected local Provider.
    pub fn accept(self: *Listener) !?i32 {
        if (comptime builtin.os.tag != .linux) return error.UnsupportedPlatform;
        const fd = self.fd orelse return error.ListenerClosed;
        const result = linux.accept4(fd, null, null, linux.SOCK.CLOEXEC | linux.SOCK.NONBLOCK);
        switch (linux.errno(result)) {
            .SUCCESS => {},
            .AGAIN, .INTR => return null,
            else => return error.LocalAcceptFailed,
        }
        const accepted: i32 = @intCast(result);
        errdefer closeFd(accepted);
        try peerAuthorized(accepted);
        return accepted;
    }
    pub fn close(self: *Listener) void {
        if (self.fd) |fd| closeFd(fd);
        self.fd = null;
    }
};

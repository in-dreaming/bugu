//! Explicit same-user, same-session local Windows named pipes. No discovery,
//! remote hosts, inheritance, TCP, or fallback. Host/tool thread only.
//! Stream is a unique heap-pinned owner: never copy it. Pending OVERLAPPEDs and
//! buffers remain alive until pollClose confirms completion (CancelIoEx alone
//! is NOT completion). Caller must retain allocator until destroy succeeds.
//! Server authenticates the first completed wire read BEFORE exposing bytes;
//! it cannot write before that. Client authenticates server before any write.
const std = @import("std");
const builtin = @import("builtin");
const w = std.os.windows;
const H = w.HANDLE;
const B = i32;
const D = u32;
const call = std.builtin.CallingConvention.winapi;
const Overlapped = extern struct { internal: usize = 0, internal_high: usize = 0, offset: u32 = 0, offset_high: u32 = 0, event: ?H = null };
const SecurityDescriptor = extern struct { revision: u8 = 0, sbz: u8 = 0, control: u16 = 0, owner: ?*anyopaque = null, group: ?*anyopaque = null, sacl: ?*anyopaque = null, dacl: ?*anyopaque = null };
const Api = struct {
    extern "kernel32" fn GetLastError() callconv(call) D;
    extern "kernel32" fn GetCurrentProcess() callconv(call) H;
    extern "kernel32" fn GetCurrentThread() callconv(call) H;
    extern "kernel32" fn CloseHandle(H) callconv(call) B;
    extern "kernel32" fn CreateEventW(?*anyopaque, B, B, ?[*:0]const u16) callconv(call) ?H;
    extern "kernel32" fn ResetEvent(H) callconv(call) B;
    extern "kernel32" fn CreateNamedPipeW([*:0]const u16, D, D, D, D, D, D, *w.SECURITY_ATTRIBUTES) callconv(call) H;
    extern "kernel32" fn ConnectNamedPipe(H, *Overlapped) callconv(call) B;
    extern "kernel32" fn CreateFileW([*:0]const u16, D, D, ?*w.SECURITY_ATTRIBUTES, D, D, ?H) callconv(call) H;
    extern "kernel32" fn ReadFile(H, [*]u8, D, ?*D, *Overlapped) callconv(call) B;
    extern "kernel32" fn WriteFile(H, [*]const u8, D, ?*D, *Overlapped) callconv(call) B;
    extern "kernel32" fn GetOverlappedResult(H, *Overlapped, *D, B) callconv(call) B;
    extern "kernel32" fn CancelIoEx(H, ?*Overlapped) callconv(call) B;
    extern "kernel32" fn GetNamedPipeServerProcessId(H, *D) callconv(call) B;
    extern "kernel32" fn OpenProcess(D, B, D) callconv(call) ?H;
    extern "kernel32" fn LocalFree(?*anyopaque) callconv(call) ?*anyopaque;
    extern "kernel32" fn ExitProcess(D) callconv(call) noreturn;
    extern "advapi32" fn OpenProcessToken(H, D, *H) callconv(call) B;
    extern "advapi32" fn OpenThreadToken(H, D, B, *H) callconv(call) B;
    extern "advapi32" fn GetTokenInformation(H, D, *anyopaque, D, *D) callconv(call) B;
    extern "advapi32" fn IsValidSid(*const anyopaque) callconv(call) B;
    extern "advapi32" fn GetLengthSid(*const anyopaque) callconv(call) D;
    extern "advapi32" fn CopySid(D, *anyopaque, *const anyopaque) callconv(call) B;
    extern "advapi32" fn EqualSid(*const anyopaque, *const anyopaque) callconv(call) B;
    extern "advapi32" fn InitializeAcl(*anyopaque, D, D) callconv(call) B;
    extern "advapi32" fn AddAccessAllowedAce(*anyopaque, D, D, *const anyopaque) callconv(call) B;
    extern "advapi32" fn InitializeSecurityDescriptor(*SecurityDescriptor, D) callconv(call) B;
    extern "advapi32" fn SetSecurityDescriptorDacl(*SecurityDescriptor, B, *anyopaque, B) callconv(call) B;
    extern "advapi32" fn SetSecurityDescriptorControl(*SecurityDescriptor, u16, u16) callconv(call) B;
    extern "advapi32" fn SetSecurityDescriptorOwner(*SecurityDescriptor, *const anyopaque, B) callconv(call) B;
    extern "advapi32" fn GetSecurityInfo(H, D, D, *?*anyopaque, ?*?*anyopaque, ?*?*anyopaque, ?*?*anyopaque, *?*anyopaque) callconv(call) D;
    extern "advapi32" fn ImpersonateNamedPipeClient(H) callconv(call) B;
    extern "advapi32" fn RevertToSelf() callconv(call) B;
};
pub const capacity = 4096;
pub const max_name_bytes = 80;
pub const Limits = struct { auth_timeout_ms: u32 = 2000 };
/// Pure syntax check: only a single local name, never an arbitrary pipe path.
pub fn validateName(name: []const u8) !void {
    if (name.len == 0 or name.len > max_name_bytes) return error.InvalidLocalAddress;
    for (name) |c| if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '_') return error.InvalidLocalAddress;
}
fn path(name: []const u8) ![128:0]u16 {
    try validateName(name);
    var out: [128:0]u16 = @splat(0);
    const prefix = "\\\\.\\pipe\\bugu-sme-";
    for (prefix, 0..) |c, i| out[i] = c;
    for (name, 0..) |c, i| out[prefix.len + i] = c;
    return out;
}
const Identity = struct {
    sid: [68]u8 align(8) = undefined,
    sid_len: D = 0,
    session: D = 0,
    fn fromToken(token: H) !Identity {
        var storage: [512]u8 align(8) = undefined;
        var required: D = 0;
        if (Api.GetTokenInformation(token, 1, &storage, storage.len, &required) == 0) return error.TokenQueryFailed;
        const User = extern struct { sid: *const anyopaque, attributes: D };
        if (required < @sizeOf(User) or required > storage.len) return error.InvalidPeerToken;
        const user: *const User = @ptrCast(&storage);
        if (Api.IsValidSid(user.sid) == 0) return error.InvalidPeerToken;
        var result: Identity = .{};
        result.sid_len = Api.GetLengthSid(user.sid);
        if (result.sid_len == 0 or result.sid_len > result.sid.len or Api.CopySid(result.sid.len, &result.sid, user.sid) == 0) return error.InvalidPeerToken;
        if (Api.GetTokenInformation(token, 12, &result.session, @sizeOf(D), &required) == 0 or required != @sizeOf(D)) return error.TokenQueryFailed;
        return result;
    }
    fn process(process_handle: H) !Identity {
        var token: H = undefined;
        if (Api.OpenProcessToken(process_handle, 8, &token) == 0) return error.TokenQueryFailed;
        defer _ = Api.CloseHandle(token);
        return fromToken(token);
    }
    fn matches(self: *const Identity, other: *const Identity) bool {
        return self.session == other.session and self.sid_len == other.sid_len and Api.EqualSid(&self.sid, &other.sid) != 0;
    }
};
// Preserve caller thread security context: this adapter never nests impersonation.
fn requireUnimpersonatedThread() !void {
    var token: H = undefined;
    if (Api.OpenThreadToken(Api.GetCurrentThread(), 8, 1, &token) != 0) {
        _ = Api.CloseHandle(token);
        return error.UnsupportedImpersonationContext;
    }
    if (Api.GetLastError() != 1008) return error.TokenQueryFailed; // ERROR_NO_TOKEN
}
const Operation = struct {
    ov: Overlapped = .{},
    active: bool = false,
    fn reset(self: *Operation) !void {
        std.debug.assert(!self.active);
        const event = self.ov.event orelse return error.TransportClosed;
        if (Api.ResetEvent(event) == 0) return error.EventFailed;
        self.ov = .{ .event = event };
    }
    /// null means pending; terminal error clears custody just like success.
    fn poll(self: *Operation, handle: H) !?D {
        std.debug.assert(self.active);
        var n: D = 0;
        if (Api.GetOverlappedResult(handle, &self.ov, &n, 0) != 0) {
            self.active = false;
            return n;
        }
        const code = Api.GetLastError();
        if (code == 996) return null; // ERROR_IO_INCOMPLETE
        self.active = false;
        if (code == 995) return error.OperationAborted;
        if (code == 109 or code == 232 or code == 233) return error.PeerClosed;
        return error.LocalIoFailed;
    }
};
pub const Stream = struct {
    allocator: std.mem.Allocator,
    handle: ?H = null,
    peer_process: ?H = null,
    identity: Identity = .{},
    server: bool,
    connected: bool = false,
    authenticated: bool = false,
    closing: bool = false,
    deadline_ms: u64,
    last_ms: u64,
    accept_op: Operation = .{},
    read_op: Operation = .{},
    write_op: Operation = .{},
    read_buffer: [capacity]u8 = undefined,
    write_buffer: [capacity]u8 = undefined,
    read_limit: D = 0,
    write_len: D = 0,
    fn allocate(allocator: std.mem.Allocator, server: bool, now_ms: u64, limits: Limits) !*Stream {
        if (comptime builtin.os.tag != .windows) return error.UnsupportedPlatform;
        if (limits.auth_timeout_ms == 0 or limits.auth_timeout_ms > 60_000) return error.InvalidLimits;
        const deadline = std.math.add(u64, now_ms, limits.auth_timeout_ms) catch return error.InvalidClock;
        const self = try allocator.create(Stream);
        self.* = .{ .allocator = allocator, .server = server, .deadline_ms = deadline, .last_ms = now_ms };
        errdefer {
            self.releaseHandles();
            allocator.destroy(self);
        }
        try requireUnimpersonatedThread();
        self.identity = try Identity.process(Api.GetCurrentProcess());
        self.accept_op.ov.event = Api.CreateEventW(null, 1, 0, null) orelse return error.EventFailed;
        self.read_op.ov.event = Api.CreateEventW(null, 1, 0, null) orelse return error.EventFailed;
        self.write_op.ov.event = Api.CreateEventW(null, 1, 0, null) orelse return error.EventFailed;
        return self;
    }
    /// Creates one explicit pipe instance. pollAccept performs bounded completion
    /// polling. Once closed/drained, reconnect uses a NEW Stream owner.
    pub fn listen(allocator: std.mem.Allocator, name: []const u8, now_ms: u64, limits: Limits) !*Stream {
        if (comptime builtin.os.tag != .windows) return error.UnsupportedPlatform;
        const name_w = try path(name);
        const self = try allocate(allocator, true, now_ms, limits);
        errdefer {
            self.releaseHandles();
            allocator.destroy(self);
        }
        var acl: [128]u8 align(8) = undefined;
        var sd: SecurityDescriptor = .{};
        // Non-null protected explicit ACL: ONE allow ACE, current
        // user only. No inherited/default/Everyone/anonymous access.
        if (Api.InitializeAcl(&acl, acl.len, 2) == 0 or Api.AddAccessAllowedAce(&acl, 2, 0x001f01ff, &self.identity.sid) == 0 or Api.InitializeSecurityDescriptor(&sd, 1) == 0 or Api.SetSecurityDescriptorDacl(&sd, 1, &acl, 0) == 0 or Api.SetSecurityDescriptorOwner(&sd, &self.identity.sid, 0) == 0 or Api.SetSecurityDescriptorControl(&sd, 0x1000, 0x1000) == 0) return error.SecurityDescriptorFailed;
        var sa: w.SECURITY_ATTRIBUTES = .{ .nLength = @sizeOf(w.SECURITY_ATTRIBUTES), .lpSecurityDescriptor = &sd, .bInheritHandle = .FALSE };
        const h = Api.CreateNamedPipeW(&name_w, 3 | 0x40000000 | 0x00080000, 8, 1, capacity, capacity, 0, &sa);
        if (h == w.INVALID_HANDLE_VALUE) return switch (Api.GetLastError()) {
            5 => error.LocalListenPermissionDenied, // also name already owned with FIRST_PIPE_INSTANCE
            8, 14, 1450 => error.LocalPipeLimitReached,
            else => error.LocalListenFailed,
        };
        self.handle = h;
        // All fallible allocation/initialization precedes starting asynchronous
        // custody. On pending success, the caller MUST own self until drain.
        if (Api.ConnectNamedPipe(h, &self.accept_op.ov) != 0) {
            self.connected = true;
        } else switch (Api.GetLastError()) {
            997 => self.accept_op.active = true,
            535 => self.connected = true, // client connected before Connect
            else => return error.LocalAcceptFailed,
        }
        return self;
    }
    /// One CreateFile attempt; no WaitNamedPipe, retry loop, or remote path.
    /// SECURITY_IDENTIFICATION prevents a server using this client token to act.
    pub fn connect(allocator: std.mem.Allocator, name: []const u8, now_ms: u64, limits: Limits) !*Stream {
        if (comptime builtin.os.tag != .windows) return error.UnsupportedPlatform;
        const name_w = try path(name);
        const self = try allocate(allocator, false, now_ms, limits);
        errdefer {
            self.releaseHandles();
            allocator.destroy(self);
        }
        // FILE_READ_DATA | FILE_WRITE_DATA | FILE_READ_ATTRIBUTES |
        // READ_CONTROL (owner query) | SYNCHRONIZE; no generic WRITE grant
        // and therefore no FILE_CREATE_PIPE_INSTANCE access.
        const h = Api.CreateFileW(&name_w, 0x00120083, 0, null, 3, 0x40000000 | 0x00100000 | 0x00010000, null);
        if (h == w.INVALID_HANDLE_VALUE) return switch (Api.GetLastError()) {
            231 => error.ConnectionBusy,
            2 => error.ConnectionRefused,
            5 => error.PeerNotAuthorized,
            else => error.LocalConnectFailed,
        };
        self.handle = h;
        // Owner SID is an additional kernel-held identity check, independent
        // of PID lookup/reuse. A foreign ordinary user cannot assign our SID
        // as owner. Privileged administrators are outside same-user isolation.
        var owner: ?*anyopaque = null;
        var descriptor: ?*anyopaque = null;
        if (Api.GetSecurityInfo(h, 6, 1, &owner, null, null, null, &descriptor) != 0) return error.PeerNotAuthorized;
        defer _ = Api.LocalFree(descriptor);
        if (owner == null or Api.IsValidSid(owner.?) == 0 or Api.EqualSid(owner.?, &self.identity.sid) == 0) return error.PeerNotAuthorized;
        var pid: D = 0;
        if (Api.GetNamedPipeServerProcessId(h, &pid) == 0 or pid == 0) return error.PeerNotAuthorized;
        const process_handle = Api.OpenProcess(0x1000, 0, pid) orelse return error.PeerNotAuthorized;
        self.peer_process = process_handle;
        const peer = try Identity.process(process_handle);
        var again: D = 0;
        if (!self.identity.matches(&peer) or Api.GetNamedPipeServerProcessId(h, &again) == 0 or again != pid) return error.PeerNotAuthorized;
        self.connected = true;
        self.authenticated = true;
        return self;
    }
    fn tick(self: *Stream, now_ms: u64) !void {
        if (self.closing or self.handle == null) return error.TransportClosed;
        if (now_ms < self.last_ms) {
            self.beginClose();
            return error.InvalidClock;
        }
        self.last_ms = now_ms;
        if (!self.authenticated and now_ms >= self.deadline_ms) {
            self.beginClose();
            return error.AuthenticationTimeout;
        }
    }
    pub fn pollAccept(self: *Stream, now_ms: u64) !bool {
        if (comptime builtin.os.tag != .windows) return error.UnsupportedPlatform;
        try self.tick(now_ms);
        if (!self.server) return error.InvalidState;
        if (self.connected) return true;
        _ = (self.accept_op.poll(self.handle.?) catch |err| {
            self.beginClose();
            return err;
        }) orelse return false;
        self.connected = true;
        return true;
    }
    fn authenticateClient(self: *Stream) !void {
        try requireUnimpersonatedThread();
        if (Api.ImpersonateNamedPipeClient(self.handle.?) == 0) return error.PeerNotAuthorized;
        // Continuing after failed RevertToSelf would leave caller impersonated.
        // This unrecoverable OS failure must terminate rather than return unsafe.
        defer if (Api.RevertToSelf() == 0) Api.ExitProcess(1);
        var token: H = undefined;
        if (Api.OpenThreadToken(Api.GetCurrentThread(), 8, 1, &token) == 0) return error.PeerNotAuthorized;
        defer _ = Api.CloseHandle(token);
        var level: D = 0;
        var required: D = 0;
        if (Api.GetTokenInformation(token, 9, &level, @sizeOf(D), &required) == 0 or required != @sizeOf(D) or level < 1) return error.PeerNotAuthorized;
        const peer = try Identity.fromToken(token);
        if (!self.identity.matches(&peer)) return error.PeerNotAuthorized;
        self.authenticated = true;
    }
    /// Submits one owned-buffer read or polls once. Caller destination is never
    /// retained by Windows. null=pending; nonzero result=copied bytes.
    pub fn pollRead(self: *Stream, destination: []u8, now_ms: u64) !?usize {
        if (comptime builtin.os.tag != .windows) return error.UnsupportedPlatform;
        try self.tick(now_ms);
        if (!self.connected) return error.NotConnected;
        if (destination.len == 0 or destination.len > capacity) return error.InvalidBuffer;
        if (self.read_op.active and destination.len < self.read_limit) return error.BufferTooSmall;
        if (!self.read_op.active) {
            try self.read_op.reset();
            self.read_limit = @intCast(destination.len);
            if (Api.ReadFile(self.handle.?, &self.read_buffer, self.read_limit, null, &self.read_op.ov) == 0 and Api.GetLastError() != 997) {
                self.beginClose();
                return error.LocalReadFailed;
            }
            self.read_op.active = true;
            return null;
        }
        const n = (self.read_op.poll(self.handle.?) catch |err| {
            self.beginClose();
            return err;
        }) orelse return null;
        if (n == 0 or n > self.read_limit) {
            self.beginClose();
            return error.PeerClosed;
        }
        if (!self.authenticated) self.authenticateClient() catch |err| {
            self.beginClose();
            return err;
        };
        @memcpy(destination[0..n], self.read_buffer[0..n]);
        return n;
    }
    /// Copies input immediately. Exactly one write may be in flight. Completion
    /// can be partial; caller advances by pollWrite's count, then resubmits tail.
    pub fn beginWrite(self: *Stream, bytes: []const u8, now_ms: u64) !void {
        if (comptime builtin.os.tag != .windows) return error.UnsupportedPlatform;
        try self.tick(now_ms);
        if (!self.connected or !self.authenticated) return error.PeerNotAuthenticated;
        if (self.write_op.active) return error.WritePending;
        if (bytes.len == 0 or bytes.len > capacity) return error.InvalidBuffer;
        try self.write_op.reset();
        @memcpy(self.write_buffer[0..bytes.len], bytes);
        self.write_len = @intCast(bytes.len);
        if (Api.WriteFile(self.handle.?, &self.write_buffer, self.write_len, null, &self.write_op.ov) == 0 and Api.GetLastError() != 997) {
            self.beginClose();
            return error.LocalWriteFailed;
        }
        self.write_op.active = true;
    }
    pub fn pollWrite(self: *Stream, now_ms: u64) !?usize {
        if (comptime builtin.os.tag != .windows) return error.UnsupportedPlatform;
        try self.tick(now_ms);
        if (!self.write_op.active) return error.NoWritePending;
        const n = (self.write_op.poll(self.handle.?) catch |err| {
            self.beginClose();
            return err;
        }) orelse return null;
        if (n == 0 or n > self.write_len) {
            self.beginClose();
            return error.LocalWriteFailed;
        }
        return n;
    }
    pub fn beginClose(self: *Stream) void {
        if (comptime builtin.os.tag != .windows) return;
        if (self.closing) return;
        self.closing = true;
        if (self.handle) |h| _ = Api.CancelIoEx(h, null);
        // Even ERROR_NOT_FOUND is not authority to free any active operation.
    }
    /// At most three nonblocking completion queries. False retains ALL custody.
    pub fn pollClose(self: *Stream) bool {
        if (comptime builtin.os.tag != .windows) return true;
        self.beginClose();
        if (self.handle) |h| {
            for ([_]*Operation{ &self.accept_op, &self.read_op, &self.write_op }) |op| {
                if (op.active) _ = op.poll(h) catch null;
            }
        }
        if (self.hasPending()) return false;
        self.releaseHandles();
        return true;
    }
    pub fn hasPending(self: *const Stream) bool {
        return self.accept_op.active or self.read_op.active or self.write_op.active;
    }
    fn releaseHandles(self: *Stream) void {
        std.debug.assert(!self.hasPending());
        if (self.handle) |h| _ = Api.CloseHandle(h);
        self.handle = null;
        if (self.peer_process) |h| _ = Api.CloseHandle(h);
        self.peer_process = null;
        for ([_]*Operation{ &self.accept_op, &self.read_op, &self.write_op }) |op| {
            if (op.ov.event) |h| _ = Api.CloseHandle(h);
            op.ov.event = null;
        }
    }
    /// Does not cancel, poll, close, or free while pending. After refusal caller
    /// must beginClose/pollClose until true, then destroy; never abandon owner.
    pub fn destroy(self: *Stream) !void {
        if (self.hasPending()) return error.CleanupPending;
        if (comptime builtin.os.tag == .windows) self.releaseHandles();
        const allocator = self.allocator;
        allocator.destroy(self);
    }
};

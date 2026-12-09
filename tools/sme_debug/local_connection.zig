//! Bounded local client for explicit @name: Linux abstract AF_UNIX or Windows
//! named pipe. Windows close retains pinned IO custody until pollClose. No
//! mutable runtime pointer, filesystem discovery, TCP or platform fallback.
const std = @import("std");
const builtin = @import("builtin");
const linux = std.os.linux;
const music = @import("music");
const socket = music.RuntimeDebugLocalSocketV1;
const wire = music.RuntimeDebugWireV2;
const windows_pipe = music.RuntimeDebugLocalWindowsV1;
const Receiver = @import("sme-debug-model").WireReceiver;
pub const Limits = struct {
    handshake_ms: u32 = 2000,
    response_ms: u32 = 1000,
    bytes_per_step: u32 = 4096,
    fn validate(self: Limits) !void {
        if (self.handshake_ms == 0 or self.response_ms == 0 or self.bytes_per_step == 0 or self.bytes_per_step > 4096) return error.InvalidCapacity;
    }
};
pub const Step = enum { disconnected, idle, would_block, writing, receiving, response };
pub const frame_step_budget = 4;
/// Bounded UI work, not a deadline extension. The same caller clock is used for
/// every step. Stop on actual pending IO, terminal state, or one full response;
/// request submission remains the caller's separate action after this pump.
/// At most 16 KiB/Linux or 8 KiB/Windows completed data at 4096-byte step limits.
pub fn pumpFrame(peer: anytype, now_ms: u64) !Step {
    var last: Step = .idle;
    for (0..frame_step_budget) |_| {
        last = try peer.step(now_ms);
        switch (last) {
            .writing, .receiving => {},
            .idle, .would_block, .disconnected, .response => return last,
        }
    }
    return last;
}
/// Unique host-serialized owner. Receiver data is owned readonly protocol data;
/// caller may render it between step calls, never concurrently mutate this owner.
pub const Connection = struct {
    allocator: std.mem.Allocator,
    receiver: *Receiver,
    limits: Limits,
    fd: ?i32,
    windows_stream: ?*windows_pipe.Stream,
    tx: [wire.max_request_bytes]u8,
    tx_count: usize,
    tx_offset: usize,
    rx: [wire.max_response_bytes]u8,
    details_rx: ?[]u8,
    rx_count: usize,
    expected: usize,
    started_ms: u64,
    last_ms: u64,
    pub fn requiredBytes() !usize {
        return std.math.add(usize, try connectionAndTransportBytes(), try Receiver.requiredBytes());
    }
    pub fn requiredBytesWithDetails() !usize {
        return std.math.add(usize, try std.math.add(usize, try connectionAndTransportBytes(), wire.details_max_response_bytes), try Receiver.requiredBytesWithDetails());
    }
    fn connectionAndTransportBytes() !usize {
        return std.math.add(usize, @sizeOf(Connection), if (builtin.os.tag == .windows) @sizeOf(windows_pipe.Stream) else 0);
    }
    pub fn create(allocator: std.mem.Allocator, budget: usize, limits: Limits) !*Connection {
        return createMode(allocator, budget, limits, false);
    }
    pub fn createWithDetails(allocator: std.mem.Allocator, budget: usize, limits: Limits) !*Connection {
        return createMode(allocator, budget, limits, true);
    }
    fn createMode(allocator: std.mem.Allocator, budget: usize, limits: Limits, enabled: bool) !*Connection {
        if (comptime builtin.os.tag != .linux and builtin.os.tag != .windows) return error.UnsupportedPlatform;
        try limits.validate();
        if (budget < (if (enabled) try requiredBytesWithDetails() else try requiredBytes())) return error.ObserverBudgetExceeded;
        const receiver = if (enabled) try Receiver.createWithDetails(allocator, try Receiver.requiredBytesWithDetails()) else try Receiver.create(allocator, try Receiver.requiredBytes());
        errdefer receiver.destroy();
        const self = try allocator.create(Connection);
        errdefer allocator.destroy(self);
        @memset(std.mem.asBytes(self), 0);
        self.allocator = allocator;
        self.details_rx = if (enabled) try allocator.alloc(u8, wire.details_max_response_bytes) else null;
        self.receiver = receiver;
        self.limits = limits;
        self.fd = null;
        self.windows_stream = null;
        return self;
    }
    fn rxBuffer(self: *Connection) []u8 {
        return self.details_rx orelse &self.rx;
    }
    fn closeTransport(self: *Connection) void {
        if (self.fd) |fd| socket.closeFd(fd);
        self.fd = null;
        if (self.windows_stream) |stream| stream.beginClose();
        self.tx_count = 0;
        self.tx_offset = 0;
        self.rx_count = 0;
    }
    pub fn close(self: *Connection) void {
        self.closeTransport();
        self.receiver.disconnected();
    }
    fn pollTransportClose(self: *Connection) bool {
        const stream = self.windows_stream orelse return true;
        if (!stream.closing or !stream.pollClose()) return false;
        stream.destroy() catch return false;
        self.windows_stream = null;
        return true;
    }
    /// Cancels then polls bounded completions. False requires retaining this
    /// owner and allocator; reconnect and destroy cannot discard old IO.
    pub fn pollClose(self: *Connection) bool {
        self.close();
        return self.pollTransportClose();
    }
    pub fn destroy(self: *Connection) !void {
        self.close();
        if (!self.pollTransportClose()) return error.TransportClosePending;
        self.receiver.destroy();
        if (self.details_rx) |bytes| self.allocator.free(bytes);
        self.allocator.destroy(self);
    }
    pub fn connect(self: *Connection, name: []const u8, now_ms: u64) !void {
        if (comptime builtin.os.tag != .linux and builtin.os.tag != .windows) return error.UnsupportedPlatform;
        if (self.windows_stream) |stream| return if (stream.closing) error.TransportClosePending else error.AlreadyConnected;
        if (self.fd != null) return error.AlreadyConnected;
        // Existing-owner refusals above are read-only. From here any failed
        // explicit attempt remains visibly failed, including address/permission
        // errors before an OS transport is obtained. Preserve owned old view
        // only as failed data; a successful new connection resets it below.
        errdefer {
            self.closeTransport();
            self.receiver.pending = null;
            self.receiver.state = .failed;
        }
        if (comptime builtin.os.tag == .windows) {
            if (name.len < 2 or name[0] != '@') return error.InvalidLocalAddress;
            self.windows_stream = try windows_pipe.Stream.connect(self.allocator, name[1..], now_ms, .{ .auth_timeout_ms = self.limits.handshake_ms });
        } else self.fd = try socket.connect(name);
        self.receiver.reset();
        self.last_ms = now_ms;
        try self.request(.hello, now_ms);
    }
    pub fn request(self: *Connection, kind: wire.Kind, now_ms: u64) !void {
        if (comptime builtin.os.tag != .linux and builtin.os.tag != .windows) return error.UnsupportedPlatform;
        if (self.fd == null and self.windows_stream == null) return error.NotConnected;
        if (self.windows_stream) |stream| if (stream.closing) return error.TransportClosePending;
        if (now_ms < self.last_ms) {
            self.closeTransport();
            self.receiver.pending = null;
            self.receiver.state = .failed;
            return error.ClockRegressed;
        }
        const bytes = try self.receiver.request(&self.tx, kind);
        self.tx_count = bytes.len;
        self.tx_offset = 0;
        self.rx_count = 0;
        self.expected = wire.prefix_bytes;
        self.started_ms = now_ms;
        self.last_ms = now_ms;
    }
    /// At most one bounded send or receive. Deadline covers the entire request
    /// and response, never extended by trickled bytes. Caller schedules steps.
    pub fn step(self: *Connection, now_ms: u64) !Step {
        if (comptime builtin.os.tag != .linux and builtin.os.tag != .windows) return error.UnsupportedPlatform;
        if (self.windows_stream) |stream| {
            if (stream.closing) {
                _ = self.pollTransportClose();
                return .disconnected;
            }
        }
        if (self.fd == null and self.windows_stream == null) return .disconnected;
        errdefer {
            self.closeTransport();
            self.receiver.pending = null;
            self.receiver.state = .failed;
        }
        if (now_ms < self.last_ms) return error.ClockRegressed;
        self.last_ms = now_ms;
        const pending = self.receiver.pending orelse return .idle;
        const deadline = if (pending == .hello) self.limits.handshake_ms else self.limits.response_ms;
        if (now_ms - self.started_ms >= deadline) return if (pending == .hello) error.HandshakeTimeout else error.ResponseTimeout;
        if (self.tx_offset < self.tx_count) {
            const count = @min(self.tx_count - self.tx_offset, self.limits.bytes_per_step);
            const sent: usize = if (comptime builtin.os.tag == .windows) blk: {
                const stream = self.windows_stream.?;
                if (!stream.write_op.active) {
                    try stream.beginWrite(self.tx[self.tx_offset..][0..count], now_ms);
                    return .writing;
                }
                break :blk (try stream.pollWrite(now_ms)) orelse return .would_block;
            } else blk: {
                const result = linux.sendto(self.fd.?, self.tx[self.tx_offset..].ptr, count, linux.MSG.DONTWAIT | linux.MSG.NOSIGNAL, null, 0);
                switch (linux.errno(result)) {
                    .SUCCESS => {},
                    .AGAIN, .INTR => return .would_block,
                    else => return error.ConnectionClosed,
                }
                break :blk result;
            };
            if (sent == 0) return error.ConnectionClosed;
            self.tx_offset += sent;
            return .writing;
        }
        const count = @min(self.expected - self.rx_count, self.limits.bytes_per_step);
        const received: usize = if (comptime builtin.os.tag == .windows) blk: {
            const stream = self.windows_stream.?;
            const was_pending = stream.read_op.active;
            const completion = try stream.pollRead(self.rxBuffer()[self.rx_count..][0..count], now_ms);
            // Successful submission is progress; a later incomplete completion
            // poll is real would_block. This permits a bounded same-frame poll
            // without pretending the submitted bytes have already arrived.
            break :blk completion orelse return if (was_pending) .would_block else .receiving;
        } else blk: {
            const result = linux.recvfrom(self.fd.?, self.rxBuffer()[self.rx_count..].ptr, count, linux.MSG.DONTWAIT, null, null);
            switch (linux.errno(result)) {
                .SUCCESS => {},
                .AGAIN, .INTR => return .would_block,
                else => return error.ConnectionClosed,
            }
            break :blk result;
        };
        if (received == 0) return error.ConnectionClosed;
        self.rx_count += received;
        if (self.rx_count < wire.prefix_bytes) return .receiving;
        const envelope = try wire.decodeEnvelope(self.rxBuffer()[0..wire.prefix_bytes], self.rxBuffer().len);
        self.expected = wire.prefix_bytes + envelope.payload_bytes;
        if (self.rx_count < self.expected) return .receiving;
        try self.receiver.accept(self.rxBuffer()[0..self.expected]);
        if (self.receiver.state != .connected) self.closeTransport();
        return .response;
    }
};

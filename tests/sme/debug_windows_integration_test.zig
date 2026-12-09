//! Platform integration tests. Actual Windows cases are compile-only in cloud;
//! pure budget and explicitly synthetic close-custody cases run on Linux.
const std = @import("std");
const builtin = @import("builtin");
const music = @import("music");
const local = music.RuntimeDebugLocalProviderV1;
const pipe = music.RuntimeDebugLocalWindowsV1;
const client = @import("sme-debug-connection");
const fixture = @import("sme-runtime-v1-fixture");
const t = std.testing;
const Win = struct {
    extern "kernel32" fn GetCurrentProcessId() callconv(.winapi) u32;
    extern "kernel32" fn GetTickCount64() callconv(.winapi) u64;
    extern "kernel32" fn Sleep(u32) callconv(.winapi) void;
};
test "local platform budgets include one owned Windows pinned Stream" {
    const extra: usize = if (builtin.os.tag == .windows) @sizeOf(pipe.Stream) else 0;
    try t.expectEqual(@sizeOf(local.Provider) + extra + try local.bridge.Host.requiredBytes(), try local.Provider.requiredBytes());
    try t.expectEqual(@sizeOf(client.Connection) + extra + try @import("sme-debug-model").WireReceiver.requiredBytes(), try client.Connection.requiredBytes());
    try t.expectError(error.ObserverBudgetExceeded, local.Provider.create(t.allocator, (try local.Provider.requiredBytes()) - 1, .{}));
    try t.expectError(error.ObserverBudgetExceeded, client.Connection.create(t.allocator, (try client.Connection.requiredBytes()) - 1, .{}));
}
fn syntheticPending() !*pipe.Stream {
    // No handle, event, OS request, or fake token. This models only the presence
    // of a retained pending owner; never claims to exercise OS cancellation.
    const stream = try t.allocator.create(pipe.Stream);
    stream.* = .{ .allocator = t.allocator, .server = true, .deadline_ms = 1, .last_ms = 0, .closing = true };
    stream.read_op.active = true;
    return stream;
}
test "synthetic pending Windows custody survives provider and connection destruction refusal" {
    const provider = try local.Provider.create(t.allocator, try local.Provider.requiredBytes(), .{});
    const provider_stream = try syntheticPending();
    provider.windows_stream = provider_stream;
    // Synthetic unsent frame marker: verifies accounting, not runtime facts.
    provider.tx_is_frame = true;
    provider.tx_count = 1;
    try t.expectError(error.TransportClosePending, provider.destroy());
    try t.expect(provider.windows_stream == provider_stream);
    try t.expectEqual(@as(u64, 1), provider.transport_dropped_frames);
    try t.expect(!provider.pollClose());
    try t.expectEqual(@as(u64, 1), provider.transport_dropped_frames);
    provider_stream.read_op.active = false; // remove synthetic marker, not real completion
    try t.expect(provider.pollClose());
    try provider.destroy();
    const peer = try client.Connection.create(t.allocator, try client.Connection.requiredBytes(), .{});
    const peer_stream = try syntheticPending();
    peer.windows_stream = peer_stream;
    try t.expectError(error.TransportClosePending, peer.destroy());
    try t.expect(peer.windows_stream == peer_stream);
    peer.receiver.state = .connected; // synthetic state-preservation oracle only
    peer.receiver.pending = .poll;
    try t.expectError(error.TransportClosePending, peer.connect("@not-opened", 0));
    try t.expectEqual(.connected, peer.receiver.state);
    try t.expectEqual(.poll, peer.receiver.pending.?);
    try t.expect(peer.windows_stream == peer_stream);
    peer_stream.closing = false;
    try t.expectError(error.AlreadyConnected, peer.connect("@not-opened", 0));
    try t.expectEqual(.connected, peer.receiver.state);
    try t.expectEqual(.poll, peer.receiver.pending.?);
    try t.expect(peer.windows_stream == peer_stream);
    peer_stream.closing = true;
    try t.expect(!peer.pollClose());
    peer_stream.read_op.active = false;
    try t.expect(peer.pollClose());
    try peer.destroy();
}
fn drain(provider: *local.Provider, peer: *client.Connection) void {
    provider.closePeer();
    peer.close();
    for (0..10_000) |_| {
        const a = provider.pollClose();
        const b = peer.pollClose();
        if (a and b) return;
        Win.Sleep(1);
    }
    @panic("pending Windows transport retained; cannot tear down allocator");
}
fn exchange(provider: *local.Provider, peer: *client.Connection) !void {
    for (0..4000) |_| {
        const now = Win.GetTickCount64();
        _ = try provider.step(now);
        if (try peer.step(now) == .response) return;
        Win.Sleep(1);
    }
    return error.BoundedExchangeExhausted;
}
fn attach(provider: *local.Provider, peer: *client.Connection, name: []const u8) !void {
    const now = Win.GetTickCount64();
    const stream = try pipe.Stream.listen(t.allocator, name[1..], now, .{});
    provider.adoptWindowsStream(stream, .{ .exclusive_description = true }, now) catch |err| {
        stream.beginClose();
        for (0..10_000) |_| {
            if (stream.pollClose()) {
                try stream.destroy();
                return err;
            }
            Win.Sleep(1);
        }
        @panic("rejected Windows adoption still owns pending accept");
    };
    try peer.connect(name, now);
    try exchange(provider, peer);
}
test "Windows provider exact wire handshake poll bye fresh nonce and stale session rejection" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var name_buffer: [81]u8 = undefined;
    const name = try std.fmt.bufPrint(&name_buffer, "@integration-{d}-{d}", .{ Win.GetCurrentProcessId(), Win.GetTickCount64() });
    const provider = try local.Provider.create(t.allocator, try local.Provider.requiredBytes(), .{ .bytes_per_step = 31 });
    defer provider.destroy() catch @panic("provider cleanup pending");
    const run = try fixture.Run.create(.{ .control_driver = .integrated });
    defer run.finish() catch @panic("runtime cleanup pending");
    const handle = try run.owner.subscribeObserverV1(provider.storage());
    try provider.adoptSubscription(handle);
    const peer = try client.Connection.create(t.allocator, try client.Connection.requiredBytes(), .{ .bytes_per_step = 37 });
    defer peer.destroy() catch @panic("connection cleanup pending");
    defer drain(provider, peer);
    try attach(provider, peer, name);
    try t.expectEqual(.connected, peer.receiver.state);
    const previous_nonce = peer.receiver.nonce;
    try peer.request(.poll, Win.GetTickCount64());
    try exchange(provider, peer);
    try t.expect(peer.receiver.view != null);
    try peer.request(.bye, Win.GetTickCount64());
    try exchange(provider, peer);
    try t.expectEqual(.disconnected, peer.receiver.state);
    drain(provider, peer);
    try attach(provider, peer, name);
    const fresh_view = peer.receiver.view orelse return error.ExpectedFreshWelcomeView;
    try t.expect(fresh_view.latest == null and fresh_view.details == null and fresh_view.footer == null);
    try t.expectEqual(@as(u64, 0), fresh_view.last_record_sequence);
    for (fresh_view.records) |row| try t.expect(row == null);
    try t.expect(!std.mem.eql(u8, &previous_nonce, &peer.receiver.nonce));
    // Mutate only this diagnostic client's request nonce, not runtime state.
    peer.receiver.nonce = previous_nonce;
    try peer.request(.poll, Win.GetTickCount64());
    // The real Provider rejects the old session; Receiver may return its strict
    // nonce error because the rejection envelope carries the NEW session nonce.
    exchange(provider, peer) catch |err| {
        try t.expectEqual(error.StaleSession, err);
    };
    try t.expect(provider.last_close == .protocol);
    try t.expect(peer.receiver.state != .connected);
}

test "invalid explicit address fails before IO and disconnected step preserves failed state" {
    const peer = try client.Connection.create(t.allocator, try client.Connection.requiredBytes(), .{});
    defer peer.destroy() catch unreachable;
    try t.expectError(error.InvalidLocalAddress, peer.connect("@", 0));
    try t.expectEqual(.failed, peer.receiver.state);
    try t.expect(peer.receiver.pending == null and peer.fd == null and peer.windows_stream == null);
    try t.expectEqual(.disconnected, try peer.step(1));
    try t.expectEqual(.failed, peer.receiver.state);
}
const PinnedHeap = std.heap.DebugAllocator(.{ .thread_safe = true });
const PinnedFixture = struct { heap: *PinnedHeap, peer: *client.Connection };
fn pinnedFactory() !PinnedFixture {
    // Matches main's stable allocator context; factory stack may disappear.
    const heap = try std.heap.page_allocator.create(PinnedHeap);
    heap.* = .init;
    errdefer {
        _ = heap.deinit();
        std.heap.page_allocator.destroy(heap);
    }
    const allocator = heap.allocator();
    const peer = try client.Connection.create(allocator, try client.Connection.requiredBytes(), .{});
    errdefer peer.destroy() catch unreachable;
    const stream = try allocator.create(pipe.Stream);
    stream.* = .{ .allocator = allocator, .server = false, .deadline_ms = 1, .last_ms = 0, .closing = true };
    stream.read_op.active = true; // synthetic presence only: no handle or IO
    peer.windows_stream = stream;
    return .{ .heap = heap, .peer = peer };
}
test "heap pinned allocator context outlives factory and retained synthetic transport" {
    const value = try pinnedFactory();
    try t.expect(value.peer.allocator.ptr == @as(*anyopaque, @ptrCast(value.heap)));
    try t.expectError(error.TransportClosePending, value.peer.destroy());
    // Exercise the allocator after factory return and refused destruction.
    const probe = try value.peer.allocator.alloc(u8, 16);
    @memset(probe, 0x5a);
    value.peer.allocator.free(probe);
    value.peer.windows_stream.?.read_op.active = false; // remove synthetic marker
    try t.expect(value.peer.pollClose());
    try value.peer.destroy();
    const status = value.heap.deinit();
    std.heap.page_allocator.destroy(value.heap);
    try t.expectEqual(.ok, status);
}

const PumpMock = struct {
    results: [4]client.Step = @splat(.receiving),
    completed_bytes: [4]usize = @splat(0),
    calls: usize = 0,
    bytes: usize = 0,
    expected_now: u64 = 123,
    error_at: ?usize = null,
    pub fn step(self: *PumpMock, clock: u64) !client.Step {
        if (clock != self.expected_now) return error.ClockChangedByPump;
        const index = self.calls;
        if (index >= self.results.len) return error.ExceededPumpBudget;
        self.calls += 1;
        if (self.error_at == index) return error.InjectedFailure;
        self.bytes += self.completed_bytes[index];
        return self.results[index];
    }
};
test "frame pump bounds Linux reads and Windows submit completion progress without changing clock" {
    var linux_mock: PumpMock = .{ .completed_bytes = @splat(4096) };
    try t.expectEqual(.receiving, try client.pumpFrame(&linux_mock, 123));
    try t.expectEqual(@as(usize, 4), linux_mock.calls);
    try t.expectEqual(@as(usize, 16 * 1024), linux_mock.bytes);
    // Windows submit has no completed bytes; only the following completion
    // consumes bytes. This is a scheduling mock, not an OS throughput claim.
    var windows_mock: PumpMock = .{ .completed_bytes = .{ 0, 4096, 0, 4096 } };
    try t.expectEqual(.receiving, try client.pumpFrame(&windows_mock, 123));
    try t.expectEqual(@as(usize, 4), windows_mock.calls);
    try t.expectEqual(@as(usize, 8 * 1024), windows_mock.bytes);
}
test "frame pump stops on genuine pending response idle disconnect and propagates errors" {
    for ([_]client.Step{ .would_block, .response, .idle, .disconnected }) |terminal| {
        var mock: PumpMock = .{ .results = .{ .receiving, terminal, .receiving, .receiving } };
        try t.expectEqual(terminal, try client.pumpFrame(&mock, 123));
        try t.expectEqual(@as(usize, 2), mock.calls);
    }
    var failed: PumpMock = .{ .error_at = 1 };
    try t.expectError(error.InjectedFailure, client.pumpFrame(&failed, 123));
    try t.expectEqual(@as(usize, 2), failed.calls);
}

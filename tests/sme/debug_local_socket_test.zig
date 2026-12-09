//! Real process-local Linux abstract sockets. No filesystem permissions, UID
//! changes, external services or discovery. Transport tests are not GPU evidence.
const std = @import("std");
const builtin = @import("builtin");
const linux = std.os.linux;
const music = @import("music");
const socket = music.RuntimeDebugLocalSocketV1;
const local = music.RuntimeDebugLocalProviderV1;
const wire = music.RuntimeDebugWireV2;
const client = @import("sme-debug-connection");
const fixture = @import("sme-runtime-v1-fixture");
const t = std.testing;
fn name(buffer: []u8, label: []const u8) ![]const u8 {
    return std.fmt.bufPrint(buffer, "@bugu-test-{d}-{s}", .{ linux.getpid(), label });
}
fn send(fd: i32, bytes: []const u8) !void {
    const n = linux.sendto(fd, bytes.ptr, bytes.len, linux.MSG.DONTWAIT | linux.MSG.NOSIGNAL, null, 0);
    try t.expectEqual(linux.E.SUCCESS, linux.errno(n));
    try t.expectEqual(bytes.len, n);
}
fn connection(limits: client.Limits) !*client.Connection {
    return client.Connection.create(t.allocator, try client.Connection.requiredBytes(), limits);
}
fn exchange(provider: *local.Provider, peer: *client.Connection, now: u64) !void {
    for (0..8192) |_| {
        _ = try provider.step(now);
        if (try peer.step(now) == .response) return;
    }
    return error.BoundedExchangeExhausted;
}
test "local address syntax rejects nonlocal and malformed names without socket IO" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    for ([_][]const u8{ "", "@", "/tmp/socket", "@a\x00b" }) |bad| {
        try t.expectError(error.InvalidLocalAddress, socket.Listener.open(bad));
        try t.expectError(error.InvalidLocalAddress, socket.connect(bad));
    }
    var long: [109]u8 = @splat('x');
    long[0] = '@';
    try t.expectError(error.InvalidLocalAddress, socket.Listener.open(&long));
}
test "explicit local address collision refusal close and no peer" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var buffer: [108]u8 = undefined;
    const address = try name(&buffer, "address");
    try t.expectError(error.ConnectionRefused, socket.connect(address));
    var listener = try socket.Listener.open(address);
    defer listener.close();
    try t.expectEqual(@as(?i32, null), try listener.accept());
    try t.expectError(error.AddressInUse, socket.Listener.open(address));
    listener.close();
    listener.close();
    try t.expectError(error.ListenerClosed, listener.accept());
    listener = try socket.Listener.open(address);
}
test "local client capacity and disconnected state need no socket IO" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    try t.expectError(error.ObserverBudgetExceeded, client.Connection.create(t.allocator, 0, .{}));
    try t.expectError(error.InvalidCapacity, connection(.{ .bytes_per_step = 0 }));
    try t.expectError(error.InvalidCapacity, connection(.{ .bytes_per_step = 4097 }));
    const peer = try connection(.{});
    defer peer.destroy() catch unreachable;
    try t.expectEqual(.disconnected, try peer.step(0));
    try t.expectError(error.NotConnected, peer.request(.poll, 0));
}
test "local client absolute handshake deadline cannot be trickled" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var buffer: [108]u8 = undefined;
    const address = try name(&buffer, "deadline");
    var listener = try socket.Listener.open(address);
    defer listener.close();
    const peer = try connection(.{ .handshake_ms = 10, .bytes_per_step = 1 });
    defer peer.destroy() catch unreachable;
    try peer.connect(address, 100);
    const server = (try listener.accept()).?;
    defer socket.closeFd(server);
    for (101..110) |now| _ = try peer.step(now);
    try t.expectError(error.HandshakeTimeout, peer.step(110));
    try t.expect(peer.fd == null);
    try t.expectEqual(.failed, peer.receiver.state);
}
test "client rejects oversized and incompatible prefix before payload and closes on regressed clock" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    inline for (.{ "oversize", "version", "clock", "eof" }) |label| {
        var buffer: [108]u8 = undefined;
        const address = try name(&buffer, label);
        var listener = try socket.Listener.open(address);
        defer listener.close();
        const peer = try connection(.{});
        defer peer.destroy() catch unreachable;
        try peer.connect(address, 10);
        const server = (try listener.accept()).?;
        var server_open = true;
        defer if (server_open) socket.closeFd(server);
        _ = try peer.step(10); // Send hello; no host/runtime is fabricated.
        if (comptime std.mem.eql(u8, label, "clock")) {
            try t.expectError(error.ClockRegressed, peer.step(9));
        } else if (comptime std.mem.eql(u8, label, "eof")) {
            // Drain hello before closing to produce an orderly socket EOF.
            var request: [wire.max_request_bytes]u8 = undefined;
            _ = linux.recvfrom(server, &request, request.len, linux.MSG.DONTWAIT, null, null);
            socket.closeFd(server);
            server_open = false;
            try t.expectError(error.ConnectionClosed, peer.step(10));
        } else {
            var prefix: [wire.prefix_bytes]u8 = undefined;
            try wire.encodeEnvelope(&prefix, .{ .kind = .welcome, .payload_bytes = if (comptime std.mem.eql(u8, label, "oversize")) wire.max_response_bytes else 0, .request_sequence = 1, .nonce = @splat(1) });
            if (comptime std.mem.eql(u8, label, "version")) prefix[8] = 99;
            try send(server, &prefix);
            if (comptime std.mem.eql(u8, label, "oversize")) try t.expectError(error.MessageTooLarge, peer.step(10)) else try t.expectError(error.ProtocolVersionMismatch, peer.step(10));
        }
        try t.expect(peer.fd == null);
        try t.expectEqual(.failed, peer.receiver.state);
    }
}
test "explicit listener client real provider partial IO reconnect and actual runtime closure" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var buffer: [108]u8 = undefined;
    const address = try name(&buffer, "runtime");
    var listener = try socket.Listener.open(address);
    defer listener.close();
    const provider = try local.Provider.create(t.allocator, try local.Provider.requiredBytes(), .{ .bytes_per_step = 31 });
    defer provider.destroy() catch unreachable;
    var run: ?*fixture.Run = try fixture.Run.create(.{ .control_driver = .integrated });
    defer if (run) |r| r.finish() catch unreachable;
    const handle = try run.?.owner.subscribeObserverV1(provider.storage());
    try provider.adoptSubscription(handle);
    const peer = try connection(.{ .bytes_per_step = 37 });
    defer peer.destroy() catch unreachable;
    try peer.connect(address, 0);
    var accepted = (try listener.accept()).?;
    provider.adoptConnectedFd(accepted, .{ .exclusive_description = true }, 0) catch |err| {
        socket.closeFd(accepted);
        return err;
    };
    try exchange(provider, peer, 0);
    try t.expectEqual(.connected, peer.receiver.state);
    const nonce = peer.receiver.nonce;
    try peer.request(.poll, 1);
    try exchange(provider, peer, 1);
    try t.expect(peer.receiver.view != null);
    try peer.request(.bye, 2);
    try exchange(provider, peer, 2);
    try t.expectEqual(.disconnected, peer.receiver.state);
    try t.expect(peer.fd == null);
    try peer.connect(address, 3);
    try t.expect(peer.receiver.view == null);
    accepted = (try listener.accept()).?;
    provider.adoptConnectedFd(accepted, .{ .exclusive_description = true }, 3) catch |err| {
        socket.closeFd(accepted);
        return err;
    };
    try exchange(provider, peer, 3);
    try t.expect(!std.mem.eql(u8, &nonce, &peer.receiver.nonce));
    try run.?.finish();
    run = null;
    for (0..64) |_| {
        try peer.request(.poll, 4);
        try exchange(provider, peer, 4);
        if (peer.receiver.state == .runtime_closed) break;
    }
    try t.expectEqual(.runtime_closed, peer.receiver.state);
    try t.expectEqual(.disconnected, try peer.step(5));
    try t.expectEqual(.runtime_closed, peer.receiver.state);
    try t.expect(peer.fd == null);
    try t.expect(!provider.storage().usage().publisher_attached);
}

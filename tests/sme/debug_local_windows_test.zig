//! Isolated transport qualification. Linux executes only pure/unsupported and
//! synthetic custody tests. Windows IO cases are cross-compiled here, NOT run.
//! Reconnect is new transport ownership; wire epoch validation belongs to the
//! existing Provider/Receiver integration and is not claimed by these tests.
const std = @import("std");
const builtin = @import("builtin");
const pipe = @import("sme-debug-windows");
const t = std.testing;
const Win = struct {
    extern "kernel32" fn GetCurrentProcessId() callconv(.winapi) u32;
    extern "kernel32" fn GetTickCount64() callconv(.winapi) u64;
    extern "kernel32" fn Sleep(u32) callconv(.winapi) void;
};
test "Windows pipe names exclude paths remote hosts and ambiguous syntax" {
    try pipe.validateName("sme-debug_123");
    for ([_][]const u8{ "", "\\\\remote\\pipe\\x", "\\\\.\\pipe\\x", "a/b", "a.b", "a b", "a\x00b", "@name" }) |name| try t.expectError(error.InvalidLocalAddress, pipe.validateName(name));
    const too_long = [_]u8{'a'} ** (pipe.max_name_bytes + 1);
    try t.expectError(error.InvalidLocalAddress, pipe.validateName(&too_long));
}
test "non-Windows operations fail before IO and synthetic pending owner cannot be destroyed" {
    if (builtin.os.tag != .windows) {
        try t.expectError(error.UnsupportedPlatform, pipe.Stream.listen(t.allocator, "test", 0, .{}));
        try t.expectError(error.UnsupportedPlatform, pipe.Stream.connect(t.allocator, "test", 0, .{}));
    }
    // Presence-only synthetic guard, never an OS operation or fake completion.
    const stream = try t.allocator.create(pipe.Stream);
    stream.* = .{ .allocator = t.allocator, .server = true, .deadline_ms = 10, .last_ms = 0 };
    stream.read_op.active = true;
    try t.expect(stream.hasPending());
    try t.expectError(error.CleanupPending, stream.destroy());
    try t.expect(stream.read_op.active);
    stream.read_op.active = false;
    try stream.destroy();
}
fn cleanup(stream: *pipe.Stream) void {
    stream.beginClose();
    for (0..10_000) |_| {
        if (stream.pollClose()) {
            stream.destroy() catch @panic("owner unexpectedly pending");
            return;
        }
        Win.Sleep(1);
    }
    // Never free retained OVERLAPPED storage or let allocator teardown continue.
    @panic("Windows cancellation not completed; pinned owner retained");
}
fn roundtrip(name: []const u8) !void {
    const server = try pipe.Stream.listen(t.allocator, name, Win.GetTickCount64(), .{});
    defer cleanup(server);
    try t.expectError(error.LocalListenPermissionDenied, pipe.Stream.listen(t.allocator, name, Win.GetTickCount64(), .{}));
    try t.expectError(error.PeerNotAuthenticated, server.beginWrite("forbidden", Win.GetTickCount64()));
    const client = try pipe.Stream.connect(t.allocator, name, Win.GetTickCount64(), .{});
    defer cleanup(client);
    var accepted = false;
    for (0..2000) |_| {
        if (try server.pollAccept(Win.GetTickCount64())) {
            accepted = true;
            break;
        }
        Win.Sleep(1);
    }
    try t.expect(accepted);
    try t.expect(!server.authenticated);
    try client.beginWrite("hello", Win.GetTickCount64());
    try t.expectError(error.WritePending, client.beginWrite("second", Win.GetTickCount64()));
    var destination: [16]u8 = undefined;
    var read: ?usize = null;
    var written: ?usize = null;
    for (0..2000) |_| {
        const now = Win.GetTickCount64();
        if (written == null) written = try client.pollWrite(now);
        if (read == null) read = try server.pollRead(&destination, now);
        if (written != null and read != null) break;
        Win.Sleep(1);
    }
    try t.expectEqual(@as(?usize, 5), read);
    try t.expectEqual(@as(?usize, 5), written);
    try t.expectEqualStrings("hello", destination[0..read.?]);
    try t.expect(server.authenticated);
    try server.beginWrite("world", Win.GetTickCount64());
    read = null;
    written = null;
    for (0..2000) |_| {
        const now = Win.GetTickCount64();
        if (written == null) written = try server.pollWrite(now);
        if (read == null) read = try client.pollRead(&destination, now);
        if (written != null and read != null) break;
        Win.Sleep(1);
    }
    try t.expectEqual(@as(?usize, 5), read);
    try t.expectEqual(@as(?usize, 5), written);
    try t.expectEqualStrings("world", destination[0..read.?]);
    // Pending read retains storage across cancellation, even when cancel returns.
    try t.expectEqual(@as(?usize, null), try server.pollRead(&destination, Win.GetTickCount64()));
    try t.expectError(error.CleanupPending, server.destroy());
}
test "Windows same-user local pipe authenticates first wire read and reconnects fresh owner" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var buffer: [80]u8 = undefined;
    const name = try std.fmt.bufPrint(&buffer, "test-{d}-{d}", .{ Win.GetCurrentProcessId(), Win.GetTickCount64() });
    try roundtrip(name);
    try roundtrip(name);
}
test "Windows unaccepted connection timeout retains cancellation custody" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var buffer: [80]u8 = undefined;
    const name = try std.fmt.bufPrint(&buffer, "timeout-{d}-{d}", .{ Win.GetCurrentProcessId(), Win.GetTickCount64() });
    const server = try pipe.Stream.listen(t.allocator, name, 10, .{ .auth_timeout_ms = 1 });
    defer cleanup(server);
    try t.expectError(error.AuthenticationTimeout, server.pollAccept(11));
    try t.expect(server.closing);
    if (server.hasPending()) try t.expectError(error.CleanupPending, server.destroy());
}

test "Windows connected silent peer cannot extend authentication deadline" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var buffer: [80]u8 = undefined;
    const name = try std.fmt.bufPrint(&buffer, "silent-{d}-{d}", .{ Win.GetCurrentProcessId(), Win.GetTickCount64() });
    const server = try pipe.Stream.listen(t.allocator, name, 100, .{ .auth_timeout_ms = 100 });
    defer cleanup(server);
    const client = try pipe.Stream.connect(t.allocator, name, 100, .{});
    defer cleanup(client);
    for (0..2000) |_| {
        if (try server.pollAccept(101)) break;
        Win.Sleep(1);
    }
    try t.expect(server.connected);
    try t.expectError(error.PeerNotAuthenticated, server.beginWrite("no", 101));
    var destination: [8]u8 = @splat(0x5a);
    try t.expectEqual(@as(?usize, null), try server.pollRead(&destination, 101));
    try t.expectError(error.AuthenticationTimeout, server.pollRead(&destination, 200));
    try t.expectEqualSlices(u8, &([_]u8{0x5a} ** 8), &destination);
    try t.expect(!server.authenticated);
    try t.expectError(error.CleanupPending, server.destroy());
}

//! New adopted-descriptor provider consumers. Source only: no test here has run.
//! Actual Linux socket pairs are confined to the test process when qualified;
//! there is no listener, external process, permission change or UID mutation.
const std = @import("std");
const builtin = @import("builtin");
const linux = std.os.linux;
const music = @import("music");
const f = @import("sme-runtime-v1-fixture");
const model = @import("sme-debug-model");
const local = music.RuntimeDebugLocalProviderV1;
const wire = music.RuntimeDebugWireV2;
const t = std.testing;
const a = t.allocator;

fn pair(kind: u32) ![2]i32 {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var result: [2]i32 = undefined;
    if (linux.errno(linux.socketpair(linux.AF.UNIX, kind | linux.SOCK.CLOEXEC, 0, &result)) != .SUCCESS) return error.SocketPairFailed;
    return result;
}
fn send(fd: i32, bytes: []const u8) !void {
    const count = linux.sendto(fd, bytes.ptr, bytes.len, linux.MSG.DONTWAIT | linux.MSG.NOSIGNAL, null, 0);
    try t.expectEqual(linux.E.SUCCESS, linux.errno(count));
    try t.expectEqual(bytes.len, count);
}
const Case = struct {
    run: ?*f.Run,
    provider: *local.Provider,
    peer: i32,
    buffer: []u8,
    fn create(limits: local.Limits) !Case {
        const fds = try pair(linux.SOCK.STREAM);
        errdefer { _ = linux.close(fds[0]); _ = linux.close(fds[1]); }
        const run = try f.Run.create(.{ .control_driver = .integrated });
        errdefer run.finish() catch unreachable;
        const provider = try local.Provider.create(a, try local.Provider.requiredBytes(), limits);
        errdefer provider.destroy() catch {};
        const handle = try run.owner.subscribeObserverV1(provider.storage());
        errdefer run.owner.detachObserverV1(handle) catch unreachable;
        try provider.adoptSubscription(handle);
        const buffer = try a.alloc(u8, wire.max_response_bytes);
        errdefer a.free(buffer);
        try provider.adoptConnectedFd(fds[0], .{ .exclusive_description = true }, 0);
        return .{ .run = run, .provider = provider, .peer = fds[1], .buffer = buffer };
    }
    fn finishRuntime(self: *Case) !void {
        if (self.run) |run| { try run.finish(); self.run = null; }
    }
    fn deinit(self: *Case) void {
        self.finishRuntime() catch |err| {
            std.debug.print("local provider secondary runtime cleanup: {s}\n", .{@errorName(err)});
        };
        if (self.provider.storage().usage().publisher_attached) {
            // Preserve the primary test error and keep the live publisher's
            // allocation. Closing the peer does not detach that publisher.
            self.provider.closePeer();
            std.debug.print("local provider cleanup retained allocation: publisher still attached\n", .{});
        } else self.provider.destroy() catch |err| {
            std.debug.print("local provider secondary cleanup retained allocation: {s}\n", .{@errorName(err)});
        };
        _ = linux.close(self.peer);
        a.free(self.buffer);
    }
    fn receive(self: *Case, now: u64) ![]const u8 {
        var count: usize = 0;
        var expected: ?usize = null;
        for (0..128) |_| {
            _ = try self.provider.step(now);
            const n = linux.recvfrom(self.peer, self.buffer[count..].ptr, self.buffer.len - count, linux.MSG.DONTWAIT, null, null);
            switch (linux.errno(n)) {
                .AGAIN, .INTR => continue,
                .SUCCESS => {},
                else => return error.PeerReceiveFailed,
            }
            if (n == 0) return error.UnexpectedPeerEof;
            count += n;
            if (expected == null and count >= wire.prefix_bytes) expected = wire.prefix_bytes + (try wire.decodeEnvelope(self.buffer[0..wire.prefix_bytes], wire.max_response_bytes)).payload_bytes;
            if (expected) |size| {
                if (count > size) return error.UnexpectedExtraMessage;
                if (count == size) return self.buffer[0..count];
            }
        }
        return error.ResponseDidNotComplete;
    }
    fn exchange(self: *Case, receiver: *model.WireReceiver, kind: wire.Kind, now: u64) !void {
        var request: [wire.max_request_bytes]u8 = undefined;
        try send(self.peer, try receiver.request(&request, kind));
        try receiver.accept(try self.receive(now));
    }
};

test "local provider adoption failures preserve caller fd flags and sole ownership contract" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const run = try f.Run.create(.{});
    defer run.finish() catch unreachable;
    const provider = try local.Provider.create(a, try local.Provider.requiredBytes(), .{});
    defer provider.destroy() catch unreachable;
    const handle = try run.owner.subscribeObserverV1(provider.storage());
    try provider.adoptSubscription(handle);
    defer run.owner.detachObserverV1(handle) catch unreachable;
    const fds = try pair(linux.SOCK.STREAM);
    defer { _ = linux.close(fds[0]); _ = linux.close(fds[1]); }
    const flags = linux.fcntl(fds[0], linux.F.GETFL, 0);
    const descriptor_flags = linux.fcntl(fds[0], linux.F.GETFD, 0);
    try t.expectError(error.ExclusiveOwnershipRequired, provider.adoptConnectedFd(fds[0], .{ .exclusive_description = false }, 0));
    try t.expectEqual(flags, linux.fcntl(fds[0], linux.F.GETFL, 0));
    try t.expectEqual(descriptor_flags, linux.fcntl(fds[0], linux.F.GETFD, 0));
    try send(fds[0], "still caller owned");
    const datagrams = try pair(linux.SOCK.DGRAM);
    defer { _ = linux.close(datagrams[0]); _ = linux.close(datagrams[1]); }
    const before = linux.fcntl(datagrams[0], linux.F.GETFL, 0);
    try t.expectError(error.NotStreamSocket, provider.adoptConnectedFd(datagrams[0], .{ .exclusive_description = true }, 0));
    try t.expectEqual(before, linux.fcntl(datagrams[0], linux.F.GETFL, 0));
    try t.expect(provider.fd == null);
}

test "local adopted socket carries actual runtime status trace and immutable footer to receiver" {
    var case = try Case.create(.{});
    defer case.deinit();
    const receiver = try model.WireReceiver.create(a, try model.WireReceiver.requiredBytes());
    defer receiver.destroy();
    try case.exchange(receiver, .hello, 0);
    try t.expectEqual(model.WireReceiverState.connected, receiver.state);
    // This positive-record case is a fast consumer. Drain the real subscribed
    // publication and all three load status copies before start offers records.
    try case.exchange(receiver, .poll, 1);
    try t.expectEqual(@as(u32, 0), receiver.view.?.latest.?.record_count);
    try case.run.?.load();
    for (0..music.RuntimeObserverV1.publication_capacity) |_| {
        const previous_sequence = receiver.view.?.latest.?.sequence;
        try case.exchange(receiver, .poll, 2);
        try t.expectEqual(previous_sequence + 1, receiver.view.?.latest.?.sequence);
        try t.expectEqual(@as(u32, 0), receiver.view.?.latest.?.record_count);
    }
    _ = try case.run.?.start();
    var copied_records: usize = 0;
    for (0..2) |_| {
        const previous_sequence = receiver.view.?.latest.?.sequence;
        try case.exchange(receiver, .poll, 3);
        try t.expect(receiver.view.?.latest.?.sequence > previous_sequence);
        copied_records += receiver.view.?.latest.?.record_count;
    }
    try t.expect(copied_records > 0);
    try case.finishRuntime();
    for (0..8) |_| {
        if (receiver.state == .runtime_closed) break;
        try case.exchange(receiver, .poll, 4);
    }
    try t.expectEqual(model.WireReceiverState.runtime_closed, receiver.state);
    try t.expectEqual(.runtime_destroyed, receiver.view.?.footer.?.reason);
    try t.expectEqual(local.Close.runtime_closed, case.provider.last_close.?);
}

test "local slow consumer preserves early frames and forwards actual source loss without transport loss" {
    var case = try Case.create(.{});
    defer case.deinit();
    const receiver = try model.WireReceiver.create(a, try model.WireReceiver.requiredBytes());
    defer receiver.destroy();
    try case.exchange(receiver, .hello, 0);
    try case.exchange(receiver, .poll, 1);
    const initial_sequence = receiver.view.?.latest.?.sequence;
    try t.expectEqual(@as(u64, 0), receiver.view.?.latest.?.offered_records);

    // Deliberately do not poll between load and start. The three older load
    // publications occupy every source cell; actual start facts encounter a
    // full source queue. No partial transport write or artificial loss injection.
    try case.run.?.load();
    _ = try case.run.?.start();
    const offered_before_close: u64 = @intCast(case.run.?.owner.replayInputs().len + case.run.?.owner.scheduleRecords().len);
    try t.expect(offered_before_close > 0);
    for (0..music.RuntimeObserverV1.publication_capacity) |i| {
        try case.exchange(receiver, .poll, 2);
        const header = receiver.view.?.latest.?;
        try t.expectEqual(initial_sequence + @as(u64, @intCast(i)) + 1, header.sequence);
        try t.expectEqual(@as(u32, 0), header.record_count);
        try t.expectEqual(@as(u64, 0), header.offered_records);
        try t.expectEqualDeep(music.RuntimeObserverV1.Loss{}, header.loss);
    }
    try t.expect(!receiver.view.?.saw_debug_loss);
    try t.expectEqual(@as(u64, 0), receiver.transport_dropped_frames);

    try case.finishRuntime();
    for (0..8) |_| {
        if (receiver.state == .runtime_closed) break;
        try case.exchange(receiver, .poll, 3);
    }
    try t.expectEqual(model.WireReceiverState.runtime_closed, receiver.state);
    const footer = receiver.view.?.footer.?;
    try t.expectEqual(.runtime_destroyed, footer.reason);
    try t.expect(footer.loss.dropped_publications >= 2);
    try t.expect(footer.loss.dropped_records >= offered_before_close);
    try t.expect(footer.offered_records >= offered_before_close);
    try t.expect(!footer.loss.counters_exhausted);
    try t.expect(receiver.view.?.saw_debug_loss);
    try t.expectEqual(@as(u64, 0), receiver.transport_dropped_frames);
    try t.expectEqual(@as(u64, 0), case.provider.transport_dropped_frames);
    try t.expectEqual(local.Close.runtime_closed, case.provider.last_close.?);
}

test "local handshake rejection and stale nonce never become runtime control requests" {
    var case = try Case.create(.{});
    defer case.deinit();
    var bytes: [wire.max_request_bytes]u8 = undefined;
    const before = case.run.?.owner.replayInputs().len;
    try send(case.peer, try wire.encodeRequest(&bytes, .hello, 1, wire.zero_nonce, .{ .required_sections = 1 << 63 }));
    const response = try case.receive(0);
    const envelope = try wire.decodeEnvelope(response[0..wire.prefix_bytes], wire.max_response_bytes);
    try t.expectEqual(wire.Kind.rejected, envelope.kind);
    var decoder: music.trace.codec.Decoder = .{ .bytes = response[wire.prefix_bytes..] };
    try t.expectEqual(wire.Reject.capability, try decoder.get(wire.Reject));
    try t.expectEqual(before, case.run.?.owner.replayInputs().len);
    try t.expect(case.provider.fd == null);
    const next = try pair(linux.SOCK.STREAM);
    _ = linux.close(case.peer);
    case.peer = next[1];
    try case.provider.adoptConnectedFd(next[0], .{ .exclusive_description = true }, 1);
    const receiver = try model.WireReceiver.create(a, try model.WireReceiver.requiredBytes());
    defer receiver.destroy();
    try case.exchange(receiver, .hello, 1);
    var nonce = receiver.nonce;
    nonce[0] ^= 1;
    try send(case.peer, try wire.encodeRequest(&bytes, .poll, 2, nonce, null));
    const rejected = try case.receive(2);
    var reject_decoder: music.trace.codec.Decoder = .{ .bytes = rejected[wire.prefix_bytes..] };
    try t.expectEqual(wire.Reject.nonce, try reject_decoder.get(wire.Reject));
    try t.expectEqual(before, case.run.?.owner.replayInputs().len);
}

test "local provider handshake and partial-byte deadlines are absolute and nonblocking" {
    var handshake = try Case.create(.{ .handshake_ms = 5 });
    defer handshake.deinit();
    try t.expectEqual(local.Step.would_block, try handshake.provider.step(0));
    try t.expectEqual(local.Step.disconnected, try handshake.provider.step(5));
    try t.expectEqual(local.Close.handshake_timeout, handshake.provider.last_close.?);
    var partial = try Case.create(.{ .partial_request_ms = 3 });
    defer partial.deinit();
    try send(partial.peer, "S");
    try t.expectEqual(local.Step.receiving, try partial.provider.step(0));
    try send(partial.peer, "M");
    try t.expectEqual(local.Step.receiving, try partial.provider.step(2));
    try t.expectEqual(local.Step.disconnected, try partial.provider.step(3));
    try t.expectEqual(local.Close.partial_request_timeout, partial.provider.last_close.?);
}

test "local oversized length and backwards clock fail without polling observer storage" {
    var oversized = try Case.create(.{});
    defer oversized.deinit();
    var envelope: [wire.prefix_bytes]u8 = undefined;
    try wire.encodeEnvelope(&envelope, .{ .kind = .hello, .payload_bytes = std.math.maxInt(u32), .request_sequence = 1, .nonce = wire.zero_nonce });
    try send(oversized.peer, &envelope);
    try t.expectError(error.MessageTooLarge, oversized.provider.step(0));
    try t.expectEqual(@as(u64, 0), oversized.provider.host.last_sequence);
    var clock = try Case.create(.{});
    defer clock.deinit();
    _ = try clock.provider.step(2);
    try t.expectError(error.ClockRegressed, clock.provider.step(1));
    try t.expectEqual(local.Close.clock_regressed, clock.provider.last_close.?);
}

test "local partial frame timeout counts transport loss and preserves source drain" {
    var case = try Case.create(.{ .bytes_per_step = 8, .write_ms = 5 });
    defer case.deinit();
    const receiver = try model.WireReceiver.create(a, try model.WireReceiver.requiredBytes());
    defer receiver.destroy();
    try case.exchange(receiver, .hello, 0);
    var request: [wire.max_request_bytes]u8 = undefined;
    try send(case.peer, try receiver.request(&request, .poll));
    for (0..16) |_| {
        if ((try case.provider.step(1)) == .response_queued) break;
    }
    try t.expect(case.provider.tx_is_frame and case.provider.tx_count > 0);
    try t.expectEqual(local.Step.writing, try case.provider.step(1));
    try t.expectEqual(local.Step.disconnected, try case.provider.step(6));
    try t.expectEqual(@as(u64, 1), case.provider.transport_dropped_frames);
    try t.expect(case.provider.storage().usage().publisher_attached);
    try case.finishRuntime();
    try t.expect(!case.provider.storage().usage().publisher_attached);
}

test "local successful adoption changes no flags and rejects duplicate adoption atomically" {
    const fds = try pair(linux.SOCK.STREAM);
    defer _ = linux.close(fds[1]);
    const run = try f.Run.create(.{});
    defer run.finish() catch unreachable;
    const provider = try local.Provider.create(a, try local.Provider.requiredBytes(), .{});
    defer provider.destroy() catch unreachable;
    const handle = try run.owner.subscribeObserverV1(provider.storage());
    try provider.adoptSubscription(handle);
    defer run.owner.detachObserverV1(handle) catch unreachable;
    const flags = linux.fcntl(fds[0], linux.F.GETFL, 0);
    const descriptor_flags = linux.fcntl(fds[0], linux.F.GETFD, 0);
    try provider.adoptConnectedFd(fds[0], .{ .exclusive_description = true }, 0);
    try t.expectEqual(flags, linux.fcntl(fds[0], linux.F.GETFL, 0));
    try t.expectEqual(descriptor_flags, linux.fcntl(fds[0], linux.F.GETFD, 0));
    try t.expectError(error.PeerAlreadyAttached, provider.adoptConnectedFd(fds[1], .{ .exclusive_description = true }, 1));
    try send(fds[1], "still owned peer");
    try t.expectError(error.ObserverInUse, provider.destroy());
    try t.expect(provider.fd != null);
    provider.closePeer();
    try t.expectEqual(linux.E.BADF, linux.errno(linux.fcntl(fds[0], linux.F.GETFL, 0)));
}


test "local unconnected and wrong-family rejection preserves original descriptor and flags" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const run = try f.Run.create(.{});
    defer run.finish() catch unreachable;
    const provider = try local.Provider.create(a, try local.Provider.requiredBytes(), .{});
    defer provider.destroy() catch unreachable;
    const handle = try run.owner.subscribeObserverV1(provider.storage());
    try provider.adoptSubscription(handle);
    defer run.owner.detachObserverV1(handle) catch unreachable;
    for ([_]u32{ linux.AF.UNIX, linux.AF.INET }) |family| {
        // Unbound sockets only. No listen, connect, address, port or peer process.
        const result = linux.socket(family, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0);
        try t.expectEqual(linux.E.SUCCESS, linux.errno(result));
        const fd: i32 = @intCast(result);
        defer _ = linux.close(fd);
        const flags = linux.fcntl(fd, linux.F.GETFL, 0);
        const descriptor_flags = linux.fcntl(fd, linux.F.GETFD, 0);
        if (family == linux.AF.UNIX) {
            try t.expectError(error.NotConnected, provider.adoptConnectedFd(fd, .{ .exclusive_description = true }, 0));
        } else try t.expectError(error.NotLocalSocket, provider.adoptConnectedFd(fd, .{ .exclusive_description = true }, 0));
        try t.expectEqual(flags, linux.fcntl(fd, linux.F.GETFL, 0));
        try t.expectEqual(descriptor_flags, linux.fcntl(fd, linux.F.GETFD, 0));
        try t.expect(provider.fd == null);
    }
}

test "local reconnect refreshes nonce preserves loss and resends actual footer after client bye" {
    var case = try Case.create(.{ .bytes_per_step = 8, .write_ms = 5 });
    defer case.deinit();
    const receiver = try model.WireReceiver.create(a, try model.WireReceiver.requiredBytes());
    defer receiver.destroy();
    try case.exchange(receiver, .hello, 0);
    const first_nonce = receiver.nonce;
    var request: [wire.max_request_bytes]u8 = undefined;
    try send(case.peer, try receiver.request(&request, .poll));
    for (0..16) |_| if ((try case.provider.step(1)) == .response_queued) break;
    try t.expect(case.provider.tx_is_frame);
    _ = try case.provider.step(6);
    try t.expectEqual(@as(u64, 1), case.provider.transport_dropped_frames);
    const next = try pair(linux.SOCK.STREAM);
    _ = linux.close(case.peer);
    case.peer = next[1];
    receiver.reset();
    try case.provider.adoptConnectedFd(next[0], .{ .exclusive_description = true }, 7);
    try case.exchange(receiver, .hello, 7);
    try t.expect(!std.mem.eql(u8, &first_nonce, &receiver.nonce));
    try t.expectEqual(@as(u64, 1), receiver.transport_dropped_frames);
    try case.exchange(receiver, .bye, 8);
    try t.expectEqual(model.WireReceiverState.disconnected, receiver.state);
    try t.expect(receiver.view.?.footer == null);
    try t.expect(case.provider.storage().usage().publisher_attached);
    try case.finishRuntime();
    const final = try pair(linux.SOCK.STREAM);
    _ = linux.close(case.peer);
    case.peer = final[1];
    receiver.reset();
    try case.provider.adoptConnectedFd(final[0], .{ .exclusive_description = true }, 9);
    try case.exchange(receiver, .hello, 9);
    for (0..8) |_| {
        if (receiver.state == .runtime_closed) break;
        try case.exchange(receiver, .poll, 10);
    }
    try t.expectEqual(model.WireReceiverState.runtime_closed, receiver.state);
    try t.expectEqual(.runtime_destroyed, receiver.view.?.footer.?.reason);
    try t.expectEqual(@as(u64, 1), receiver.transport_dropped_frames);
}

test "local incomplete peer EOF leaves runtime and observer subscription alive" {
    var case = try Case.create(.{});
    defer case.deinit();
    try send(case.peer, "SME");
    try t.expectEqual(local.Step.receiving, try case.provider.step(0));
    try t.expectEqual(linux.E.SUCCESS, linux.errno(linux.shutdown(case.peer, 1)));
    try t.expectEqual(local.Step.disconnected, try case.provider.step(1));
    try t.expectEqual(local.Close.peer_eof, case.provider.last_close.?);
    try t.expect(case.provider.host.subscription != null);
    try t.expect(case.provider.storage().usage().publisher_attached);
    try t.expectEqual(@as(u64, 0), case.provider.host.last_sequence);
}

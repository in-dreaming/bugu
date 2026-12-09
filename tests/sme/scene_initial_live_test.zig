//! Actual native-null callbacks and genuine Worker decoding of original scene bytes.
const std = @import("std");
const t = std.testing;
const Route = @import("sme-owned-device-route").Route;
const f = @import("sme-owned-scene-cycle-connected").f;
const Capture = struct {
    samples: []f32,
    frames: std.atomic.Value(u64) = .init(0),
    failed: std.atomic.Value(bool) = .init(false),
    fn pcm(raw: *anyopaque, epoch: u64, first: u64, channels: u16, samples: []const f32) void {
        const self: *Capture = @ptrCast(@alignCast(raw));
        const before = self.frames.load(.monotonic);
        if (epoch != 1 or channels != 2 or samples.len % 2 != 0 or first != before or first > self.samples.len / 2 or samples.len > self.samples.len - first * 2) {
            self.failed.store(true, .release);
            return;
        }
        @memcpy(self.samples[@intCast(first * 2)..][0..samples.len], samples);
        self.frames.store(first + samples.len / 2, .release);
    }
};
fn sleep() !void {
    try std.Io.sleep(t.io, .fromMilliseconds(1), .awake);
}
fn close(route: *Route) !void {
    const begin = std.Io.Clock.awake.now(t.io);
    while (true) {
        _ = route.close() catch |err| {
            if (err != error.DrainPending) return err;
            if (begin.durationTo(std.Io.Clock.awake.now(t.io)).nanoseconds > 20 * std.time.ns_per_s) return error.CloseTimeout;
            try sleep();
            continue;
        };
        break;
    }
}
fn destroy(route: *Route) void {
    close(route) catch |err| {
        std.debug.print("initial scene close failed: {s}\n", .{@errorName(err)});
        @panic("retaining native scene custody");
    };
    route.destroy() catch @panic("retaining scene allocation");
}
fn prepare(route: *Route, identity: Route.AttachmentIdentity) !void {
    for (0..10000) |_| {
        const status = try route.prepareSceneBankTurn(identity);
        if (status.phase == .load_failed) return error.LoadFailed;
        if (status.phase == .loaded_for_retirement) break;
        try sleep();
    } else return error.LoadTimeout;
    for (0..10000) |_| {
        if (try route.armInitialScene(identity)) return;
        try sleep();
    }
    return error.AdmissionTimeout;
}
fn command(route: *Route, identity: Route.AttachmentIdentity, comptime value: enum { start, stop }) !void {
    for (0..10000) |_| {
        if (try route.initialSceneTurn(identity, if (value == .start) .start else .stop)) |_| return;
        try sleep();
    }
    return error.CommandTimeout;
}
fn requireClosed(route: *Route, identity: Route.AttachmentIdentity) !void {
    const status = try route.sceneBankStatus(identity);
    try t.expect(status.phase == .closed and status.worker_joined and !status.playable);
    try t.expectEqual(@as(usize, 16), status.provider_counts.opened);
    try t.expectEqual(status.provider_counts.opened, status.provider_counts.closed);
    try t.expectEqual(status.provider_counts.binds, status.provider_counts.unbound);
    try t.expectEqual(@as(usize, 0), status.provider_counts.live);
    const device = try route.status();
    try t.expect(device.cleanup_complete and !device.callback_registered and !device.explicit_context_live);
    try t.expectEqual(device.accounting.?.generated_frames, device.accounting.?.submitted_frames + device.accounting.?.flushed_frames);
}

test "scene initial-only native callback PCM matches real source and emergency Stop without scene switching" {
    try f.beginBudget();
    defer f.endBudget();
    const bytes = try f.build();
    defer f.a.free(bytes);
    var oracle = try f.Oracle.init(bytes);
    defer oracle.deinit();
    const pcm = try t.allocator.alloc(f32, 2 * 131072);
    defer t.allocator.free(pcm);
    var capture: Capture = .{ .samples = pcm };
    var callbacks = std.atomic.Value(u64).init(0);
    const route = try Route.create(t.allocator, .{ .backend = .null_backend });
    defer destroy(route);
    const identity = try route.attachInitialSceneStartup((try route.status()).route_epoch, bytes, .{ .io = t.io, .transition_ids = f.transition_ids });
    try prepare(route, identity);
    for (0..10000) |_| {
        if (try Route.Testing.checkInitialRestrictions(route, identity)) break;
        try sleep();
    } else return error.ParkTimeout;
    try Route.Testing.observeCallbacks(route, &callbacks);
    try Route.Testing.observeInitialScenePcm(route, identity, .{ .context = &capture, .call = Capture.pcm });
    try route.openInitialSceneNullDevice(identity);
    try route.startInitialSceneNullDevice(identity);
    try command(route, identity, .start);
    var start: ?u64 = null;
    for (0..10000) |_| {
        if (try route.initialSceneTurn(identity, .pump)) |status| {
            if (status.initial_terminal_failure) |failure| {
                std.debug.print("initial terminal {s}\n", .{@tagName(failure)});
                return error.StartFailed;
            }
            try t.expectEqual(@as(u64, 0), status.stream_faults);
            start = status.initial_start_frame;
            if (start != null and capture.frames.load(.acquire) >= start.? + 32768) break;
        }
        try sleep();
    } else return error.PlayTimeout;
    // A second Play must not enqueue a second state entry.
    for (0..10000) |_| {
        const result = route.initialSceneTurn(identity, .start) catch |err| {
            try t.expectEqual(error.UnsupportedCapability, err);
            break;
        };
        try t.expect(result == null);
        try sleep();
    } else return error.ReplayRejectionTimeout;
    try command(route, identity, .stop);
    var stop: ?u64 = null;
    for (0..10000) |_| {
        if (try route.initialSceneTurn(identity, .pump)) |status| {
            if (status.initial_terminal_failure != null) return error.StopFailed;
            try t.expectEqual(@as(u64, 0), status.stream_faults);
            stop = status.initial_stop_frame;
            if (stop != null and capture.frames.load(.acquire) >= stop.? + 32 + 512) break;
        }
        try sleep();
    } else return error.StopTimeout;
    try close(route); // real device join is the PCM reader ownership transfer
    try requireClosed(route, identity);
    const healthy = try route.sceneBankStatus(identity);
    try t.expect(healthy.worker_error == null and healthy.control_error == null);
    try t.expect(!capture.failed.load(.acquire));
    const total: usize = @intCast(capture.frames.load(.acquire));
    try t.expect(callbacks.load(.acquire) > 4 and total > stop.? + 32);
    for (pcm[0..@intCast(start.? * 2)]) |sample| try t.expectEqual(@as(f32, 0), sample);
    try oracle.expectStable(pcm[0 .. total * 2], 0, start.?, start.?, stop.?);
    for (stop.?..stop.? + 32) |frame| {
        var sum: f64 = 0;
        for (0..oracle.active_counts[0]) |layer| sum += oracle.samples[oracle.active_sounds[0][layer]][@intCast((frame - start.?) % f.source_frames)] * oracle.active_gains[0][layer];
        const expected: f32 = @floatCast(sum * @sqrt(@as(f64, 0.5)) * @as(f64, @floatFromInt(stop.? + 32 - frame)) / 32);
        try t.expectApproxEqAbs(expected, pcm[frame * 2], 0.00006);
        try t.expectApproxEqAbs(expected, pcm[frame * 2 + 1], 0.00006);
    }
    for (pcm[@intCast((stop.? + 32) * 2) .. total * 2]) |sample| try t.expectApproxEqAbs(@as(f32, 0), sample, 0.000001);
    const after = callbacks.load(.acquire);
    try std.Io.sleep(t.io, .fromMilliseconds(50), .awake);
    try t.expectEqual(after, callbacks.load(.acquire));
}

test "initial scene native start and stop failures retain and close original Worker sources" {
    try f.beginBudget();
    defer f.endBudget();
    const bytes = try f.build();
    defer f.a.free(bytes);
    for ([_]bool{ true, false }) |start_failure| {
        const route = try Route.create(t.allocator, .{ .backend = .null_backend });
        defer destroy(route);
        const identity = try route.attachInitialSceneStartup((try route.status()).route_epoch, bytes, .{ .io = t.io, .transition_ids = f.transition_ids });
        try prepare(route, identity);
        try route.openInitialSceneNullDevice(identity);
        if (start_failure) {
            try Route.Testing.failStartAfterCallback(route);
            if (route.startInitialSceneNullDevice(identity)) |_| return error.MissingInjectedFailure else |_| {}
        } else {
            try route.startInitialSceneNullDevice(identity);
            try command(route, identity, .start);
            for (0..10000) |_| {
                if (try route.initialSceneTurn(identity, .pump)) |status| {
                    if (status.initial_terminal_failure != null) return error.StartFailed;
                    if (status.initial_start_frame != null) break;
                }
                try sleep();
            } else return error.PlayTimeout;
            try Route.Testing.failStopOnce(route);
        }
        try close(route);
        try requireClosed(route, identity);
        const closed = try route.status();
        try t.expect(closed.loss_observed and closed.loss_accepted);
        if (!start_failure) try t.expectEqual(error.DeviceLossObserved, closed.first_error.?);
    }
}

test "playing scene close retains custody across actual Q contention and provider retire failures" {
    try f.beginBudget();
    defer f.endBudget();
    const bytes = try f.build();
    defer f.a.free(bytes);
    const Fault = @FieldType(Route.SceneBankOptions, "test_fault");
    for ([_]Fault{ .{}, .{ .fail_close_call = 1 }, .{ .fail_unbind_call = 1 } }, 0..) |fault, index| {
        var counter = std.atomic.Value(u64).init(0);
        const route = try Route.create(t.allocator, .{ .backend = .null_backend });
        defer destroy(route);
        const identity = try route.attachInitialSceneStartup((try route.status()).route_epoch, bytes, .{ .io = t.io, .transition_ids = f.transition_ids, .test_fault = fault });
        try prepare(route, identity);
        try Route.Testing.observeCallbacks(route, &counter);
        try route.openInitialSceneNullDevice(identity);
        try route.startInitialSceneNullDevice(identity);
        try command(route, identity, .start);
        for (0..10000) |_| {
            if (try route.initialSceneTurn(identity, .pump)) |status| {
                if (status.initial_terminal_failure != null) return error.StartFailed;
                if (status.initial_start_frame != null) break;
            }
            try sleep();
        } else return error.PlayTimeout;
        const token = try Route.Testing.stopInitialSceneAndHoldQuiescence(route);
        var token_live = true;
        defer if (token_live) Route.Testing.releaseQuiescence(route, token) catch @panic("test retained Q");
        // A pending park alone is not proof of Q contention. Reach the real
        // close collector and its fresh acquire while this token remains held.
        for (0..10000) |_| {
            try t.expectError(error.DrainPending, route.close());
            if ((try route.sceneBankStatus(identity)).phase == .closing) break;
            try sleep();
        } else return error.CloseDidNotReachQuiescence;
        try t.expectError(error.CleanupPending, route.destroy());
        const retained = try route.sceneBankStatus(identity);
        try t.expect(!retained.worker_joined and retained.phase != .closed);
        try Route.Testing.releaseQuiescence(route, token);
        token_live = false;
        try close(route);
        try requireClosed(route, identity);
        const final = try route.sceneBankStatus(identity);
        if (index == 1) try t.expect(final.provider_counts.close_attempts > final.provider_counts.closed);
        if (index == 2) try t.expect(final.provider_counts.unbind_attempts > final.provider_counts.unbound);
        const count = counter.load(.acquire);
        try t.expect(count > 0);
        try std.Io.sleep(t.io, .fromMilliseconds(50), .awake);
        try t.expectEqual(count, counter.load(.acquire));
    }
}

test "initial route rejects system backend and stale identity without device publication" {
    try f.beginBudget();
    defer f.endBudget();
    const bytes = try f.build();
    defer f.a.free(bytes);
    const route = try Route.create(t.allocator, .{});
    defer destroy(route);
    const identity = try route.attachInitialSceneStartup((try route.status()).route_epoch, bytes, .{ .io = t.io, .transition_ids = f.transition_ids });
    var stale = identity;
    stale.context += 1;
    try t.expectError(error.StaleRoute, route.armInitialScene(stale));
    try t.expectError(error.InvalidState, route.startInitialSceneNullDevice(identity));
    try prepare(route, identity);
    try t.expectError(error.StaleRoute, route.openInitialSceneNullDevice(stale));
    try t.expectError(error.UnsupportedDeviceConfiguration, route.openInitialSceneNullDevice(identity));
    const status = try route.status();
    try t.expect(!status.device_open and !status.callback_registered and status.callbacks == 0);
    try close(route);
    try requireClosed(route, identity);
}

test "Stop during actual initial preparation preserves cancellation receipt without invented PCM" {
    try f.beginBudget();
    defer f.endBudget();
    const bytes = try f.build();
    defer f.a.free(bytes);
    const pcm = try t.allocator.alloc(f32, 2 * 131072);
    defer t.allocator.free(pcm);
    var capture: Capture = .{ .samples = pcm };
    const route = try Route.create(t.allocator, .{ .backend = .null_backend });
    defer destroy(route);
    const identity = try route.attachInitialSceneStartup((try route.status()).route_epoch, bytes, .{ .io = t.io, .transition_ids = f.transition_ids });
    try prepare(route, identity);
    try Route.Testing.observeInitialScenePcm(route, identity, .{ .context = &capture, .call = Capture.pcm });
    try route.openInitialSceneNullDevice(identity);
    try route.startInitialSceneNullDevice(identity);
    try command(route, identity, .start);
    // The route has submitted and ticked the real Start, not just queued a mock.
    try t.expect((try route.sceneBankStatus(identity)).initial_start_receipt == null);
    try command(route, identity, .stop);
    var terminal: ?Route.BankStatus = null;
    for (0..10000) |_| {
        if (try route.initialSceneTurn(identity, .pump)) |status| {
            try t.expectEqual(@as(u64, 0), status.stream_faults);
            if (status.initial_start_receipt != null and status.initial_stop_receipt != null) {
                terminal = status;
                break;
            }
        }
        try sleep();
    } else return error.PendingStopTimeout;
    try t.expect(terminal.?.initial_start_frame == null and terminal.?.initial_stop_frame == null);
    try t.expectEqual(.cancelled, terminal.?.initial_start_receipt.?.event.terminal.rejected);
    const stopped = terminal.?.initial_stop_receipt.?.event.terminal;
    try t.expect(stopped == .unchanged or stopped == .cancelled_before_entry);
    try close(route);
    try requireClosed(route, identity);
    try t.expect(!capture.failed.load(.acquire));
    const total: usize = @intCast(capture.frames.load(.acquire));
    try t.expect(total > 0);
    for (pcm[0 .. total * 2]) |sample| try t.expectEqual(@as(f32, 0), sample);
}

test "initial admission rejects incompatible transition binding order without rewriting the bank" {
    try f.beginBudget();
    defer f.endBudget();
    const bytes = try f.build();
    defer f.a.free(bytes);
    var ids = f.transition_ids;
    std.mem.swap(u64, &ids[0], &ids[1]);
    const route = try Route.create(t.allocator, .{ .backend = .null_backend });
    defer destroy(route);
    const identity = try route.attachInitialSceneStartup((try route.status()).route_epoch, bytes, .{ .io = t.io, .transition_ids = ids });
    try t.expectError(error.UnsupportedCapability, prepare(route, identity));
    const status = try route.sceneBankStatus(identity);
    try t.expect(!status.initial_playback_available and !status.playable);
    var original_hash: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &original_hash, .{});
    try t.expectEqualSlices(u8, &original_hash, &status.source_hash);
    try t.expectEqual(@as(u64, 0), (try route.status()).callbacks);
    try close(route);
    try requireClosed(route, identity);
}

test "Close during unfinished initial Start joins callbacks and retires actual sources without Stop" {
    try f.beginBudget();
    defer f.endBudget();
    const bytes = try f.build();
    defer f.a.free(bytes);
    var counter = std.atomic.Value(u64).init(0);
    const route = try Route.create(t.allocator, .{ .backend = .null_backend });
    defer destroy(route);
    const identity = try route.attachInitialSceneStartup((try route.status()).route_epoch, bytes, .{ .io = t.io, .transition_ids = f.transition_ids });
    try prepare(route, identity);
    try Route.Testing.observeCallbacks(route, &counter);
    try route.openInitialSceneNullDevice(identity);
    try route.startInitialSceneNullDevice(identity);
    try command(route, identity, .start);
    const pending = try route.sceneBankStatus(identity);
    try t.expect(!pending.initial_playback_available and pending.initial_start_receipt == null and pending.initial_stop_receipt == null);
    try close(route);
    try requireClosed(route, identity);
    const count = counter.load(.acquire);
    try std.Io.sleep(t.io, .fromMilliseconds(50), .awake);
    try t.expectEqual(count, counter.load(.acquire));
}

test "production initial PCM tap drains bounded genuine callback blocks and matches original bank" {
    try f.beginBudget();
    defer f.endBudget();
    const bytes = try f.build();
    defer f.a.free(bytes);
    var oracle = try f.Oracle.init(bytes);
    defer oracle.deinit();
    const pcm = try t.allocator.alloc(f32, 2 * 131072);
    defer t.allocator.free(pcm);
    const tap = try t.allocator.create(Route.InitialPcmTap);
    defer t.allocator.destroy(tap);
    tap.* = .{};
    const route = try Route.create(t.allocator, .{ .backend = .null_backend });
    defer destroy(route);
    const id = try route.attachInitialSceneStartup((try route.status()).route_epoch, bytes, .{ .io = t.io, .transition_ids = f.transition_ids });
    try prepare(route, id);
    try route.attachInitialScenePcmTap(id, tap);
    try t.expectError(error.InvalidState, route.attachInitialScenePcmTap(id, tap));
    try route.openInitialSceneNullDevice(id);
    try route.startInitialSceneNullDevice(id);
    try t.expectError(error.InvalidState, route.attachInitialScenePcmTap(id, tap));
    try command(route, id, .start);
    var total: usize = 0;
    var onset: ?u64 = null;
    for (0..10000) |_| {
        if (try route.initialSceneTurn(id, .pump)) |status| {
            if (status.initial_terminal_failure != null or status.stream_faults != 0) return error.PlayFailed;
            onset = status.initial_start_frame;
        }
        var block: Route.InitialPcmTap.Block = undefined;
        for (0..8) |_| {
            if (!tap.pop(&block)) break;
            if (total + block.len > pcm.len) return error.CaptureFull;
            @memcpy(pcm[total..][0..block.len], &block);
            total += block.len;
        }
        try t.expect(!tap.failed.load(.acquire));
        if (onset != null and total / 2 >= onset.? + 32768) break;
        try sleep();
    } else return error.PlayTimeout;
    try command(route, id, .stop);
    try close(route);
    try requireClosed(route, id);
    try oracle.expectStable(pcm[0..total], 0, onset.?, onset.?, total / 2);
    for (pcm[0..@intCast(onset.? * 2)]) |sample| try t.expectEqual(@as(f32, 0), sample);
    try t.expect(!tap.failed.load(.acquire));
    const produced = tap.written.load(.acquire);
    try std.Io.sleep(t.io, .fromMilliseconds(50), .awake);
    try t.expectEqual(produced, tap.written.load(.acquire));
}

test "production PCM tap owns copies and poisons overflow or fallback without overwriting unread data" {
    const tap = try t.allocator.create(Route.InitialPcmTap);
    defer t.allocator.destroy(tap);
    tap.* = .{};
    var block: Route.InitialPcmTap.Block = @splat(0.25);
    const sink = tap.sink();
    for (0..Route.InitialPcmTap.capacity) |i| sink.call(sink.context, .{ .pcm = .{
        .disposition = .submitted,
        .device_epoch = 1,
        .first_frame = i * 256,
        .channels = 2,
        .samples = &block,
    } });
    block = @splat(0.75);
    sink.call(sink.context, .{ .pcm = .{ .disposition = .submitted, .device_epoch = 1, .first_frame = Route.InitialPcmTap.capacity * 256, .channels = 2, .samples = &block } });
    try t.expect(tap.failed.load(.acquire));
    for (0..Route.InitialPcmTap.capacity) |_| {
        try t.expect(tap.pop(&block));
        for (block) |sample| try t.expectEqual(@as(f32, 0.25), sample);
    }
    try t.expect(!tap.pop(&block));
    tap.* = .{};
    sink.call(sink.context, .{ .pcm = .{ .disposition = .submitted, .device_epoch = 1, .first_frame = null, .channels = 2, .samples = &block } });
    try t.expect(tap.failed.load(.acquire));
    try t.expect(!tap.pop(&block));
}

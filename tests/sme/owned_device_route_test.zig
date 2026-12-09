//! Empty-device null callback and bankless Music attachment lifecycle qualification.
const std = @import("std");
const t = std.testing;
const Route = @import("sme-owned-device-route").Route;

fn destroy(route: *Route) void {
    _ = route.close() catch @panic("test retains an unclosed empty route");
    route.destroy() catch @panic("test retains closed route storage");
}
fn awaitCallback(route: *Route) !void {
    const begin = std.Io.Clock.awake.now(t.io);
    while ((try route.status()).callbacks == 0) {
        if (begin.durationTo(std.Io.Clock.awake.now(t.io)).nanoseconds > 5 * std.time.ns_per_s) return error.CallbackTimeout;
        try std.Io.sleep(t.io, .fromMilliseconds(1), .awake);
    }
}
test "empty owned route refuses premature destroy and retains final close report" {
    const route = try Route.create(t.allocator, .{ .backend = .null_backend });
    defer destroy(route);
    try t.expectError(error.CleanupPending, route.destroy());
    try t.expectError(error.InvalidState, route.start());
    const result = try route.close();
    try t.expect(result.cleanup_complete and !result.callback_registered and !result.explicit_context_live);
    try t.expectEqual(@as(u64, 0), result.callbacks);
    try t.expectEqualDeep(result, try route.close());
    try t.expectError(error.InvalidState, route.open());
}
test "empty owned route closes native null callbacks before releasing storage" {
    var callbacks = std.atomic.Value(u64).init(0);
    const route = try Route.create(t.allocator, .{ .backend = .null_backend });
    defer destroy(route);
    try Route.Testing.observeCallbacks(route, &callbacks);
    try route.open();
    try route.start();
    try awaitCallback(route);
    try t.expectError(error.CleanupPending, route.destroy());
    const result = try route.close();
    try t.expect(result.cleanup_complete and !result.callback_registered and !result.explicit_context_live);
    try t.expect(result.callbacks > 0 and result.render_frame > 0);
    try t.expect(result.first_error == null);
    // Independent callback-owned observation, not the cached final status.
    const count = callbacks.load(.acquire);
    try t.expect(count > 0);
    try std.Io.sleep(t.io, .fromMilliseconds(50), .awake);
    try t.expectEqual(count, callbacks.load(.acquire));
    try t.expectEqual(@as(u64, 0), result.accounting.?.pending_frames);
}
test "opened but unstarted null device closes without fabricating callbacks" {
    const route = try Route.create(t.allocator, .{ .backend = .null_backend });
    defer destroy(route);
    try route.open();
    const opened = try route.status();
    try t.expect(opened.device_open and opened.explicit_context_live);
    try t.expect(!opened.callback_registered);
    const result = try route.close();
    try t.expect(result.cleanup_complete and !result.device_open and !result.explicit_context_live);
    try t.expectEqual(@as(u64, 0), result.callbacks);
}
test "failed close retains real renderer exclusion and supports explicit retry" {
    const route = try Route.create(t.allocator, .{ .backend = .null_backend });
    defer destroy(route);
    const held = try Route.Testing.holdQuiescence(route);
    try t.expectError(error.DrainPending, route.close());
    try t.expectError(error.CleanupPending, route.destroy());
    try t.expect(!(try route.status()).cleanup_complete);
    try Route.Testing.releaseQuiescence(route, held);
    const result = try route.close();
    try t.expect(result.cleanup_complete);
    try t.expectEqual(error.DrainPending, result.first_error.?);
}
test "start failure after an actual callback retains owner until close" {
    const route = try Route.create(t.allocator, .{ .backend = .null_backend });
    defer destroy(route);
    try route.open();
    try Route.Testing.failStartAfterCallback(route);
    try t.expectError(error.DeviceStartFailed, route.start());
    try t.expectError(error.CleanupPending, route.destroy());
    const before = try route.status();
    try t.expect(before.callbacks > 0 and !before.cleanup_complete);
    const result = try route.close();
    try t.expect(result.cleanup_complete);
    try t.expectEqual(error.DeviceStartFailed, result.first_error.?);
    try t.expect(!result.callback_registered and !result.explicit_context_live);
    try t.expect(result.accounting.?.flushed_frames > 0);
}
test "stop failure still joins actual callbacks and preserves loss evidence" {
    const route = try Route.create(t.allocator, .{ .backend = .null_backend });
    defer destroy(route);
    try route.open();
    try route.start();
    try awaitCallback(route);
    try Route.Testing.failStopOnce(route);
    const result = try route.close();
    try t.expect(result.cleanup_complete and result.loss_observed);
    try t.expectEqual(error.DeviceLossObserved, result.first_error.?);
    try t.expect(!result.callback_registered and !result.explicit_context_live);
}
test "empty route allocation failures free every unpublished allocation" {
    var completed = false;
    for (0..16) |index| {
        var allocator = t.FailingAllocator.init(t.allocator, .{ .fail_index = index });
        const route = Route.create(allocator.allocator(), .{ .backend = .null_backend }) catch |err| {
            try t.expectEqual(error.OutOfMemory, err);
            try t.expectEqual(allocator.allocated_bytes, allocator.freed_bytes);
            continue;
        };
        destroy(route);
        try t.expectEqual(allocator.allocated_bytes, allocator.freed_bytes);
        completed = true;
        break;
    }
    try t.expect(completed);
}
test "empty route rejects unsupported formats before constructing a device" {
    try t.expectError(error.UnsupportedDeviceConfiguration, Route.create(t.allocator, .{ .sample_rate = 44100 }));
    try t.expectError(error.UnsupportedDeviceConfiguration, Route.create(t.allocator, .{ .channels = 1 }));
}
test "foreign caller cannot start close inspect or destroy owned route" {
    const route = try Route.create(t.allocator, .{ .backend = .null_backend });
    defer destroy(route);
    const Foreign = struct {
        fn run(value: *Route, result: *?anyerror) void {
            check(value) catch |err| {
                result.* = err;
            };
        }
        fn check(value: *Route) !void {
            try t.expectError(error.WrongThread, value.open());
            try t.expectError(error.WrongThread, value.start());
            try t.expectError(error.WrongThread, value.status());
            try t.expectError(error.WrongThread, value.close());
            try t.expectError(error.WrongThread, value.destroy());
        }
    };
    var failure: ?anyerror = null;
    const thread = try std.Thread.spawn(.{}, Foreign.run, .{ route, &failure });
    thread.join();
    try t.expect(failure == null);
    try t.expectEqual(Route.Phase.created, (try route.status()).phase);
}

test "startup typed Music attachment owns shutdown without opening a device" {
    const route = try Route.create(t.allocator, .{ .backend = .null_backend });
    defer destroy(route);
    const epoch = (try route.status()).route_epoch;
    const identity = try route.attachMusicStartup(epoch, .{ .context = 17, .seed = 99 });
    try t.expectEqual(epoch, identity.route_epoch);
    try t.expectEqual(@as(u64, 17), identity.context);
    const attached = try route.status();
    try t.expectEqual(Route.Phase.music_attached, attached.phase);
    try t.expectEqualDeep(identity, attached.attachment.?);
    try t.expectError(error.InvalidState, route.attachMusicStartup(epoch, .{}));
    try t.expectError(error.InvalidState, route.open());
    try t.expectError(error.InvalidState, route.start());
    try t.expectError(error.CleanupPending, route.destroy());
    const closed = try route.close();
    try t.expect(closed.cleanup_complete and !closed.device_open and !closed.callback_registered);
    try t.expect(closed.first_error == null);
    try t.expectEqual(@as(u64, 0), closed.callbacks);
    try t.expectEqual(@as(u64, 0), closed.accounting.?.submitted_frames);
    try t.expect(closed.accounting.?.flushed_frames > 0);
    try t.expectEqual(closed.accounting.?.generated_frames, closed.accounting.?.flushed_frames);
    try t.expectEqualDeep(closed, try route.close());
    try t.expectError(error.InvalidState, route.attachMusicStartup(epoch, .{}));
}

test "typed Music attachment rejects stale route identity and invalid options without publication" {
    const first = try Route.create(t.allocator, .{ .backend = .null_backend });
    defer destroy(first);
    const second = try Route.create(t.allocator, .{ .backend = .null_backend });
    defer destroy(second);
    const epoch = (try first.status()).route_epoch;
    try t.expect(epoch != (try second.status()).route_epoch);
    try t.expectError(error.StaleRoute, second.attachMusicStartup(epoch, .{}));
    try t.expectError(error.InvalidState, first.attachMusicStartup(epoch, .{ .context = 0 }));
    try t.expectEqual(Route.Phase.created, (try first.status()).phase);
    try t.expect((try first.status()).attachment == null);
    _ = try first.attachMusicStartup(epoch, .{});
}

test "typed Music attachment cannot upgrade an opened or running empty device" {
    const route = try Route.create(t.allocator, .{ .backend = .null_backend });
    defer destroy(route);
    const epoch = (try route.status()).route_epoch;
    try route.open();
    try t.expectError(error.InvalidState, route.attachMusicStartup(epoch, .{}));
    try route.start();
    try awaitCallback(route);
    try t.expectError(error.InvalidState, route.attachMusicStartup(epoch, .{}));
    try t.expect((try route.status()).attachment == null);
}

test "typed Music close retains owner across a genuine quiescence conflict" {
    const route = try Route.create(t.allocator, .{ .backend = .null_backend });
    defer destroy(route);
    const epoch = (try route.status()).route_epoch;
    _ = try route.attachMusicStartup(epoch, .{});
    const held = try Route.Testing.holdQuiescence(route);
    try t.expectError(error.DrainPending, route.close());
    const blocked = try route.status();
    try t.expectEqual(Route.Phase.music_closing, blocked.phase);
    try t.expect(!blocked.cleanup_complete and blocked.attachment != null);
    try t.expectError(error.CleanupPending, route.destroy());
    try t.expectError(error.InvalidState, route.open());
    try Route.Testing.releaseQuiescence(route, held);
    const closed = try route.close();
    try t.expect(closed.cleanup_complete);
    try t.expectEqual(error.DrainPending, closed.first_error.?);
}

test "typed Music attachment allocation failures retain a closable empty route" {
    var completed = false;
    for (0..128) |index| {
        var allocator = t.FailingAllocator.init(t.allocator, .{ .fail_index = index });
        const route = Route.create(allocator.allocator(), .{ .backend = .null_backend }) catch |err| {
            try t.expectEqual(error.OutOfMemory, err);
            try t.expectEqual(allocator.allocated_bytes, allocator.freed_bytes);
            continue;
        };
        const epoch = (try route.status()).route_epoch;
        _ = route.attachMusicStartup(epoch, .{}) catch |err| {
            try t.expectEqual(error.OutOfMemory, err);
            try t.expectEqual(Route.Phase.created, (try route.status()).phase);
            try t.expect((try route.status()).attachment == null);
            destroy(route);
            try t.expectEqual(allocator.allocated_bytes, allocator.freed_bytes);
            continue;
        };
        destroy(route);
        try t.expectEqual(allocator.allocated_bytes, allocator.freed_bytes);
        completed = true;
        break;
    }
    try t.expect(completed);
}

test "typed Music attachment rejects a foreign Control thread" {
    const route = try Route.create(t.allocator, .{ .backend = .null_backend });
    defer destroy(route);
    const epoch = (try route.status()).route_epoch;
    const Foreign = struct {
        fn run(value: *Route, expected: u64, result: *?anyerror) void {
            _ = value.attachMusicStartup(expected, .{}) catch |err| {
                result.* = err;
                return;
            };
        }
    };
    var failure: ?anyerror = null;
    const thread = try std.Thread.spawn(.{}, Foreign.run, .{ route, epoch, &failure });
    thread.join();
    try t.expectEqual(error.WrongThread, failure.?);
    try t.expect((try route.status()).attachment == null);
}

test "bankless Music null callbacks join before owner and route storage are freed" {
    var counter = std.atomic.Value(u64).init(0);
    var final_count: u64 = 0;
    {
        const route = try Route.create(t.allocator, .{ .backend = .null_backend });
        defer destroy(route);
        const identity = try route.attachMusicStartup((try route.status()).route_epoch, .{});
        try Route.Testing.observeCallbacks(route, &counter);
        try route.openMusicNullDevice(identity);
        try route.startMusicNullDevice(identity);
        try awaitCallback(route);
        try t.expectError(error.CleanupPending, route.destroy());
        try t.expectError(error.InvalidState, route.openMusicNullDevice(identity));
        const closed = try route.close();
        try t.expect(closed.cleanup_complete and !closed.callback_registered and !closed.device_open);
        try t.expect(closed.first_error == null);
        try t.expect(closed.callbacks > 0 and closed.accounting.?.submitted_frames > 0);
        try t.expectEqual(@as(u64, 0), closed.accounting.?.pending_frames);
        final_count = counter.load(.acquire);
        try t.expect(final_count > 0);
        try t.expectError(error.InvalidState, route.startMusicNullDevice(identity));
    }
    // Observer remains alive after actual Music/Control/Route deallocation.
    try std.Io.sleep(t.io, .fromMilliseconds(50), .awake);
    try t.expectEqual(final_count, counter.load(.acquire));
}

test "bankless Music start callback failure transfers Q then closes safely" {
    const route = try Route.create(t.allocator, .{ .backend = .null_backend });
    defer destroy(route);
    const identity = try route.attachMusicStartup((try route.status()).route_epoch, .{});
    try route.openMusicNullDevice(identity);
    try Route.Testing.failStartAfterCallback(route);
    try t.expectError(error.DeviceStartFailed, route.startMusicNullDevice(identity));
    try t.expect((try route.status()).callbacks > 0);
    try t.expectError(error.CleanupPending, route.destroy());
    // Existing backend publishes the loss with an actual Q token retained by
    // Music. Host cannot steal it before the integrated loss-acceptance tick.
    try t.expectError(error.DrainPending, Route.Testing.holdQuiescence(route));
    const closed = try route.close();
    try t.expect(closed.cleanup_complete and closed.loss_observed and closed.loss_accepted);
    try t.expectEqual(error.DeviceStartFailed, closed.first_error.?);
    try t.expect(closed.accounting.?.flushed_frames > 0);
    try t.expectEqualDeep(closed, try route.close());
}

test "bankless Music real null stop failure joins and accepts the transferred loss" {
    var counter = std.atomic.Value(u64).init(0);
    const route = try Route.create(t.allocator, .{ .backend = .null_backend });
    defer destroy(route);
    const identity = try route.attachMusicStartup((try route.status()).route_epoch, .{});
    try Route.Testing.observeCallbacks(route, &counter);
    try route.openMusicNullDevice(identity);
    try route.startMusicNullDevice(identity);
    try awaitCallback(route);
    try Route.Testing.failStopOnce(route);
    const closed = try route.close();
    try t.expect(closed.cleanup_complete and closed.loss_observed and closed.loss_accepted);
    try t.expectEqual(error.DeviceLossObserved, closed.first_error.?);
    const count = counter.load(.acquire);
    try std.Io.sleep(t.io, .fromMilliseconds(50), .awake);
    try t.expectEqual(count, counter.load(.acquire));
}

test "bankless Music null device validates identity backend and open-only shutdown" {
    const system = try Route.create(t.allocator, .{});
    defer destroy(system);
    const system_id = try system.attachMusicStartup((try system.status()).route_epoch, .{});
    try t.expectError(error.UnsupportedDeviceConfiguration, system.openMusicNullDevice(system_id));
    try t.expect(!(try system.status()).device_open);
    const route = try Route.create(t.allocator, .{ .backend = .null_backend });
    defer destroy(route);
    const identity = try route.attachMusicStartup((try route.status()).route_epoch, .{});
    try t.expectError(error.StaleRoute, route.openMusicNullDevice(system_id));
    try t.expectError(error.InvalidState, route.startMusicNullDevice(identity));
    try route.openMusicNullDevice(identity);
    try t.expectError(error.StaleRoute, route.startMusicNullDevice(system_id));
    const closed = try route.close();
    try t.expect(closed.cleanup_complete and closed.first_error == null);
    try t.expectEqual(@as(u64, 0), closed.callbacks);
}

test "bankless Music null device entry points reject a foreign Control thread" {
    const route = try Route.create(t.allocator, .{ .backend = .null_backend });
    defer destroy(route);
    const identity = try route.attachMusicStartup((try route.status()).route_epoch, .{});
    const Foreign = struct {
        fn run(value: *Route, expected: Route.AttachmentIdentity, result: *?anyerror) void {
            check(value, expected) catch |err| {
                result.* = err;
            };
        }
        fn check(value: *Route, expected: Route.AttachmentIdentity) !void {
            try t.expectError(error.WrongThread, value.openMusicNullDevice(expected));
            try t.expectError(error.WrongThread, value.startMusicNullDevice(expected));
        }
    };
    var failure: ?anyerror = null;
    const thread = try std.Thread.spawn(.{}, Foreign.run, .{ route, identity, &failure });
    thread.join();
    try t.expect(failure == null);
    try t.expectEqual(Route.Phase.music_attached, (try route.status()).phase);
}

test "bankless Music native stop notification becomes an accepted loss at close" {
    const route = try Route.create(t.allocator, .{ .backend = .null_backend });
    defer destroy(route);
    const identity = try route.attachMusicStartup((try route.status()).route_epoch, .{});
    try route.openMusicNullDevice(identity);
    try route.startMusicNullDevice(identity);
    try awaitCallback(route);
    try Route.Testing.notifyMusicDeviceStopped(route);
    const begin = std.Io.Clock.awake.now(t.io);
    while (!(try route.status()).loss_observed) {
        if (begin.durationTo(std.Io.Clock.awake.now(t.io)).nanoseconds > 5 * std.time.ns_per_s) return error.NotificationTimeout;
        try std.Io.sleep(t.io, .fromMilliseconds(1), .awake);
    }
    // Native stopped notification alone is not a host close/join certificate.
    try t.expect((try route.status()).callback_registered);
    try t.expectError(error.CleanupPending, route.destroy());
    const closed = try route.close();
    try t.expect(closed.cleanup_complete and closed.loss_accepted and !closed.callback_registered);
}

test "bankless Music callback-joined close retains owner under real Q contention" {
    var counter = std.atomic.Value(u64).init(0);
    const route = try Route.create(t.allocator, .{ .backend = .null_backend });
    defer destroy(route);
    const identity = try route.attachMusicStartup((try route.status()).route_epoch, .{});
    try Route.Testing.observeCallbacks(route, &counter);
    try route.openMusicNullDevice(identity);
    try route.startMusicNullDevice(identity);
    try awaitCallback(route);
    const held = try Route.Testing.stopMusicAndHoldQuiescence(route);
    const count = counter.load(.acquire);
    try t.expectError(error.DrainPending, route.close());
    try t.expectError(error.CleanupPending, route.destroy());
    try t.expectEqual(Route.Phase.music_closing, (try route.status()).phase);
    try t.expect(!(try route.status()).cleanup_complete);
    try std.Io.sleep(t.io, .fromMilliseconds(50), .awake);
    try t.expectEqual(count, counter.load(.acquire));
    try Route.Testing.releaseQuiescence(route, held);
    const closed = try route.close();
    try t.expect(closed.cleanup_complete);
    try t.expectEqual(error.DrainPending, closed.first_error.?);
    try t.expectEqualDeep(closed, try route.close());
}

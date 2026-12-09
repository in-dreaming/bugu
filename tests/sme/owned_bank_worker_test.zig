//! Original load/retire and Worker claim contracts; explicit initial-only live tests imported below.
const std = @import("std");
const t = std.testing;
const Route = @import("sme-owned-device-route").Route;
const fixture = @import("sme-owned-scene-cycle-connected").f;

fn finish(route: *Route) !void {
    const begin = std.Io.Clock.awake.now(t.io);
    while (true) {
        _ = route.close() catch |err| {
            if (err != error.DrainPending) return err;
            if (begin.durationTo(std.Io.Clock.awake.now(t.io)).nanoseconds > 20 * std.time.ns_per_s) return error.CloseTimeout;
            try std.Io.sleep(t.io, .fromMilliseconds(1), .awake);
            continue;
        };
        break;
    }
}
fn destroy(route: *Route) void {
    finish(route) catch |err| {
        std.debug.print("bank close failed: {s}\n", .{@errorName(err)});
        @panic("retained bank custody");
    };
    route.destroy() catch @panic("retained route storage");
}
fn load(route: *Route, identity: Route.AttachmentIdentity) !Route.BankStatus {
    const begin = std.Io.Clock.awake.now(t.io);
    while (true) {
        const status = try route.prepareSceneBankTurn(identity);
        if (status.phase == .loaded_for_retirement or status.phase == .load_failed) return status;
        if (begin.durationTo(std.Io.Clock.awake.now(t.io)).nanoseconds > 20 * std.time.ns_per_s) return error.LoadTimeout;
        try std.Io.sleep(t.io, .fromMilliseconds(1), .awake);
    }
}

test "fixed Worker loads unchanged real scene bytes and retires every actual provider source" {
    try fixture.beginBudget();
    defer fixture.endBudget();
    const bytes = try fixture.build();
    defer fixture.a.free(bytes);
    var hash: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &hash, .{});
    const route = try Route.create(t.allocator, .{ .backend = .null_backend });
    defer destroy(route);
    const copy = try t.allocator.dupe(u8, bytes);
    const identity = route.attachSceneBankStartup((try route.status()).route_epoch, copy, .{ .io = t.io, .transition_ids = fixture.transition_ids }) catch |err| {
        t.allocator.free(copy);
        return err;
    };
    t.allocator.free(copy); // host-owned bytes must already be independently retained
    try t.expectError(error.InvalidState, route.open());
    try t.expectError(error.InvalidState, route.start());
    try t.expectError(error.InvalidState, route.openMusicNullDevice(identity));
    const loaded = try load(route, identity);
    if (loaded.load_failure) |failure| std.debug.print("real scene load failure: {s}\n", .{@tagName(failure)});
    try t.expectEqual(@as(@TypeOf(loaded.phase), .loaded_for_retirement), loaded.phase);
    try t.expectEqualSlices(u8, &hash, &loaded.source_hash);
    try t.expect(!loaded.playable and loaded.worker_calls > 0 and loaded.worker_error == null and loaded.control_error == null);
    try t.expectEqual(@as(usize, 16), loaded.provider_counts.live);
    try t.expectEqual(@as(usize, 16), loaded.provider_counts.opened);
    try t.expect(loaded.load_submitted and loaded.provider_counts.read_attempts > 0);
    try t.expectEqual(@as(u64, 0), (try route.status()).callbacks);
    try t.expectEqual(@as(u64, 0), (try route.status()).render_frame);
    try finish(route);
    const closed = try route.sceneBankStatus(identity);
    try t.expect(closed.worker_joined and closed.phase == .closed);
    try t.expectEqual(@as(usize, 0), closed.provider_counts.live);
    try t.expectEqual(closed.provider_counts.opened, closed.provider_counts.closed);
    try t.expectEqual(closed.provider_counts.binds, closed.provider_counts.unbound);
    try t.expectEqual(@as(u64, 0), (try route.status()).callbacks);
}

test "fixed Worker startup owner can close without publishing a load" {
    try fixture.beginBudget();
    defer fixture.endBudget();
    const bytes = try fixture.build();
    defer fixture.a.free(bytes);
    const route = try Route.create(t.allocator, .{ .backend = .null_backend });
    defer destroy(route);
    const identity = try route.attachSceneBankStartup((try route.status()).route_epoch, bytes, .{ .io = t.io, .transition_ids = fixture.transition_ids });
    try finish(route);
    const closed = try route.sceneBankStatus(identity);
    try t.expect(closed.worker_joined);
    try t.expectEqual(@as(usize, 0), closed.provider_counts.opened);
    try t.expectEqual(@as(usize, 0), closed.provider_counts.binds);
}

test "scene binding rejects a changed transition identity before Worker or provider publication" {
    try fixture.beginBudget();
    defer fixture.endBudget();
    const bytes = try fixture.build();
    defer fixture.a.free(bytes);
    const route = try Route.create(t.allocator, .{ .backend = .null_backend });
    defer destroy(route);
    var ids = fixture.transition_ids;
    ids[0] = 0;
    try t.expectError(error.UnsupportedSceneBank, route.attachSceneBankStartup((try route.status()).route_epoch, bytes, .{ .io = t.io, .transition_ids = ids }));
    try t.expectEqual(Route.Phase.created, (try route.status()).phase);
    try t.expect((try route.status()).attachment == null);
}

test "fixed Worker retains real failed provider custody until close and unbind complete" {
    try fixture.beginBudget();
    defer fixture.endBudget();
    const bytes = try fixture.build();
    defer fixture.a.free(bytes);
    const Fault = @FieldType(Route.SceneBankOptions, "test_fault");
    for ([_]Fault{ .{ .fail_bind_call = 1 }, .{ .fail_open_call = 2 }, .{ .fail_close_call = 1 }, .{ .fail_unbind_call = 1 } }, 0..) |fault, index| {
        const route = try Route.create(t.allocator, .{ .backend = .null_backend });
        defer destroy(route);
        const identity = try route.attachSceneBankStartup((try route.status()).route_epoch, bytes, .{ .io = t.io, .transition_ids = fixture.transition_ids, .test_fault = fault });
        const terminal = try load(route, identity);
        if (index < 2) {
            try t.expect(terminal.phase == .load_failed and terminal.load_failure != null);
        } else try t.expect(terminal.phase == .loaded_for_retirement);
        try finish(route);
        const closed = try route.sceneBankStatus(identity);
        try t.expect(closed.worker_joined and closed.phase == .closed);
        try t.expectEqual(@as(usize, 0), closed.provider_counts.live);
        try t.expectEqual(closed.provider_counts.opened, closed.provider_counts.closed);
        try t.expectEqual(closed.provider_counts.binds, closed.provider_counts.unbound);
        try t.expectEqual(@as(u64, 0), (try route.status()).callbacks);
        switch (index) {
            0 => try t.expect(closed.provider_counts.bind_attempts > closed.provider_counts.binds),
            1 => try t.expect(closed.provider_counts.open_attempts > closed.provider_counts.opened),
            2 => try t.expect(closed.provider_counts.close_attempts > closed.provider_counts.closed),
            3 => try t.expect(closed.provider_counts.unbind_attempts > closed.provider_counts.unbound),
            else => unreachable,
        }
    }
}

test "fixed Worker closes after actual queued load handoff without requiring a ready report" {
    try fixture.beginBudget();
    defer fixture.endBudget();
    const bytes = try fixture.build();
    defer fixture.a.free(bytes);
    const route = try Route.create(t.allocator, .{ .backend = .null_backend });
    defer destroy(route);
    const identity = try route.attachSceneBankStartup((try route.status()).route_epoch, bytes, .{ .io = t.io, .transition_ids = fixture.transition_ids });
    // A Control turn that submits the initial load is necessarily still loading
    // while its same parked Worker has not yet acquired that new request.
    var submitted = false;
    for (0..1000) |_| {
        const status = try route.prepareSceneBankTurn(identity);
        try t.expect(status.phase == .loading);
        if (status.load_submitted) {
            submitted = true;
            break;
        }
        try std.Io.sleep(t.io, .fromMilliseconds(1), .awake);
    }
    try t.expect(submitted);
    try finish(route);
    const closed = try route.sceneBankStatus(identity);
    try t.expect(closed.worker_joined and closed.load_submitted);
    try t.expectEqual(@as(usize, 0), closed.provider_counts.live);
    try t.expectEqual(closed.provider_counts.opened, closed.provider_counts.closed);
    try t.expectEqual(closed.provider_counts.binds, closed.provider_counts.unbound);
}

test "fixed Worker unpublished allocation failures abort and join before storage release" {
    try fixture.beginBudget();
    defer fixture.endBudget();
    const bytes = try fixture.build();
    defer fixture.a.free(bytes);
    var complete = false;
    for (0..512) |index| {
        var fail = t.FailingAllocator.init(t.allocator, .{ .fail_index = index });
        const route = Route.create(fail.allocator(), .{ .backend = .null_backend }) catch |err| {
            try t.expectEqual(error.OutOfMemory, err);
            try t.expectEqual(fail.allocated_bytes, fail.freed_bytes);
            continue;
        };
        _ = route.attachSceneBankStartup((try route.status()).route_epoch, bytes, .{ .io = t.io, .transition_ids = fixture.transition_ids }) catch |err| {
            try t.expectEqual(error.OutOfMemory, err);
            try t.expectEqual(Route.Phase.created, (try route.status()).phase);
            destroy(route);
            try t.expectEqual(fail.allocated_bytes, fail.freed_bytes);
            continue;
        };
        destroy(route);
        try t.expectEqual(fail.allocated_bytes, fail.freed_bytes);
        std.debug.print("scene Worker startup allocation-failure points={d}\n", .{index});
        complete = true;
        break;
    }
    try t.expect(complete);
}

const Observer = @typeInfo(@FieldType(Route.SceneBankOptions, "test_schedule")).optional.child;
const Point = @typeInfo(@typeInfo(@FieldType(Observer, "call")).pointer.child).@"fn".params[1].type.?;
const ScheduleProbe = struct {
    hold: Point,
    held: std.atomic.Value(bool) = .init(false),
    release: std.atomic.Value(bool) = .init(false),
    once: std.atomic.Value(bool) = .init(false),
    worker_active: std.atomic.Value(bool) = .init(false),
    control_active: std.atomic.Value(bool) = .init(false),
    violation: std.atomic.Value(bool) = .init(false),
    control_entries: std.atomic.Value(usize) = .init(0),
    stage: std.atomic.Value(u8) = .init(0),
    fn observer(self: *ScheduleProbe) Observer {
        return .{ .context = self, .call = observe };
    }
    fn observe(raw: *anyopaque, point: Point) void {
        const self: *ScheduleProbe = @ptrCast(@alignCast(raw));
        switch (point) {
            .worker_enter => {
                if (self.control_active.load(.acquire) or self.stage.load(.acquire) != 0) self.violation.store(true, .release);
                self.worker_active.store(true, .release);
            },
            .worker_returned => self.worker_active.store(false, .release),
            .control_enter => {
                if (self.worker_active.load(.acquire)) self.violation.store(true, .release);
                self.control_active.store(true, .release);
                _ = self.control_entries.fetchAdd(1, .release);
            },
            .control_leave => self.control_active.store(false, .release),
            .owner_destroyed => {
                if (self.stage.swap(1, .acq_rel) != 0) self.violation.store(true, .release);
            },
            .worker_joined => {
                if (self.stage.swap(2, .acq_rel) != 1) self.violation.store(true, .release);
            },
            .provider_destroy_before => {
                if (self.stage.swap(3, .acq_rel) != 2) self.violation.store(true, .release);
            },
            else => {},
        }
        if (point == self.hold and !self.once.swap(true, .acq_rel)) {
            self.held.store(true, .release);
            while (!self.release.load(.acquire)) std.atomic.spinLoopHint();
        }
    }
    fn waitHeld(self: *ScheduleProbe) !void {
        const begin = std.Io.Clock.awake.now(t.io);
        while (!self.held.load(.acquire)) {
            if (begin.durationTo(std.Io.Clock.awake.now(t.io)).nanoseconds > 10 * std.time.ns_per_s) return error.ScheduleTimeout;
            try std.Io.sleep(t.io, .fromMilliseconds(1), .awake);
        }
    }
};

test "real scene Worker held before pump cannot acknowledge park or permit Control and close" {
    try fixture.beginBudget();
    defer fixture.endBudget();
    const bytes = try fixture.build();
    defer fixture.a.free(bytes);
    for ([_]Point{ .worker_enter, .worker_returned }) |point| {
        var probe: ScheduleProbe = .{ .hold = point };
        const route = try Route.create(t.allocator, .{ .backend = .null_backend });
        defer destroy(route);
        // On every assertion/error path unblock Worker before close/join cleanup.
        defer probe.release.store(true, .release);
        const identity = try route.attachSceneBankStartup((try route.status()).route_epoch, bytes, .{ .io = t.io, .transition_ids = fixture.transition_ids, .test_schedule = probe.observer() });
        try probe.waitHeld();
        for (0..8) |_| {
            const pending = try route.prepareSceneBankTurn(identity);
            try t.expect(!pending.load_submitted and !pending.playable);
        }
        for (0..8) |_| try t.expectError(error.DrainPending, route.close());
        try t.expectError(error.InvalidState, route.prepareSceneBankTurn(identity));
        try t.expectEqual(@as(usize, 0), probe.control_entries.load(.acquire));
        try t.expectEqual(@as(u8, 0), probe.stage.load(.acquire));
        try t.expect(!(try route.sceneBankStatus(identity)).worker_joined);
        probe.release.store(true, .release);
        try finish(route);
        try t.expectEqual(@as(u8, 3), probe.stage.load(.acquire));
        try t.expect(!probe.violation.load(.acquire));
        try t.expect((try route.sceneBankStatus(identity)).worker_joined);
        try t.expectEqual(@as(u64, 0), (try route.status()).callbacks);
    }
}

test "unacknowledged exact park blocks Control then release permits real scene load and retirement" {
    try fixture.beginBudget();
    defer fixture.endBudget();
    const bytes = try fixture.build();
    defer fixture.a.free(bytes);
    var probe: ScheduleProbe = .{ .hold = .park_ack_before };
    const route = try Route.create(t.allocator, .{ .backend = .null_backend });
    defer destroy(route);
    defer probe.release.store(true, .release);
    const identity = try route.attachSceneBankStartup((try route.status()).route_epoch, bytes, .{ .io = t.io, .transition_ids = fixture.transition_ids, .test_schedule = probe.observer() });
    _ = try route.prepareSceneBankTurn(identity); // publishes actual park request
    try probe.waitHeld();
    for (0..8) |_| {
        try t.expect(!(try route.prepareSceneBankTurn(identity)).load_submitted);
    }
    try t.expectEqual(@as(usize, 0), probe.control_entries.load(.acquire));
    try t.expectEqual(@as(u8, 0), probe.stage.load(.acquire));
    probe.release.store(true, .release);
    const loaded = try load(route, identity);
    try t.expect(loaded.phase == .loaded_for_retirement and loaded.provider_counts.live == 16);
    // Re-arm only while no new park request exists. Force a second real ACK
    // boundary with all sixteen sources actually adopted and still retained.
    probe.held.store(false, .release);
    probe.release.store(false, .release);
    probe.once.store(false, .release);
    const entries_before_close = probe.control_entries.load(.acquire);
    const begin = std.Io.Clock.awake.now(t.io);
    while (!probe.held.load(.acquire)) {
        try t.expectError(error.DrainPending, route.close());
        if (begin.durationTo(std.Io.Clock.awake.now(t.io)).nanoseconds > 10 * std.time.ns_per_s) return error.ScheduleTimeout;
        try std.Io.sleep(t.io, .fromMilliseconds(1), .awake);
    }
    for (0..8) |_| try t.expectError(error.DrainPending, route.close());
    const retained = try route.sceneBankStatus(identity);
    try t.expectEqual(@as(usize, 16), retained.provider_counts.live);
    try t.expect(!retained.worker_joined);
    try t.expectEqual(entries_before_close, probe.control_entries.load(.acquire));
    try t.expectEqual(@as(u8, 0), probe.stage.load(.acquire));
    probe.release.store(true, .release);
    try finish(route);
    const closed = try route.sceneBankStatus(identity);
    try t.expect(closed.worker_joined and closed.provider_counts.live == 0);
    try t.expectEqual(closed.provider_counts.opened, closed.provider_counts.closed);
    try t.expectEqual(closed.provider_counts.binds, closed.provider_counts.unbound);
    try t.expectEqual(@as(u8, 3), probe.stage.load(.acquire));
    try t.expect(!probe.violation.load(.acquire));
}

test "scene release Worker defers only the real initial Control claim and resumes genuine progress" {
    try fixture.beginBudget();
    defer fixture.endBudget();
    const bytes = try fixture.build();
    defer fixture.a.free(bytes);
    const route = try Route.create(t.allocator, .{ .backend = .null_backend });
    defer destroy(route);
    const identity = try route.attachSceneBankStartup((try route.status()).route_epoch, bytes, .{ .io = t.io, .transition_ids = fixture.transition_ids });
    const loaded = try load(route, identity);
    try t.expect(loaded.phase == .loaded_for_retirement and loaded.provider_counts.live == 16);
    const began = std.Io.Clock.awake.now(t.io);
    while (true) {
        if (try Route.SceneWorkerTests.claim(route, identity)) |evidence| {
            try t.expect(evidence.actual_claim and evidence.deferred);
            try t.expect(evidence.attempt.kind == .worker and evidence.attempt.observed != 0);
            try t.expectEqual(@as(u64, 0), evidence.scans_during_claim);
            try t.expectEqual(@as(u8, 0), evidence.failure_latch);
            try t.expect(evidence.progress_pending and evidence.real_progress_after_release);
            break;
        }
        if (began.durationTo(std.Io.Clock.awake.now(t.io)).nanoseconds > 10 * std.time.ns_per_s) return error.ClaimTimeout;
        try std.Io.sleep(t.io, .fromMilliseconds(1), .awake);
    }
    try t.expect((try route.sceneBankStatus(identity)).worker_deferrals > 0);
    try finish(route);
    const closed = try route.sceneBankStatus(identity);
    try t.expect(closed.worker_joined and closed.worker_error == null and !closed.playable);
    try t.expectEqual(@as(usize, 0), closed.provider_counts.live);
    try t.expectEqual(closed.provider_counts.opened, closed.provider_counts.closed);
    try t.expectEqual(closed.provider_counts.binds, closed.provider_counts.unbound);
    try t.expectEqual(@as(u64, 0), (try route.status()).callbacks);
}

test "scene Worker profile rejects ordinary bankless owner before binding a Worker" {
    const route = try Route.create(t.allocator, .{ .backend = .null_backend });
    defer destroy(route);
    const identity = try route.attachMusicStartup((try route.status()).route_epoch, .{});
    try t.expectError(error.InvalidMode, Route.SceneWorkerTests.banklessAttempt(route, identity));
    try t.expectEqual(@as(u64, 0), (try route.status()).callbacks);
    try finish(route);
}

test "scene Worker wrong-thread failure is retained while the original Worker safely closes" {
    try fixture.beginBudget();
    defer fixture.endBudget();
    const bytes = try fixture.build();
    defer fixture.a.free(bytes);
    const route = try Route.create(t.allocator, .{ .backend = .null_backend });
    defer destroy(route);
    const identity = try route.attachSceneBankStartup((try route.status()).route_epoch, bytes, .{ .io = t.io, .transition_ids = fixture.transition_ids });
    try t.expect((try load(route, identity)).phase == .loaded_for_retirement);
    const began = std.Io.Clock.awake.now(t.io);
    while (!try Route.SceneWorkerTests.wrongThread(route, identity)) {
        if (began.durationTo(std.Io.Clock.awake.now(t.io)).nanoseconds > 10 * std.time.ns_per_s) return error.ClaimTimeout;
        try std.Io.sleep(t.io, .fromMilliseconds(1), .awake);
    }
    try finish(route);
    const closed = try route.sceneBankStatus(identity);
    try t.expect(closed.worker_joined and closed.provider_counts.live == 0);
    try t.expectEqual(closed.provider_counts.opened, closed.provider_counts.closed);
    try t.expectEqual(closed.provider_counts.binds, closed.provider_counts.unbound);
}

test "initial-only scene native route contract" {
    _ = @import("scene_initial_live_test.zig");
}

test "single-edge scene native route contract" {
    _ = @import("scene_edge_live_test.zig");
}

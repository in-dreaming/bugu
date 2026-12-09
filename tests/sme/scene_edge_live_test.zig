//! Actual native-null callbacks and genuine Worker decoding of original scene bytes.
const std = @import("std");
const t = std.testing;
const Route = @import("sme-owned-device-route").Route;
const f = @import("sme-owned-scene-cycle-connected").f;
const visibility_experiment = @import("scene_edge_visibility_probe.zig");
const source_jobs = @import("scene_source_job_probe.zig");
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
fn dumpDiagnosticFacts(optional: anytype) void {
    const facts = optional orelse {
        std.debug.print("diagnostic facts unavailable\n", .{});
        return;
    };
    std.debug.print("diagnostic summary={any}\n", .{facts});
    for (facts.projection.attempts, 0..) |attempt, i| std.debug.print("projection_attempt[{d}]={any}\n", .{ i, attempt });
    for (facts.window_trace, 0..) |window, i| if (window.sound != 0) std.debug.print("window[{d}]={any}\n", .{ i, window });
    const first = facts.supply_count -| facts.supply_trace.len;
    for (first..facts.supply_count) |n| {
        const row = facts.supply_trace[n % facts.supply_trace.len];
        std.debug.print("supply[{d}] frame={d} point={s} worker_job={d} ", .{ n, row.frame, @tagName(row.point), row.job });
        if (row.returned) |returned| std.debug.print("return={any}\n", .{returned}) else std.debug.print("\n", .{});
    }
    for (facts.schedule_tail, 0..) |row, i| if (row) |record| std.debug.print("schedule[{d}]={any}\n", .{ i, record });
}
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
        if (try route.armSceneEdge(identity)) return;
        try sleep();
    }
    return error.AdmissionTimeout;
}
fn pumpCompleted(route: *Route, identity: Route.AttachmentIdentity) !Route.BankStatus {
    for (0..10000) |_| {
        if (try route.sceneEdgeTurn(identity, .pump)) |status| {
            if (status.initial_terminal_failure != null) std.debug.print("pump failure facts={any}\n", .{try Route.Testing.sceneEdgeFacts(route, identity)});
            try t.expect(status.control_error == null and status.worker_error == null and status.initial_terminal_failure == null);
            try t.expectEqual(@as(u64, 0), status.stream_faults);
            return status;
        }
        try sleep();
    }
    return error.PumpTimeout;
}
fn command(route: *Route, identity: Route.AttachmentIdentity, comptime value: enum { start, stop, transition }) !void {
    var retries: usize = 0;
    for (0..10000) |_| {
        const result = route.sceneEdgeTurn(identity, switch (value) {
            .start => .start,
            .stop => .stop,
            .transition => .transition,
        }) catch |err| {
            // A Start phase receipt is not proof that its Pending block has
            // already been collected. Only this pre-ticket busy rejection may
            // progress via a real completed Control turn and then be retried.
            if (value != .transition or err != error.RequestInProgress) return err;
            if (retries == 8) return error.TransitionBusyLimit;
            const before = try route.sceneBankStatus(identity);
            try t.expect(before.edge_playback_available and before.edge_receipt == null);
            _ = try pumpCompleted(route, identity);
            retries += 1;
            std.debug.print("edge transition pre-ticket RequestInProgress: real pump completed, retry={d}\n", .{retries});
            continue;
        };
        if (result != null) return;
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

const LateStopProbe = struct {
    capture: *Capture,
    enabled: bool = false,
    route: *Route = undefined,
    identity: Route.AttachmentIdentity = undefined,
    edge_enabled: bool = false,
    edge_fired: bool = false,
    edge_advanced: bool = false,
    edge_onset: u64 = 0,
    retained: ?Route.Testing.RetainedEdgeIdentity = null,
    retained_checks: usize = 0,
    identity_failed: bool = false,
    fired: bool = false,
    advanced: bool = false,
    fn hook(raw: *anyopaque, stage: @import("bugu_audio").music.MusicRuntime.TickStage) void {
        const self: *LateStopProbe = @ptrCast(@alignCast(raw));
        if (self.edge_advanced and stage == .before_stream_supply) {
            const captured = Route.Testing.retainedEdgeIdentity(self.route, self.identity, self.retained == null) catch {
                self.identity_failed = true;
                return;
            };
            if (captured) |value| {
                if (self.retained) |prior| {
                    if (!std.meta.eql(prior, value)) self.identity_failed = true;
                } else self.retained = value;
                self.retained_checks += 1;
            }
        }
        if (self.edge_enabled and !self.edge_fired and stage == .before_schedule_prepare) {
            self.edge_onset = Route.Testing.sceneEdgePlanningOnset(self.route, self.identity) catch return;
            self.edge_fired = true;
            const began = std.Io.Clock.awake.now(t.io);
            while (self.capture.frames.load(.acquire) < self.edge_onset + 256) {
                if (began.durationTo(std.Io.Clock.awake.now(t.io)).nanoseconds > 5 * std.time.ns_per_s) return;
                sleep() catch return;
            }
            self.edge_advanced = true;
            std.debug.print("controlled edge preparation late: planned={d} actual_callback={d}\n", .{ self.edge_onset, self.capture.frames.load(.acquire) });
            return;
        }
        if (!self.enabled or self.fired or stage != .before_operation_schedule_prepare) return;
        self.fired = true;
        const before = self.capture.frames.load(.acquire);
        const begin = std.Io.Clock.awake.now(t.io);
        while (self.capture.frames.load(.acquire) < before + 1024) {
            if (begin.durationTo(std.Io.Clock.awake.now(t.io)).nanoseconds > 5 * std.time.ns_per_s) return;
            sleep() catch return;
        }
        self.advanced = true; // only actual native callback progress, no forged frame
    }
};
const edges = [_]f.GraphEdge{ .{ .from = 1, .to = 2 }, .{ .from = 0, .to = 1 } };
fn edgeIds() [2]u64 {
    return .{ f.graphTransition(1), f.graphTransition(0) };
}

test "scene single edge native callbacks match original 6000-frame crossfade and replenish target beyond ring capacity" {
    try runEdgePcm(4, 4, false);
}
test "scene explicit variable-track edges cover all sixteen original endpoint combinations with real PCM and retirement" {
    var failures: usize = 0;
    for (1..5) |source_count| for (1..5) |target_count| {
        runEdgePcm(@intCast(source_count), @intCast(target_count), true) catch |err| {
            failures += 1;
            std.debug.print("variable endpoint {d}->{d} FAILED {s}\n", .{ source_count, target_count, @errorName(err) });
            continue;
        };
        std.debug.print("variable endpoint {d}->{d} PCM/Stop/join/16-source retirement PASS\n", .{ source_count, target_count });
    };
    try t.expectEqual(@as(usize, 0), failures);
}
test "production selected-edge PCM tap preserves initial-only rejection and actual transition PCM" {
    try runEdgePcmMode(3, 2, true, true);
}
fn drainProductionTap(tap: *Route.InitialPcmTap, capture: *Capture) !void {
    for (0..Route.InitialPcmTap.capacity) |_| {
        var block: Route.InitialPcmTap.Block = undefined;
        if (!tap.pop(&block)) break;
        Capture.pcm(capture, 1, capture.frames.load(.acquire), 2, &block);
    }
    try t.expect(!tap.failed.load(.acquire));
}
fn runEdgePcm(source_count: u32, target_count: u32, variable_tracks: bool) !void {
    return runEdgePcmMode(source_count, target_count, variable_tracks, false);
}
fn runEdgePcmMode(source_count: u32, target_count: u32, variable_tracks: bool, production_tap: bool) !void {
    return runEdgePcmModeControlled(source_count, target_count, variable_tracks, production_tap, false);
}
fn runEdgePcmModeControlled(source_count: u32, target_count: u32, variable_tracks: bool, production_tap: bool, forced_edge_late: bool) !void {
    return runEdgePcmExperiment(source_count, target_count, variable_tracks, production_tap, forced_edge_late, .none, false);
}
fn runEdgePcmExperiment(source_count: u32, target_count: u32, variable_tracks: bool, production_tap: bool, forced_edge_late: bool, visibility_mode: visibility_experiment.Mode, source_trace: bool) !void {
    try f.beginBudget();
    defer f.endBudget();
    // Three-state acyclic graph, non-index-ordered edge IDs and a two-track
    // unvisited sink. Only actual four-track selected endpoints are admitted.
    const bytes = try f.buildGraph(.{ .counts = &.{ source_count, target_count, 2 }, .edges = &edges, .reverse_edges = true });
    defer f.a.free(bytes);
    var oracle = try f.Oracle.init(bytes);
    defer oracle.deinit();
    const pcm = try t.allocator.alloc(f32, 2 * f.max_frames);
    defer t.allocator.free(pcm);
    var capture: Capture = .{ .samples = pcm };
    var late_stop: LateStopProbe = .{ .capture = &capture };
    var callbacks = std.atomic.Value(u64).init(0);
    const source_probe = if (source_trace) try t.allocator.create(source_jobs.Probe) else null;
    defer if (source_probe) |probe| t.allocator.destroy(probe);
    if (source_probe) |probe| probe.* = .{ .frames = &capture.frames };
    const route = try Route.create(t.allocator, .{ .backend = .null_backend });
    defer destroy(route);
    const ids = edgeIds();
    const options: Route.SceneEdgeOptions = .{ .io = t.io, .transition_ids = &ids, .selected_transition = f.graphTransition(1), .test_schedule = if (source_probe) |probe| .{ .context = probe, .call = source_jobs.Probe.schedule } else null };
    const identity = if (variable_tracks) try route.attachSceneEdgeTracksStartup((try route.status()).route_epoch, bytes, options) else try route.attachSceneEdgeStartup((try route.status()).route_epoch, bytes, options);
    try prepare(route, identity);
    var visibility: visibility_experiment.Probe = .{ .mode = visibility_mode, .frames = &capture.frames, .route = route, .identity = identity };
    if (visibility_mode != .none) try visibility.install();
    // Also retain evidence on every assertion/error path, only after real join.
    defer if (visibility_mode != .none) {
        close(route) catch @panic("visibility experiment retains unjoined owners");
        visibility.dump();
    };
    defer if (source_probe) |probe| {
        // Preserve a bounded tail on every exit, independent of the old cue
        // diagnostic freeze. Owner lanes are read only after actual joins.
        probe.freeze(3, 0);
        close(route) catch @panic("source job experiment retains unjoined owners");
        probe.dump();
    };
    var retained_facts = Route.Testing.sceneEdgeFacts(route, identity) catch null;
    errdefer dumpDiagnosticFacts(Route.Testing.sceneEdgeFacts(route, identity) catch retained_facts);

    late_stop.route = route;
    late_stop.identity = identity;
    if (!production_tap) try Route.Testing.observeSceneEdgeTick(route, identity, .{ .context = &late_stop, .call = LateStopProbe.hook });
    if (source_probe) |probe| {
        var installed = false;
        for (0..2000) |_| {
            probe.install(route, identity) catch |err| switch (err) {
                error.DrainPending => {
                    try sleep();
                    continue;
                },
                else => return err,
            };
            installed = true;
            break;
        }
        if (!installed) return error.SourceProbeInstallTimeout;
    }
    try t.expectError(error.InvalidMode, route.armInitialScene(identity));
    try t.expectError(error.InvalidMode, route.openInitialSceneNullDevice(identity));
    var initial_only_tap: Route.InitialPcmTap = .{};
    try t.expectError(error.InvalidMode, route.attachInitialScenePcmTap(identity, &initial_only_tap));
    try Route.Testing.observeCallbacks(route, &callbacks);
    var tap: Route.InitialPcmTap = .{};
    if (production_tap) try route.attachSceneEdgePcmTap(identity, &tap) else try Route.Testing.observeInitialScenePcm(route, identity, .{ .context = &capture, .call = Capture.pcm });
    try route.openSceneEdgeNullDevice(identity);
    try route.startSceneEdgeNullDevice(identity);
    try command(route, identity, .start);
    var start: ?u64 = null;
    for (0..10000) |_| {
        if (production_tap) try drainProductionTap(&tap, &capture);
        if (try route.sceneEdgeTurn(identity, .pump)) |status| {
            if (status.initial_terminal_failure) |failure| {
                std.debug.print("edge initial terminal {s} status={any} facts={any}\n", .{ @tagName(failure), status, try Route.Testing.sceneEdgeFacts(route, identity) });
                return error.StartFailed;
            }
            try t.expectEqual(@as(u64, 0), status.stream_faults);
            start = status.initial_start_frame;
            if (start != null and capture.frames.load(.acquire) > start.? + 8192) break;
        }
        try sleep();
    } else return error.StartTimeout;
    visibility.first_cue = start.? + f.exit_frame;
    visibility.armed = visibility_mode != .none;
    late_stop.edge_enabled = forced_edge_late;
    try command(route, identity, .transition);
    var onset: ?u64 = null;
    for (0..10000) |_| {
        if (production_tap) try drainProductionTap(&tap, &capture);
        if (try route.sceneEdgeTurn(identity, .pump)) |status| {
            if (visibility_mode == .cross_deadline) if (visibility.failure) |failure| return failure;
            if (status.stream_faults != 0) if (source_probe) |probe| {
                const current = try Route.Testing.sceneEdgeFacts(route, identity);
                probe.freeze(1, if (current) |facts| if (facts.stream_fault_detail) |fault| fault.frame else 0 else 0);
            };
            if (status.initial_terminal_failure) |failure| {
                std.debug.print("edge transition terminal {s} facts={any}\n", .{ @tagName(failure), try Route.Testing.sceneEdgeFacts(route, identity) });
                return error.TransitionFailed;
            }
            try t.expectEqual(@as(u64, 0), status.stream_faults);
            onset = status.edge_frame;
            if (onset != null and status.edge_settled and capture.frames.load(.acquire) >= onset.? + 32768) {
                if (source_probe) |probe| probe.freeze(2, 0);
                break;
            }
        }
        try sleep();
    } else {
        std.debug.print("edge timeout status={any} facts={any} captured={d} failed={any}\n", .{ try route.sceneBankStatus(identity), try Route.Testing.sceneEdgeFacts(route, identity), capture.frames.load(.acquire), capture.failed.load(.acquire) });
        return error.TransitionTimeout;
    }
    std.debug.print("actual scene edge start={d}, onset={d}, first authored cue={d}\n", .{ start.?, onset.?, start.? + f.exit_frame });
    if (forced_edge_late) {
        try t.expect(late_stop.edge_fired and late_stop.edge_advanced);
        try t.expect(late_stop.retained != null and late_stop.retained_checks >= 2 and !late_stop.identity_failed);
        std.debug.print("retained identity unchanged checks={d}; real correct-group accepted/wrong-group rejected; target={any}\n", .{ late_stop.retained_checks, late_stop.retained.?.target });
        try t.expectEqual(start.? + f.exit_frame, late_stop.edge_onset);
        try t.expect((try route.sceneBankStatus(identity)).edge_late_deferrals >= 1);
        try t.expect((try Route.Testing.sceneEdgeFacts(route, identity)).?.projection.retained_candidate_waits >= 1);
        try t.expectEqual(start.? + f.exit_frame + 384000, onset.?);
    } else if (visibility_mode == .cross_deadline) {
        try t.expectEqual(start.? + f.exit_frame + 384000, onset.?);
    } else try t.expectEqual(start.? + f.exit_frame, onset.?);
    const burst = (try Route.Testing.sceneEdgeFacts(route, identity)).?.worker_max_consecutive_completed;
    std.debug.print("actual edge Worker max consecutive completed={d}\n", .{burst});
    try t.expect(burst >= 1 and burst <= 8);
    if (!variable_tracks) try t.expect(burst > 1);
    const settled = try route.sceneBankStatus(identity);
    try t.expect(settled.edge_settled and !settled.playable and !settled.edge_playback_available);
    try t.expect(settled.edge_receipt != null and settled.edge_receipt.?.event.terminal == .executed);
    for (0..10000) |_| {
        const result = route.sceneEdgeTurn(identity, .transition) catch |err| {
            try t.expectEqual(error.InvalidState, err);
            break;
        };
        try t.expect(result == null);
        try sleep();
    } else return error.SecondEdgeRejectionTimeout;
    late_stop.enabled = true;
    try command(route, identity, .stop);
    var stop: ?u64 = null;
    for (0..10000) |_| {
        if (production_tap) try drainProductionTap(&tap, &capture);
        if (try route.sceneEdgeTurn(identity, .pump)) |status| {
            if (status.initial_terminal_failure != null) return error.StopFailed;
            try t.expectEqual(@as(u64, 0), status.stream_faults);
            stop = status.initial_stop_frame;
            if (stop != null and capture.frames.load(.acquire) >= stop.? + 1024) break;
        }
        try sleep();
    } else return error.StopTimeout;
    if (!production_tap) try t.expect(late_stop.fired and late_stop.advanced);
    if (!production_tap) try t.expect((try route.sceneBankStatus(identity)).edge_late_deferrals >= 1);
    retained_facts = Route.Testing.sceneEdgeFacts(route, identity) catch retained_facts;
    try close(route);
    if (production_tap) try drainProductionTap(&tap, &capture);
    try requireClosed(route, identity);
    if (visibility_mode != .none) try visibility.verify();
    if (source_probe) |probe| try probe.verifyAfterJoin();
    try t.expect(!capture.failed.load(.acquire));
    const total: usize = @intCast(capture.frames.load(.acquire));
    for (pcm[0..@intCast(start.? * 2)]) |sample| try t.expectEqual(@as(f32, 0), sample);
    try oracle.expectTransition(pcm[0 .. total * 2], 0, 1, start.?, onset.?, start.?, stop.?);
    for (stop.?..stop.? + 32) |frame| {
        var sum: f64 = 0;
        for (0..oracle.active_counts[1]) |layer| sum += oracle.samples[oracle.active_sounds[1][layer]][@intCast((frame - onset.?) % oracle.frames)] * oracle.active_gains[1][layer];
        const expected: f32 = @floatCast(sum * @sqrt(@as(f64, 0.5)) * @as(f64, @floatFromInt(stop.? + 32 - frame)) / 32);
        try t.expectApproxEqAbs(expected, pcm[frame * 2], 0.00006);
        try t.expectApproxEqAbs(expected, pcm[frame * 2 + 1], 0.00006);
    }
    for (pcm[@intCast((stop.? + 32) * 2) .. total * 2]) |sample| try t.expectApproxEqAbs(@as(f32, 0), sample, 0.000001);
    const after = callbacks.load(.acquire);
    try std.Io.sleep(t.io, .fromMilliseconds(50), .awake);
    try t.expectEqual(after, callbacks.load(.acquire));
}

test "scene selected edge rejects non-four-track endpoints without padding or opening callbacks" {
    try f.beginBudget();
    defer f.endBudget();
    for ([_][2]u32{ .{ 4, 1 }, .{ 4, 2 }, .{ 4, 3 }, .{ 3, 4 } }) |counts| {
        const bytes = try f.buildGraph(.{ .counts = &counts, .edges = &.{.{ .from = 0, .to = 1 }} });
        defer f.a.free(bytes);
        const route = try Route.create(t.allocator, .{ .backend = .null_backend });
        defer destroy(route);
        const identity = try route.attachSceneEdgeStartup((try route.status()).route_epoch, bytes, .{ .io = t.io, .transition_ids = &.{f.graphTransition(0)}, .selected_transition = f.graphTransition(0) });
        for (0..10000) |_| {
            const status = try route.prepareSceneBankTurn(identity);
            if (status.phase == .loaded_for_retirement) break;
            if (status.phase == .load_failed) return error.LoadFailed;
            try sleep();
        } else return error.LoadTimeout;
        for (0..10000) |_| {
            const armed = route.armSceneEdge(identity) catch |err| {
                try t.expectEqual(error.UnsupportedCapability, err);
                break;
            };
            try t.expect(!armed);
            try sleep();
        } else return error.RejectionTimeout;
        try t.expectEqual(@as(u64, 0), (try route.status()).callbacks);
        try close(route);
        try requireClosed(route, identity);
    }
}

fn awaitInitial(route: *Route, identity: Route.AttachmentIdentity) !u64 {
    try command(route, identity, .start);
    for (0..10000) |_| {
        if (try route.sceneEdgeTurn(identity, .pump)) |status| {
            if (status.initial_terminal_failure != null) return error.StartFailed;
            if (status.initial_start_frame) |frame| return frame;
        }
        try sleep();
    }
    return error.StartTimeout;
}

const LifecycleCase = enum { stop_preparing, stop_published, stop_overlap, close_overlap };
fn lifecycleCase(case: LifecycleCase, bytes: []const u8, ids: []const u64, oracle: anytype, variable_tracks: bool) !void {
    const Fault = @FieldType(Route.SceneEdgeOptions, "test_fault");
    errdefer |err| std.debug.print("edge lifecycle case={s} error={s}\n", .{ @tagName(case), @errorName(err) });
    const pcm = try t.allocator.alloc(f32, 2 * f.max_frames);
    defer t.allocator.free(pcm);
    var capture: Capture = .{ .samples = pcm };
    var callbacks = std.atomic.Value(u64).init(0);
    const route = try Route.create(t.allocator, .{ .backend = .null_backend });
    defer destroy(route);
    const fault: Fault = if (case == .close_overlap) .{ .fail_close_call = 1, .fail_unbind_call = 1 } else .{};
    const options: Route.SceneEdgeOptions = .{ .io = t.io, .transition_ids = ids, .selected_transition = f.graphTransition(1), .test_fault = fault };
    const identity = if (variable_tracks) try route.attachSceneEdgeTracksStartup((try route.status()).route_epoch, bytes, options) else try route.attachSceneEdgeStartup((try route.status()).route_epoch, bytes, options);
    try prepare(route, identity);
    var retained_facts = Route.Testing.sceneEdgeFacts(route, identity) catch null;
    errdefer dumpDiagnosticFacts(Route.Testing.sceneEdgeFacts(route, identity) catch retained_facts);
    try Route.Testing.observeCallbacks(route, &callbacks);
    try Route.Testing.observeInitialScenePcm(route, identity, .{ .context = &capture, .call = Capture.pcm });
    try route.openSceneEdgeNullDevice(identity);
    try route.startSceneEdgeNullDevice(identity);
    const start_frame = try awaitInitial(route, identity);
    var stop_frame: ?u64 = null;
    try command(route, identity, .transition);
    var onset: ?u64 = null;
    var published_onset: ?u64 = null;
    var published_facts = try Route.Testing.sceneEdgeFacts(route, identity);
    var actual_phase_seen = false;
    for (0..10000) |_| {
        if (try Route.Testing.sceneEdgeFacts(route, identity)) |facts| {
            actual_phase_seen = switch (case) {
                .stop_preparing => facts.preparing and !facts.published,
                .stop_published => facts.published and facts.pending_onset != null and facts.observed_render_frame + 256 < facts.pending_onset.?,
                .stop_overlap, .close_overlap => facts.outgoing and facts.retired_groups > 0 and facts.group_windows == @as(usize, oracle.active_counts[0]) + oracle.active_counts[1] and facts.outgoing_end != null and facts.observed_render_frame + 2048 < facts.outgoing_end.?,
            };
            if (actual_phase_seen) {
                published_onset = facts.pending_onset;
                published_facts = facts;
                break;
            }
        }
        if (try route.sceneEdgeTurn(identity, .pump)) |status| {
            if (status.initial_terminal_failure) |failure| {
                std.debug.print("edge phase case={s} terminal={s} status={any} facts={any}\n", .{ @tagName(case), @tagName(failure), status, try Route.Testing.sceneEdgeFacts(route, identity) });
                return error.TransitionFailed;
            }
            onset = status.edge_frame;
        }
        try sleep();
    } else return error.RequiredActualPhaseNotReached;
    try t.expect(actual_phase_seen);
    if (case == .close_overlap) {
        try Route.Testing.failStopOnce(route);
    } else {
        try command(route, identity, .stop);
        for (0..10000) |_| {
            if (try route.sceneEdgeTurn(identity, .pump)) |status| {
                if (status.initial_terminal_failure) |failure| {
                    // The original transition ticket is rejected.cancelled
                    // even after publication. cancelled_before_entry belongs
                    // to an interruption of an initial entry with no source.
                    // Host's aggregate failure is not the Stop ticket.
                    if ((case != .stop_preparing and case != .stop_published) or failure != .cancelled or
                        status.edge_receipt == null or status.edge_receipt.?.event.terminal != .rejected or
                        status.edge_receipt.?.event.terminal.rejected != .cancelled or
                        (status.initial_stop_receipt != null and status.initial_stop_receipt.?.event.terminal == .rejected))
                    {
                        std.debug.print("edge stop case={s} failure={s} status={any} facts={any}\n", .{ @tagName(case), @tagName(failure), status, try Route.Testing.sceneEdgeFacts(route, identity) });
                        return error.StopFailed;
                    }
                }
                onset = status.edge_frame;
                if (status.initial_stop_frame) |stop| {
                    try t.expect(status.initial_stop_receipt != null);
                    try t.expect(status.initial_stop_receipt.?.event.terminal == .executed);
                    try t.expectEqual(stop, status.initial_stop_receipt.?.event.terminal.executed.effective_frame);
                    if (stop_frame == null) std.debug.print("edge lifecycle {s}: Stop executed frame={d}, original cue={any}, edge terminal={s}\n", .{ @tagName(case), stop, published_onset, @tagName(status.edge_receipt.?.event.terminal) });
                    stop_frame = stop;
                    if (case == .stop_overlap) {
                        // Actual executed receipt proves coverage, not an earlier
                        // Control snapshot. A missed timing window is a test
                        // coverage failure, not an invalid engine result.
                        if (onset == null or stop <= onset.? or stop >= onset.? + 6000) return error.RequiredOverlapWindowMissed;
                        try t.expect(status.edge_receipt.?.event.terminal == .executed);
                    } else {
                        if (onset != null) return error.RequiredPreEntryWindowMissed;
                        // Source Stop is scheduled only after the real target
                        // cancellation ACK; it has no deadline at the old cue.
                        // Below, source-only PCM proves the target never sounded.
                        if (case == .stop_published and published_onset == null) return error.RequiredPreEntryWindowMissed;
                        try t.expect(status.edge_receipt != null);
                        try t.expect(status.edge_receipt.?.event.terminal == .rejected);
                        try t.expectEqual(.cancelled, status.edge_receipt.?.event.terminal.rejected);
                    }
                    const capture_until = if (case == .stop_published) @max(stop + 1024, published_onset.? + 1024) else stop + 1024;
                    if (capture.frames.load(.acquire) >= capture_until) break;
                }
            }
            try sleep();
        } else return error.StopTimeout;
    }
    if (case == .stop_published) {
        const current = (try Route.Testing.sceneEdgeFacts(route, identity)).?;
        try t.expect(published_facts != null and published_facts.?.published_token != null);
        try t.expect(current.cancelled_phase != null and !current.executed_phase_seen);
        try t.expectEqualDeep(published_facts.?.published_token.?, current.cancelled_phase.?.token);
        try t.expectEqual(.cancelled, current.cancelled_phase.?.outcome);
        try t.expect(current.cancelled_phase.?.effective_frame <= stop_frame.?);
        std.debug.print("actual published target cancellation frame={d} vs original cue={d}\n", .{ current.cancelled_phase.?.effective_frame, published_onset.? });
    }
    retained_facts = Route.Testing.sceneEdgeFacts(route, identity) catch retained_facts;
    try close(route);
    try requireClosed(route, identity);
    try t.expect(!capture.failed.load(.acquire));
    if (case == .stop_preparing or case == .stop_published) {
        const stop = stop_frame orelse return error.StopTimeout;
        const total: usize = @intCast(capture.frames.load(.acquire));
        try t.expect(total >= stop + 1024);
        for (0..total) |frame| {
            var sum: f64 = 0;
            if (frame >= start_frame and frame < stop + 32) {
                for (0..oracle.active_counts[0]) |layer| sum += oracle.samples[oracle.active_sounds[0][layer]][@intCast((frame - start_frame) % oracle.frames)] * oracle.active_gains[0][layer];
                if (frame >= stop) sum *= @as(f64, @floatFromInt(stop + 32 - frame)) / 32;
            }
            const expected: f32 = @floatCast(sum * @sqrt(@as(f64, 0.5)));
            try t.expectApproxEqAbs(expected, pcm[frame * 2], 0.00006);
            try t.expectApproxEqAbs(expected, pcm[frame * 2 + 1], 0.00006);
        }
    }
    const closed = try route.sceneBankStatus(identity);
    if (case == .close_overlap) {
        try t.expect(closed.provider_counts.close_attempts > closed.provider_counts.closed);
        try t.expect(closed.provider_counts.unbind_attempts > closed.provider_counts.unbound);
    }
    const after = callbacks.load(.acquire);
    try std.Io.sleep(t.io, .fromMilliseconds(50), .awake);
    try t.expectEqual(after, callbacks.load(.acquire));
}

test "scene edge Stop and Close retain real prepared or outgoing groups through native and provider cleanup failure" {
    try f.beginBudget();
    defer f.endBudget();
    const bytes = try f.buildGraph(.{ .counts = &.{ 4, 4, 2 }, .edges = &edges });
    defer f.a.free(bytes);
    const ids = edgeIds();
    var oracle = try f.Oracle.init(bytes);
    defer oracle.deinit();
    var failed: ?anyerror = null;
    for ([_]LifecycleCase{ .stop_preparing, .stop_published, .stop_overlap, .close_overlap }) |case| {
        lifecycleCase(case, bytes, &ids, &oracle, false) catch |err| {
            if (failed == null) failed = err;
            continue;
        };
    }
    if (failed) |err| return err;
}

const EdgeGateProbe = struct {
    const Observer = std.meta.Child(@FieldType(Route.SceneEdgeOptions, "test_schedule"));
    const Point = @typeInfo(@typeInfo(@FieldType(Observer, "call")).pointer.child).@"fn".params[1].type.?;
    enabled: std.atomic.Value(bool) = .init(false),
    held: std.atomic.Value(bool) = .init(false),
    release: std.atomic.Value(bool) = .init(false),
    once: std.atomic.Value(bool) = .init(false),
    control_entries: std.atomic.Value(u64) = .init(0),
    fn observe(raw: *anyopaque, point: Point) void {
        const self: *EdgeGateProbe = @ptrCast(@alignCast(raw));
        if (point == .control_enter) _ = self.control_entries.fetchAdd(1, .release);
        if (point == .worker_returned and self.enabled.load(.acquire) and !self.once.swap(true, .acq_rel)) {
            // The real work grant is still held until workerCompleted. Never
            // supply an ACK or let the test fabricate a completion prefix.
            self.held.store(true, .release);
            while (!self.release.load(.acquire)) std.atomic.spinLoopHint();
        }
    }
};

test "scene edge Close waits for an actual in-flight work grant before owner and provider retirement" {
    try f.beginBudget();
    defer f.endBudget();
    const bytes = try f.buildGraph(.{ .counts = &.{ 4, 4, 2 }, .edges = &edges });
    defer f.a.free(bytes);
    const ids = edgeIds();
    var probe: EdgeGateProbe = .{};
    const route = try Route.create(t.allocator, .{ .backend = .null_backend });
    defer destroy(route);
    defer probe.release.store(true, .release);
    const identity = try route.attachSceneEdgeStartup((try route.status()).route_epoch, bytes, .{
        .io = t.io,
        .transition_ids = &ids,
        .selected_transition = f.graphTransition(1),
        .test_schedule = .{ .context = &probe, .call = EdgeGateProbe.observe },
    });
    try prepare(route, identity);
    try route.openSceneEdgeNullDevice(identity);
    try route.startSceneEdgeNullDevice(identity);
    _ = try awaitInitial(route, identity);
    // No pump after arming the probe: it must remain a real Worker grant while
    // Close attempts quiescence. A native callback may continue until actual stop.
    probe.enabled.store(true, .release);
    const began = std.Io.Clock.awake.now(t.io);
    while (!probe.held.load(.acquire)) {
        if (began.durationTo(std.Io.Clock.awake.now(t.io)).nanoseconds > 5 * std.time.ns_per_s) return error.EdgeWorkGrantNotObserved;
        try sleep();
    }
    const entered = probe.control_entries.load(.acquire);
    for (0..8) |_| try t.expectError(error.DrainPending, route.close());
    try t.expectEqual(entered, probe.control_entries.load(.acquire));
    try t.expect(!(try route.sceneBankStatus(identity)).worker_joined);
    probe.release.store(true, .release);
    try close(route);
    try requireClosed(route, identity);
}

test "scene variable endpoints retain cancellation and overlap fault cleanup at asymmetric counts" {
    try f.beginBudget();
    defer f.endBudget();
    var failed: ?anyerror = null;
    for ([_][2]u32{ .{ 1, 4 }, .{ 4, 1 }, .{ 2, 3 }, .{ 3, 2 } }) |counts| {
        const bytes = try f.buildGraph(.{ .counts = &.{ counts[0], counts[1], 2 }, .edges = &edges });
        defer f.a.free(bytes);
        const ids = edgeIds();
        var oracle = try f.Oracle.init(bytes);
        defer oracle.deinit();
        for ([_]LifecycleCase{ .stop_preparing, .stop_published, .stop_overlap, .close_overlap }) |case| {
            lifecycleCase(case, bytes, &ids, &oracle, true) catch |err| {
                std.debug.print("variable lifecycle {d}->{d} {s}: {s}\n", .{ counts[0], counts[1], @tagName(case), @errorName(err) });
                if (failed == null) failed = err;
            };
        }
    }
    if (failed) |err| return err;
}

const InitialCollectGapProbe = struct {
    capture: *Capture,
    route: *Route,
    identity: Route.AttachmentIdentity,
    fired: bool = false,
    advanced: bool = false,
    fn hook(raw: *anyopaque, stage: @import("bugu_audio").music.MusicRuntime.CollectStage) void {
        const self: *InitialCollectGapProbe = @ptrCast(@alignCast(raw));
        if (self.fired or stage != .after_schedule_result) return;
        const onset = Route.Testing.initialPendingOnset(self.route, self.identity) catch |err| {
            std.debug.print("initial gap onset read failed: {s}\n", .{@errorName(err)});
            return;
        };
        self.fired = true;
        const begin = std.Io.Clock.awake.now(t.io);
        while (self.capture.frames.load(.acquire) < onset + 256) {
            if (begin.durationTo(std.Io.Clock.awake.now(t.io)).nanoseconds > 5 * std.time.ns_per_s) return;
            sleep() catch return;
        }
        self.advanced = true;
    }
};
fn proveInitialReceiptGap(bytes: []const u8, counts: [2]u32) !bool {
    var stage: []const u8 = "setup";
    errdefer |err| std.debug.print("initial gap {d}->{d} stage={s} error={s}\n", .{ counts[0], counts[1], stage, @errorName(err) });
    var oracle = try f.Oracle.init(bytes);
    defer oracle.deinit();
    const pcm = try t.allocator.alloc(f32, 2 * f.max_frames);
    defer t.allocator.free(pcm);
    var capture: Capture = .{ .samples = pcm };
    var callbacks = std.atomic.Value(u64).init(0);
    const route = try Route.create(t.allocator, .{ .backend = .null_backend });
    defer destroy(route);
    stage = "attach";
    const identity = try route.attachSceneEdgeTracksStartup((try route.status()).route_epoch, bytes, .{ .io = t.io, .transition_ids = &.{f.graphTransition(0)}, .selected_transition = f.graphTransition(0) });
    stage = "prepare";
    try prepare(route, identity);
    var retained_facts = Route.Testing.sceneEdgeFacts(route, identity) catch null;
    errdefer dumpDiagnosticFacts(Route.Testing.sceneEdgeFacts(route, identity) catch retained_facts);
    stage = "observe";
    var probe: InitialCollectGapProbe = .{ .capture = &capture, .route = route, .identity = identity };
    try Route.Testing.observeSceneEdgeCollect(route, identity, .{ .context = &probe, .call = InitialCollectGapProbe.hook });
    try Route.Testing.observeCallbacks(route, &callbacks);
    try Route.Testing.observeInitialScenePcm(route, identity, .{ .context = &capture, .call = Capture.pcm });
    stage = "open";
    try route.openSceneEdgeNullDevice(identity);
    stage = "device start";
    try route.startSceneEdgeNullDevice(identity);
    stage = "start";
    try command(route, identity, .start);
    var initial = try route.sceneBankStatus(identity);
    for (0..10000) |_| {
        if (initial.initial_start_frame != null) break;
        initial = try pumpCompleted(route, identity);
    } else return error.StartTimeout;
    const start = initial.initial_start_frame.?;
    stage = "probe advancement";
    std.debug.print("initial gap fired={} advanced={} capture_failed={} frame={d} start={d}\n", .{ probe.fired, probe.advanced, capture.failed.load(.acquire), capture.frames.load(.acquire), start });
    try t.expect(probe.fired and probe.advanced and !capture.failed.load(.acquire));
    const facts = (try Route.Testing.sceneEdgeFacts(route, identity)).?;
    if (!facts.published) {
        // Real scheduling may have completed before this observation window.
        // This attempt provides no causal proof; the caller requires repeated
        // actually captured windows, with a fixed total attempt bound.
        retained_facts = Route.Testing.sceneEdgeFacts(route, identity) catch retained_facts;
        try close(route);
        try requireClosed(route, identity);
        std.debug.print("initial receipt gap {d}->{d}: window not captured\n", .{ counts[0], counts[1] });
        return false;
    }
    stage = "active pending window";
    try t.expect(facts.initial_pending and facts.has_active and !facts.preparing);
    const before = try route.sceneBankStatus(identity);
    try t.expect(before.initial_start_receipt.?.event.terminal == .executed);
    try t.expect(before.edge_playback_available and before.edge_receipt == null);
    stage = "pre-ticket rejection";
    var rejected = false;
    for (0..10000) |_| {
        const result = route.sceneEdgeTurn(identity, .transition) catch |err| {
            try t.expectEqual(error.RequestInProgress, err);
            rejected = true;
            break;
        };
        try t.expect(result == null);
        try sleep();
    }
    try t.expect(rejected);
    try t.expect((try route.sceneBankStatus(identity)).edge_playback_available);
    stage = "pending retirement";
    var retirement_pumps: usize = 0;
    for (0..8) |_| {
        const status = try pumpCompleted(route, identity);
        retirement_pumps += 1;
        try t.expect(status.edge_playback_available and status.edge_receipt == null);
        const after = (try Route.Testing.sceneEdgeFacts(route, identity)).?;
        std.debug.print("initial gap pump={d} pending={} initial={} cancellation={} active={} frame={d}\n", .{ retirement_pumps, after.published, after.initial_pending, after.initial_cancel_pending, after.has_active, after.observed_render_frame });
        try t.expect(after.has_active and !after.preparing);
        if (!after.published) {
            try t.expect(!after.initial_pending and !after.initial_cancel_pending);
            break;
        }
        // The phase commit clears Director.desired while the sampled block
        // terminal is still absent, so normal preparation can request cancel.
        // Its exact acknowledgement belongs to Render: wait for real callback
        // progress before another bounded Control pump, never fabricate it.
        try t.expect(after.initial_pending and after.initial_cancel_pending);
        const frame = capture.frames.load(.acquire);
        const began = std.Io.Clock.awake.now(t.io);
        while (capture.frames.load(.acquire) <= frame) {
            if (began.durationTo(std.Io.Clock.awake.now(t.io)).nanoseconds > 5 * std.time.ns_per_s) return error.CallbackProgressTimeout;
            try sleep();
        }
    } else return error.InitialRetirementTimeout;
    const retired = (try Route.Testing.sceneEdgeFacts(route, identity)).?;
    try t.expectEqual(@as(u64, 0), retired.observation_lost);
    const cancel = retired.initial_cancel_receipt orelse return error.MissingCancellationReceipt;
    try t.expect(cancel.kind == .cancel_too_late and cancel.result == .too_late and cancel.state_before == .complete);
    try t.expectEqual(@as(u32, 1), cancel.executed_prefix_count);
    try t.expectEqual(start, cancel.executed_frame);
    try t.expectEqual(@as(u32, 0), cancel.cancelled_suffix_count);
    try t.expect(std.meta.eql(before.initial_start_receipt, (try route.sceneBankStatus(identity)).initial_start_receipt));
    std.debug.print("initial gap cancellation kind={s} state={s} prefix={d} suffix={d} executed={d}\n", .{ @tagName(cancel.kind), @tagName(cancel.state_before), cancel.executed_prefix_count, cancel.cancelled_suffix_count, cancel.executed_frame });
    stage = "transition admission after pump";
    try command(route, identity, .transition);
    stage = "transition ticket accepted";
    try t.expect(!(try route.sceneBankStatus(identity)).edge_playback_available);
    stage = "transition PCM";
    var onset: ?u64 = null;
    for (0..10000) |_| {
        const status = try pumpCompleted(route, identity);
        onset = status.edge_frame;
        if (onset != null and status.edge_settled and capture.frames.load(.acquire) >= onset.? + 32768) break;
        try sleep();
    } else return error.TransitionTimeout;
    if (onset.? != start + f.exit_frame) std.debug.print("initial gap final facts={any}\n", .{try Route.Testing.sceneEdgeFacts(route, identity)});
    try t.expectEqual(start + f.exit_frame, onset.?);
    const settled = try route.sceneBankStatus(identity);
    try t.expect(settled.edge_receipt != null and settled.edge_receipt.?.event.terminal == .executed);
    try t.expect(std.meta.eql(before.initial_start_receipt, settled.initial_start_receipt));
    stage = "stop";
    try command(route, identity, .stop);
    var stop: ?u64 = null;
    for (0..10000) |_| {
        const status = try pumpCompleted(route, identity);
        stop = status.initial_stop_frame;
        if (stop != null and capture.frames.load(.acquire) >= stop.? + 1024) break;
        try sleep();
    } else return error.StopTimeout;
    stage = "close";
    retained_facts = Route.Testing.sceneEdgeFacts(route, identity) catch retained_facts;
    try close(route);
    try requireClosed(route, identity);
    stage = "original PCM oracle";
    try t.expect(!capture.failed.load(.acquire));
    const total: usize = @intCast(capture.frames.load(.acquire));
    for (pcm[0..@intCast(start * 2)]) |sample| try t.expectEqual(@as(f32, 0), sample);
    try oracle.expectTransition(pcm[0 .. total * 2], 0, 1, start, onset.?, start, stop.?);
    for (stop.?..stop.? + 32) |frame| {
        var sum: f64 = 0;
        for (0..oracle.active_counts[1]) |layer| sum += oracle.samples[oracle.active_sounds[1][layer]][@intCast((frame - onset.?) % oracle.frames)] * oracle.active_gains[1][layer];
        const expected: f32 = @floatCast(sum * @sqrt(@as(f64, 0.5)) * @as(f64, @floatFromInt(stop.? + 32 - frame)) / 32);
        try t.expectApproxEqAbs(expected, pcm[frame * 2], 0.00006);
        try t.expectApproxEqAbs(expected, pcm[frame * 2 + 1], 0.00006);
    }
    for (pcm[@intCast((stop.? + 32) * 2) .. total * 2]) |sample| try t.expectApproxEqAbs(@as(f32, 0), sample, 0.000001);
    const count = callbacks.load(.acquire);
    try std.Io.sleep(t.io, .fromMilliseconds(50), .awake);
    try t.expectEqual(count, callbacks.load(.acquire));
    std.debug.print("initial receipt gap {d}->{d}: Start={d}, pending=true, no-ticket rejection, real pump/Render acknowledgement retired pending, transition executed with full source/fade/post-fade/Stop PCM, cleanup/join PASS\n", .{ counts[0], counts[1], start });
    return true;
}
test "scene variable initial phase receipt can precede Pending retirement and requires actual pump before transition" {
    try f.beginBudget();
    defer f.endBudget();
    for ([_][2]u32{ .{ 1, 4 }, .{ 4, 1 } }) |counts| {
        const bytes = try f.buildGraph(.{ .counts = &counts, .edges = &.{.{ .from = 0, .to = 1 }} });
        defer f.a.free(bytes);
        var captured: usize = 0;
        for (0..6) |_| {
            if (try proveInitialReceiptGap(bytes, counts)) captured += 1;
            if (captured == 2) break;
        }
        try t.expectEqual(@as(usize, 2), captured);
    }
}

// Focused diagnostic entry points reuse the original helper and every original
// assertion. The exhaustive endpoint/lifecycle tests above remain unchanged.
test "diagnostic original endpoint 3 to 4" {
    try runEdgePcm(3, 4, true);
}
test "diagnostic original endpoint 4 to 1" {
    try runEdgePcm(4, 1, true);
}

// Real callback advancement forces the existing late-preparation witness. No
// readiness, phase, group, ticket, or cancellation outcome is fabricated.
test "controlled retained edge candidate waits after actual late preparation" {
    try runEdgePcmModeControlled(3, 4, true, false, true);
}

fn retainedCleanup(close_only: bool) !void {
    try f.beginBudget();
    defer f.endBudget();
    const bytes = try f.buildGraph(.{ .counts = &.{ 3, 4, 2 }, .edges = &edges });
    defer f.a.free(bytes);
    const pcm = try t.allocator.alloc(f32, 2 * f.max_frames);
    defer t.allocator.free(pcm);
    var capture: Capture = .{ .samples = pcm };
    const route = try Route.create(t.allocator, .{ .backend = .null_backend });
    defer destroy(route);
    const ids = edgeIds();
    const identity = try route.attachSceneEdgeTracksStartup((try route.status()).route_epoch, bytes, .{ .io = t.io, .transition_ids = &ids, .selected_transition = f.graphTransition(1) });
    try prepare(route, identity);
    var retained_facts = Route.Testing.sceneEdgeFacts(route, identity) catch null;
    errdefer dumpDiagnosticFacts(Route.Testing.sceneEdgeFacts(route, identity) catch retained_facts);
    var probe: LateStopProbe = .{ .capture = &capture, .route = route, .identity = identity };
    try Route.Testing.observeSceneEdgeTick(route, identity, .{ .context = &probe, .call = LateStopProbe.hook });
    try Route.Testing.observeInitialScenePcm(route, identity, .{ .context = &capture, .call = Capture.pcm });
    try route.openSceneEdgeNullDevice(identity);
    try route.startSceneEdgeNullDevice(identity);
    const start = try awaitInitial(route, identity);
    probe.edge_enabled = true;
    try command(route, identity, .transition);
    for (0..10000) |_| {
        _ = try pumpCompleted(route, identity);
        if (probe.retained_checks >= 2) break;
        try sleep();
    } else return error.RetainedCandidateNotObserved;
    try t.expect(probe.edge_fired and probe.edge_advanced and !probe.identity_failed and probe.retained != null);
    try t.expectEqual(start + f.exit_frame, probe.edge_onset);
    try t.expect((try route.sceneBankStatus(identity)).edge_late_deferrals >= 1);
    if (!close_only) {
        try command(route, identity, .stop);
        for (0..10000) |_| {
            if (try route.sceneEdgeTurn(identity, .pump)) |status| {
                try t.expect(status.edge_frame == null);
                if (status.initial_stop_frame) |stop| {
                    try t.expect(status.initial_stop_receipt.?.event.terminal == .executed);
                    try t.expect(status.edge_receipt.?.event.terminal == .rejected and status.edge_receipt.?.event.terminal.rejected == .cancelled);
                    std.debug.print("retained Stop executed={d}, edge rejected.cancelled, target never executed\n", .{stop});
                    break;
                }
            }
            try sleep();
        } else return error.StopTimeout;
    }
    retained_facts = try Route.Testing.sceneEdgeFacts(route, identity);
    try close(route);
    try requireClosed(route, identity);
    try t.expect((try route.sceneBankStatus(identity)).edge_frame == null);
    std.debug.print("retained cleanup close_only={} all16 sources retired and Worker joined; identity checks={d}\n", .{ close_only, probe.retained_checks });
}
test "controlled retained edge candidate Stop retires original group windows" {
    try retainedCleanup(false);
}
test "controlled retained edge candidate Close retires original group windows" {
    try retainedCleanup(true);
}

test "controlled visibility publication after frontier with margin preserves strict first cue" {
    try runEdgePcmExperiment(4, 4, false, false, false, .before_cue, false);
}
test "controlled visibility publication after frontier crosses deadline selects next legal cue" {
    try runEdgePcmExperiment(4, 4, false, false, false, .cross_deadline, false);
}

test "natural source replenishment job chain for original 4 to 1 keeps strict cue PCM and cleanup" {
    try runEdgePcmExperiment(4, 1, true, false, false, .none, true);
}

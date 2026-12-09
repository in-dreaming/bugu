//! Real author live owner integration through miniaudio's explicit null driver.
//! No manual Render, fabricated PCM, readiness counters, or hardware claims.
const std = @import("std");
const live = @import("sme-author-live-owner");
const f = @import("sme-stream-reload-fixture");
const t = std.testing;
const a = t.allocator;

// These are observation deadlines only. Expiry never permits freeing an owner
// whose callback, Worker, Control, or provider still has custody.
const observation_turns = 20_000;
fn pause() !void {
    try std.Io.sleep(t.io, .fromMilliseconds(1), .awake);
}
fn buildBank() ![]u8 {
    const source = try std.mem.replaceOwned(u8, a, f.authored_source, "max_chunk_bytes=262144", "max_chunk_bytes=65536");
    defer a.free(source);
    return f.buildSource(.a, source, null);
}
fn launch(bytes: []const u8) live.Launch {
    var draft_hash: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(f.authored_source, &draft_hash, .{});
    return .{ .document_id = 19, .revision = 7, .draft_hash = draft_hash, .state = f.state, .compiled = bytes };
}

const ReceiptLog = struct {
    const Entry = struct {
        id: u64,
        accepted: ?f.music.MusicRuntimeReceiptV1 = null,
        terminal: ?f.music.MusicRuntimeReceiptV1 = null,
        terminal_seen: bool = false,
    };
    entries: [8]Entry = undefined,
    len: usize = 0,
    fn track(self: *ReceiptLog, command: anytype) void {
        std.debug.assert(self.len < self.entries.len);
        self.entries[self.len] = .{ .id = command.id };
        self.len += 1;
    }
    fn drain(self: *ReceiptLog, host: *live.Host, acknowledge: bool) !void {
        while (host.popEvent()) |event| {
            try t.expectEqualDeep(host.identity(), event.command.identity);
            var found = false;
            for (self.entries[0..self.len]) |*entry| {
                if (entry.id != event.command.id) continue;
                found = true;
                switch (event.kind) {
                    .accepted => {
                        try t.expect(entry.accepted == null and !entry.terminal_seen);
                        const receipt = event.receipt orelse return error.MissingAcceptedReceipt;
                        try t.expect(receipt.event == .accepted);
                        entry.accepted = receipt;
                    },
                    .terminal => {
                        try t.expect(!entry.terminal_seen);
                        entry.terminal_seen = true;
                        entry.terminal = event.receipt;
                        if (event.receipt) |receipt| {
                            try t.expect(receipt.event == .terminal);
                            if (entry.accepted) |accepted|
                                try t.expectEqualDeep(accepted.ticket, receipt.ticket);
                        }
                        if (acknowledge) try host.acknowledgeTerminal(entry.id);
                    },
                }
                break;
            }
            try t.expect(found);
        }
    }
    fn allTerminal(self: *const ReceiptLog) bool {
        for (self.entries[0..self.len]) |entry| if (!entry.terminal_seen) return false;
        return true;
    }
    fn executed(self: *const ReceiptLog, index: usize) bool {
        const receipt = self.entries[index].terminal orelse return false;
        return receipt.event == .terminal and receipt.event.terminal == .executed;
    }
};

// Heap residence preserves allocator lifetime even if a failed test observes a
// retained cleanup gate. Only successful actual joins permit allocator teardown.
fn testMemory() !*live.TestAllocator {
    const memory = try a.create(live.TestAllocator);
    memory.* = .init;
    return memory;
}
fn releaseMemory(memory: *live.TestAllocator) !void {
    const result = memory.deinit();
    a.destroy(memory);
    try t.expectEqual(std.heap.Check.ok, result);
}

const null_options: live.Options = .{ .io = t.io, .device = .{ .backend = .null_backend } };
fn awaitExecution(host: *live.Host, receipts: *ReceiptLog, index: usize) !live.Status {
    for (0..observation_turns) |_| {
        try receipts.drain(host, true);
        if (host.readStatus()) |snapshot| {
            if (snapshot.value.first_error) |err| {
                const status = snapshot.value;
                std.debug.print("live execution failed: cause={s} site={s} phase={s} load={s} cleanup={s} callbacks={d} worker_calls={d}\n", .{
                    @errorName(err),                                                  @tagName(status.first_error_site),                                   @tagName(status.phase),
                    if (status.load_failure) |failure| @tagName(failure) else "none", if (status.cleanup_error) |failure| @errorName(failure) else "none", status.callback_sequence,
                    status.worker_calls,
                });
                for (receipts.entries[0..receipts.len]) |entry|
                    std.debug.print("  command={d} accepted={} terminal={}\n", .{ entry.id, entry.accepted != null, entry.terminal_seen });
                return err;
            }
            if (receipts.executed(index) and snapshot.value.callback_sequence > 0 and
                (if (index == 0) snapshot.value.play_executed else snapshot.value.stop_executed))
                return snapshot.value;
        }
        try pause();
    }
    return error.LiveExecutionObservationTimedOut;
}
fn awaitClosed(host: *live.Host) !live.Status {
    for (0..observation_turns) |_| {
        if (host.isClosed()) {
            host.join() catch |err| switch (err) {
                error.CleanupPending => {
                    try pause();
                    continue;
                },
            };
            try t.expect(host.joined);
            if (host.readStatus()) |snapshot| return snapshot.value;
        }
        try pause();
    }
    return error.LiveCloseObservationTimedOut;
}
fn expectReleased(status: live.Status) !void {
    try t.expectEqual(.closed, status.phase);
    try t.expect(status.worker_joined);
    try t.expect(status.control_thread_id != 0 and status.worker_thread_id != 0);
    try t.expect(status.control_thread_id != status.worker_thread_id);
    try t.expect(status.control_thread_id != @as(u64, @intCast(std.Thread.getCurrentId())));
    try t.expect(status.worker_thread_id != @as(u64, @intCast(std.Thread.getCurrentId())));
    try t.expectEqual(@as(usize, 0), status.provider.live);
    try t.expectEqual(status.provider.opened, status.provider.closed);
    try t.expectEqual(@as(u64, 0), status.sample_leases);
    try t.expectEqual(@as(u64, 0), status.live_instances);
}
fn finish(host: *live.Host, receipts: *ReceiptLog) !live.Status {
    try host.requestClose(host.identity().epoch);
    const status = try awaitClosed(host);
    try receipts.drain(host, true);
    try t.expect(receipts.allTerminal());
    try expectReleased(status);
    // Control and Worker may be joined, but unread Close still owns storage.
    try t.expectError(error.CleanupPending, host.destroy());
    try host.acknowledgeClosed();
    try host.destroy();
    return status;
}
// Error cleanup makes a real close request and waits for genuine joins. It never
// interprets a test deadline as a right to destroy retained runtime storage.
fn cleanupOnFailure(host: *live.Host) bool {
    host.requestClose(host.identity().epoch) catch return false;
    _ = awaitClosed(host) catch return false;
    while (host.popEvent()) |event| if (event.kind == .terminal)
        host.acknowledgeTerminal(event.command.id) catch {};
    host.acknowledgeClosed() catch return false;
    host.destroy() catch return false;
    return true;
}

const ReadObservation = f.rt.streaming.stream.readiness_observation;

// Cross-revision diagnostic: force the original Play plan to become late by
// allowing genuine null-driver callbacks to advance at its existing test seam.
const PlayLateBoundaryProbe = struct {
    owner: ?*f.music.MusicRuntime = null,
    armed: std.atomic.Value(bool) = .init(false),
    advanced: std.atomic.Value(bool) = .init(false),
    abort: std.atomic.Value(bool) = .init(false),
    planned_frame: std.atomic.Value(u64) = .init(0),
    callback_frame: std.atomic.Value(u64) = .init(0),
    callback_thread: std.atomic.Value(u64) = .init(0),
    observed_horizon: u64 = 0, // Control only; read after real join
    fn install(raw: *anyopaque, owner: *f.music.MusicRuntime) void {
        const self: *PlayLateBoundaryProbe = @ptrCast(@alignCast(raw));
        self.owner = owner;
        owner.test_tick_hook = .{ .context = self, .call = tick };
        owner.owned_streaming.?.test_frontier_hook = .{ .context = self, .call = frontier };
    }
    fn tick(raw: *anyopaque, stage: f.music.MusicRuntime.TickStage) void {
        const self: *PlayLateBoundaryProbe = @ptrCast(@alignCast(raw));
        if (stage != .before_schedule_prepare or self.armed.load(.acquire)) return;
        const owner = self.owner.?;
        self.planned_frame.store(owner.generation.?.scratch_plan.?.execute_frame, .release);
        self.armed.store(true, .release);
        const began = std.Io.Clock.awake.now(t.io);
        while (!self.advanced.load(.acquire)) {
            if (self.abort.load(.acquire)) return;
            if (began.durationTo(std.Io.Clock.awake.now(t.io)).nanoseconds > 5 * std.time.ns_per_s) {
                self.abort.store(true, .release);
                return;
            }
            std.atomic.spinLoopHint();
        }
        self.observed_horizon = owner.control.scheduled.commit_horizon.load(.acquire);
    }
    fn frontier(raw: *anyopaque, stage: ReadObservation.FrontierStage, frame: u64) void {
        const self: *PlayLateBoundaryProbe = @ptrCast(@alignCast(raw));
        if (stage != .after_runtime_frame or !self.armed.load(.acquire) or self.advanced.load(.acquire)) return;
        if (frame <= self.planned_frame.load(.acquire)) return;
        self.callback_frame.store(frame, .release);
        self.callback_thread.store(@intCast(std.Thread.getCurrentId()), .release);
        self.advanced.store(true, .release);
    }
};

test "live parent comparison preserves Play LateCommand at real callback prepare boundary" {
    const bytes = try buildBank();
    defer a.free(bytes);
    const memory = try testMemory();
    var release_memory = true;
    errdefer if (release_memory) releaseMemory(memory) catch {};
    const probe = try a.create(PlayLateBoundaryProbe);
    probe.* = .{};
    var release_probe = true;
    defer if (release_probe) a.destroy(probe);
    var options = null_options;
    options.source_fault = .{ .fail_close_call = 1 };
    options.test_setup = .{ .context = probe, .call = PlayLateBoundaryProbe.install };
    const host = try live.Host.createWithTestAllocator(memory, launch(bytes), options);
    var host_alive = true;
    errdefer {
        probe.abort.store(true, .release);
        if (host_alive and !cleanupOnFailure(host)) {
            release_probe = false;
            release_memory = false;
        }
    }
    var receipts: ReceiptLog = .{};
    receipts.track(try host.submit(host.identity(), .play));
    const status = try awaitClosed(host);
    try receipts.drain(host, true);
    try t.expect(probe.armed.load(.acquire) and probe.advanced.load(.acquire));
    try t.expect(!probe.abort.load(.acquire));
    const planned = probe.planned_frame.load(.acquire);
    const observed = probe.callback_frame.load(.acquire);
    try t.expect(observed > planned and probe.observed_horizon > planned);
    try t.expect(probe.callback_thread.load(.acquire) != status.control_thread_id);
    try t.expect(probe.callback_thread.load(.acquire) != status.worker_thread_id);
    try t.expectEqual(error.LateCommand, status.first_error.?);
    try t.expectEqual(.control_tick, status.first_error_site);
    try t.expect(!status.play_executed);
    try t.expect(receipts.entries[0].accepted != null);
    const terminal = receipts.entries[0].terminal orelse return error.MissingActualPlayTerminal;
    try t.expect(terminal.event == .terminal and terminal.event.terminal == .rejected);
    try t.expectEqualDeep(receipts.entries[0].accepted.?.ticket, terminal.ticket);
    std.debug.print("parent Play boundary: planned={d} callback={d} horizon={d} first={s} site={s}\n", .{ planned, observed, probe.observed_horizon, @errorName(status.first_error.?), @tagName(status.first_error_site) });
    _ = try finish(host, &receipts);
    host_alive = false;
    release_memory = false;
    try releaseMemory(memory);
}

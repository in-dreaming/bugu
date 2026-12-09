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

// Control waits for real null-driver callback progress. Render is never paused
// or manually pumped, and UI never reads mutable runtime/backend state.
const ColdPlayCut = struct {
    owner: ?*f.music.MusicRuntime = null,
    limit: u32 = 65,
    hold_last: bool = false,
    armed: std.atomic.Value(bool) = .init(false),
    advanced: std.atomic.Value(bool) = .init(false),
    abort: std.atomic.Value(bool) = .init(false),
    release: std.atomic.Value(bool) = .init(false),
    captured: std.atomic.Value(bool) = .init(false),
    planned_frame: std.atomic.Value(u64) = .init(0),
    callback_thread: std.atomic.Value(u64) = .init(0),
    count: u32 = 0, // Control-owned; read only after real joins.
    failure: ?anyerror = null,
    group: ?f.rt.GroupHandle = null,
    handles: [4]f.rt.streaming.stream.Handle = undefined,
    previous_plan: u64 = 0,
    original_ticket: ?f.music.MusicRequestTicketV1 = null,
    first_tick: u64 = 0,
    last_tick: u64 = 0,
    pending_leases: u32 = 0,
    preparation_leases: u32 = 0,

    fn install(raw: *anyopaque, owner: *f.music.MusicRuntime) void {
        const self: *ColdPlayCut = @ptrCast(@alignCast(raw));
        self.owner = owner;
        owner.test_tick_hook = .{ .context = self, .call = tick };
        owner.owned_streaming.?.test_frontier_hook = .{ .context = self, .call = frontier };
    }
    fn wait(self: *ColdPlayCut, flag: *std.atomic.Value(bool)) void {
        const began = std.Io.Clock.awake.now(t.io);
        while (!flag.load(.acquire)) {
            if (self.abort.load(.acquire)) return;
            if (began.durationTo(std.Io.Clock.awake.now(t.io)).nanoseconds > 5 * std.time.ns_per_s) {
                self.abort.store(true, .release);
                return;
            }
            std.atomic.spinLoopHint();
        }
    }
    fn tick(raw: *anyopaque, stage: f.music.MusicRuntime.TickStage) void {
        const self: *ColdPlayCut = @ptrCast(@alignCast(raw));
        if (stage != .before_schedule_prepare or self.count >= self.limit or self.armed.load(.acquire)) return;
        const owner = self.owner.?;
        if (owner.active_group != null) return;
        self.planned_frame.store(owner.generation.?.scratch_plan.?.execute_frame, .release);
        self.advanced.store(false, .release);
        self.armed.store(true, .release);
        self.wait(&self.advanced);
    }
    fn frontier(raw: *anyopaque, stage: ReadObservation.FrontierStage, frame: u64) void {
        const self: *ColdPlayCut = @ptrCast(@alignCast(raw));
        if (stage != .after_runtime_frame or !self.armed.load(.acquire) or self.advanced.load(.acquire)) return;
        if (frame <= self.planned_frame.load(.acquire)) return;
        self.callback_thread.store(@intCast(std.Thread.getCurrentId()), .release);
        self.advanced.store(true, .release);
    }
    fn inspect(self: *ColdPlayCut) !void {
        const owner = self.owner.?;
        const generation = owner.generation.?;
        try t.expect(owner.pending == null and owner.active_group == null);
        try t.expect(owner.preparing != null and owner.in_flight != null);
        try t.expect(generation.solver.?.last_plan_id > self.previous_plan);
        self.previous_plan = generation.solver.?.last_plan_id;
        try t.expect(owner.preparing.?.plan_id > self.previous_plan);
        if (self.count == 0) self.first_tick = owner.tick else try t.expect(owner.tick > self.last_tick);
        self.last_tick = owner.tick;
        var groups: usize = 0;
        for (&owner.control.prepared_groups, 0..) |*slot, index| {
            if (!slot.occupied) continue;
            groups += 1;
            const handle: f.rt.GroupHandle = .{ .index = @intCast(index), .generation = slot.generation };
            if (self.group) |original| try t.expectEqualDeep(original, handle) else self.group = handle;
            try t.expectEqual(@as(u16, 0), slot.references);
            try t.expect(!slot.start_scheduled);
            try t.expectEqual(@as(u16, 0b1111), slot.source_ownership.initial_stream_leases);
            try t.expect(slot.source_ownership.current_continuity == null);
            try t.expect(slot.generation_credit != null);
        }
        try t.expectEqual(@as(usize, 1), groups);
        for (owner.retired_groups) |retired| try t.expect(retired == null);
        for (&owner.control.scheduled.slots) |*slot| try t.expectEqual(.free, slot.state.load(.acquire));
        var windows: usize = 0;
        for (generation.windows) |entry| if (entry) |window| {
            try t.expect(!window.retiring and windows < self.handles.len);
            try t.expectEqualDeep(self.group.?, window.group.?);
            const prepared = &owner.control.prepared_groups[self.group.?.index];
            const ring = &owner.owned_streaming.?.slots[window.binding.handle.index].pcm_ring;
            var matching_sources: usize = 0;
            for (prepared.prepared.layers[0..4]) |layer| if (layer.stream) |source| {
                if (source.ring == ring) {
                    matching_sources += 1;
                    try t.expect(source.validate());
                }
            };
            try t.expectEqual(@as(usize, 1), matching_sources);
            const refs = owner.owned_streaming.?.slots[window.binding.handle.index].pcm_ring.references.load(.acquire);
            try t.expect(refs > 0);
            if (self.count == 0) {
                self.handles[windows] = window.binding.handle;
            } else {
                try t.expectEqualDeep(self.handles[windows], window.binding.handle);
            }
            windows += 1;
        };
        try t.expectEqual(@as(usize, 4), windows);
        if (self.count == 0) {
            self.pending_leases = generation.pending_plan_leases;
            self.preparation_leases = generation.preparation_leases;
        } else {
            try t.expectEqual(self.pending_leases, generation.pending_plan_leases);
            try t.expectEqual(self.preparation_leases, generation.preparation_leases);
        }
    }
    fn outcome(raw: *anyopaque, result: f.music.MusicRuntime.LiveControlTickOutcomeV1) void {
        const self: *ColdPlayCut = @ptrCast(@alignCast(raw));
        if (!self.armed.load(.acquire) or !self.advanced.load(.acquire)) return;
        self.checkOutcome(result) catch |err| {
            self.failure = err;
            self.abort.store(true, .release);
            return;
        };
        self.count += 1;
        self.armed.store(false, .release);
        if (self.count == self.limit) {
            self.captured.store(true, .release);
            if (self.hold_last) self.wait(&self.release);
        }
    }
    fn checkOutcome(self: *ColdPlayCut, result: f.music.MusicRuntime.LiveControlTickOutcomeV1) !void {
        const deferred = result.cold_start_deferred orelse return error.MissingTypedColdStartDefer;
        try t.expect(result.stop_deferred == null and result.deferred == null);
        const owner = self.owner.?;
        try t.expectEqual(owner.tick, deferred.control_tick);
        try t.expectEqual(owner.control_frame, deferred.accepted_control_frame);
        try t.expectEqual(self.planned_frame.load(.acquire), deferred.prepare.start_frame);
        try t.expect(deferred.prepare.observed_horizon > deferred.prepare.start_frame);
        try t.expect(deferred.prepare.minimum_frame > deferred.prepare.start_frame);
        try t.expectEqual(owner.generation.?.solver.?.last_plan_id, deferred.plan_id);
        if (self.original_ticket) |ticket| try t.expectEqualDeep(ticket, deferred.ticket) else self.original_ticket = deferred.ticket;
        try self.inspect();
        try t.expectEqualDeep(self.group.?, deferred.group);
    }
    fn awaitCaptured(self: *ColdPlayCut) !void {
        for (0..observation_turns) |_| {
            if (self.abort.load(.acquire)) return error.ColdPlayCutAborted;
            if (self.captured.load(.acquire)) return;
            try pause();
        }
        return error.ColdPlayCutTimedOut;
    }
};

const Ending = enum { execute, close, loss };
fn runColdPlay(ending: Ending) !void {
    const bytes = try buildBank();
    defer a.free(bytes);
    const memory = try testMemory();
    var release_memory = true;
    errdefer if (release_memory) releaseMemory(memory) catch {};
    const cut = try a.create(ColdPlayCut);
    cut.* = .{ .limit = if (ending == .execute) 65 else 1, .hold_last = ending != .execute };
    var release_cut = true;
    defer if (release_cut) a.destroy(cut);
    var options = null_options;
    options.test_setup = .{ .context = cut, .call = ColdPlayCut.install };
    options.test_tick_outcome = .{ .context = cut, .call = ColdPlayCut.outcome };
    const host = try live.Host.createWithTestAllocator(memory, launch(bytes), options);
    var host_alive = true;
    errdefer {
        cut.abort.store(true, .release);
        if (host_alive and !cleanupOnFailure(host)) {
            release_cut = false;
            release_memory = false;
        }
    }
    var receipts: ReceiptLog = .{};
    receipts.track(try host.submit(host.identity(), .play));
    try cut.awaitCaptured();
    switch (ending) {
        .execute => {
            _ = try awaitExecution(host, &receipts, 0);
        },
        .close => try host.requestClose(host.identity().epoch),
        .loss => try host.testRequestLoss(),
    }
    cut.release.store(true, .release);
    // Normal completion requests Close; cancellation cases first await the
    // already requested Close or genuine loss-induced default Close.
    if (ending != .execute) _ = try awaitClosed(host);
    const status = try finish(host, &receipts);
    host_alive = false;
    try t.expect(!cut.abort.load(.acquire));
    if (cut.failure) |err| return err;
    try t.expectEqual(cut.limit, cut.count);
    try t.expect(cut.callback_thread.load(.acquire) != status.control_thread_id);
    try t.expect(cut.callback_thread.load(.acquire) != status.worker_thread_id);
    try t.expect(receipts.entries[0].accepted != null);
    try t.expectEqualDeep(cut.original_ticket.?, receipts.entries[0].accepted.?.ticket);
    try t.expectEqual(ending == .execute, receipts.executed(0));
    if (ending == .execute) {
        try t.expect(status.first_error == null);
        try t.expect(cut.last_tick > cut.first_tick);
    }
    release_memory = false;
    try releaseMemory(memory);
}

test "live cold Play retains one candidate through sixty-five real callback late prepares" {
    try runColdPlay(.execute);
}
test "live cold Play Close wins after a typed preblock defer" {
    try runColdPlay(.close);
}
test "live cold Play default loss retires an unpublished deferred candidate" {
    try runColdPlay(.loss);
}

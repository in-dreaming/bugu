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

test "live author immutable four-stem launch executes real null callbacks and Stop then joins" {
    const bytes = try buildBank();
    defer a.free(bytes);
    const memory = try testMemory();
    var free_memory_on_error = true;
    errdefer if (free_memory_on_error) releaseMemory(memory) catch {};
    const caller_copy = try a.dupe(u8, bytes);
    const input = launch(caller_copy);
    const host = live.Host.createWithTestAllocator(memory, input, null_options) catch |err| {
        a.free(caller_copy);
        return err;
    };
    var host_alive = true;
    errdefer {
        if (host_alive and !cleanupOnFailure(host)) free_memory_on_error = false;
    }
    // Release the caller's bytes before asynchronous provider/load preparation.
    @memset(caller_copy, 0);
    a.free(caller_copy);
    const id = host.identity();
    try t.expect(id.epoch != 0);
    try t.expectEqual(input.document_id, id.document_id);
    try t.expectEqual(input.revision, id.revision);
    try t.expectEqualDeep(input.draft_hash, id.draft_hash);
    try t.expectEqual(input.state, id.state);
    var artifact_hash: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &artifact_hash, .{});
    try t.expectEqualDeep(artifact_hash, id.artifact_hash);
    var stale = id;
    stale.epoch = 0;
    try t.expectError(error.InvalidEpoch, host.submit(stale, .play));
    try t.expectError(error.InvalidEpoch, host.requestClose(0));
    stale = id;
    stale.revision += 1;
    try t.expectError(error.IdentityMismatch, host.submit(stale, .play));
    try t.expectError(error.CleanupPending, host.join());
    try t.expectError(error.CleanupPending, host.destroy());
    var receipts: ReceiptLog = .{};
    receipts.track(try host.submit(id, .play));
    const playing = try awaitExecution(host, &receipts, 0);
    try t.expect(playing.play_executed);
    try t.expect(receipts.entries[0].accepted != null);
    try t.expect(playing.worker_calls > 0);
    try t.expect(playing.output != null);
    // UI polling is absent during this wait; callback and Control must progress.
    try std.Io.sleep(t.io, .fromMilliseconds(40), .awake);
    var progressed = false;
    for (0..observation_turns) |_| {
        if (host.readStatus()) |snapshot| {
            if (snapshot.value.callback_sequence > playing.callback_sequence) {
                progressed = true;
                break;
            }
        }
        try pause();
    }
    try t.expect(progressed);
    receipts.track(try host.submit(id, .stop));
    const stopped = try awaitExecution(host, &receipts, 1);
    try t.expect(stopped.stop_executed);
    try t.expect(receipts.entries[1].accepted != null);
    const closed = try finish(host, &receipts);
    host_alive = false;
    try t.expect(closed.provider.opened >= 4 and closed.provider.read_attempts > 0);
    try t.expect(closed.destroy_attempts > 0);
    try t.expect(closed.first_error == null);
    free_memory_on_error = false;
    try releaseMemory(memory);
}

test "live author stalled UI retains all command terminals while sticky Close bypasses full credits" {
    const bytes = try buildBank();
    defer a.free(bytes);
    const memory = try testMemory();
    var free_memory_on_error = true;
    errdefer if (free_memory_on_error) releaseMemory(memory) catch {};
    const host = try live.Host.createWithTestAllocator(memory, launch(bytes), null_options);
    errdefer {
        if (!cleanupOnFailure(host)) free_memory_on_error = false;
    }
    var receipts: ReceiptLog = .{};
    for (0..8) |_| receipts.track(try host.submit(host.identity(), .stop));
    try t.expectError(error.QueueFull, host.submit(host.identity(), .stop));
    // Permit Control to consume commands without UI consuming completions.
    try std.Io.sleep(t.io, .fromMilliseconds(40), .awake);
    try t.expectError(error.QueueFull, host.submit(host.identity(), .stop));
    try host.requestClose(host.identity().epoch);
    try host.requestClose(host.identity().epoch);
    const closed = try awaitClosed(host);
    try expectReleased(closed);
    try t.expectError(error.CleanupPending, host.destroy());
    try receipts.drain(host, false);
    try t.expect(receipts.allTerminal());
    // Merely consuming terminal events does not return their reservations.
    try host.acknowledgeClosed();
    try t.expectError(error.CleanupPending, host.destroy());
    for (receipts.entries[0..receipts.len]) |entry|
        try host.acknowledgeTerminal(entry.id);
    try host.destroy();
    free_memory_on_error = false;
    try releaseMemory(memory);
}

// The failed-start seam invokes the installed callback synchronously through
// existing DriverTest.renderThenFailStart. Only the healthy null-driver test
// above establishes callback progress on miniaudio's actual device thread.
test "live author open and callback-before-failed-start paths close without a fake stopped backend" {
    const bytes = try buildBank();
    defer a.free(bytes);
    const memory = try testMemory();
    var free_memory_on_error = true;
    errdefer if (free_memory_on_error) releaseMemory(memory) catch {};
    for ([_]@FieldType(live.Options, "test_fault"){ .open, .start_after_callback, .loss_after_start }) |fault| {
        var options = null_options;
        options.test_fault = fault;
        const host = try live.Host.createWithTestAllocator(memory, launch(bytes), options);
        errdefer {
            if (!cleanupOnFailure(host)) free_memory_on_error = false;
        }
        var receipts: ReceiptLog = .{};
        receipts.track(try host.submit(host.identity(), .play));
        const closed = try awaitClosed(host);
        try receipts.drain(host, true);
        try t.expect(receipts.allTerminal());
        try expectReleased(closed);
        try t.expect(closed.first_error != null);
        if (fault == .open) {
            try t.expectEqual(@as(u64, 0), closed.callback_sequence);
            try t.expect(!closed.play_executed);
        } else {
            if (fault == .start_after_callback) try t.expect(closed.callback_sequence > 0);
            try t.expect(closed.loss_observed and closed.loss_accepted);
        }
        try t.expectError(error.AdmissionClosed, host.submit(host.identity(), .play));
        try host.acknowledgeClosed();
        try host.destroy();
    }
    free_memory_on_error = false;
    try releaseMemory(memory);
}

test "live author partial source open and transient retirement errors retain custody until actual release" {
    const bytes = try buildBank();
    defer a.free(bytes);
    const memory = try testMemory();
    var free_memory_on_error = true;
    errdefer if (free_memory_on_error) releaseMemory(memory) catch {};
    // Real allocator refusal before owner admission; no fabricated error path.
    memory.requested_memory_limit = 0;
    try t.expectError(error.OutOfMemory, live.Host.createWithTestAllocator(memory, launch(bytes), null_options));
    try t.expectEqual(@as(usize, 0), memory.detectLeaks());
    memory.requested_memory_limit = std.math.maxInt(usize);
    for ([_]live.source.Fault{ .{ .fail_open_call = 2 }, .{ .fail_close_call = 1 } }) |fault| {
        var options = null_options;
        options.source_fault = fault;
        const host = try live.Host.createWithTestAllocator(memory, launch(bytes), options);
        var host_alive = true;
        errdefer {
            if (host_alive and !cleanupOnFailure(host)) free_memory_on_error = false;
        }
        var receipts: ReceiptLog = .{};
        receipts.track(try host.submit(host.identity(), .play));
        if (fault.fail_open_call == null) {
            _ = try awaitExecution(host, &receipts, 0);
        } else {
            _ = try awaitClosed(host);
        }
        const closed = try finish(host, &receipts);
        host_alive = false;
        try t.expect(closed.provider.opened > 0);
        if (fault.fail_open_call != null) {
            try t.expect(closed.load_failure != null);
            try t.expect(!closed.play_executed);
        } else {
            try t.expect(closed.provider.close_attempts > closed.provider.closed);
            try t.expect(closed.destroy_attempts > 0);
        }
    }
    free_memory_on_error = false;
    try releaseMemory(memory);
}

const stream = f.rt.streaming.stream;
const ReadObservation = stream.readiness_observation;
const RaceSite = enum { supply, readiness, background };
const RaceCut = enum { odd_sequence, frame_mismatch, sequence_changed, coherent_frontier, cancelled_source };
const RaceProbe = struct {
    site: RaceSite,
    cut: RaceCut,
    close_on_defer: bool = false,
    allow_next_tick: std.atomic.Value(bool) = .init(false),
    owner: ?*f.music.MusicRuntime = null, // Control-only after installation.
    armed: std.atomic.Value(bool) = .init(false),
    held: std.atomic.Value(bool) = .init(false),
    released: std.atomic.Value(bool) = .init(false),
    advance: std.atomic.Value(bool) = .init(false),
    advanced: std.atomic.Value(bool) = .init(false),
    abort: std.atomic.Value(bool) = .init(false),
    triggered: std.atomic.Value(bool) = .init(false),
    request_id: std.atomic.Value(u64) = .init(0),
    target_tick: std.atomic.Value(u64) = .init(0),
    progressed_tick: std.atomic.Value(u64) = .init(0),
    callback_thread: std.atomic.Value(u64) = .init(0),
    cancel_succeeded: std.atomic.Value(bool) = .init(false),
    captured: std.atomic.Value(bool) = .init(false),
    deferred: ?f.music.MusicRuntime.LiveTickDeferV1 = null,
    // Control writes the first actual availability read and the target outcome;
    // captured's release publishes these immutable copies to the test owner.
    availability_sequence_before: ?u64 = null,
    availability_frame: ?u64 = null,
    availability_sequence_after: ?u64 = null,
    accepted_frame: ?u64 = null,
    coherent_progress: bool = false,

    fn wait(self: *RaceProbe, comptime field: []const u8) bool {
        const started = std.Io.Clock.awake.now(t.io);
        while (!@field(self, field).load(.acquire)) {
            if (self.abort.load(.acquire)) return false;
            if (started.durationTo(std.Io.Clock.awake.now(t.io)).nanoseconds > 5 * std.time.ns_per_s) {
                self.abort.store(true, .release);
                self.released.store(true, .release);
                return false;
            }
            std.atomic.spinLoopHint();
        }
        return true;
    }
    fn install(raw: *anyopaque, owner: *f.music.MusicRuntime) void {
        const self: *RaceProbe = @ptrCast(@alignCast(raw));
        self.owner = owner;
        owner.test_tick_hook = .{ .context = self, .call = tick };
        const service = owner.owned_streaming.?;
        service.test_frontier_hook = .{ .context = self, .call = frontier };
        service.test_readiness_hook = .{ .context = self, .call = readiness };
        service.test_availability_hook = .{ .context = self, .call = availability };
    }
    fn tick(raw: *anyopaque, stage: f.music.MusicRuntime.TickStage) void {
        const self: *RaceProbe = @ptrCast(@alignCast(raw));
        if (stage == .before_music_publish) {
            self.released.store(true, .release);
            return;
        }
        const target: f.music.MusicRuntime.TickStage = switch (self.site) {
            .supply => .before_stream_supply,
            .readiness => .before_stream_readiness,
            .background => .before_background_supply,
        };
        if (stage != target) return;
        if (self.triggered.load(.acquire) and
            (self.cut != .sequence_changed or self.advance.load(.acquire))) return;
        const owner = self.owner.?;
        const request = if (self.site == .background) blk: {
            if (owner.state != .playing or owner.active_group == null) return;
            // The first collected entry may still retain Pending custody. Arm
            // only after the real initial group reaches the stable live path.
            if (owner.pending != null or owner.preparing != null or owner.device_stream_candidate != null) return;
            const origin = owner.device_stream_origin orelse return;
            if (origin.generation != owner.generation.?.runtime_generation or !origin.group.eql(owner.active_group.?)) return;
            break :blk owner.generation.?.director.?.last_request_id;
        } else (owner.preparing orelse return).intent.request_id;
        const prior_request = self.request_id.swap(request, .acq_rel);
        if (prior_request != 0 and prior_request != request) {
            self.abort.store(true, .release);
            return;
        }
        self.target_tick.store(owner.tick, .release);
        self.triggered.store(true, .release);
        self.released.store(false, .release);
        if (self.cut == .cancelled_source) {
            const bindings = owner.generation.?.entryBindings(request) catch {
                self.abort.store(true, .release);
                return;
            };
            if (bindings.len == 0) {
                self.abort.store(true, .release);
                return;
            }
            owner.owned_streaming.?.cancel(bindings[0].handle) catch {
                self.abort.store(true, .release);
                return;
            };
            self.cancel_succeeded.store(true, .release);
            return;
        }
        self.armed.store(true, .release);
        if (self.cut != .sequence_changed) _ = self.wait("held");
    }
    fn frontier(raw: *anyopaque, stage: ReadObservation.FrontierStage, _: u64) void {
        const self: *RaceProbe = @ptrCast(@alignCast(raw));
        if (!self.armed.load(.acquire) or self.abort.load(.acquire)) return;
        self.callback_thread.store(@intCast(std.Thread.getCurrentId()), .release);
        if (self.cut == .sequence_changed) {
            if (self.advance.load(.acquire) and stage == .after_even)
                self.advanced.store(true, .release);
            return;
        }
        const target: ReadObservation.FrontierStage = if (self.cut == .odd_sequence) .after_odd else .after_even;
        if (stage != target or self.held.swap(true, .acq_rel)) return;
        _ = self.wait("released");
    }
    fn outcome(raw: *anyopaque, value: f.music.MusicRuntime.LiveControlTickOutcomeV1) void {
        const self: *RaceProbe = @ptrCast(@alignCast(raw));
        if (self.captured.load(.acquire)) {
            const tick_number = self.owner.?.tick;
            if (tick_number > self.target_tick.load(.acquire)) self.progressed_tick.store(tick_number, .release);
            return;
        }
        if (self.cut == .coherent_frontier) {
            if (!self.triggered.load(.acquire) or self.owner.?.tick != self.target_tick.load(.acquire)) return;
            self.accepted_frame = self.owner.?.control_frame;
            self.coherent_progress = value.deferred == null and value.stop_deferred == null and value.cold_start_deferred == null;
            self.captured.store(true, .release);
            return;
        }
        const actual = value.deferred orelse return;
        if (actual.control_tick != self.target_tick.load(.acquire)) return;
        if (!std.mem.eql(u8, @tagName(actual.observation.reason), @tagName(self.cut))) return;
        const stage: @FieldType(f.music.MusicRuntime.LiveTickDeferV1, "stage") = switch (self.site) {
            .supply => .entry_supply,
            .readiness => .entry_readiness,
            .background => .background_supply,
        };
        if (actual.stage != stage) return;
        self.deferred = actual;
        self.captured.store(true, .release);
        if (self.close_on_defer) _ = self.wait("allow_next_tick");
    }
    fn crossFinalRead(self: *RaceProbe) void {
        if (!self.armed.load(.acquire) or self.cut != .sequence_changed or self.advance.swap(true, .acq_rel)) return;
        _ = self.wait("advanced");
    }
    fn readiness(raw: *anyopaque, stage: ReadObservation.ReadStage, _: u64) void {
        const self: *RaceProbe = @ptrCast(@alignCast(raw));
        if (self.site == .readiness and stage == .before_final_sequence) self.crossFinalRead();
    }
    fn availability(raw: *anyopaque, stage: stream.AvailabilityStage, value: u64) void {
        const self: *RaceProbe = @ptrCast(@alignCast(raw));
        if (self.cut == .coherent_frontier and self.armed.load(.acquire) and !self.captured.load(.acquire)) {
            // No after-the-fact frontier reread: capture the first actual
            // prefetch read while the callback is held after its even publish.
            switch (stage) {
                .after_sequence => if (self.availability_sequence_before == null) {
                    self.availability_sequence_before = value;
                },
                .after_frame => if (self.availability_frame == null) {
                    self.availability_frame = value;
                },
                .after_final_sequence => if (self.availability_sequence_after == null) {
                    self.availability_sequence_after = value;
                },
                else => {},
            }
        }
        if (self.site != .readiness and stage == .before_final_sequence) self.crossFinalRead();
    }
};

fn runLiveRace(bytes: []const u8, site: RaceSite, cut: RaceCut, close_on_defer: bool) !void {
    const memory = try testMemory();
    var release_memory = true;
    errdefer if (release_memory) releaseMemory(memory) catch {};
    const probe = try a.create(RaceProbe);
    probe.* = .{ .site = site, .cut = cut, .close_on_defer = close_on_defer };
    var release_probe = true;
    errdefer if (release_probe) a.destroy(probe);
    var options = null_options;
    options.test_setup = .{ .context = probe, .call = RaceProbe.install };
    options.test_tick_outcome = .{ .context = probe, .call = RaceProbe.outcome };
    const host = try live.Host.createWithTestAllocator(memory, launch(bytes), options);
    var host_alive = true;
    errdefer {
        probe.abort.store(true, .release);
        probe.released.store(true, .release);
        if (host_alive and !cleanupOnFailure(host)) {
            release_memory = false;
            release_probe = false;
        }
    }
    var receipts: ReceiptLog = .{};
    receipts.track(try host.submit(host.identity(), .play));
    if (close_on_defer) {
        for (0..observation_turns) |_| {
            if (probe.captured.load(.acquire) or probe.abort.load(.acquire)) break;
            try pause();
        }
        try t.expect(probe.captured.load(.acquire));
        try host.requestClose(host.identity().epoch);
        probe.allow_next_tick.store(true, .release);
        const closed = try awaitClosed(host);
        try receipts.drain(host, true);
        try t.expect(!probe.abort.load(.acquire));
        try t.expect(!closed.play_executed);
        try t.expect(receipts.allTerminal() and !receipts.executed(0));
        const terminal = receipts.entries[0].terminal orelse return error.MissingCancellationReceipt;
        try t.expectEqual(probe.request_id.load(.acquire), terminal.ticket.request_id);
    } else if (cut == .cancelled_source) {
        const closed = try awaitClosed(host);
        try receipts.drain(host, true);
        try t.expect(probe.triggered.load(.acquire));
        try t.expect(probe.cancel_succeeded.load(.acquire));
        try t.expect(!probe.abort.load(.acquire));
        try t.expectEqual(@as(anyerror, error.InvalidState), closed.first_error orelse return error.MissingFailureCause);
        try t.expect(!closed.play_executed);
        try t.expect(receipts.allTerminal());
        const terminal = receipts.entries[0].terminal orelse return error.MissingActualRejectedReceipt;
        try t.expect(terminal.event == .terminal and terminal.event.terminal == .rejected);
        try t.expectEqual(.invalid_state, terminal.event.terminal.rejected);
        try t.expectEqual(probe.request_id.load(.acquire), terminal.ticket.request_id);
    } else {
        const playing = try awaitExecution(host, &receipts, 0);
        for (0..observation_turns) |_| {
            if ((probe.captured.load(.acquire) and probe.progressed_tick.load(.acquire) > probe.target_tick.load(.acquire)) or probe.abort.load(.acquire)) break;
            try pause();
        }
        try t.expect(probe.triggered.load(.acquire));
        try t.expect(!probe.abort.load(.acquire));
        try t.expect(probe.captured.load(.acquire));
        if (site != .background) try t.expect(playing.live_tick_deferred > 0);
        try t.expect(probe.progressed_tick.load(.acquire) > probe.target_tick.load(.acquire));
        if (cut == .coherent_frontier) {
            try t.expect(probe.held.load(.acquire));
            try t.expect(probe.coherent_progress);
            try t.expect(probe.deferred == null);
            const sequence = probe.availability_sequence_before orelse return error.MissingAvailabilitySequence;
            try t.expectEqual(@as(u64, 0), sequence & 1);
            try t.expectEqual(sequence, probe.availability_sequence_after orelse return error.MissingFinalAvailabilitySequence);
            const observed_frame = probe.availability_frame orelse return error.MissingAvailabilityFrame;
            try t.expect(observed_frame > (probe.accepted_frame orelse return error.MissingAcceptedFrame));
        } else {
            const deferred = probe.deferred.?;
            try t.expectEqual(probe.target_tick.load(.acquire), deferred.control_tick);
            if (site == .background) {
                try t.expectEqual(.prefetch, deferred.observation.operation);
                try t.expect(deferred.observation.requested_frame == null);
                if (cut == .odd_sequence) try t.expectEqual(@as(u64, 1), deferred.observation.sequence_before.? & 1);
                if (cut == .sequence_changed) try t.expect(deferred.observation.sequence_before.? != deferred.observation.sequence_after.?);
            }
        }
        const terminal = receipts.entries[0].terminal.?;
        try t.expectEqual(probe.request_id.load(.acquire), terminal.ticket.request_id);
        try t.expect(probe.callback_thread.load(.acquire) != 0);
        try t.expect(probe.callback_thread.load(.acquire) != playing.control_thread_id);
        try t.expect(probe.callback_thread.load(.acquire) != playing.worker_thread_id);
        try t.expect(probe.callback_thread.load(.acquire) != @as(u64, @intCast(std.Thread.getCurrentId())));
        if (cut == .sequence_changed) try t.expect(probe.advanced.load(.acquire));
        // An accepted receipt, when present, must belong to that same ticket;
        // no earlier receipt is invented while entry preparation is deferred.
        if (receipts.entries[0].accepted) |accepted|
            try t.expectEqualDeep(accepted.ticket, terminal.ticket);
    }
    _ = try finish(host, &receipts);
    host_alive = false;
    release_probe = false;
    a.destroy(probe);
    release_memory = false;
    try releaseMemory(memory);
}

test "live author defers six genuine callback read cuts without replacing the original Play ticket" {
    const bytes = try buildBank();
    defer a.free(bytes);
    for ([_]RaceSite{ .supply, .readiness }) |site|
        for ([_]RaceCut{ .odd_sequence, .frame_mismatch, .sequence_changed }) |cut| {
            std.debug.print("live callback cut: site={s} reason={s}\n", .{ @tagName(site), @tagName(cut) });
            try runLiveRace(bytes, site, cut, false);
        };
    // Close after an observed deferred result, before any next Control tick.
    try runLiveRace(bytes, .supply, .frame_mismatch, true);
}

test "live active background supply uses a coherent newer frame and still defers overlapping reads" {
    const bytes = try buildBank();
    defer a.free(bytes);
    try runLiveRace(bytes, .background, .coherent_frontier, false);
    for ([_]RaceCut{ .odd_sequence, .sequence_changed }) |cut|
        try runLiveRace(bytes, .background, cut, false);
}

test "live author retains genuine cancelled-source InvalidState rejection and closes" {
    const bytes = try buildBank();
    defer a.free(bytes);
    try runLiveRace(bytes, .supply, .cancelled_source, false);
}

const StopRaceProbe = struct {
    owner: ?*f.music.MusicRuntime = null,
    close_on_defer: bool = false,
    allow_next_tick: std.atomic.Value(bool) = .init(false),
    armed: std.atomic.Value(bool) = .init(false),
    advanced: std.atomic.Value(bool) = .init(false),
    abort: std.atomic.Value(bool) = .init(false),
    captured: std.atomic.Value(bool) = .init(false),
    before_horizon: std.atomic.Value(u64) = .init(0),
    target_tick: std.atomic.Value(u64) = .init(0),
    later_tick: std.atomic.Value(u64) = .init(0),
    callback_thread: std.atomic.Value(u64) = .init(0),
    before_pending_leases: u32 = 0,
    after_pending_leases: u32 = 0,
    deferred: ?f.music.MusicRuntime.LiveStopDeferV1 = null,
    fn install(raw: *anyopaque, owner: *f.music.MusicRuntime) void {
        const self: *StopRaceProbe = @ptrCast(@alignCast(raw));
        self.owner = owner;
        owner.test_tick_hook = .{ .context = self, .call = tick };
        owner.owned_streaming.?.test_frontier_hook = .{ .context = self, .call = frontier };
    }
    fn tick(raw: *anyopaque, stage: f.music.MusicRuntime.TickStage) void {
        const self: *StopRaceProbe = @ptrCast(@alignCast(raw));
        if (stage != .before_operation_schedule_prepare or self.armed.load(.acquire)) return;
        const owner = self.owner.?;
        self.target_tick.store(owner.tick, .release);
        self.before_pending_leases = owner.generation.?.pending_plan_leases;
        self.before_horizon.store(owner.control.scheduled.commit_horizon.load(.acquire), .release);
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
    }
    fn frontier(raw: *anyopaque, stage: ReadObservation.FrontierStage, frame: u64) void {
        const self: *StopRaceProbe = @ptrCast(@alignCast(raw));
        if (stage != .after_runtime_frame or !self.armed.load(.acquire)) return;
        // Preserve the first callback that advances this exact prepare cut.
        // Later quiescent shutdown rendering can run on Control after device stop.
        if (self.advanced.load(.acquire)) return;
        if (frame <= self.before_horizon.load(.acquire)) return;
        self.callback_thread.store(@intCast(std.Thread.getCurrentId()), .release);
        self.advanced.store(true, .release);
    }
    fn outcome(raw: *anyopaque, actual: f.music.MusicRuntime.LiveControlTickOutcomeV1) void {
        const self: *StopRaceProbe = @ptrCast(@alignCast(raw));
        if (self.captured.load(.acquire)) {
            if (self.owner.?.tick > self.target_tick.load(.acquire)) self.later_tick.store(self.owner.?.tick, .release);
            return;
        }
        const deferred = actual.stop_deferred orelse return;
        if (deferred.control_tick != self.target_tick.load(.acquire)) return;
        self.after_pending_leases = self.owner.?.generation.?.pending_plan_leases;
        self.deferred = deferred;
        self.captured.store(true, .release);
        if (self.close_on_defer) {
            const began = std.Io.Clock.awake.now(t.io);
            while (!self.allow_next_tick.load(.acquire)) {
                if (self.abort.load(.acquire)) return;
                if (began.durationTo(std.Io.Clock.awake.now(t.io)).nanoseconds > 5 * std.time.ns_per_s) {
                    self.abort.store(true, .release);
                    return;
                }
                std.atomic.spinLoopHint();
            }
        }
    }
};

fn runLateStop(bytes: []const u8, close_on_defer: bool) !void {
    const memory = try testMemory();
    var release_memory = true;
    errdefer if (release_memory) releaseMemory(memory) catch {};
    const probe = try a.create(StopRaceProbe);
    probe.* = .{ .close_on_defer = close_on_defer };
    var release_probe = true;
    errdefer if (release_probe) a.destroy(probe);
    var options = null_options;
    options.test_setup = .{ .context = probe, .call = StopRaceProbe.install };
    options.test_tick_outcome = .{ .context = probe, .call = StopRaceProbe.outcome };
    const host = try live.Host.createWithTestAllocator(memory, launch(bytes), options);
    var host_alive = true;
    errdefer {
        probe.abort.store(true, .release);
        if (host_alive and !cleanupOnFailure(host)) {
            release_memory = false;
            release_probe = false;
        }
    }
    var receipts: ReceiptLog = .{};
    receipts.track(try host.submit(host.identity(), .play));
    _ = try awaitExecution(host, &receipts, 0);
    receipts.track(try host.submit(host.identity(), .stop));
    const stopped = if (close_on_defer) blk: {
        for (0..observation_turns) |_| {
            if (probe.captured.load(.acquire) or probe.abort.load(.acquire)) break;
            try pause();
        }
        try t.expect(probe.captured.load(.acquire));
        try host.requestClose(host.identity().epoch);
        probe.allow_next_tick.store(true, .release);
        const closed = try awaitClosed(host);
        try receipts.drain(host, true);
        try t.expect(receipts.allTerminal() and !receipts.executed(1));
        try t.expect(!closed.stop_executed);
        break :blk closed;
    } else try awaitExecution(host, &receipts, 1);
    try t.expect(!probe.abort.load(.acquire));
    try t.expect(probe.advanced.load(.acquire) and probe.captured.load(.acquire));
    if (!close_on_defer) try t.expect(probe.later_tick.load(.acquire) > probe.target_tick.load(.acquire));
    const deferred = probe.deferred.?;
    try t.expect(deferred.prepare.start_frame < deferred.prepare.minimum_frame);
    try t.expect(deferred.prepare.observed_horizon > probe.before_horizon.load(.acquire));
    try t.expectEqual(probe.after_pending_leases + 1, probe.before_pending_leases);
    try t.expectEqualDeep(deferred.ticket, receipts.entries[1].terminal.?.ticket);
    if (!close_on_defer) try t.expect(@intFromEnum(receipts.entries[1].terminal.?.event.terminal.executed.token.plan_id) > deferred.plan_id);
    try t.expect(receipts.entries[1].accepted != null);
    try t.expectEqualDeep(deferred.ticket, receipts.entries[1].accepted.?.ticket);
    try t.expect(probe.callback_thread.load(.acquire) != stopped.control_thread_id);
    try t.expect(probe.callback_thread.load(.acquire) != stopped.worker_thread_id);
    _ = try finish(host, &receipts);
    host_alive = false;
    release_probe = false;
    a.destroy(probe);
    release_memory = false;
    try releaseMemory(memory);
}

test "live author witnessed late Stop retains one ticket through retry or sticky Close" {
    const bytes = try buildBank();
    defer a.free(bytes);
    try runLateStop(bytes, false);
    try runLateStop(bytes, true);
}

// Actual independent Host dependency test. These bounded per-role probes test
// native call/lifetime binding; they are not a persisted semantic recording.
const HostRecording = @import("controlled_host_recording.zig");

const CaptureProbe = struct {
    const C = live.TestCapture;
    const rt = live.audio.runtime;
    const native_stream = rt.streaming.stream;
    const readiness = native_stream.readiness_observation;
    const witness = rt.readiness_witness;
    const scheduler = rt.scheduler;
    const trace = f.music.trace;
    const render_facts = rt.owned_render_facts;
    const Control = struct {
        recording: ?*HostRecording.Lane = null,
        record_operation: u64 = 0,
        query_key: readiness.QueryKey = .{},
        supply_handle: readiness.Handle = .{ .index = 0, .generation = 0 },
        supply_requested: ?u64 = null,
        supply_parent: u64 = 0,
        thread: ?std.Thread.Id = null,
        active: ?u64 = null,
        begins: u64 = 0,
        results: u64 = 0,
        ends: u64 = 0,
        ticks: u64 = 0,
        cleanup_ticks: u64 = 0,
        inputs: u64 = 0,
        accepted_tick: ?u64 = null,
        accepted_frames: [1025]u64 = undefined,
        accepted_frame_count: usize = 0,
        multi_frame_ticks: u64 = 0,
        first_multi_tick: ?u64 = null,
        first_multi_frames: [1025]u64 = undefined,
        first_multi_count: usize = 0,
        accepted: u64 = 0,
        queries: u64 = 0,
        supplies: u64 = 0,
        acquisitions: u64 = 0,
        reconciliations: u64 = 0,
        lifecycle: u64 = 0,
        source_finals: u64 = 0,
        publications: u64 = 0,
        birth_ready: bool = false,
        session: ?*C.Session = null,
        before_close: ?f.music.MusicRuntimeDrainStatusV1 = null,
        clean_stop_seen: std.atomic.Value(bool) = .init(false),
        empty_negatives: bool = false,
        empty_rejections: u8 = 0,
        issued: bool = false,
        destroyed: bool = false,
        joined: bool = false,
        bad: bool = false,
        ordinal: u64 = 0,
        query: readiness.QueryRead = .{},
        acquisition: witness.Acquisition = .{ .kind = .collect_frame },
        reconciliation: witness.Reconciliation = .{ .kind = .completion_pop },
        invalidation: scheduler.render_observation.InvalidationPublication = .{},
        supply: readiness.SupplyRead = .{ .kind = .prefetch },
        fn from(raw: *anyopaque) *Control {
            return @ptrCast(@alignCast(raw));
        }
        fn event(raw: *anyopaque, value: C.ControlEvent) void {
            const self = from(raw);
            if (value == .enter) {
                self.record_operation = value.enter.operation orelse 0;
                if (value.enter.call_id > HostRecording.max_calls) if (self.recording) |lane| lane.fail(.corpus_bound);
            }
            if (self.recording) |lane| lane.push(.control_event, self.record_operation, value);
            const thread = std.Thread.getCurrentId();
            if (self.thread) |old| {
                if (old != thread) self.bad = true;
            } else self.thread = thread;
            switch (value) {
                .enter => |entry| {
                    if (self.active != null) self.bad = true;
                    self.active = entry.call_id;
                    self.begins += 1;
                    if (entry.call == .tick) {
                        self.ticks += 1;
                        if (entry.call.tick.mode != .playback) self.cleanup_ticks += 1;
                    }
                },
                .result => |result| {
                    if (self.active != result.call_id) self.bad = true;
                    self.results += 1;
                    if (result.value == .load_status and result.value.load_status == .ready) self.birth_ready = true;
                    if (result.value == .drain_status and !self.clean_stop_seen.load(.monotonic) and cleanStop(result.value.drain_status)) {
                        self.before_close = result.value.drain_status;
                        self.clean_stop_seen.store(true, .release);
                    }
                },
                .end => |end| {
                    if (self.active != end.call_id) self.bad = true;
                    self.active = null;
                    self.record_operation = 0;
                    self.ends += 1;
                },
                .boundary => |boundary| {
                    if (boundary.phase == .issued) self.issued = true;
                    if (!boundary.owner_alive) {
                        self.destroyed = true;
                        if (boundary.control_torn_down != null or boundary.report == null) self.bad = true;
                        if (boundary.phase == .destroyed_empty and self.empty_negatives) self.emptyChecks();
                    }
                },
                .worker_joined => self.joined = true,
                else => {},
            }
        }
        // This copies an actual Control return. It is an observation gate for
        // this test, not an atomic proof of all cancellation/plan lifetimes.
        fn cleanStop(d: f.music.MusicRuntimeDrainStatusV1) bool {
            return !d.shutting_down and !d.unloading and d.queued_requests == 0 and d.active_producers == 0 and
                d.in_flight_requests == 0 and d.load_transactions == 0 and !d.worker_active and d.pending_plans == 0 and
                d.prepared_stream_windows == 0 and d.active_music_groups == 0 and d.retired_music_groups == 0 and
                d.live_instances == 0 and d.snapshot_readers == 0 and d.control_drained and d.preview_seek_transactions == 0 and
                d.resident_reload_transactions == 0 and d.resident_state_transactions == 0 and d.layer_controller_lifetimes == 0 and
                d.policy_request_slots == 0 and d.policy_occupied_slots == 0 and d.policy_retained_results == 0 and
                d.policy_physical_lifetimes == 0 and !d.policy_graph_retained and d.event_instances == 0 and d.event_terminal_credits == 0 and
                d.source_continuity_descriptors == 0 and !d.source_close_pending and d.borrowed_sound_leases == 0 and
                d.borrowed_sound_returns_pending == 0 and d.play_envelope_reservations == 0 and d.play_active_producers == 0;
        }
        fn rejectedEmpty(self: *Control, host: *live.Host) void {
            if (live.Host.TestCaptureTests.validateDestroyedEmpty(host)) |_| {
                self.bad = true;
            } else |err| {
                if (err != error.InvalidState) self.bad = true else self.empty_rejections += 1;
            }
        }
        fn emptyChecks(self: *Control) void {
            self.empty_negatives = false;
            const session = self.session.?;
            const host: *live.Host = @ptrCast(@alignCast(session.host.?));
            // The original free has occurred. Only surviving Control storage
            // and retained receipts are touched, on Control under its real ACK.
            live.Host.TestCaptureTests.validateDestroyedEmpty(host) catch {
                self.bad = true;
                return;
            };
            const report = session.finalization.actual_report.?;
            session.finalization.actual_report.?.live_instances +|= 1;
            self.rejectedEmpty(host);
            session.finalization.actual_report = report;
            const park = session.finalization.empty_receipt.?.park;
            session.finalization.empty_receipt.?.park.?.sequence +|= 1;
            self.rejectedEmpty(host);
            session.finalization.empty_receipt.?.park = park;
            const control = session.finalization.control.?;
            const hook = control.test_live_readiness_checkpoint_hook;
            control.test_live_readiness_checkpoint_hook = session.config.hooks.control_readiness;
            self.rejectedEmpty(host);
            control.test_live_readiness_checkpoint_hook = hook;
            const renderer = session.finalization.renderer.?;
            const render_hook = renderer.test_owned_render_facts;
            renderer.test_owned_render_facts = session.config.hooks.native.?.render_facts;
            self.rejectedEmpty(host);
            renderer.test_owned_render_facts = render_hook;
            live.Host.TestCaptureTests.validateDestroyedEmpty(host) catch {
                self.bad = true;
            };
        }
        fn queryBegin(raw: *anyopaque, key: readiness.QueryKey) ?*readiness.QueryRead {
            const self = from(raw);
            self.query_key = key;
            self.query = .{};
            self.queries += 1;
            return &self.query;
        }
        fn queryEnd(raw: *anyopaque, returned: ?*const trace.Input) void {
            const self = from(raw);
            if (self.recording) |lane| lane.push(.query, self.record_operation, .{ .key = self.query_key, .read = self.query, .returned = if (returned) |value| value.* else null });
        }
        fn acquireBegin(raw: *anyopaque, kind: witness.AcquisitionKind, handle: scheduler.Handle, cursor: u16) ?*witness.Acquisition {
            const self = from(raw);
            self.acquisitions += 1;
            self.acquisition = .{ .kind = kind, .handle = handle, .cursor_before = cursor, .cursor_after = cursor };
            return &self.acquisition;
        }
        fn acquireEnd(raw: *anyopaque) void {
            const self = from(raw);
            if (self.recording) |lane| lane.push(.acquisition, self.record_operation, self.acquisition);
        }
        fn reconcileBegin(raw: *anyopaque, kind: witness.ReconciliationKind) ?*witness.Reconciliation {
            const self = from(raw);
            self.reconciliations += 1;
            self.reconciliation = .{ .kind = kind };
            return &self.reconciliation;
        }
        fn next(raw: *anyopaque) u64 {
            const self = from(raw);
            self.ordinal += 1;
            return self.ordinal;
        }
        fn invalidationBegin(raw: *anyopaque) ?*scheduler.render_observation.InvalidationPublication {
            const self = from(raw);
            self.invalidation = .{};
            return &self.invalidation;
        }
        fn invalidationEnd(raw: *anyopaque) void {
            const self = from(raw);
            if (self.recording) |lane| lane.push(.invalidation, self.record_operation, self.invalidation);
        }
        fn supplyBegin(raw: *anyopaque, kind: readiness.SupplyKind, handle: rt.streaming.Handle, requested: ?u64, parent: u64) ?*readiness.SupplyRead {
            const self = from(raw);
            self.supplies += 1;
            self.supply_handle = handle;
            self.supply_requested = requested;
            self.supply_parent = parent;
            self.supply = .{ .kind = kind, .parent_attempt = parent };
            return &self.supply;
        }
        fn supplyFinish(raw: *anyopaque) u64 {
            const self = from(raw);
            const attempt = next(raw);
            if (self.recording) |lane| lane.push(.supply, self.record_operation, .{ .handle = self.supply_handle, .requested = self.supply_requested, .parent = self.supply_parent, .read = self.supply, .attempt = attempt });
            return attempt;
        }
        fn reconcileFinish(raw: *anyopaque) u64 {
            const self = from(raw);
            const attempt = next(raw);
            if (self.recording) |lane| lane.push(.reconciliation, self.record_operation, .{ .read = self.reconciliation, .attempt = attempt });
            return attempt;
        }
        fn throughput(raw: *anyopaque, value: readiness.ThroughputFold) void {
            const self = from(raw);
            if (self.recording) |lane| lane.push(.throughput, self.record_operation, value);
        }
        fn lifecycleFact(raw: *anyopaque, value: readiness.LifecycleRead) u64 {
            const self = from(raw);
            self.lifecycle += 1;
            const attempt = next(raw);
            if (self.recording) |lane| lane.push(.lifecycle, self.record_operation, .{ .read = value, .attempt = attempt });
            return attempt;
        }
        fn schedule(raw: *anyopaque, value: scheduler.ControlObservation) void {
            const self = from(raw);
            if (self.recording) |lane| lane.push(.scheduler_control, self.record_operation, value);
        }
        fn publication(raw: *anyopaque, value: scheduler.CausalPublication) void {
            const self = from(raw);
            self.publications += 1;
            if (self.recording) |lane| lane.push(.publication, self.record_operation, value);
        }
        fn sourceFinal(raw: *anyopaque, value: rt.GroupSourceFinal) void {
            const self = from(raw);
            self.source_finals += 1;
            if (value.published) self.bad = true;
            if (self.recording) |lane| lane.push(.source_final, self.record_operation, value);
        }
        fn acceptance(raw: *anyopaque, value: *const native_stream.LiveAcceptanceAttemptV1, effective: u64) void {
            const self = from(raw);
            self.accepted += 1;
            if (self.recording) |lane| lane.push(.acceptance, self.record_operation, .{ .attempt = value.*, .effective_frame = effective });
        }
        fn tickEvent(raw: *anyopaque, value: rt.ControlRuntime.LiveTickEventV1) void {
            const self = from(raw);
            switch (value) {
                .begin => |begin| {
                    self.accepted_tick = begin.tick;
                    self.accepted_frame_count = 0;
                },
                .end => {
                    if (self.accepted_frame_count >= 2) {
                        self.multi_frame_ticks += 1;
                        if (self.first_multi_tick == null) {
                            self.first_multi_tick = self.accepted_tick;
                            self.first_multi_count = self.accepted_frame_count;
                            @memcpy(self.first_multi_frames[0..self.first_multi_count], self.accepted_frames[0..self.first_multi_count]);
                        }
                    }
                    self.accepted_tick = null;
                },
                else => {},
            }
            if (self.recording) |lane| lane.push(.tick_event, self.record_operation, value);
        }
        fn frontier(raw: *anyopaque, phase: rt.ControlRuntime.TickPhaseV1, observed: u64, effective: u64) void {
            const self = from(raw);
            if (self.recording) |lane| lane.push(.frontier, self.record_operation, .{ .phase = phase, .observed = observed, .effective = effective });
        }
        fn input(raw: *anyopaque, value: trace.Input) void {
            const self = from(raw);
            self.inputs += 1;
            if (value.payload == .worker) {
                if (self.accepted_tick != value.position.control_tick) self.bad = true;
                const frame = value.position.accepted_control_frame;
                if (self.accepted_frame_count == 0 or self.accepted_frames[self.accepted_frame_count - 1] != frame) {
                    if (self.accepted_frame_count == self.accepted_frames.len) {
                        self.bad = true;
                        if (self.recording) |lane| lane.fail(.payload_bound);
                    } else {
                        if (self.accepted_frame_count != 0 and frame < self.accepted_frames[self.accepted_frame_count - 1]) self.bad = true;
                        self.accepted_frames[self.accepted_frame_count] = frame;
                        self.accepted_frame_count += 1;
                    }
                }
            }
            if (self.recording) |lane| lane.push(.input, self.record_operation, value);
        }
        fn acceptanceHook(raw: *anyopaque, stage: native_stream.AcceptanceStage, index: usize) void {
            const self = from(raw);
            if (self.recording) |lane| lane.push(.acceptance_hook, self.record_operation, .{ .stage = stage, .index = index });
        }
        fn readinessCheckpoint(raw: *anyopaque, value: rt.CausalReplayPoint) void {
            const self = from(raw);
            if (self.recording) |lane| lane.push(.readiness_checkpoint, self.record_operation, value);
        }
    };
    const Worker = struct {
        recording: ?*HostRecording.Lane = null,
        record_operation: u64 = 0,
        thread: ?std.Thread.Id = null,
        active: ?u64 = null,
        begins: u64 = 0,
        ends: u64 = 0,
        results: u64 = 0,
        facts: u64 = 0,
        clocks: u64 = 0,
        acknowledgments: u64 = 0,
        birth: ?C.Binding.ServiceBirth = null,
        session: ?*C.Session = null,
        enter_rejections: u64 = 0,
        bad: bool = false,
        fn from(raw: *anyopaque) *Worker {
            return @ptrCast(@alignCast(raw));
        }
        fn event(raw: *anyopaque, value: C.WorkerEvent) void {
            const self = from(raw);
            if (value == .enter) self.record_operation = value.enter.operation;
            if (self.recording) |lane| lane.push(.worker_event, self.record_operation, value);
            const thread = std.Thread.getCurrentId();
            if (self.thread) |old| {
                if (old != thread) self.bad = true;
            } else self.thread = thread;
            switch (value) {
                .enter => |entry| {
                    if (self.active != null) self.bad = true;
                    self.active = entry.operation;
                    self.begins += 1;
                    if (self.enter_rejections == 0) {
                        const owner = self.session.?.owner.?;
                        const before_thread = owner.worker_thread;
                        const before_failure = owner.worker_failure.load(.acquire);
                        const before_guard = owner.worker_guard.load(.acquire);
                        if (owner.workerOneLiveV1()) |_| {
                            self.bad = true;
                        } else |err| {
                            if (err != error.InvalidState) self.bad = true else self.enter_rejections += 1;
                        }
                        if (owner.worker_thread != before_thread or owner.worker_failure.load(.acquire) != before_failure or
                            owner.worker_guard.load(.acquire) != before_guard) self.bad = true;
                    }
                },
                .result => |result| {
                    if (self.active != result.operation) self.bad = true;
                    self.results += 1;
                },
                .end => |end| {
                    if (self.active != end.operation or self.results != self.begins) self.bad = true;
                    self.active = null;
                    self.record_operation = 0;
                    self.ends += 1;
                },
                .gate => |gate| if (gate.value == .acknowledgment) {
                    if (self.active != null or self.ends != self.results) self.bad = true;
                    self.acknowledgments += 1;
                },
                .rejected_entry => self.bad = true,
                else => {},
            }
        }
        fn birthFact(raw: *anyopaque, value: C.Binding.ServiceBirth) void {
            const self = from(raw);
            if (self.birth != null or self.active != value.worker_operation or value.next_job != 1 or value.next_generation != 1) self.bad = true;
            self.birth = value;
            if (self.recording) |lane| lane.push(.birth, self.record_operation, value);
        }
        fn fact(raw: *anyopaque, value: native_stream.WorkerFact) void {
            const self = from(raw);
            self.facts += 1;
            if (self.recording) |lane| lane.push(.worker_fact, self.record_operation, value);
        }
        fn clock(raw: *anyopaque, stage: native_stream.WorkerClockStage, job: u64, sample: native_stream.OfflineClockSample) void {
            const self = from(raw);
            self.clocks += 1;
            if (self.recording) |lane| lane.push(.raw_clock, self.record_operation, .{ .stage = stage, .job = job, .sample = sample });
        }
    };
    const Render = struct {
        const Failure = enum { outer_enter, callback_thread, callback_identity, callback_return, cleanup_identity, outer_end, outside_span, call_begin, call_end, replay_gate, stream_attempt, span_begin_order, span_scope, group_scope, stop_entry, layer_scope, span_end_order, missing_end_group, end_identity, consumed_delta, loop_shape, cursor_progress, missing_terminal, terminal_boundary, unexpected_end_group };
        recording: ?*HostRecording.Lane = null,
        record_operation: u64 = 0,
        first_bad: ?Failure = null,
        gate_modes: [3]u64 = @splat(0), // actual absent/live/replay counts
        callback_thread: ?std.Thread.Id = null,
        cleanup_thread: ?std.Thread.Id = null,
        active: ?u64 = null,
        begins: u64 = 0,
        ends: u64 = 0,
        callbacks: u64 = 0,
        admissions: u64 = 0,
        discarded: u64 = 0,
        terminal: ?rt.music_group.Terminal = null,
        fact_calls: u64 = 0,
        fact_ends: u64 = 0,
        gates: u64 = 0,
        gate_ends: u64 = 0,
        frontiers: u64 = 0,
        attempts: u64 = 0,
        scans: u64 = 0,
        polls: u64 = 0,
        resources: [3]u64 = @splat(0),
        spans: u64 = 0,
        span_ends: u64 = 0,
        active_span: bool = false,
        span_begin: render_facts.SpanBegin = undefined,
        span_end: render_facts.SpanEnd = undefined,
        four_layer_spans: u64 = 0,
        stop_ramp_frames: u64 = 0,
        stop_ramp_started: bool = false,
        stopped_span: bool = false,
        bad: bool = false,
        submitted_frames: std.atomic.Value(u64) = .init(0),
        nonzero: bool = false,
        fn fail(self: *Render, reason: Failure) void {
            self.bad = true;
            if (self.first_bad == null) self.first_bad = reason;
        }
        fn requireHealthy(self: *const Render) !void {
            try t.expectEqual(@as(?Failure, null), self.first_bad);
            try t.expect(!self.bad);
        }
        fn requireLive(self: *const Render) !void {
            try self.requireHealthy();
            try t.expect(self.gates != 0);
            try t.expectEqual(@as(u64, 0), self.gate_modes[@intFromEnum(rt.render_causal_witness.StreamMode.absent)]);
            try t.expectEqual(self.gates, self.gate_modes[@intFromEnum(rt.render_causal_witness.StreamMode.live)]);
        }
        fn requireEmpty(self: *const Render) !void {
            try self.requireHealthy();
            try t.expect(self.gates != 0 and self.spans != 0 and self.fact_calls != 0);
            try t.expectEqual(self.gates, self.gate_modes[@intFromEnum(rt.render_causal_witness.StreamMode.absent)]);
            try t.expectEqual(@as(u64, 0), self.gate_modes[@intFromEnum(rt.render_causal_witness.StreamMode.live)]);
            try t.expectEqual(self.fact_calls, self.fact_ends);
            try t.expectEqual(self.gates, self.gate_ends);
            try t.expectEqual(self.spans, self.span_ends);
            try t.expectEqual(@as(u64, 0), self.four_layer_spans);
            try t.expectEqual(@as(u64, 0), self.frontiers);
            try t.expectEqual(@as(u64, 0), self.attempts);
            for (self.resources) |count| try t.expectEqual(@as(u64, 0), count);
            try t.expect(self.terminal == null and !self.stop_ramp_started and self.stop_ramp_frames == 0);
            try t.expect(self.callbacks == 0 and !self.nonzero and self.submitted_frames.load(.acquire) == 0);
            try t.expect(self.cleanup_thread != null and self.discarded != 0);
        }

        fn from(raw: *anyopaque) *Render {
            return @ptrCast(@alignCast(raw));
        }
        fn event(raw: *anyopaque, value: C.RenderEvent) void {
            const self = from(raw);
            if (value == .enter) self.record_operation = value.enter.operation;
            if (value != .cleanup_pcm) if (self.recording) |lane| lane.push(.render_event, self.record_operation, value);
            switch (value) {
                .enter => |entry| {
                    if (self.active != null) self.fail(.outer_enter);
                    self.active = entry.operation;
                    self.begins += 1;
                    if (entry.source == .callback) {
                        const thread = std.Thread.getCurrentId();
                        if (self.callback_thread) |old| {
                            if (old != thread) self.fail(.callback_thread);
                        } else self.callback_thread = thread;
                        self.callbacks += 1;
                        if (self.callbacks > HostRecording.max_callbacks) if (self.recording) |lane| lane.fail(.corpus_bound);
                    } else self.cleanup_thread = std.Thread.getCurrentId();
                },
                .callback => |callback| {
                    if (self.active != callback.operation) self.fail(.callback_identity);
                    if (callback.value == .returned and callback.value.returned.kind != .completed) self.fail(.callback_return);
                },
                .cleanup_pcm => |shutdown_pcm| {
                    if (self.active != shutdown_pcm.operation) self.fail(.cleanup_identity);
                    self.discarded += shutdown_pcm.samples.len / shutdown_pcm.channels;
                    if (self.recording) |lane| lane.pcm(.discarded_pcm, self.record_operation, shutdown_pcm.epoch, shutdown_pcm.first_frame, shutdown_pcm.channels, shutdown_pcm.samples);
                },
                .end => |end| {
                    if (self.active != end.operation) self.fail(.outer_end);
                    self.active = null;
                    self.record_operation = 0;
                    self.ends += 1;
                },
            }
        }
        fn pcm(raw: *anyopaque, epoch: u64, first_frame: u64, channels: u16, samples: []const f32) void {
            const self = from(raw);
            for (samples) |value| if (value != 0) {
                self.nonzero = true;
                break;
            };
            _ = self.submitted_frames.fetchAdd(samples.len / channels, .release);
            if (self.recording) |lane| lane.pcm(.submitted_pcm, self.record_operation, epoch, first_frame, channels, samples);
        }
        fn admission(raw: *anyopaque, value: rt.RuntimeRenderer.TestRenderAdmission) void {
            const self = from(raw);
            self.admissions += 1;
            if (self.recording) |lane| lane.push(.admission, self.record_operation, value);
        }
        fn progress(raw: *anyopaque, value: scheduler.CausalProgress) void {
            const self = from(raw);
            if (self.recording) |lane| lane.push(.progress, self.record_operation, value);
        }
        fn terminalFact(raw: *anyopaque, value: rt.music_group.Terminal) void {
            const self = from(raw);
            self.terminal = value;
            if (self.recording) |lane| lane.push(.terminal, self.record_operation, value);
        }
        fn nativeFact(raw: *anyopaque, event_value: *const render_facts.Event) void {
            const self = from(raw);
            if (self.recording) |lane| lane.push(.render_fact, self.record_operation, event_value.*);
            if (self.active == null) self.fail(.outside_span);
            switch (event_value.*) {
                .call_begin => |value| {
                    self.fact_calls += 1;
                    if (!value.valid or !value.observable or value.frame == null) self.fail(.call_begin);
                },
                .call_end => |value| {
                    self.fact_ends += 1;
                    if (!value.completed or value.err != null or value.frame == null or self.active_span) self.fail(.call_end);
                },
                .gate_begin => |value| {
                    self.gates += 1;
                    self.gate_modes[@intFromEnum(value.mode)] += 1;
                    if (value.mode == .replay) self.fail(.replay_gate);
                },
                .gate_end => {
                    self.gate_ends += 1;
                },
                .frontier => {
                    self.frontiers += 1;
                },
                .stream_attempt => |value| {
                    self.attempts += 1;
                    if (value.err != null) self.fail(.stream_attempt);
                },
                .scan_chunk => {
                    self.scans += 1;
                },
                .invalidation_poll => {
                    self.polls += 1;
                },
                .resource => |value| {
                    self.resources[@intFromEnum(value.kind)] += 1;
                },
                // Retained in the full recorder. This source fixture does not
                // promote the aggregate shutdown flag to per-acquire evidence.
                .shutdown_pass, .invalidation_result => {},
            }
        }
        fn reserveSpanBegin(raw: *anyopaque) ?*render_facts.SpanBegin {
            const self = from(raw);
            if (self.active == null or self.active_span) self.fail(.span_begin_order);
            return &self.span_begin;
        }
        fn finishSpanBegin(raw: *anyopaque, value: *const render_facts.SpanBegin) void {
            const self = from(raw);
            if (self.recording) |lane| lane.push(.span_begin, self.record_operation, value.*);
            self.active_span = true;
            self.spans += 1;
            if (value.active_groups > 1 or value.individual_voices != 0 or value.graph or value.graph_binding or value.graph_programs) self.fail(.span_scope);
            if (value.selected) |selected| {
                self.four_layer_spans += 1;
                if (value.active_groups != 1 or selected.control == null or selected.state.layer_count != 4 or selected.layers == null or
                    selected.policy_managed or selected.emergency or selected.state.paused or selected.state.degraded or selected.state.optional_dropped != 0 or
                    selected.state.source_incarnation != 1 or selected.state.mutation_epoch != 1 or selected.state.virtualized != 0 or selected.state.realized != 0 or
                    selected.state.dropped != 0 or selected.state.stolen != 0) self.fail(.group_scope);
                if (selected.state.state == .releasing and !self.stop_ramp_started) {
                    self.stop_ramp_started = true;
                    if (selected.state.ramp_remaining != scheduler.default_profile.emergency_ramp_frames or
                        selected.state.curve != .linear or @as(f32, @bitCast(selected.state.gains.current)) <= 0) self.fail(.stop_entry);
                }
                if (selected.layers) |layers| for (layers, 0..) |layer, ordinal| {
                    if (layer.ordinal != ordinal or layer.source == null or layer.ring == null or !layer.required or layer.initial_state != .real or
                        layer.state != .real or layer.source_override or layer.continuity_source or layer.automation or !layer.ring.?.gated or
                        layer.source.?.channels != selected.input_layout.count or layer.ring.?.channels != selected.input_layout.count or
                        layer.source.?.stream_generation != layer.ring.?.generation) self.fail(.layer_scope);
                };
            } else if (value.active_groups != 0) self.fail(.span_scope);
        }
        fn reserveSpanEnd(raw: *anyopaque) ?*render_facts.SpanEnd {
            return &from(raw).span_end;
        }
        fn finishSpanEnd(raw: *anyopaque, value: *const render_facts.SpanEnd) void {
            const self = from(raw);
            if (self.recording) |lane| lane.push(.span_end, self.record_operation, value.*);
            const begin = &self.span_begin;
            if (!self.active_span or !std.meta.eql(begin.at, value.at) or begin.end_frame != value.end_frame) self.fail(.span_end_order);
            self.active_span = false;
            self.span_ends += 1;
            if (begin.selected) |selected| {
                const actual = value.selected orelse {
                    self.fail(.missing_end_group);
                    return;
                };
                if (!actual.render.eql(selected.state.render) or value.layers == null or selected.layers == null) {
                    self.fail(.end_identity);
                    return;
                }
                // Whole-required-set consumption, including zero-amplitude
                // releasing frames. Last ramp frame consumes BEFORE terminal.
                const frames = begin.end_frame - begin.at.frame;
                const expected = if (selected.state.state == .releasing) @min(frames, selected.state.ramp_remaining) else frames;
                for (selected.layers.?, value.layers.?) |before, after| {
                    if (before.ring == null or after.consumed == null or after.consumed.? < before.ring.?.consumed or
                        after.consumed.? - before.ring.?.consumed != expected or after.sample_reads != before.sample_reads +| expected) self.fail(.consumed_delta);
                }
                var cursor = selected.state.cursor;
                var epoch = selected.state.loop_epoch;
                if (selected.state.loop) |loop| {
                    if (loop.start >= loop.end or cursor >= loop.end) {
                        self.fail(.loop_shape);
                        return;
                    }
                    const first = loop.end - cursor;
                    if (expected < first) cursor += expected else {
                        const remaining = expected - first;
                        const length = loop.end - loop.start;
                        cursor = loop.start + remaining % length;
                        epoch = epoch +| 1 +| (remaining / length);
                    }
                } else cursor += expected;
                if (actual.cursor != cursor or actual.loop_epoch != epoch or
                    actual.rendered_frames != selected.state.rendered_frames +| expected or actual.timeline_frames != selected.state.timeline_frames +| expected) self.fail(.cursor_progress);
                if (selected.state.state == .releasing) {
                    self.stop_ramp_frames += expected;
                    if (actual.state == .finished) {
                        const terminal = self.terminal orelse {
                            self.fail(.missing_terminal);
                            return;
                        };
                        if (actual.ramp_remaining != 0 or !actual.terminal_published or actual.terminal_reason != .stopped or
                            actual.last_sample_frame == null or actual.last_sample_frame.? + 1 != begin.at.frame + expected or
                            terminal.boundary_frame != begin.at.frame + expected or selected.control == null or !terminal.group.eql(selected.control.?)) self.fail(.terminal_boundary);
                        self.stopped_span = true;
                    }
                }
            } else if (value.selected != null) self.fail(.unexpected_end_group);
        }
    };
    corpus: ?*HostRecording.Corpus = null,
    session: C.Session = .{},
    control: Control = .{},
    worker: Worker = .{},
    render: Render = .{},
    clock: C.Binding.JoinedClock = .{},
    c: C.order.Storage(65536) = .{},
    w: C.order.Storage(65536) = .{},
    r: C.order.Storage(65536) = .{},
    consumed: [3]u64 = @splat(0), // UI/consumer only
    fn inertCheckpoint(_: *anyopaque, _: native_stream.OfflineCheckpoint) void {}
    fn init(self: *CaptureProbe) !void {
        self.* = .{};
        self.control.session = &self.session;
        self.worker.session = &self.session;
        try self.c.initInPlace(.control);
        try self.w.initInPlace(.worker);
        try self.r.initInPlace(.render);
        try self.clock.init(&self.worker, null);
        try self.session.init(.{
            .roles = .{ .control = &self.c.collector, .worker = &self.w.collector, .render = &self.r.collector },
            .hooks = .{
                .checkpoint = .{ .context = self, .call = inertCheckpoint },
                .acceptance = .{ .context = &self.control, .call = Control.acceptanceHook },
                .worker_clock = .{ .context = &self.worker, .observe = Worker.clock, .joined = &self.clock },
                .control_readiness = .{ .context = &self.control, .checkpoint = Control.readinessCheckpoint },
                .native = .{
                    .render_facts = .{ .context = &self.render, .emit = Render.nativeFact, .reserve_span_begin = Render.reserveSpanBegin, .finish_span_begin = Render.finishSpanBegin, .reserve_span_end = Render.reserveSpanEnd, .finish_span_end = Render.finishSpanEnd },
                    .birth = .{ .context = &self.worker, .emit = Worker.birthFact },
                    .worker = .{ .context = &self.worker, .emit = Worker.fact },
                    .supply = .{ .context = &self.control, .begin = Control.supplyBegin, .finish = Control.supplyFinish, .throughput = Control.throughput },
                    .lifecycle = .{ .context = &self.control, .emit = Control.lifecycleFact },
                    .scheduler_control = .{ .context = &self.control, .emit = Control.schedule },
                    .publication = .{ .context = &self.control, .emit = Control.publication },
                    .progress = .{ .context = &self.render, .emit = Render.progress },
                    .terminal = .{ .context = &self.render, .emit = Render.terminalFact },
                    .source_final = .{ .context = &self.control, .emit = Control.sourceFinal },
                    .admission = .{ .context = &self.render, .call = Render.admission },
                    .control_facts = .{ .context = &self.control, .begin_query = Control.queryBegin, .finish_query = Control.queryEnd, .begin_acquisition = Control.acquireBegin, .finish_acquisition = Control.acquireEnd, .begin_reconciliation = Control.reconcileBegin, .finish_reconciliation = Control.reconcileFinish, .begin_invalidation = Control.invalidationBegin, .finish_invalidation = Control.invalidationEnd },
                },
            },
            .control = .{ .context = &self.control, .emit = Control.event },
            .worker = .{ .context = &self.worker, .emit = Worker.event },
            .render = .{ .context = &self.render, .emit = Render.event },
            .tick = .{ .context = &self.control, .emit = Control.acceptance, .frontier = Control.frontier, .event = Control.tickEvent, .input = Control.input },
            .pcm = .{ .context = &self.render, .call = Render.pcm },
        });
    }
    fn attachRecording(self: *CaptureProbe, corpus: *HostRecording.Corpus) void {
        self.corpus = corpus;
        self.control.recording = &corpus.lanes[0];
        self.worker.recording = &corpus.lanes[1];
        self.render.recording = &corpus.lanes[2];
    }
    fn roles(self: *CaptureProbe) C.order.Roles {
        return .{ .control = &self.c.collector, .worker = &self.w.collector, .render = &self.r.collector };
    }
    fn hasBacklog(self: *CaptureProbe) bool {
        return if (self.corpus) |corpus| corpus.hasBacklog(self.roles()) else false;
    }
    fn drain(self: *CaptureProbe) void {
        if (self.corpus) |corpus| {
            corpus.drain(self.roles());
            for (&corpus.writers, 0..) |*writer, index| self.consumed[index] = writer.stats.native_records;
            return;
        }
        inline for (.{ &self.c.collector, &self.w.collector, &self.r.collector }, 0..) |lane, index|
            while (lane.pop()) |_| {
                self.consumed[index] += 1;
            };
    }
};

fn finishCaptured(host: *live.Host, receipts: *ReceiptLog, probe: *CaptureProbe) !live.Status {
    try host.requestClose(host.identity().epoch);
    for (0..observation_turns) |_| {
        probe.drain();
        try receipts.drain(host, true);
        if (host.isClosed()) {
            host.join() catch |err| switch (err) {
                error.CleanupPending => {
                    if (!probe.hasBacklog()) try pause();
                    continue;
                },
            };
            const status = (host.readStatus() orelse return error.MissingClosedStatus).value;
            try expectReleased(status);
            try t.expect(receipts.allTerminal());
            try host.acknowledgeClosed();
            try host.destroy();
            probe.drain();
            return status;
        }
        if (!probe.hasBacklog()) try pause();
    }
    return error.CapturedCloseObservationTimedOut;
}

test "private actual Host binds independent roles through four-stem Play Stop and sealed joins" {
    const bytes = try buildBank();
    defer a.free(bytes);
    const probe = try a.create(CaptureProbe);
    var probe_releasable = true;
    defer if (probe_releasable) a.destroy(probe);
    try probe.init();
    var directory = t.tmpDir(.{});
    defer directory.cleanup();
    const corpus = try a.create(HostRecording.Corpus);
    var corpus_releasable = true;
    defer if (corpus_releasable) {
        corpus.close();
        a.destroy(corpus);
    };
    try corpus.init(directory.dir, bytes);
    probe.attachRecording(corpus);
    const memory = try testMemory();
    var memory_releasable = true;
    defer if (memory_releasable) releaseMemory(memory) catch @panic("captured Host allocator retained");
    var options = null_options;
    options.test_capture = &probe.session;
    const host = try live.Host.createWithTestAllocator(memory, launch(bytes), options);
    var alive = true;
    errdefer if (alive and !cleanupOnFailure(host)) {
        probe_releasable = false;
        corpus_releasable = false;
        memory_releasable = false;
    };
    var receipts: ReceiptLog = .{};
    receipts.track(try host.submit(host.identity(), .play));
    var played_frames: ?u64 = null;
    var stop_sent = false;
    var settled = false;
    for (0..observation_turns) |_| {
        probe.drain();
        try receipts.drain(host, true);
        if (host.readStatus()) |snapshot| {
            if (snapshot.value.first_error) |err| return err;
            if (snapshot.value.play_executed and receipts.executed(0) and played_frames == null)
                played_frames = probe.render.submitted_frames.load(.acquire);
            if (played_frames) |first| if (!stop_sent and probe.render.submitted_frames.load(.acquire) >= first + 32_768) {
                receipts.track(try host.submit(host.identity(), .stop));
                stop_sent = true;
            };
            if (stop_sent and receipts.executed(1) and snapshot.value.phase == .stopped and probe.control.clean_stop_seen.load(.acquire)) {
                settled = true;
                break;
            }
        }
        if (!probe.hasBacklog()) try pause();
    }
    try t.expect(settled);
    try t.expect(CaptureProbe.Control.cleanStop(probe.control.before_close.?));
    const status = try finishCaptured(host, &receipts, probe);
    alive = false;
    try t.expect(status.first_error == null and probe.session.committed and !probe.session.owner_alive and probe.session.host == null);
    try t.expectEqual(.destroyed, probe.session.finalization.phase.load(.acquire));
    try t.expect(probe.session.bootstrap.native_ended and probe.session.engine_borrows_ended);
    try t.expect(!probe.control.bad);
    try t.expect(!probe.worker.bad);
    try probe.render.requireLive();
    try t.expectEqual(probe.control.begins, probe.control.ends);
    try t.expectEqual(probe.control.results, probe.control.ends);
    try t.expectEqual(probe.worker.begins, probe.worker.ends);
    try t.expectEqual(probe.worker.results, probe.worker.ends);
    try t.expectEqual(probe.render.begins, probe.render.ends);
    try t.expect(probe.control.birth_ready and probe.control.issued and probe.control.destroyed and probe.control.joined);
    try t.expect(probe.control.queries != 0 and probe.control.supplies != 0 and probe.control.inputs != 0 and probe.control.accepted != 0);
    try t.expect(probe.control.acquisitions != 0 and probe.control.reconciliations != 0 and probe.control.source_finals != 0);
    try t.expectEqual(@as(u64, 1), probe.worker.enter_rejections);
    try t.expect(probe.worker.birth != null and probe.worker.facts != 0 and probe.worker.clocks != 0 and probe.worker.acknowledgments != 0);
    try t.expect(probe.render.callbacks != 0 and probe.render.admissions != 0 and probe.render.nonzero and probe.render.discarded != 0);
    try t.expect(probe.render.terminal != null and probe.render.terminal.?.reason == .stopped);
    try t.expectEqual(probe.render.fact_calls, probe.render.fact_ends);
    try t.expectEqual(probe.render.gates, probe.render.gate_ends);
    try t.expectEqual(probe.render.spans, probe.render.span_ends);
    try t.expect(probe.render.four_layer_spans != 0 and probe.render.stopped_span);
    // Host submits .stop=.emergency_ramp; prepareOperation's actual group_stop
    // uses this profile value. Span partitioning never supplies the duration.
    try t.expectEqual(@as(u32, 32), live.audio.runtime.scheduler.default_profile.emergency_ramp_frames);
    try t.expectEqual(@as(u64, live.audio.runtime.scheduler.default_profile.emergency_ramp_frames), probe.render.stop_ramp_frames);
    try t.expect(probe.render.frontiers != 0 and probe.render.attempts != 0 and probe.render.scans != 0 and probe.render.polls != 0);
    for (probe.render.resources) |count| try t.expect(count != 0);
    try t.expect(live.audio.runtime.owned_render_facts.span_begin_max_bytes <= 2048 and live.audio.runtime.owned_render_facts.span_end_max_bytes <= 512);
    try t.expect(probe.control.thread != probe.worker.thread and probe.control.thread != probe.render.callback_thread and probe.worker.thread != probe.render.callback_thread);
    try t.expect(probe.render.cleanup_thread == probe.control.thread);
    // A poisoned scalar lane is not silently a complete native recording. Its
    // semantic completeness is tested by the later actual file consumer.
    for (probe.consumed) |count| try t.expect(count != 0);
    corpus.finish(probe.roles(), bytes) catch |err| {
        std.debug.print("actual-host-capture failure after genuine cleanup: {s}\n", .{@errorName(err)});
        return err;
    };
    std.debug.print("actual-host-capture-storage: corpus={d} probe_with_native_lanes={d} non_rt_scratch_reservation={d} combined={d} limit={d} engine_and_bank_excluded=true\n", .{ @sizeOf(HostRecording.Corpus), @sizeOf(CaptureProbe), capture_scratch_reservation, @sizeOf(HostRecording.Corpus) + @sizeOf(CaptureProbe) + capture_scratch_reservation, 64 * 1024 * 1024 });
    std.debug.print("actual-host-accepted-frames: multi_frame_ticks={d} first_tick={any} actual_frames={any}\n", .{ probe.control.multi_frame_ticks, probe.control.first_multi_tick, probe.control.first_multi_frames[0..probe.control.first_multi_count] });
    // Absence of the natural multi-frame witness is reported, not repaired by
    // a capture barrier, random rerun, or invented callback/frame identity.
}

test "private actual Host precommit failure and real candidate open failure retain cleanup authority" {
    const bytes = try buildBank();
    defer a.free(bytes);
    inline for (.{ false, true }) |committed_failure| {
        const probe = try a.create(CaptureProbe);
        try probe.init();
        var probe_releasable = true;
        defer if (probe_releasable) a.destroy(probe);
        probe.session.fail_before_commit = !committed_failure;
        probe.control.empty_negatives = committed_failure;
        const memory = try testMemory();
        var memory_releasable = true;
        defer if (memory_releasable) releaseMemory(memory) catch @panic("failed captured Host allocator retained");
        var options = null_options;
        options.test_capture = &probe.session;
        if (committed_failure) options.source_fault = .{ .fail_open_call = 2 };
        const host = try live.Host.createWithTestAllocator(memory, launch(bytes), options);
        var alive = true;
        errdefer if (alive and !cleanupOnFailure(host)) {
            probe_releasable = false;
            memory_releasable = false;
        };
        var receipts: ReceiptLog = .{};
        // Let the actual constructor/load failure request Close itself; no UI
        // Close races ahead and cancels the intended source-open witness.
        var failed = false;
        for (0..observation_turns) |_| {
            probe.drain();
            if (host.readStatus()) |snapshot| if (snapshot.value.first_error != null) {
                failed = true;
                break;
            };
            try pause();
        }
        try t.expect(failed);
        const status = try finishCaptured(host, &receipts, probe);
        alive = false;
        try t.expect(status.first_error != null and !probe.session.owner_alive and probe.session.host == null);
        try t.expectEqual(committed_failure, probe.session.committed);
        if (committed_failure) {
            try t.expectEqual(.destroyed_empty, probe.session.finalization.phase.load(.acquire));
            try t.expect(probe.session.empty_destroyed and probe.session.bootstrap.native_ended and probe.session.engine_borrows_ended);
            try t.expect(probe.worker.birth != null and probe.worker.ends != 0 and probe.control.destroyed and probe.control.joined);
            try t.expect(status.provider.opened != 0);
            try t.expectEqual(@as(u8, 4), probe.control.empty_rejections);
            // Actual failed preparation never transferred a Service into
            // Control. The real empty destruction receipt and no published
            // generation qualify this observed streamless shutdown suffix.
            try t.expect(probe.session.bootstrap.published_generation == null);
            try probe.render.requireEmpty();
        } else {
            try t.expectEqual(error.TestBeforeHostCommit, status.first_error.?);
            try t.expectEqual(.empty, probe.session.finalization.phase.load(.acquire));
            try t.expect(probe.session.bootstrap.address == null and probe.clock.session == null and probe.worker.birth == null);
            try t.expectEqual(@as(u64, 0), probe.render.fact_calls);
            try t.expectEqual(@as(u64, 0), probe.render.gates);
            try t.expectEqual(@as(u64, 0), probe.render.spans);
        }
        try t.expect(!probe.worker.bad);
        try t.expect(!probe.control.bad);
        try probe.render.requireHealthy();
    }
}

// Fixed reserve for consumer stack buffers/recursive codec scratch. Engine,
// bank/provider data and test-runner memory remain separately measured costs.
const capture_scratch_reservation = 1024 * 1024;
comptime {
    if (@sizeOf(CaptureProbe) + @sizeOf(HostRecording.Corpus) + capture_scratch_reservation > 64 * 1024 * 1024)
        @compileError("actual Host recorder and native producer storage exceeds its fixed capture budget");
}

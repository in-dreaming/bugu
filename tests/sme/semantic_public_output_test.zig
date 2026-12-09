//! Output-only production fan-out, exercised through real public owner calls.
//! No expected value is supplied to planning, admission, rendering or teardown.
const std = @import("std");
const f = @import("sme-runtime-v1-fixture");
const music = f.music;
const trace = music.trace;
const t = std.testing;
const a = t.allocator;

const Probe = struct {
    owner: *music.MusicRuntime,
    inputs: [256]trace.Input = undefined,
    schedule: [256]trace.ScheduleEntry = undefined,
    input_count: usize = 0,
    schedule_count: usize = 0,
    outside_input: usize = 0,
    outside_schedule: usize = 0,
    shutdown_outputs: usize = 0,
    invalidated: bool = false,
    retaining: bool = true,
    check_reentrant: bool = false,
    attach_error: ?anyerror = null,
    detach_error: ?anyerror = null,
    fn sink(self: *Probe) music.MusicRuntime.SemanticOutputSinkV1 {
        return .{ .context = self, .input = input, .schedule = observe, .invalidate = invalidate };
    }
    fn input(raw: *anyopaque, value: trace.Input) void {
        const self: *Probe = @ptrCast(@alignCast(raw));
        if (self.retaining) {
            if (self.input_count < self.inputs.len) self.inputs[self.input_count] = value else self.invalidated = true;
        }
        self.input_count += 1;
        self.outside_input += @intFromBool(self.owner.tick_scope == null);
        self.shutdown_outputs += @intFromBool(self.owner.shutdown_requested.load(.acquire));
        // A deliberately misbehaving observer cannot reconfigure the borrow
        // while the original Control operation is still publishing this value.
        if (self.check_reentrant) {
            self.check_reentrant = false;
            self.owner.attachSemanticOutputSinkV1(self.sink()) catch |err| {
                self.attach_error = err;
            };
            self.owner.detachSemanticOutputSinkV1(self) catch |err| {
                self.detach_error = err;
            };
        }
    }
    fn observe(raw: *anyopaque, value: trace.ScheduleEntry) void {
        const self: *Probe = @ptrCast(@alignCast(raw));
        if (self.retaining) {
            if (self.schedule_count < self.schedule.len) self.schedule[self.schedule_count] = value else self.invalidated = true;
        }
        self.schedule_count += 1;
        self.outside_schedule += @intFromBool(self.owner.tick_scope == null);
        self.shutdown_outputs += @intFromBool(self.owner.shutdown_requested.load(.acquire));
    }
    fn invalidate(raw: *anyopaque) void {
        const self: *Probe = @ptrCast(@alignCast(raw));
        self.invalidated = true;
    }
};
fn newProbe(run: *f.Run) !*Probe {
    const result = try a.create(Probe);
    result.* = .{ .owner = run.owner };
    return result;
}
fn create() !*f.Run {
    return f.Run.create(.{ .kind = .offline, .control_driver = .integrated });
}
fn finish(run: *f.Run) void {
    run.finish() catch @panic("semantic output fixture retained actual custody");
}
fn captureOutsideTick(run: *f.Run) !void {
    const snapshot = try a.create(music.MusicResidentSnapshotV1);
    defer a.destroy(snapshot);
    const ticket = try run.owner.captureStateV1(run.bank.?);
    try run.pump();
    const pcm = try run.render(256);
    a.free(pcm);
    // Collect the genuine capture terminal here, not in a fabricated tick.
    try t.expect((try run.owner.pollCaptureStateV1(ticket, snapshot)) == .ready);
    try run.owner.acknowledgeCaptureV1(ticket);
}
fn drainReceipts(run: *f.Run) !void {
    while (try run.owner.pollReceiptV1()) |_| {}
    while (try run.owner.pollPhaseReceiptV1()) |_| {}
}

test "semantic public output preserves original values PCM and lifecycle emissions outside ticks" {
    const observed = try create();
    const probe = try newProbe(observed);
    defer a.destroy(probe);
    defer finish(observed);
    const plain = try create();
    defer finish(plain);
    try observed.owner.attachSemanticOutputSinkV1(probe.sink());
    try observed.load();
    try plain.load();
    try t.expectEqual(.disabled, observed.owner.public_recording.phase);
    try t.expect(observed.owner.causal_sink == null);
    try t.expectError(error.InvalidState, observed.owner.destroyQuiescent());
    try t.expect(observed.owner.semantic_output_sink.?.context == @as(*anyopaque, @ptrCast(probe)));
    try t.expectError(error.InvalidState, observed.owner.detachSemanticOutputSinkV1(probe));
    probe.check_reentrant = true;
    _ = try observed.start();
    _ = try plain.start();
    try t.expectEqual(error.ConcurrentControl, probe.attach_error.?);
    try t.expectEqual(error.ConcurrentControl, probe.detach_error.?);
    const actual_pcm = try observed.render(256);
    defer a.free(actual_pcm);
    const plain_pcm = try plain.render(256);
    defer a.free(plain_pcm);
    try t.expectEqualSlices(u8, std.mem.sliceAsBytes(plain_pcm), std.mem.sliceAsBytes(actual_pcm));
    try observed.pump();
    try plain.pump();
    try captureOutsideTick(observed);
    try captureOutsideTick(plain);
    try t.expect(probe.outside_input > 0 and probe.outside_schedule > 0);
    try t.expect(!probe.invalidated);
    try t.expectEqualDeep(plain.owner.replayInputs(), observed.owner.replayInputs());
    try t.expectEqualDeep(plain.owner.scheduleRecords(), observed.owner.scheduleRecords());
    try t.expectEqualDeep(observed.owner.replayInputs(), probe.inputs[0..probe.input_count]);
    try t.expectEqualDeep(observed.owner.scheduleRecords(), probe.schedule[0..probe.schedule_count]);
    try t.expectEqualDeep(try plain.owner.snapshotV1(), try observed.owner.snapshotV1());
}

test "semantic public output rejects duplicate foreign-thread and late attachment without replacing context" {
    const run = try create();
    const first = try newProbe(run);
    defer a.destroy(first);
    const second = try newProbe(run);
    defer a.destroy(second);
    defer finish(run);
    try run.owner.attachSemanticOutputSinkV1(first.sink());
    try t.expectError(error.InvalidState, run.owner.attachSemanticOutputSinkV1(second.sink()));
    try t.expectError(error.InvalidState, run.owner.detachSemanticOutputSinkV1(second));
    const Foreign = struct {
        probe: *Probe,
        attach_error: ?anyerror = null,
        detach_error: ?anyerror = null,
        fn call(self: *@This()) void {
            self.probe.owner.attachSemanticOutputSinkV1(self.probe.sink()) catch |err| {
                self.attach_error = err;
            };
            self.probe.owner.detachSemanticOutputSinkV1(self.probe) catch |err| {
                self.detach_error = err;
            };
        }
    };
    var foreign: Foreign = .{ .probe = first };
    const thread = try std.Thread.spawn(.{}, Foreign.call, .{&foreign});
    thread.join();
    try t.expectEqual(error.WrongThread, foreign.attach_error.?);
    try t.expectEqual(error.WrongThread, foreign.detach_error.?);
    try t.expect(run.owner.semantic_output_sink.?.context == @as(*anyopaque, @ptrCast(first)));
    try run.owner.detachSemanticOutputSinkV1(first);
    try t.expect(run.owner.semantic_output_sink == null);
    try t.expectError(error.InvalidState, run.owner.detachSemanticOutputSinkV1(first));
    try run.load();
    try t.expectError(error.InvalidState, run.owner.attachSemanticOutputSinkV1(second.sink()));
    try t.expect(run.owner.semantic_output_sink == null);
    try t.expectEqual(@as(usize, 0), first.input_count);
    try t.expectEqual(@as(usize, 0), second.input_count);
}

const HeldWorker = struct {
    owner: *music.MusicRuntime,
    entered: std.atomic.Value(bool) = .init(false),
    released: std.atomic.Value(bool) = .init(false),
    failure: ?anyerror = null,
    fn hook(raw: *anyopaque, stage: music.MusicRuntime.LoadStage) void {
        const self: *HeldWorker = @ptrCast(@alignCast(raw));
        if (stage != .claimed) return;
        self.entered.store(true, .release);
        const start = std.Io.Clock.awake.now(t.io);
        while (!self.released.load(.acquire)) {
            if (start.durationTo(std.Io.Clock.awake.now(t.io)).nanoseconds > 5 * std.time.ns_per_s) @panic("semantic output held Worker timed out");
            std.Io.sleep(t.io, .fromMilliseconds(1), .awake) catch @panic("held Worker sleep failed");
        }
    }
    fn work(self: *HeldWorker) void {
        _ = self.owner.workerOneV1() catch |err| {
            self.failure = err;
            return;
        };
    }
};
test "semantic public output rejects attachment while real load Worker owns its guard" {
    const run = try create();
    const probe = try newProbe(run);
    defer a.destroy(probe);
    defer finish(run);
    var worker: HeldWorker = .{ .owner = run.owner };
    run.owner.test_load_hook = .{ .context = &worker, .call = HeldWorker.hook };
    defer run.owner.test_load_hook = null;
    const bytes = try f.source.build(a);
    defer a.free(bytes);
    const load = try run.owner.loadBank(bytes);
    const thread = try std.Thread.spawn(.{}, HeldWorker.work, .{&worker});
    var joined = false;
    defer if (!joined) {
        worker.released.store(true, .release);
        thread.join();
    };
    const start = std.Io.Clock.awake.now(t.io);
    while (!worker.entered.load(.acquire)) {
        if (start.durationTo(std.Io.Clock.awake.now(t.io)).nanoseconds > 5 * std.time.ns_per_s) return error.WorkerDidNotEnter;
        try std.Io.sleep(t.io, .fromMilliseconds(1), .awake);
    }
    try t.expectError(error.ConcurrentWorker, run.owner.attachSemanticOutputSinkV1(probe.sink()));
    try t.expect(run.owner.semantic_output_sink == null);
    worker.released.store(true, .release);
    thread.join();
    joined = true;
    if (worker.failure) |err| return err;
    const loaded = try run.owner.pollLoad(load);
    try t.expect(loaded == .ready);
    run.bank = loaded.ready.bank;
    try run.owner.acknowledgeLoad(load);
    try t.expectError(error.InvalidState, run.owner.attachSemanticOutputSinkV1(probe.sink()));
}

test "semantic public output survives optional diagnostic suffix exhaustion without certifying snapshots" {
    const run = try create();
    const probe = try newProbe(run);
    defer a.destroy(probe);
    defer finish(run);
    probe.retaining = false;
    try run.owner.attachSemanticOutputSinkV1(probe.sink());
    try run.load();
    // Real rejected pause commands are still canonical inputs. No engine
    // counter, readiness result, command outcome or diagnostic slot is edited.
    for (0..4100) |_| {
        _ = try run.owner.submitV1(run.bank.?, .pause);
        try run.pump();
        try drainReceipts(run);
    }
    try t.expect(probe.input_count > 4096);
    const status = try run.owner.snapshotV1();
    try t.expect(status.trace_inputs_dropped > 0);
    try t.expect(!status.complete and !status.diagnostics_complete);
    try t.expect(!probe.invalidated);
    try t.expectEqual(@as(usize, 4096) + status.trace_inputs_dropped, probe.input_count);
    try t.expectEqual(.disabled, run.owner.public_recording.phase);
}

test "semantic public output invalidation remains output only and pinned through actual shutdown" {
    const run = try create();
    const probe = try newProbe(run);
    defer a.destroy(probe);
    var finished = false;
    defer if (!finished) finish(run);
    try run.owner.attachSemanticOutputSinkV1(probe.sink());
    try run.load();
    // Existing explicit trace failure must reach the dedicated output sink.
    run.owner.failRecordingV1();
    try t.expect(probe.invalidated);
    _ = try run.start();
    try t.expectEqual(.playing, (try run.owner.snapshotV1()).state);
    // Publish an authentic pause schedule, but do not Render or collect its
    // terminal before shutdown. Unlike a merely queued ingress rejection,
    // this owned plan must produce canonical admission/phase/cancellation
    // facts during genuine shutdown collection while the sink stays pinned.
    const pause_ticket = try run.owner.submitV1(run.bank.?, .pause);
    try run.pump();
    try t.expect(run.owner.pending != null);
    try t.expectEqualDeep(pause_ticket, run.owner.pending.?.request_ticket.?);
    const before = probe.input_count + probe.schedule_count;
    finish(run);
    finished = true;
    try t.expect(probe.shutdown_outputs > 0);
    try t.expect(probe.input_count + probe.schedule_count > before);
}

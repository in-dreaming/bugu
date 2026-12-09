//! Public retained-trace regressions using real compiled Opus, Worker/Service,
//! readiness collection and RuntimeOfflineBackend. Host copies grow; runtime
//! capacities never change. Fixture-local loop bounds are not per-tick proofs.
const std = @import("std");
const f = @import("sme-runtime-v1-fixture");
const music = f.music;
const trace = music.trace;
const a = std.testing.allocator;
const t = std.testing;
const trace_capacity = 4096;
const control_limit = f.audio.runtime.max_control_drain;
const bridge = music.RuntimeDebugBridgeV1;
const coverage = @import("sme-trace-coverage");
fn expectNotQualified(report: coverage.Report) !void {
    try t.expect(report.overall_release == .not_qualified);
    try t.expect(report.replay_qualification == .not_established);
    try t.expect(report.scope == .retained_input_schedule_only and report.loss_unit == .dropped_records);
}

fn replace(text: *[]u8, old: []const u8, new: []const u8) !void {
    const result = try std.mem.replaceOwned(u8, a, text.*, old, new);
    a.free(text.*);
    text.* = result;
}
fn buildStreamed() ![]u8 {
    var text = try a.dupe(u8, f.source.source);
    defer a.free(text);
    try replace(&text, "\"transitions\",\"bus\"", "\"transitions\",\"bus\",\"streaming\"");
    try replace(&text, "layers={first=0,count=2}", "layers={first=0,count=4}");
    try replace(&text, "layers={first=2,count=2}", "layers={first=4,count=4}");
    try replace(&text, "layers={first=4,count=1}", "layers={first=8,count=1}");
    try replace(&text, "storage=\"resident\"", "storage=\"streaming\"");
    try replace(&text, "storage=\"streaming\"\nlayers={first=8,count=1}", "storage=\"resident\"\nlayers={first=8,count=1}");
    const first = std.mem.indexOf(u8, text, "[[layers]]").?;
    const end = std.mem.indexOf(u8, text, "[[cues]]").?;
    var layers: std.Io.Writer.Allocating = .init(a);
    defer layers.deinit();
    const sounds = [_][]const u8{ "early-calm-a", "early-calm-b", "early-active-a", "early-active-b" };
    for ([_][]const u8{ "calm", "active" }) |segment| for (sounds, 0..) |sound, i| {
        try layers.writer.print("[[layers]]\nid=\"drain-{s}-{d}\"\nsegment=\"early-{s}-segment\"\nsound=\"{s}\"\nbus=\"early-mono\"\n", .{ segment, i, segment, sound });
    };
    try layers.writer.writeAll("[[layers]]\nid=\"early-sfx-layer\"\nsegment=\"early-sfx-asset\"\nsound=\"early-sfx\"\nbus=\"early-mono\"\n");
    const authored = try std.mem.concat(a, u8, &.{ text[0..first], layers.written(), text[end..] });
    defer a.free(authored);
    return f.source.buildSource(a, authored);
}

const Buffers = struct {
    inputs: []trace.Input,
    schedule: []trace.ScheduleEntry,
    fn init() !Buffers {
        const inputs = try a.alloc(trace.Input, trace_capacity);
        errdefer a.free(inputs);
        return .{ .inputs = inputs, .schedule = try a.alloc(trace.ScheduleEntry, trace_capacity) };
    }
    fn deinit(self: Buffers) void {
        a.free(self.inputs);
        a.free(self.schedule);
    }
    fn sentinel(self: Buffers) void {
        @memset(std.mem.sliceAsBytes(self.inputs), 0xa5);
        @memset(std.mem.sliceAsBytes(self.schedule), 0xa5);
    }
    fn untouched(self: Buffers) !void {
        try t.expect(std.mem.allEqual(u8, std.mem.sliceAsBytes(self.inputs), 0xa5));
        try t.expect(std.mem.allEqual(u8, std.mem.sliceAsBytes(self.schedule), 0xa5));
    }
};
const Frozen = struct {
    inputs: []trace.Input,
    schedule: []trace.ScheduleEntry,
    status: music.MusicRuntimeStatusV1,
    header: trace.Header,
    fn init(owner: *music.MusicRuntime) !Frozen {
        const inputs = try a.dupe(trace.Input, owner.replayInputs());
        errdefer a.free(inputs);
        const schedule = try a.dupe(trace.ScheduleEntry, owner.scheduleRecords());
        errdefer a.free(schedule);
        return .{ .inputs = inputs, .schedule = schedule, .status = try owner.snapshotV1(), .header = owner.recordingHeader() };
    }
    fn deinit(self: Frozen) void {
        a.free(self.inputs);
        a.free(self.schedule);
    }
    fn unchanged(self: Frozen, owner: *music.MusicRuntime) !void {
        try t.expectEqualDeep(self.inputs, owner.replayInputs());
        try t.expectEqualDeep(self.schedule, owner.scheduleRecords());
        try t.expectEqualDeep(self.status, try owner.snapshotV1());
        try t.expectEqualDeep(self.header, owner.recordingHeader());
    }
};
const History = struct {
    collector: ?coverage.Collector = null,
    inputs: std.ArrayList(trace.Input) = .empty,
    schedule: std.ArrayList(trace.ScheduleEntry) = .empty,
    workers: usize = 0,
    readiness: usize = 0,
    fn evidence(self: *History, owner: *music.MusicRuntime) *coverage.Collector {
        if (self.collector == null) self.collector = coverage.Collector.init(owner, null);
        return &self.collector.?;
    }
    fn deinit(self: *History) void {
        self.inputs.deinit(a);
        self.schedule.deinit(a);
    }
    fn drain(self: *History, owner: *music.MusicRuntime, buffers: Buffers) !music.MusicRetainedTraceBatchV1 {
        const before = try Frozen.init(owner);
        defer before.deinit();
        const phase = owner.public_recording.phase;
        // Exactly one real drain; the bridge returns that same owned prefix.
        const captured = try self.evidence(owner).capture(owner, buffers.inputs, buffers.schedule);
        try expectNotQualified(captured.report);
        const batch = captured.provenance.batch;
        try t.expectEqualDeep(try owner.historyRequirementsV1(), captured.provenance.requirements);
        try t.expectEqualDeep(captured.provenance.requirements, captured.report.requirements.?);
        try t.expectEqualDeep(@as([]const trace.Input, buffers.inputs[0..batch.input_count]), captured.inputs);
        try t.expectEqualDeep(@as([]const trace.ScheduleEntry, buffers.schedule[0..batch.schedule_count]), captured.schedule);
        try t.expectEqual(phase, owner.public_recording.phase);
        try t.expectEqual(@as(u64, @intCast(self.inputs.items.len)), batch.input_begin);
        try t.expectEqual(@as(u64, @intCast(self.schedule.items.len)), batch.schedule_begin);
        try t.expectEqual(before.inputs.len, batch.input_count);
        try t.expectEqual(before.schedule.len, batch.schedule_count);
        try t.expectEqualDeep(before.inputs, buffers.inputs[0..batch.input_count]);
        try t.expectEqualDeep(before.schedule, buffers.schedule[0..batch.schedule_count]);
        // Consumption itself is not a new publication or observation identity.
        try t.expectEqualDeep(before.status, try owner.snapshotV1());
        for (buffers.inputs[0..batch.input_count]) |input| switch (input.payload) {
            .worker => self.workers += 1,
            .readiness_snapshot => self.readiness += 1,
            else => {},
        };
        try self.inputs.appendSlice(a, buffers.inputs[0..batch.input_count]);
        try self.schedule.appendSlice(a, buffers.schedule[0..batch.schedule_count]);
        try t.expectEqual(@as(usize, 0), owner.replayInputs().len);
        try t.expectEqual(@as(usize, 0), owner.scheduleRecords().len);
        return batch;
    }
};
const Observer = struct {
    host: *bridge.Host,
    next_input: u64,
    next_schedule: u64,
    input_base: u64 = 0,
    schedule_base: u64 = 0,
    fn init(owner: *music.MusicRuntime, input_base: u64, schedule_base: u64) !Observer {
        const host = try bridge.Host.create(a, try bridge.Host.requiredBytes());
        errdefer host.destroy() catch unreachable;
        const handle = try owner.subscribeObserverV1(host.storage);
        try host.adopt(handle);
        return .{ .host = host, .next_input = input_base + owner.replayInputs().len, .next_schedule = schedule_base + owner.scheduleRecords().len, .input_base = input_base, .schedule_base = schedule_base };
    }
    fn poll(self: *Observer, owner: *music.MusicRuntime) !void {
        while (true) switch (try self.host.poll()) {
            .empty => return,
            .closed => return error.UnexpectedObserverClose,
            .frame => {
                const frame = &self.host.frame;
                try t.expect(!frame.header.loss.incomplete());
                for (0..frame.header.record_count) |i| {
                    const row = frame.recordAt(i).?;
                    switch (row.fact) {
                        .input => |value| {
                            try t.expectEqual(self.next_input, row.source_ordinal);
                            try t.expect(row.source_ordinal >= self.input_base);
                            try t.expectEqualDeep(owner.replayInputs()[@intCast(row.source_ordinal - self.input_base)], value);
                            self.next_input += 1;
                        },
                        .schedule => |value| {
                            try t.expectEqual(self.next_schedule, row.source_ordinal);
                            try t.expect(row.source_ordinal >= self.schedule_base);
                            try t.expectEqualDeep(owner.scheduleRecords()[@intCast(row.source_ordinal - self.schedule_base)], value);
                            self.next_schedule += 1;
                        },
                    }
                }
            },
        };
    }
    fn deinit(self: *Observer, owner: *music.MusicRuntime) !void {
        try self.poll(owner);
        try owner.detachObserverV1(self.host.subscription.?);
        try self.host.destroy();
    }
};
const Stream = struct {
    run: *f.Run,
    provider: *music.BankSourceProviderV2,
    peak: f32 = 0,
    observer: ?*Observer = null,
    live_load: ?music.MusicLoadTicketV1 = null,
    live_capture: ?music.MusicCaptureTicketV1 = null,
    fn create() !Stream {
        const bytes = try buildStreamed();
        defer a.free(bytes);
        const provider = try music.BankSourceProviderV2.create(a, bytes, .{});
        var provider_transferred = false;
        errdefer if (!provider_transferred) provider.destroy() catch unreachable;
        const run = try f.Run.create(.{ .kind = .offline, .control_driver = .integrated, .snapshot_profile = .stream_direct_v1, .streaming_reservation = .release_profile });
        var self: Stream = .{ .run = run, .provider = provider };
        provider_transferred = true;
        errdefer self.finish() catch unreachable;
        const ticket = try run.owner.loadBankWithSourcesV2(bytes, provider.provider());
        self.live_load = ticket;
        for (0..64) |_| {
            _ = try run.owner.workerOneV1();
            switch (try run.owner.pollLoad(ticket)) {
                .pending => {},
                .failed => return error.StreamLoadFailed,
                .ready => |ready| {
                    run.bank = ready.bank;
                    try run.owner.acknowledgeLoad(ticket);
                    self.live_load = null;
                    try t.expectEqual(@as(usize, 4), provider.stream_count);
                    return self;
                },
            }
        }
        return error.StreamLoadPending;
    }
    fn control(self: *Stream) !void {
        try self.run.pump();
        while (try self.run.owner.pollReceiptV1() != null) {}
        while (try self.run.owner.pollPhaseReceiptV1() != null) {}
        if (self.observer) |observer| try observer.poll(self.run.owner);
    }
    fn pump(self: *Stream) !void {
        try self.control();
        for (0..f.audio.runtime.streaming.release_profile.job_capacity) |_| {
            if (!try self.run.owner.workerOneV1()) break;
        }
        try self.control();
    }
    fn step(self: *Stream) !void {
        try self.pump();
        const pcm = try self.run.render(256);
        defer a.free(pcm);
        self.peak = @max(self.peak, f.peak(pcm));
        try self.pump();
    }
    fn start(self: *Stream) !void {
        _ = try self.run.owner.start(self.run.bank.?, f.source.state_calm);
        for (0..4) |_| try self.step();
        try t.expectEqual(.playing, (try self.run.owner.snapshotV1()).state);
    }
    fn finish(self: *Stream) !void {
        self.run.owner.failRecordingV1();
        const captured = if (self.live_capture != null) try a.create(music.MusicResidentSnapshotV1) else null;
        defer if (captured) |value| a.destroy(value);
        if (captured) |value| value.* = .{};
        if (self.live_capture) |ticket| try self.run.owner.cancelCaptureV1(ticket);
        try self.run.owner.shutdown();
        for (0..128) |_| {
            try self.step();
            if (self.live_load) |ticket| {
                if (try self.run.owner.pollLoad(ticket) != .pending) {
                    try self.run.owner.acknowledgeLoad(ticket);
                    self.live_load = null;
                }
            }
            if (self.live_capture) |ticket| {
                if (try self.run.owner.pollCaptureStateV1(ticket, captured.?) != .pending) {
                    self.run.owner.acknowledgeCaptureV1(ticket) catch |err| switch (err) {
                        error.DrainPending => continue,
                        else => return err,
                    };
                    self.live_capture = null;
                }
            }
            const report = self.run.owner.destroyQuiescent() catch |err| switch (err) {
                error.DrainPending => continue,
                else => return err,
            };
            try t.expectEqual(@as(u64, 0), report.sample_leases);
            try t.expectEqual(@as(u64, 0), report.live_instances);
            try t.expectEqual(self.provider.counts.opened, self.provider.counts.closed);
            try t.expectEqual(self.provider.counts.binds, self.provider.counts.unbound);
            try t.expectEqual(@as(usize, 0), self.provider.counts.live);
            try self.provider.destroy();
            a.destroy(self.run.renderer);
            a.destroy(self.run.control);
            a.destroy(self.run);
            return;
        }
        return error.DrainPending;
    }
};
fn resident() !*f.Run {
    const run = try f.Run.create(.{ .kind = .offline, .control_driver = .integrated });
    errdefer run.finish() catch unreachable;
    try run.load();
    return run;
}
fn finishResident(run: *f.Run) void {
    run.owner.failRecordingV1();
    run.finish() catch unreachable;
}

test "retained trace drains preserve more than 4096 real streaming facts and absolute observer ordinals" {
    var stream = try Stream.create();
    defer stream.finish() catch unreachable;
    const owner = stream.run.owner;
    var observer = try Observer.init(owner, 0, 0);
    defer observer.deinit(owner) catch unreachable;
    stream.observer = &observer;
    defer stream.observer = null;
    const buffers = try Buffers.init();
    defer buffers.deinit();
    var history: History = .{};
    defer history.deinit();
    try stream.start();
    for (0..8192) |quantum| {
        try stream.step();
        if (quantum % 8 == 7) {
            const batch = try history.drain(owner, buffers);
            try t.expectEqual(@as(u64, 0), batch.inputs_dropped);
            try t.expectEqual(@as(u64, 0), batch.schedule_dropped);
            try t.expect(!batch.counter_exhausted);
            observer.input_base += batch.input_count;
            observer.schedule_base += batch.schedule_count;
            try observer.poll(owner);
            const status = try owner.snapshotV1();
            try t.expect(status.diagnostics_complete and !status.replay_unsupported);
            if (quantum > 7) try t.expect(!status.complete);
            if (history.workers + history.readiness > trace_capacity + 512) break;
        }
    }
    const final = try history.drain(owner, buffers);
    observer.input_base += final.input_count;
    observer.schedule_base += final.schedule_count;
    try observer.poll(owner);
    try t.expect(history.workers > 0 and history.readiness > 0);
    try t.expect(history.workers + history.readiness > trace_capacity);
    try t.expectEqual(@as(u64, @intCast(history.inputs.items.len)), observer.next_input);
    try t.expectEqual(@as(u64, @intCast(history.schedule.items.len)), observer.next_schedule);
    try t.expect(stream.peak > 0.001 and stream.provider.counts.read_attempts > 0);
    const empty = try history.drain(owner, buffers);
    try t.expectEqual(@as(usize, 0), empty.input_count);
    try t.expectEqual(@as(usize, 0), empty.schedule_count);
    try t.expectEqual(@as(u64, @intCast(history.inputs.items.len)), empty.input_begin);
    try t.expectEqual(@as(u64, @intCast(history.schedule.items.len)), empty.schedule_begin);
    const report = try history.evidence(owner).requireLosslessPrefix();
    try t.expect(report.verdict == .lossless_prefix and !report.invalid);
    try t.expect(report.input_records > 0 and report.schedule_records > 0);
    try t.expectEqual(@as(u64, @intCast(history.inputs.items.len)), report.input_records);
    try t.expectEqual(@as(u64, @intCast(history.schedule.items.len)), report.schedule_records);
    // Healthy retained diagnostic prefixes are NOT a complete replay or run PASS.
}

test "real streaming overflow remains unhealthy after either atomic small-buffer rejection and full drain" {
    var stream = try Stream.create();
    defer stream.finish() catch unreachable;
    const owner = stream.run.owner;
    try stream.start();
    for (0..8192) |_| {
        try stream.step();
        if ((try owner.snapshotV1()).trace_inputs_dropped != 0) break;
    }
    const before = try Frozen.init(owner);
    defer before.deinit();
    try t.expectEqual(@as(usize, trace_capacity), before.inputs.len);
    try t.expect(before.schedule.len > 0 and before.status.trace_inputs_dropped > 0);
    try t.expect(!before.status.diagnostics_complete and !before.status.complete);
    const buffers = try Buffers.init();
    defer buffers.deinit();
    buffers.sentinel();
    var history: History = .{};
    defer history.deinit();
    const ledger = history.evidence(owner);
    const ledger_before = ledger.report();
    try t.expectError(error.BufferTooSmall, ledger.capture(owner, buffers.inputs[0 .. before.inputs.len - 1], buffers.schedule));
    try buffers.untouched();
    try before.unchanged(owner);
    try t.expectEqualDeep(ledger_before, ledger.report());
    try t.expectError(error.BufferTooSmall, ledger.capture(owner, buffers.inputs, buffers.schedule[0 .. before.schedule.len - 1]));
    try buffers.untouched();
    try before.unchanged(owner);
    try t.expectEqualDeep(ledger_before, ledger.report());
    const batch = try history.drain(owner, buffers);
    try t.expectEqual(before.status.trace_inputs_dropped, batch.inputs_dropped);
    try t.expectEqual(before.status.trace_schedule_dropped, batch.schedule_dropped);
    try t.expectEqual(before.status.trace_counter_exhausted, batch.counter_exhausted);
    const loss_report = ledger.report();
    try t.expect(loss_report.verdict == .observed_loss);
    try t.expectEqual(batch.inputs_dropped, loss_report.inputs_dropped);
    try t.expectEqual(batch.schedule_dropped, loss_report.schedule_dropped);
    try t.expectError(error.ObservedTraceLoss, ledger.requireLosslessPrefix());
    const after = try owner.snapshotV1();
    try t.expect(!after.diagnostics_complete and !after.complete);
    try t.expectEqual(before.status.trace_inputs_dropped, after.trace_inputs_dropped);
    try t.expectEqual(before.status.trace_schedule_dropped, after.trace_schedule_dropped);
    const again = try history.drain(owner, buffers);
    try t.expectEqual(batch.inputs_dropped, again.inputs_dropped);
    try t.expectEqual(batch.schedule_dropped, again.schedule_dropped);
    try t.expect(ledger.report().verdict == .observed_loss);
    try t.expectError(error.ObservedTraceLoss, ledger.requireLosslessPrefix());
    try stream.step(); // A new publication must still expose the real loss.
    const published = try owner.snapshotV1();
    try t.expect(!published.diagnostics_complete and !published.complete);
    try t.expectEqual(batch.inputs_dropped, published.trace_inputs_dropped);
    try t.expectEqual(batch.schedule_dropped, published.trace_schedule_dropped);
    _ = try history.drain(owner, buffers);
    try t.expect(ledger.report().verdict == .observed_loss);
    try t.expectError(error.ObservedTraceLoss, ledger.requireLosslessPrefix());
}

fn pinned(owner: *music.MusicRuntime, buffers: Buffers) !void {
    const before = try Frozen.init(owner);
    defer before.deinit();
    buffers.sentinel();
    try t.expectError(error.TraceRecordingPinned, owner.copyAndDrainTraceV1(buffers.inputs, buffers.schedule));
    try buffers.untouched();
    try before.unchanged(owner);
}
test "active and sealed recorder pins preserve outputs prefixes and exact replay export then failed phase may drain" {
    const run = try resident();
    defer finishResident(run);
    const owner = run.owner;
    const buffers = try Buffers.init();
    defer buffers.deinit();
    try owner.beginRecordingV1(.resident_serial_v1);
    _ = try owner.start(run.bank.?, f.source.state_calm);
    _ = try owner.recordControlTickV1(control_limit);
    try pinned(owner, buffers);
    const encoded = try a.alloc(u8, 1024 * 1024);
    defer a.free(encoded);
    try t.expectError(error.IncompleteTrace, owner.exportReplayV1(encoded));
    var pcm: [512]f32 = undefined;
    try owner.recordRenderV1(&pcm, 256);
    _ = try owner.recordControlTickV1(control_limit);
    _ = try owner.submitV1(run.bank.?, .{ .stop = .emergency_ramp });
    _ = try owner.recordControlTickV1(control_limit);
    try owner.recordRenderV1(&pcm, 256);
    _ = try owner.recordControlTickV1(control_limit);
    try owner.endRecordingV1();
    try t.expect(owner.recordingHeader().complete);
    const envelope = try owner.exportReplayV1(encoded);
    const saved = try a.dupe(u8, envelope.payload);
    defer a.free(saved);
    try pinned(owner, buffers);
    const after = try owner.exportReplayV1(encoded);
    try t.expectEqualDeep(envelope.header, after.header);
    try t.expectEqualSlices(u8, saved, after.payload);
    owner.failRecordingV1();
    var history: History = .{};
    defer history.deinit();
    _ = try history.drain(owner, buffers);
    try t.expectEqual(.failed, owner.public_recording.phase);
    try t.expect(!owner.recordingHeader().complete);
    try run.pump(); // Publish the actual sticky failure after the nonpublishing drain.
    try t.expect(!(try owner.snapshotV1()).diagnostics_complete);
    try t.expectError(error.IncompleteTrace, owner.exportReplayV1(encoded));
}

test "consumed real history prevents beginning a recorder and owner or cross-buffer overlap is pure rejection" {
    const run = try resident();
    defer finishResident(run);
    _ = try run.start();
    const owner = run.owner;
    const before = try Frozen.init(owner);
    defer before.deinit();
    try t.expect(before.inputs.len > 0 and before.schedule.len > 0);
    const buffers = try Buffers.init();
    defer buffers.deinit();
    buffers.sentinel();
    try t.expectError(error.InvalidArgument, owner.copyAndDrainTraceV1(@constCast(owner.replayInputs()), buffers.schedule));
    try buffers.untouched();
    try before.unchanged(owner);
    try t.expectError(error.InvalidArgument, owner.copyAndDrainTraceV1(buffers.inputs, @constCast(owner.scheduleRecords())));
    try buffers.untouched();
    try before.unchanged(owner);
    const Cell = union { input: trace.Input, schedule: trace.ScheduleEntry };
    const shared = try a.alloc(Cell, trace_capacity);
    defer a.free(shared);
    @memset(std.mem.sliceAsBytes(shared), 0x5a);
    const input_alias = @as([*]trace.Input, @ptrCast(shared.ptr))[0..trace_capacity];
    const schedule_alias = @as([*]trace.ScheduleEntry, @ptrCast(shared.ptr))[0..trace_capacity];
    try t.expectError(error.InvalidArgument, owner.copyAndDrainTraceV1(input_alias, schedule_alias));
    try t.expect(std.mem.allEqual(u8, std.mem.sliceAsBytes(shared), 0x5a));
    try before.unchanged(owner);
    var history: History = .{};
    defer history.deinit();
    _ = try history.drain(owner, buffers);
    try t.expectError(error.InvalidState, owner.beginRecordingV1(.resident_serial_v1));
    try t.expectEqual(.disabled, owner.public_recording.phase);
    try t.expect((try owner.snapshotV1()).diagnostics_complete);
    _ = try history.drain(owner, buffers);
}

test "foreign Control thread cannot inspect or mutate pinned retained trace" {
    const run = try resident();
    defer finishResident(run);
    try run.owner.beginRecordingV1(.resident_serial_v1);
    const before = try Frozen.init(run.owner);
    defer before.deinit();
    const buffers = try Buffers.init();
    defer buffers.deinit();
    buffers.sentinel();
    const Foreign = struct {
        owner: *music.MusicRuntime,
        buffers: Buffers,
        failure: ?anyerror = null,
        fn call(self: *@This()) void {
            self.check() catch |err| {
                self.failure = err;
            };
        }
        fn check(self: *@This()) !void {
            // WrongThread wins even though an active recording pins this trace.
            try t.expectError(error.WrongThread, self.owner.copyAndDrainTraceV1(self.buffers.inputs, self.buffers.schedule));
        }
    };
    var foreign: Foreign = .{ .owner = run.owner, .buffers = buffers };
    const thread = try std.Thread.spawn(.{}, Foreign.call, .{&foreign});
    thread.join();
    try t.expect(foreign.failure == null);
    try buffers.untouched();
    try before.unchanged(run.owner);
}

test "real streamed capture marks replay unsupported without poisoning healthy drained diagnostics" {
    var stream = try Stream.create();
    defer stream.finish() catch unreachable;
    try stream.start();
    const owner = stream.run.owner;
    const ticket = try owner.captureStateV1(stream.run.bank.?);
    stream.live_capture = ticket;
    const snapshot = try a.create(music.MusicResidentSnapshotV1);
    defer a.destroy(snapshot);
    snapshot.* = .{};
    var ready = false;
    for (0..32) |_| {
        try stream.step();
        switch (try owner.pollCaptureStateV1(ticket, snapshot)) {
            .pending => {},
            .failed => return error.CaptureFailed,
            .ready => {
                try owner.acknowledgeCaptureV1(ticket);
                stream.live_capture = null;
                ready = true;
                break;
            },
        }
    }
    try t.expect(ready and snapshot.slice().len > 0);
    try stream.pump(); // Publish removal of the acknowledged transaction.
    const before = try owner.snapshotV1();
    try t.expect(before.replay_unsupported and before.diagnostics_complete and !before.complete);
    const buffers = try Buffers.init();
    defer buffers.deinit();
    var history: History = .{};
    defer history.deinit();
    _ = try history.drain(owner, buffers);
    const after = try owner.snapshotV1();
    try t.expect(after.replay_unsupported and after.diagnostics_complete and !after.complete);
    try t.expectEqual(@as(u64, 0), after.trace_inputs_dropped);
    try t.expectEqual(@as(u64, 0), after.trace_schedule_dropped);
}

test "actual integrated Control guard rejects reentrant drain before recorder pin or output writes" {
    const run = try resident();
    defer finishResident(run);
    try run.owner.beginRecordingV1(.resident_serial_v1);
    const buffers = try Buffers.init();
    defer buffers.deinit();
    buffers.sentinel();
    const Probe = struct {
        owner: *music.MusicRuntime,
        buffers: Buffers,
        called: bool = false,
        failure: ?anyerror = null,
        fn call(raw: *anyopaque, stage: music.MusicRuntime.CollectStage) void {
            if (stage != .after_frame_observation) return;
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.called = true;
            self.check() catch |err| {
                self.failure = err;
            };
        }
        fn check(self: *@This()) !void {
            const before = try Frozen.init(self.owner);
            defer before.deinit();
            try t.expectError(error.ConcurrentControl, self.owner.copyAndDrainTraceV1(self.buffers.inputs, self.buffers.schedule));
            try self.buffers.untouched();
            try before.unchanged(self.owner);
        }
    };
    var probe: Probe = .{ .owner = run.owner, .buffers = buffers };
    run.owner.test_collect_hook = .{ .context = &probe, .call = Probe.call };
    defer run.owner.test_collect_hook = null;
    _ = try run.owner.recordControlTickV1(control_limit);
    run.owner.test_collect_hook = null;
    try t.expect(probe.called and probe.failure == null);
    try buffers.untouched();
}

// Submit and wait on actual public terminal/state facts. No retained trace is
// consumed here, so repeated resident transitions can fill the schedule channel.
fn transition(run: *f.Run, target: music.MusicStateId) !void {
    const ticket = try run.owner.submitV1(run.bank.?, .{ .set_state = .{ .state = target } });
    for (0..64) |_| {
        try run.pump();
        const pcm = try run.render(256);
        a.free(pcm);
        try run.pump();
        var executed = false;
        while (try run.owner.pollReceiptV1()) |receipt| {
            if (!std.meta.eql(receipt.ticket, ticket) or receipt.event != .terminal) continue;
            try t.expect(receipt.event.terminal == .executed);
            executed = true;
        }
        while (try run.owner.pollPhaseReceiptV1() != null) {}
        if (executed) {
            const status = try run.owner.snapshotV1();
            try t.expectEqual(target, status.committed_state);
            try t.expect(!status.pending and status.state == .playing);
            return;
        }
    }
    return error.TransitionPending;
}

test "observer attached after a consumed prefix uses actual lifetime bases" {
    const run = try resident();
    defer finishResident(run);
    _ = try run.start();
    const buffers = try Buffers.init();
    defer buffers.deinit();
    const owner = run.owner;
    const consumed = try owner.copyAndDrainTraceV1(buffers.inputs, buffers.schedule);
    try t.expect(consumed.input_count > 0 and consumed.schedule_count > 0);
    // Leave another genuine suffix before attachment, so neither the lifetime
    // base alone nor the retained length alone is the right first ordinal.
    try transition(run, f.source.state_active);
    var observer = try Observer.init(owner, consumed.input_begin + consumed.input_count, consumed.schedule_begin + consumed.schedule_count);
    defer observer.deinit(owner) catch unreachable;
    const input_start = observer.next_input;
    const schedule_start = observer.next_schedule;
    _ = try owner.submitV1(run.bank.?, .pause);
    try run.pump();
    const pcm = try run.render(256);
    defer a.free(pcm);
    try run.pump();
    try observer.poll(owner);
    try t.expect(observer.next_input > input_start and observer.next_schedule > schedule_start);
    try t.expectEqual(observer.input_base + owner.replayInputs().len, observer.next_input);
    try t.expectEqual(observer.schedule_base + owner.scheduleRecords().len, observer.next_schedule);
}

test "real resident transition observations overflow schedule independently and remain sticky after drain" {
    const run = try resident();
    defer finishResident(run);
    _ = try run.start();
    const owner = run.owner;
    for (0..2048) |i| {
        try transition(run, if (i % 2 == 0) f.source.state_active else f.source.state_calm);
        if ((try owner.snapshotV1()).trace_schedule_dropped != 0) break;
    }
    const before = try Frozen.init(owner);
    defer before.deinit();
    try t.expectEqual(@as(usize, trace_capacity), before.schedule.len);
    try t.expect(before.status.trace_schedule_dropped > 0);
    try t.expectEqual(@as(u64, 0), before.status.trace_inputs_dropped);
    try t.expect(!before.status.diagnostics_complete and !before.status.complete);
    const buffers = try Buffers.init();
    defer buffers.deinit();
    buffers.sentinel();
    var ledger = coverage.Collector.init(owner, null);
    const ledger_before = ledger.report();
    try t.expectError(error.BufferTooSmall, ledger.capture(owner, buffers.inputs, buffers.schedule[0 .. trace_capacity - 1]));
    try buffers.untouched();
    try before.unchanged(owner);
    try t.expectEqualDeep(ledger_before, ledger.report());
    const captured = try ledger.capture(owner, buffers.inputs, buffers.schedule);
    try expectNotQualified(captured.report);
    const copied = captured.provenance.batch;
    try t.expectEqualDeep(try owner.historyRequirementsV1(), captured.provenance.requirements);
    try t.expect(captured.report.verdict == .observed_loss);
    try t.expectEqual(@as(u64, 0), captured.report.inputs_dropped);
    try t.expectEqual(copied.schedule_dropped, captured.report.schedule_dropped);
    try t.expectError(error.ObservedTraceLoss, ledger.requireLosslessPrefix());
    try t.expectEqualDeep(before.schedule, buffers.schedule[0..copied.schedule_count]);
    try t.expectEqual(before.status.trace_schedule_dropped, copied.schedule_dropped);
    try t.expectEqual(@as(u64, 0), copied.inputs_dropped);
    try run.pump();
    const published = try owner.snapshotV1();
    try t.expectEqual(copied.schedule_dropped, published.trace_schedule_dropped);
    try t.expect(!published.diagnostics_complete and !published.complete);
    const again = try ledger.capture(owner, buffers.inputs, buffers.schedule);
    try t.expect(again.report.verdict == .observed_loss);
    try t.expectEqual(copied.schedule_dropped, again.report.schedule_dropped);
    try t.expectError(error.ObservedTraceLoss, ledger.requireLosslessPrefix());
}

// Real owner identity negative: two separately constructed Control/Renderer/
// Music owners use the same ordinary context/bank. No metadata forgery is used.
test "trace coverage rejects a foreign actual owner without consuming either prefix" {
    const first = try resident();
    defer finishResident(first);
    const second = try resident();
    defer finishResident(second);
    _ = try first.start();
    _ = try second.start();
    const before_first = try Frozen.init(first.owner);
    defer before_first.deinit();
    const before_second = try Frozen.init(second.owner);
    defer before_second.deinit();
    try t.expect(before_first.inputs.len > 0 and before_second.inputs.len > 0);
    const buffers = try Buffers.init();
    defer buffers.deinit();
    buffers.sentinel();
    var collector = coverage.Collector.init(first.owner, 7);
    const report = collector.report();
    try t.expectError(error.ForeignOwner, collector.capture(second.owner, buffers.inputs, buffers.schedule));
    try t.expectEqualDeep(report, collector.report());
    try buffers.untouched();
    try before_first.unchanged(first.owner);
    try before_second.unchanged(second.owner);
    const correct = try collector.capture(first.owner, buffers.inputs, buffers.schedule);
    try t.expect(correct.inputs.len > 0 and correct.schedule.len > 0);
    try t.expectEqualDeep(@as([]const trace.Input, before_first.inputs), correct.inputs);
    try t.expectEqualDeep(@as([]const trace.ScheduleEntry, before_first.schedule), correct.schedule);
    try expectNotQualified(correct.report);
    try t.expect(correct.report.verdict == .lossless_prefix);
    _ = try collector.requireLosslessPrefix();
    try before_second.unchanged(second.owner);
}

// These discontinuities are caused by REAL successful public drains, unlike
// pure ledger unit tests which intentionally construct invalid metadata.
// Gap detection happens AFTER capture and must retain its returned typed prefix;
// this is not a promise of atomic no-consume on a gap.
test "external actual drain creates sticky coverage gap and fresh ledger rejects nonzero origin" {
    const run = try resident();
    defer finishResident(run);
    _ = try run.start();
    const owner = run.owner;
    const buffers = try Buffers.init();
    defer buffers.deinit();
    const outside_buffers = try Buffers.init();
    defer outside_buffers.deinit();
    var collector = coverage.Collector.init(owner, 11);
    const first = try collector.capture(owner, buffers.inputs, buffers.schedule);
    try t.expect(first.inputs.len > 0 and first.schedule.len > 0);
    try t.expect(first.report.verdict == .lossless_prefix);
    const prior = collector.report();
    try transition(run, f.source.state_active);
    const outside = try owner.copyAndDrainTraceWithProvenanceV1(outside_buffers.inputs, outside_buffers.schedule);
    try t.expect(outside.batch.input_count > 0 and outside.batch.schedule_count > 0);
    try t.expectEqual(prior.input_next, outside.batch.input_begin);
    try t.expectEqual(prior.schedule_next, outside.batch.schedule_begin);
    try transition(run, f.source.state_calm);
    const before_gap = try Frozen.init(owner);
    defer before_gap.deinit();
    const gap = try collector.capture(owner, buffers.inputs, buffers.schedule);
    try t.expect(gap.inputs.len > 0 and gap.schedule.len > 0);
    try t.expect(gap.provenance.batch.input_begin > prior.input_next);
    try t.expect(gap.provenance.batch.schedule_begin > prior.schedule_next);
    try t.expectEqualDeep(@as([]const trace.Input, before_gap.inputs), gap.inputs);
    try t.expectEqualDeep(@as([]const trace.ScheduleEntry, before_gap.schedule), gap.schedule);
    try t.expectEqualDeep(try owner.historyRequirementsV1(), gap.provenance.requirements);
    try expectNotQualified(gap.report);
    try t.expect(gap.report.verdict == .invalid_prefix and gap.report.invalid);
    try t.expectError(error.InvalidTracePrefix, collector.requireLosslessPrefix());
    try t.expectEqual(@as(usize, 0), owner.replayInputs().len);
    try t.expectEqual(@as(usize, 0), owner.scheduleRecords().len);
    const empty = try collector.capture(owner, buffers.inputs, buffers.schedule);
    try t.expect(empty.inputs.len == 0 and empty.schedule.len == 0);
    try t.expect(empty.report.verdict == .invalid_prefix);
    try t.expectError(error.InvalidTracePrefix, collector.requireLosslessPrefix());
    // Reinitialization is not a license to reinterpret a lifetime suffix as
    // origin zero. No Runtime counters, buffers or ordinals are edited here.
    try transition(run, f.source.state_active);
    const before_reset = try Frozen.init(owner);
    defer before_reset.deinit();
    var reset = coverage.Collector.init(owner, 12);
    const suffix = try reset.capture(owner, buffers.inputs, buffers.schedule);
    try t.expect(suffix.provenance.batch.input_begin > 0 and suffix.provenance.batch.schedule_begin > 0);
    try t.expectEqualDeep(@as([]const trace.Input, before_reset.inputs), suffix.inputs);
    try t.expectEqualDeep(@as([]const trace.ScheduleEntry, before_reset.schedule), suffix.schedule);
    try expectNotQualified(suffix.report);
    try t.expect(suffix.report.verdict == .invalid_prefix and suffix.report.invalid);
    try t.expectError(error.InvalidTracePrefix, reset.requireLosslessPrefix());
    try t.expect(collector.report().verdict == .invalid_prefix);
}

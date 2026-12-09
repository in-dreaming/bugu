//! Source-only focused chunk-recorder integration coverage. Uses the existing
//! authored compiler, actual file-backed Opus provider, production owner,
//! scheduler, Worker/Service and Renderer. No replay executor or invented facts.
const std = @import("std");
const f = @import("public_stream_replay_fixture.zig");
const music = f.music;
const trace = music.trace;
const chunks = trace.chunks;
const public = music.PublicReplayV1;
const backend = music.ChunkRecordingV1;
const save = music.ResidentStateCodecV1;
const direct_config: music.MusicRuntimeConfigV1 = config: {
    var value = f.default_config;
    value.snapshot_profile = .stream_direct_v1;
    break :config value;
};
const a = std.testing.allocator;
const t = std.testing;
const limit = f.rt.max_control_drain;
const max_inputs: u64 = 20_000;
const Ticket = music.MusicRequestTicketV1;
const Terminal = @FieldType(@FieldType(music.MusicRuntimeReceiptV1, "event"), "terminal");

fn options() public.ChunkOptions {
    return .{ .profile = .stream_serial_v1, .recording_nonce = [_]u8{0x53} ** 32, .storage_id = 17, .incarnation = 1, .max_inputs = max_inputs };
}
fn healthy(status: backend.Status) !void {
    // incomplete is intentionally true until a real end is exported and acked.
    try t.expectEqual(backend.State.active, status.state);
    try t.expectEqual(chunks.TerminalReason.none, status.reason);
    try t.expect(!status.producer_closed and !status.export_failed);
}
fn started(comptime T: type, invocation: public.Invocation(T)) !@FieldType(public.Invocation(T), "started") {
    return switch (invocation) {
        .not_started => |err| {
            std.debug.print("expected an actual owner invocation, got {s}\n", .{@errorName(err)});
            return error.OwnerOperationNotStarted;
        },
        .started => |result| result,
    };
}
fn notStarted(comptime T: type, invocation: public.Invocation(T)) !void {
    switch (invocation) {
        .not_started => {},
        .started => return error.InvalidCallStarted,
    }
}
fn legacyRejected(result: anytype) !void {
    if (result) |_| return error.LegacyWrapperAcceptedChunkMode else |_| {}
}
fn legacyChunkExportsRejected(owner: *music.MusicRuntime) !void {
    const input_count = owner.replayInputs().len;
    const schedule_count = owner.scheduleRecords().len;
    var bytes: [0]u8 = .{};
    var inputs: [0]trace.Input = .{};
    var schedule: [0]trace.ScheduleEntry = .{};
    try t.expectError(error.InvalidMode, owner.exportReplayV1(&bytes));
    try t.expectError(error.InvalidMode, owner.copyAndDrainTraceV1(&inputs, &schedule));
    try t.expectEqual(input_count, owner.replayInputs().len);
    try t.expectEqual(schedule_count, owner.scheduleRecords().len);
}

/// Bounded, externally owned chunk consumer. Each frame is parsed, consumed,
/// then acknowledged before its cell is reused. No whole-session byte array,
/// decoded-input list, or manufactured expected runtime stream is retained.
const Export = struct {
    storage: *backend.Storage,
    scratch: *backend.Scratch,
    payload: []u8,
    exporter: ?backend.Exporter = null,
    validator: chunks.Validator,
    cursor: public.ChunkCursor,
    inputs: u64 = 0,
    schedule: u64 = 0,
    begins: usize = 0,
    ends: usize = 0,
    ticks: usize = 0,
    renders: usize = 0,
    requests: usize = 0,
    workers: usize = 0,
    admissions: usize = 0,
    frames: u64 = 0,
    terminal: ?chunks.Terminal = null,

    fn create() !*Export {
        const storage = try a.create(backend.Storage);
        errdefer a.destroy(storage);
        storage.* = .{};
        const scratch = try a.create(backend.Scratch);
        errdefer a.destroy(scratch);
        const payload = try a.alloc(u8, chunks.max_payload_bytes);
        errdefer a.free(payload);
        const self = try a.create(Export);
        errdefer a.destroy(self);
        self.* = .{
            .storage = storage,
            .scratch = scratch,
            .payload = payload,
            .validator = try chunks.Validator.init(payload, .{
                .max_total_inputs = max_inputs,
                .max_total_schedule = max_inputs,
                .max_frames = 100_000,
                .max_total_bytes = 256 * 1024 * 1024,
            }),
            .cursor = try public.ChunkCursor.begin(max_inputs),
        };
        return self;
    }
    /// The fixture must finish first, so its owner never outlives this storage.
    fn destroy(self: *Export) void {
        if (self.exporter) |*exporter| {
            if (!exporter.terminal_consumed) {
                self.storage.fail(.cancelled_by_host, self.storage.frontier);
                exporter.abandonArtifact() catch unreachable;
                self.storage.serviceFailure();
                exporter.discardRemaining() catch unreachable;
            }
            exporter.deinit() catch unreachable;
        }
        if (self.storage.status().state != .uninitialized) self.storage.deinit() catch unreachable;
        a.free(self.payload);
        a.destroy(self.scratch);
        a.destroy(self.storage);
        a.destroy(self);
    }
    fn begin(self: *Export, files: *f.Files) !void {
        try self.beginProfile(files, .stream_serial_v1);
    }
    fn beginProfile(self: *Export, files: *f.Files, profile: public.Profile) !void {
        var config = options();
        config.profile = profile;
        const result = try started(void, files.run.owner.beginChunkRecordingV1(self.storage, config));
        try result.engine_result;
        try healthy(result.recording_status);
        try t.expect(result.recording_status.incomplete);
        self.exporter = try backend.Exporter.init(self.storage, self.scratch);
        try legacyChunkExportsRejected(files.run.owner);
    }
    fn consume(self: *Export, owner: *music.MusicRuntime, bytes: []const u8) !void {
        var offset: usize = 0;
        while (offset < bytes.len) {
            // Exercise incremental framing even though the producer gave three
            // whole slices. The bounded parser owns the decoded frame lifetime.
            const stop = @min(bytes.len, offset + 73);
            const result = try self.validator.feed(bytes[offset..stop]);
            try t.expect(result.consumed > 0);
            offset += result.consumed;
            if (result.frame) |frame| {
                self.frames += 1;
                if (frame.terminal) |ending| {
                    try t.expect(self.terminal == null);
                    self.terminal = ending;
                }
                var records = frame.records();
                while (try records.next()) |record| switch (record) {
                    .input => |input| {
                        // Existing diagnostics are a cross-check of their real
                        // retained prefix, never a source for chunk capture.
                        if (self.inputs < owner.replayInputs().len) {
                            try t.expectEqualDeep(owner.replayInputs()[@intCast(self.inputs)], input);
                        }
                        try self.cursor.feed(&.{input});
                        self.inputs += 1;
                        switch (input.payload) {
                            .runtime_step => |recorded_step| switch (recorded_step.kind) {
                                .begin => self.begins += 1,
                                .end => self.ends += 1,
                                .control_tick => self.ticks += 1,
                                .render => self.renders += 1,
                                else => return error.UnknownRuntimeStep,
                            },
                            .request => self.requests += 1,
                            .worker => self.workers += 1,
                            .admission => self.admissions += 1,
                            else => {},
                        }
                    },
                    .schedule => |entry| {
                        if (self.schedule < owner.scheduleRecords().len) {
                            try t.expectEqualDeep(owner.scheduleRecords()[@intCast(self.schedule)], entry);
                        }
                        self.schedule += 1;
                    },
                };
            }
        }
    }
    fn accept(self: *Export, owner: *music.MusicRuntime, lease: backend.Lease) !void {
        const exporter = &self.exporter.?;
        const batch = try exporter.encodeLease(lease);
        try self.consume(owner, batch.preamble);
        try self.consume(owner, batch.header);
        try self.consume(owner, batch.payload);
        try exporter.ack(lease);
    }
    fn drain(self: *Export, owner: *music.MusicRuntime) !void {
        if (self.storage.status().state == .active) try t.expectEqual(backend.CaptureResult.retained, self.storage.flush());
        while (try self.exporter.?.poll()) |lease| try self.accept(owner, lease);
    }
    fn success(self: *Export, files: *f.Files) !void {
        const owner = files.run.owner;
        const result = try started(void, owner.endChunkRecordingV1());
        try result.engine_result;
        try t.expectEqual(backend.State.sealed, result.recording_status.state);
        try t.expectEqual(chunks.TerminalReason.none, result.recording_status.reason);
        try t.expect(result.recording_status.successful_end_staged);
        try t.expect(result.recording_status.incomplete and !result.recording_status.terminal_acknowledged);
        try self.drain(owner);
        const framing = try self.validator.finishAtEof();
        try self.cursor.finish();
        const status = try owner.chunkRecordingStatusV1();
        try t.expect(!status.incomplete and status.terminal_acknowledged);
        try t.expectEqual(chunks.TerminalStatus.complete, self.terminal.?.status);
        try t.expectEqual(chunks.TerminalReason.none, self.terminal.?.reason);
        try t.expectEqual(@as(usize, 1), self.begins);
        try t.expectEqual(@as(usize, 1), self.ends);
        try t.expectEqual(self.inputs, self.cursor.records);
        try t.expectEqual(self.inputs, framing.total_inputs);
        try t.expectEqual(self.schedule, framing.total_schedule);
        try t.expectEqual(self.inputs, status.retained_inputs);
        try t.expectEqual(self.schedule, status.retained_schedule);
        try t.expectEqual(owner.tick, self.terminal.?.final_control_tick);
        try t.expectEqual(files.run.renderer.renderFrame(), self.terminal.?.final_control_frame);
        try t.expectEqual(files.run.renderer.callObservation().sequence, self.terminal.?.final_render_call_sequence);
        try t.expectEqualDeep(chunks.Identity.fromHeader(owner.recordingHeader()), framing.identity);
        try legacyChunkExportsRejected(owner);
    }
    fn failedArtifact(self: *Export, files: *f.Files, reason: chunks.TerminalReason) !void {
        try legacyChunkExportsRejected(files.run.owner);
        try self.drain(files.run.owner);
        try t.expectEqual(@as(usize, 0), self.ends);
        try t.expectEqual(chunks.TerminalStatus.recorder_failed, self.terminal.?.status);
        try t.expectEqual(reason, self.terminal.?.reason);
        try t.expectEqual(self.inputs, self.terminal.?.total_inputs);
        try t.expectError(error.RecorderIncomplete, self.validator.finishAtEof());
        try t.expectError(error.IncompleteTrace, self.cursor.finish());
        const status = try files.run.owner.chunkRecordingStatusV1();
        try t.expect(status.incomplete and !status.successful_end_staged);
    }
};

fn tick(files: *f.Files, consumer: *Export) !usize {
    const owner = files.run.owner;
    const before = owner.tick;
    const result = try started(usize, owner.recordChunkControlTickV1(limit));
    const count = try result.engine_result;
    try healthy(result.recording_status);
    try t.expectEqual(before + 1, owner.tick);
    while (try owner.pollPhaseReceiptV1() != null) {}
    try consumer.drain(owner);
    return count;
}
fn render(files: *f.Files, consumer: *Export, output: []f32, frames: u32) !public.RenderObservation {
    const reads = files.reads;
    const renderer = files.run.renderer;
    const before = renderer.renderFrame();
    const call = renderer.callObservation().sequence;
    const result = try started(public.RenderObservation, files.run.owner.recordChunkRenderV1(output, frames));
    const observed = try result.engine_result;
    try healthy(result.recording_status);
    try t.expect(observed.completed);
    try t.expectEqual(frames, observed.requested_frames);
    try t.expectEqual(before, observed.frame_before);
    try t.expectEqual(before + frames, observed.frame_after);
    try t.expectEqual(call, observed.call_sequence_before);
    try t.expectEqual(call + 2, observed.call_sequence_after);
    try t.expectEqual(before + frames, renderer.renderFrame());
    try t.expectEqual(call + 2, renderer.callObservation().sequence);
    try t.expectEqual(reads, files.reads);
    try consumer.drain(files.run.owner);
    return observed;
}
fn step(files: *f.Files, consumer: *Export, frames: u32) !void {
    var output: [512]f32 = undefined;
    try files.workerDrain();
    _ = try tick(files, consumer);
    _ = try render(files, consumer, output[0 .. @as(usize, frames) * 2], frames);
    _ = try tick(files, consumer);
}
fn terminal(files: *f.Files, ticket: Ticket) !Terminal {
    var accepted: usize = 0;
    var result: ?Terminal = null;
    while (try files.run.owner.pollReceiptV1()) |receipt| {
        try t.expectEqual(ticket, receipt.ticket);
        if (receipt.event == .accepted) accepted += 1 else {
            try t.expect(result == null);
            result = receipt.event.terminal;
        }
    }
    try t.expectEqual(@as(usize, 1), accepted);
    return result orelse error.MissingRealTerminal;
}
fn startSource(files: *f.Files, consumer: *Export) !u64 {
    const owner = files.run.owner;
    const request = try owner.start(files.run.bank.?, f.authored.state_source);
    _ = try tick(files, consumer);
    for (0..32) |_| {
        try step(files, consumer, 256);
        const snapshot = try owner.snapshotV1();
        if (snapshot.state == .playing and snapshot.committed_state == f.authored.state_source and owner.pending == null) break;
    }
    try t.expectEqual(f.authored.state_source, (try owner.snapshotV1()).committed_state);
    try t.expectEqual(.playing, (try owner.snapshotV1()).state);
    const result = try terminal(files, request);
    try t.expect(result == .executed);
    // Drain genuine future source-window jobs before tests withhold exporters.
    for (0..8) |_| {
        try files.workerDrain();
        _ = try tick(files, consumer);
    }
    try t.expect(files.reads > 0);
    try t.expectEqual(@as(usize, 4), files.run.renderer.activeVoiceCount());
    return result.executed.effective_frame;
}
fn stopSource(files: *f.Files, consumer: *Export) !void {
    const owner = files.run.owner;
    const request = try owner.submitV1(files.run.bank.?, .{ .stop = .emergency_ramp });
    _ = try tick(files, consumer);
    for (0..16) |_| {
        try step(files, consumer, 256);
        if ((try owner.snapshotV1()).state == .ready and owner.pending == null) break;
    }
    try t.expect((try terminal(files, request)) == .executed);
    for (0..16) |_| {
        const drain = try owner.drainStatusV1();
        if (drain.prepared_stream_windows == 0 and drain.active_music_groups == 0 and drain.retired_music_groups == 0 and drain.live_instances == 0) break;
        try step(files, consumer, 32);
    }
    const drain = try owner.drainStatusV1();
    try t.expectEqual(@as(u32, 0), drain.prepared_stream_windows);
    try t.expectEqual(@as(u32, 0), drain.live_instances);
    try t.expectEqual(@as(u32, 0), drain.active_music_groups + drain.retired_music_groups + drain.pending_plans);
    try files.workerDrain();
    _ = try tick(files, consumer);
}

test "chunk runtime exports more than 4096 real inputs through reused cells with Opus PCM and a real end" {
    const bytes = try f.build();
    defer a.free(bytes);
    const oracle = try f.opusOracle(bytes);
    defer a.free(oracle);
    const consumer = try Export.create();
    defer consumer.destroy();
    const files = try f.Files.create(bytes, f.default_config);
    defer files.finish() catch unreachable;
    try consumer.begin(files);
    const origin = try startSource(files, consumer);
    var output: [2]f32 = undefined;
    var audible = false;
    // 4500 genuine public tick/render calls, plus actual source facts. The
    // 4096-element diagnostics must fill while all chunk cells keep recycling.
    for (0..1500) |_| {
        try files.workerDrain();
        _ = try tick(files, consumer);
        const before = files.run.renderer.renderFrame();
        _ = try render(files, consumer, &output, 1);
        try f.expectOpusPcm(oracle, before - origin, 0, &output);
        audible = audible or f.authored.peak(&output) > 0.001;
        _ = try tick(files, consumer);
    }
    try t.expect(audible);
    try stopSource(files, consumer);
    try consumer.success(files);
    const owner = files.run.owner;
    try t.expect(consumer.inputs > f.record_capacity);
    try t.expect(consumer.ticks + consumer.renders >= 4500);
    try t.expect(consumer.frames > backend.data_cell_count);
    try t.expect(consumer.requests >= 2 and consumer.workers > 0 and consumer.admissions > 0);
    try t.expect(consumer.schedule > 0);
    try t.expectEqual(@as(u64, @intCast(owner.scheduleRecords().len)), consumer.schedule);
    try t.expectEqual(f.record_capacity, owner.replayInputs().len);
    try t.expect(owner.input_lost > 0 and owner.incomplete);
    try t.expect(!owner.recordingHeader().complete);
    try t.expectEqual(@as(u64, 0), (try owner.snapshotV1()).stream_fault_count);
}

test "full chunk queue and held exporter lease fail the render marker but render exactly once and keep driving" {
    const bytes = try f.build();
    defer a.free(bytes);
    const oracle = try f.opusOracle(bytes);
    defer a.free(oracle);
    for ([_]bool{ false, true }) |hold_lease| {
        const consumer = try Export.create();
        defer consumer.destroy();
        const files = try f.Files.create(bytes, f.default_config);
        defer files.finish() catch unreachable;
        const owner = files.run.owner;
        try consumer.begin(files);
        const origin = try startSource(files, consumer);
        var held: ?backend.Lease = null;
        var held_payload: ?[]u8 = null;
        defer if (held_payload) |bytes_copy| a.free(bytes_copy);
        for (0..backend.data_cell_count) |index| {
            const result = try started(usize, owner.recordChunkControlTickV1(limit));
            _ = try result.engine_result;
            try healthy(result.recording_status);
            while (try owner.pollPhaseReceiptV1() != null) {}
            try t.expectEqual(backend.CaptureResult.retained, consumer.storage.flush());
            if (hold_lease and index == 0) {
                held = (try consumer.exporter.?.poll()) orelse return error.MissingLease;
                const batch = try consumer.exporter.?.encodeLease(held.?);
                held_payload = try a.dupe(u8, batch.payload);
            }
        }
        const count = consumer.storage.status().retained_inputs;
        const frame = files.run.renderer.renderFrame();
        const call = files.run.renderer.callObservation().sequence;
        const reads = files.reads;
        var output: [64]f32 = undefined;
        const failed = try started(public.RenderObservation, owner.recordChunkRenderV1(&output, 32));
        const observed = try failed.engine_result;
        try t.expect(observed.completed);
        try t.expectEqual(frame, observed.frame_before);
        try t.expectEqual(frame + 32, observed.frame_after);
        try t.expectEqual(call, observed.call_sequence_before);
        try t.expectEqual(call + 2, observed.call_sequence_after);
        try t.expectEqual(frame + 32, files.run.renderer.renderFrame());
        try t.expectEqual(call + 2, files.run.renderer.callObservation().sequence);
        try t.expectEqual(reads, files.reads);
        try f.expectOpusPcm(oracle, frame - origin, 0, &output);
        try t.expectEqual(backend.State.failed, failed.recording_status.state);
        try t.expectEqual(chunks.TerminalReason.capacity_exhausted, failed.recording_status.reason);
        try t.expectEqual(count, failed.recording_status.retained_inputs);
        if (held) |lease| {
            const batch = try consumer.exporter.?.encodeLease(lease);
            try t.expectEqualSlices(u8, held_payload.?, batch.payload);
            try consumer.accept(owner, lease);
        }
        const before_tick = owner.tick;
        const continued = try started(usize, owner.recordChunkControlTickV1(limit));
        _ = try continued.engine_result;
        try t.expectEqual(before_tick + 1, owner.tick);
        try t.expectEqual(chunks.TerminalReason.capacity_exhausted, continued.recording_status.reason);
        const again = try started(public.RenderObservation, owner.recordChunkRenderV1(&output, 32));
        const second = try again.engine_result;
        try t.expect(second.completed);
        try t.expectEqual(frame + 64, second.frame_after);
        try t.expectEqual(call + 4, second.call_sequence_after);
        try f.expectOpusPcm(oracle, frame + 32 - origin, 0, &output);
        try t.expectEqual(count, again.recording_status.retained_inputs);
        try t.expectEqual(chunks.TerminalReason.capacity_exhausted, again.recording_status.reason);
        try consumer.failedArtifact(files, .capacity_exhausted);
        try t.expectEqual(count + 1, consumer.terminal.?.attempted_input_frontier);
    }
}

const FailingSink = struct {
    calls: usize = 0,
    fn write(raw: *anyopaque, _: u64, _: []const u8) backend.WriteResult {
        const self: *FailingSink = @ptrCast(@alignCast(raw));
        self.calls += 1;
        return .failed;
    }
};

test "exporter failure stays sticky while real engine successes and a native checked tick error remain separate" {
    const bytes = try f.build();
    defer a.free(bytes);
    const consumer = try Export.create();
    defer consumer.destroy();
    const files = try f.Files.create(bytes, f.default_config);
    defer files.finish() catch unreachable;
    const owner = files.run.owner;
    try consumer.begin(files);
    try t.expectEqual(backend.CaptureResult.retained, consumer.storage.flush());
    var sink: FailingSink = .{};
    try t.expectEqual(backend.WriteProgress.failed, try consumer.exporter.?.writeStep(.{ .context = &sink, .writeAt = FailingSink.write }, 64));
    try t.expectEqual(@as(usize, 1), sink.calls);
    const first = try started(usize, owner.recordChunkControlTickV1(limit));
    try t.expectEqual(@as(usize, 0), try first.engine_result);
    try t.expectEqual(@as(u64, 1), owner.tick);
    try t.expectEqual(chunks.TerminalReason.export_failed, first.recording_status.reason);
    try t.expect(first.recording_status.export_failed and first.recording_status.incomplete);
    var output: [64]f32 = undefined;
    const rendered = try started(public.RenderObservation, owner.recordChunkRenderV1(&output, 32));
    const observed = try rendered.engine_result;
    try t.expect(observed.completed);
    try t.expectEqual(@as(u64, 32), observed.frame_after);
    try t.expectEqual(@as(u64, 2), observed.call_sequence_after);
    try t.expectEqual(chunks.TerminalReason.export_failed, rendered.recording_status.reason);
    // Fault setup at a checked lower-driver boundary. This cannot manufacture
    // a successful runtime fact; the actual native method returns Overflow.
    const serial = files.run.control.tick_v1.next;
    files.run.control.tick_v1.next = std.math.maxInt(u64);
    defer if (files.run.control.tick_v1.next == std.math.maxInt(u64)) {
        files.run.control.tick_v1.next = serial;
    };
    const native_error = try started(usize, owner.recordChunkControlTickV1(limit));
    try t.expectError(error.Overflow, native_error.engine_result);
    try t.expectEqual(chunks.TerminalReason.export_failed, native_error.recording_status.reason);
    try t.expectEqual(@as(u64, 1), owner.tick);
    files.run.control.tick_v1.next = serial;
    const recovered = try started(usize, owner.recordChunkControlTickV1(limit));
    try t.expectEqual(@as(usize, 0), try recovered.engine_result);
    try t.expectEqual(@as(u64, 2), owner.tick);
    try t.expectEqual(chunks.TerminalReason.export_failed, recovered.recording_status.reason);
    try t.expectEqual(@as(u64, 1), recovered.recording_status.retained_inputs);
    try t.expect(!recovered.recording_status.successful_end_staged);
    try t.expectEqual(@as(usize, 1), sink.calls);
}

const ForeignCall = struct {
    owner: *music.MusicRuntime,
    result: ?public.Invocation(usize) = null,
    fn run(self: *ForeignCall) void {
        self.result = self.owner.recordChunkControlTickV1(limit);
    }
};

test "chunk argument affinity and old-new wrapper rejection is pure and leaves valid capture usable" {
    const bytes = try f.build();
    defer a.free(bytes);
    const consumer = try Export.create();
    defer consumer.destroy();
    const files = try f.Files.create(bytes, f.default_config);
    defer files.finish() catch unreachable;
    const owner = files.run.owner;
    var invalid = options();
    invalid.profile = .stream_direct_state_serial_v1;
    try notStarted(void, owner.beginChunkRecordingV1(consumer.storage, invalid));
    invalid = options();
    invalid.max_inputs = 1;
    try notStarted(void, owner.beginChunkRecordingV1(consumer.storage, invalid));
    invalid = options();
    invalid.recording_nonce = @splat(0);
    try notStarted(void, owner.beginChunkRecordingV1(consumer.storage, invalid));
    invalid = options();
    invalid.storage_id = 0;
    try notStarted(void, owner.beginChunkRecordingV1(consumer.storage, invalid));
    try t.expectEqual(backend.State.uninitialized, consumer.storage.status().state);
    try t.expectEqual(@as(usize, 0), owner.replayInputs().len);
    try consumer.begin(files);
    const before = try owner.chunkRecordingStatusV1();
    var output: [512]f32 = undefined;
    try notStarted(usize, owner.recordChunkControlTickV1(limit + 1));
    try notStarted(public.RenderObservation, owner.recordChunkRenderV1(output[0..0], 0));
    try notStarted(public.RenderObservation, owner.recordChunkRenderV1(output[0..1], 1));
    try notStarted(public.RenderObservation, owner.recordChunkRenderV1(&output, 257));
    try notStarted(void, owner.beginChunkRecordingV1(consumer.storage, options()));
    try files.run.renderer.registerDeviceCallbacks();
    var registered = true;
    defer if (registered) files.run.renderer.unregisterDeviceCallbacksQuiescent();
    try notStarted(usize, owner.recordChunkControlTickV1(limit));
    try notStarted(public.RenderObservation, owner.recordChunkRenderV1(output[0..2], 1));
    files.run.renderer.unregisterDeviceCallbacksQuiescent();
    registered = false;
    try legacyRejected(owner.recordControlTickV1(limit));
    try legacyRejected(owner.recordRenderV1(output[0..2], 1));
    try legacyRejected(owner.endRecordingV1());
    try legacyRejected(owner.beginRecordingV1(.stream_serial_v1));
    var foreign: ForeignCall = .{ .owner = owner };
    const thread = try std.Thread.spawn(.{}, ForeignCall.run, .{&foreign});
    thread.join();
    switch (foreign.result orelse return error.MissingForeignResult) {
        .not_started => |err| try t.expectEqual(error.WrongThread, err),
        .started => return error.ForeignCallStarted,
    }
    try t.expectEqualDeep(before, try owner.chunkRecordingStatusV1());
    try t.expectEqual(@as(u64, 0), owner.tick);
    try t.expectEqual(@as(u64, 0), files.run.renderer.renderFrame());
    try t.expectEqual(@as(u64, 0), files.run.renderer.callObservation().sequence);
    _ = try tick(files, consumer);
    _ = try render(files, consumer, output[0..2], 1);
    _ = try tick(files, consumer);
    try consumer.success(files);
}

test "retained recorder rejects chunk driving before mutation and retains its legacy success contract" {
    const bytes = try f.build();
    defer a.free(bytes);
    const consumer = try Export.create();
    defer consumer.destroy();
    const files = try f.Files.create(bytes, f.default_config);
    defer files.finish() catch unreachable;
    const owner = files.run.owner;
    try owner.beginRecordingV1(.stream_serial_v1);
    const prefix = owner.replayInputs().len;
    var output: [2]f32 = undefined;
    try notStarted(void, owner.beginChunkRecordingV1(consumer.storage, options()));
    try notStarted(usize, owner.recordChunkControlTickV1(limit));
    try notStarted(public.RenderObservation, owner.recordChunkRenderV1(&output, 1));
    try notStarted(void, owner.endChunkRecordingV1());
    try t.expectEqual(prefix, owner.replayInputs().len);
    try t.expectEqual(backend.State.uninitialized, consumer.storage.status().state);
    try t.expectEqual(@as(u64, 0), owner.tick);
    try t.expectEqual(@as(u64, 0), files.run.renderer.renderFrame());
    _ = try owner.recordControlTickV1(limit);
    try owner.recordRenderV1(&output, 1);
    _ = try owner.recordControlTickV1(limit);
    try owner.endRecordingV1();
    try t.expect(owner.recordingHeader().complete);
    try public.validate(owner.replayInputs());
}

test "pending real stream preparation fails chunk end without a synthetic end and leaves audio callable" {
    const bytes = try f.build();
    defer a.free(bytes);
    const consumer = try Export.create();
    defer consumer.destroy();
    const files = try f.Files.create(bytes, f.default_config);
    defer files.finish() catch unreachable;
    const owner = files.run.owner;
    try consumer.begin(files);
    _ = try owner.start(files.run.bank.?, f.authored.state_source);
    _ = try tick(files, consumer);
    try t.expect(owner.preparing != null or owner.pending != null or owner.in_flight != null);
    const before = consumer.storage.status().retained_inputs;
    const result = try started(void, owner.endChunkRecordingV1());
    // End is the recording closure attempt, so its failure is artifact status,
    // not a fabricated failure from an audio operation that never existed.
    try result.engine_result;
    try t.expectEqual(backend.State.failed, result.recording_status.state);
    try t.expectEqual(chunks.TerminalReason.runtime_closure_failed, result.recording_status.reason);
    try t.expectEqual(before, result.recording_status.retained_inputs);
    try t.expect(!result.recording_status.successful_end_staged);
    var output: [64]f32 = undefined;
    const continued = try started(public.RenderObservation, owner.recordChunkRenderV1(&output, 32));
    try t.expect((try continued.engine_result).completed);
    try t.expectEqual(@as(u64, 32), files.run.renderer.renderFrame());
    try t.expectEqual(@as(u64, 2), files.run.renderer.callObservation().sequence);
    try t.expectEqual(chunks.TerminalReason.runtime_closure_failed, continued.recording_status.reason);
    try consumer.failedArtifact(files, .runtime_closure_failed);
}

test "real renderer quiescence refusal reports started but incomplete advancement without a hidden retry" {
    const bytes = try f.build();
    defer a.free(bytes);
    const consumer = try Export.create();
    defer consumer.destroy();
    const files = try f.Files.create(bytes, f.default_config);
    defer files.finish() catch unreachable;
    const owner = files.run.owner;
    const renderer = files.run.renderer;
    try consumer.begin(files);
    // Acquire an actual public host token, rather than writing device state.
    const token = try renderer.acquireDeviceQuiescence();
    var held = true;
    defer if (held) renderer.releaseDeviceQuiescence(token) catch unreachable;
    var output: [64]f32 = @splat(1);
    const result = try started(public.RenderObservation, owner.recordChunkRenderV1(&output, 32));
    const observed = try result.engine_result;
    try t.expect(!observed.completed);
    try t.expectEqual(@as(u32, 32), observed.requested_frames);
    try t.expectEqual(@as(u64, 0), observed.frame_before);
    try t.expectEqual(@as(u64, 0), observed.frame_after);
    try t.expectEqual(@as(u64, 0), observed.call_sequence_before);
    try t.expectEqual(@as(u64, 0), observed.call_sequence_after);
    try t.expectEqual(@as(u64, 0), renderer.renderFrame());
    try t.expectEqual(@as(u64, 0), renderer.callObservation().sequence);
    for (output) |sample| try t.expectEqual(@as(f32, 0), sample);
    try t.expectEqual(chunks.TerminalReason.runtime_closure_failed, result.recording_status.reason);
    // Releasing the genuine host claim permits the caller's NEXT operation.
    // The already-returned render was neither successful nor retried internally.
    try renderer.releaseDeviceQuiescence(token);
    held = false;
    const next = try started(public.RenderObservation, owner.recordChunkRenderV1(&output, 32));
    const completed = try next.engine_result;
    try t.expect(completed.completed);
    try t.expectEqual(@as(u64, 32), completed.frame_after);
    try t.expectEqual(@as(u64, 2), completed.call_sequence_after);
    try t.expectEqual(chunks.TerminalReason.runtime_closure_failed, next.recording_status.reason);
    try consumer.failedArtifact(files, .runtime_closure_failed);
    try t.expectEqual(@as(usize, 1), consumer.renders);
}

test "real optional streaming input ring saturation leaves chunk evidence healthy and sealable" {
    const bytes = try f.build();
    defer a.free(bytes);
    const consumer = try Export.create();
    defer consumer.destroy();
    const ring = try a.create(f.rt.StreamingInputRing);
    defer a.destroy(ring);
    ring.* = .{};
    const files = try f.Files.create(bytes, f.default_config);
    defer files.finish() catch unreachable;
    const owner = files.run.owner;
    const control = files.run.control;
    try t.expect(control.streaming_inputs == null);
    // Attach only an empty optional diagnostic sink, before capture starts.
    // Every item filling it is delivered by actual production acceptance.
    control.streaming_inputs = ring;
    try consumer.begin(files);
    var cycles: usize = 0;
    for (0..80) |_| {
        _ = try startSource(files, consumer);
        try stopSource(files, consumer);
        cycles += 1;
        if (control.stream_input_overflow != 0) break;
    }
    try t.expect(cycles > 1);
    try t.expect(control.stream_input_overflow > 0);
    try t.expectEqual(@as(u64, 0), control.stream_input_evidence_failures);
    try t.expectEqual(@as(u64, 0), (try owner.snapshotV1()).stream_fault_count);
    try healthy(try owner.chunkRecordingStatusV1());
    try t.expectError(error.IncompleteTrace, control.requireStreamingTraceComplete());
    try consumer.success(files);
    try t.expect(consumer.workers > 0 and consumer.admissions > 0);
    try t.expect(consumer.requests >= cycles * 2);
    try t.expect(consumer.schedule > 0);
    // Consume the genuine diagnostic prefix only after saturation was proven.
    var retained: usize = 0;
    while (ring.pop()) |_| retained += 1;
    try t.expect(retained > 0 and retained <= 256);
}

test "genuine streaming evidence failure poisons only recording while the actual tick still starts" {
    const bytes = try f.build();
    defer a.free(bytes);
    const consumer = try Export.create();
    defer consumer.destroy();
    const files = try f.Files.create(bytes, f.default_config);
    defer files.finish() catch unreachable;
    const owner = files.run.owner;
    try consumer.begin(files);
    // Failure injection only: missing authoritative evidence is irrecoverable.
    // No successful input, admission, Worker result, or schedule is synthesized.
    files.run.control.stream_input_evidence_failures = 1;
    const result = try started(usize, owner.recordChunkControlTickV1(limit));
    try t.expectEqual(@as(usize, 0), try result.engine_result);
    try t.expectEqual(@as(u64, 1), owner.tick);
    try t.expectEqual(backend.State.failed, result.recording_status.state);
    try t.expectEqual(chunks.TerminalReason.runtime_closure_failed, result.recording_status.reason);
    try t.expectEqual(@as(u64, 1), result.recording_status.retained_inputs);
    // Even repairing this test counter cannot restore the failed recording.
    files.run.control.stream_input_evidence_failures = 0;
    const again = try started(usize, owner.recordChunkControlTickV1(limit));
    try t.expectEqual(@as(usize, 0), try again.engine_result);
    try t.expectEqual(@as(u64, 2), owner.tick);
    try t.expectEqual(chunks.TerminalReason.runtime_closure_failed, again.recording_status.reason);
    try consumer.failedArtifact(files, .runtime_closure_failed);
}

/// Test-only bounded barriers. A missing hook or failed writer cannot leave
/// either participant spinning forever; cancellation also releases every wait.
fn waitForChunkTestFlag(flag: *const std.atomic.Value(bool), cancel: *const std.atomic.Value(bool)) bool {
    for (0..1_000_000) |_| {
        if (flag.load(.acquire)) return true;
        if (cancel.load(.acquire)) return false;
        std.Thread.yield() catch {};
    }
    return false;
}

const ExportFailureDuringRender = struct {
    renderer: *f.rt.RuntimeRenderer,
    exporter: *backend.Exporter,
    storage: *backend.Storage,
    output: []const f32,
    frame_before: u64,
    gate_entered: std.atomic.Value(bool) = .init(false),
    writer_done: std.atomic.Value(bool) = .init(false),
    cancel: std.atomic.Value(bool) = .init(false),
    triggered: bool = false,
    hook_failure: ?anyerror = null,
    writer_failure: ?anyerror = null,
    write_result: ?backend.WriteProgress = null,
    sink: FailingSink = .{},
    frame_at_hook: u64 = 0,
    call_at_hook: u64 = 0,
    call_at_write: u64 = 0,
    call_after_write: u64 = 0,
    audible_prefix: bool = false,
    active_voices: usize = 0,
    failure_visible_in_render: bool = false,
    writer_thread: ?std.Thread.Id = null,

    fn hook(raw: *anyopaque, stage: f.rt.scheduler.GateStage) void {
        const self: *ExportFailureDuringRender = @ptrCast(@alignCast(raw));
        if (stage != .before_span or self.triggered) return;
        const frame = self.renderer.renderFrame();
        // The first real span has already produced PCM. Pause before a later
        // span of this SAME render invocation, while its sequence is still odd.
        if (frame <= self.frame_before) return;
        self.triggered = true;
        self.frame_at_hook = frame;
        self.call_at_hook = self.renderer.callObservation().sequence;
        self.active_voices = self.renderer.activeVoiceCount();
        const mixed_frames = frame - self.frame_before;
        if (mixed_frames > self.output.len / 2) {
            self.hook_failure = error.InvalidMixedPrefix;
            self.cancel.store(true, .release);
            return;
        }
        self.audible_prefix = f.authored.peak(self.output[0 .. @as(usize, @intCast(mixed_frames)) * 2]) > 0.001;
        self.gate_entered.store(true, .release);
        if (!waitForChunkTestFlag(&self.writer_done, &self.cancel)) {
            self.hook_failure = error.ExporterBarrierTimedOut;
            self.cancel.store(true, .release);
            return;
        }
        // Only atomically published recorder state is inspected here. Plain
        // writer results/sink fields are read by the host after thread.join().
        const status = self.storage.status();
        self.failure_visible_in_render = status.export_failed and status.reason == .export_failed and
            self.renderer.callObservation().sequence == self.call_at_hook;
    }
    fn writer(self: *ExportFailureDuringRender) void {
        defer self.writer_done.store(true, .release);
        self.writer_thread = std.Thread.getCurrentId();
        if (!waitForChunkTestFlag(&self.gate_entered, &self.cancel)) {
            self.writer_failure = error.RenderBarrierTimedOut;
            return;
        }
        if (self.cancel.load(.acquire)) {
            self.writer_failure = error.RenderBarrierCancelled;
            return;
        }
        self.call_at_write = self.renderer.callObservation().sequence;
        // This is the only exporter caller from spawn through join. Its
        // existing address, Scratch, lease ownership and encoder never move.
        self.write_result = self.exporter.writeStep(.{ .context = &self.sink, .writeAt = FailingSink.write }, 64) catch |err| {
            self.writer_failure = err;
            return;
        };
        self.call_after_write = self.renderer.callObservation().sequence;
    }
};

test "real exporter fails concurrently between audible render spans without interrupting PCM or retrying audio" {
    const bytes = try f.build();
    defer a.free(bytes);
    const oracle = try f.opusOracle(bytes);
    defer a.free(oracle);
    const consumer = try Export.create();
    defer consumer.destroy();
    const files = try f.Files.create(bytes, f.default_config);
    defer files.finish() catch unreachable;
    const owner = files.run.owner;
    const renderer = files.run.renderer;
    try consumer.begin(files);
    const origin = try startSource(files, consumer);
    var before_pcm: [512]f32 = undefined;
    const before_origin = renderer.renderFrame();
    _ = try render(files, consumer, &before_pcm, 256);
    try f.expectOpusPcm(oracle, before_origin - origin, 0, &before_pcm);
    try t.expect(f.authored.peak(&before_pcm) > 0.001);
    // Leave a real completed Control marker/fact batch ready for the exporter.
    // All prior batches were consumed and acknowledged by the same consumer.
    const tick_result = try started(usize, owner.recordChunkControlTickV1(limit));
    _ = try tick_result.engine_result;
    try healthy(tick_result.recording_status);
    while (try owner.pollPhaseReceiptV1() != null) {}
    try t.expectEqual(backend.CaptureResult.retained, consumer.storage.flush());
    const frame = renderer.renderFrame();
    const call = renderer.callObservation().sequence;
    const reads = files.reads;
    var during_pcm: [512]f32 = @splat(0);
    var race: ExportFailureDuringRender = .{
        .renderer = renderer,
        .exporter = &consumer.exporter.?,
        .storage = consumer.storage,
        .output = &during_pcm,
        .frame_before = frame,
    };
    const writer = try std.Thread.spawn(.{}, ExportFailureDuringRender.writer, .{&race});
    var joined = false;
    defer {
        race.cancel.store(true, .release);
        if (!joined) writer.join();
        files.run.control.scheduled.test_hook = null;
    }
    files.run.control.scheduled.test_hook = .{ .context = &race, .call = ExportFailureDuringRender.hook };
    const invocation = owner.recordChunkRenderV1(&during_pcm, 256);
    files.run.control.scheduled.test_hook = null;
    race.cancel.store(true, .release);
    writer.join();
    joined = true;
    // No plain writer-owned field is read until after the join above.
    if (race.hook_failure) |err| return err;
    if (race.writer_failure) |err| return err;
    try t.expect(race.triggered and race.audible_prefix and race.failure_visible_in_render);
    try t.expect(race.writer_thread.? != std.Thread.getCurrentId());
    try t.expectEqual(@as(usize, 4), race.active_voices);
    try t.expect(race.frame_at_hook > frame and race.frame_at_hook < frame + 256);
    try t.expectEqual(call + 1, race.call_at_hook);
    try t.expectEqual(call + 1, race.call_at_write);
    try t.expectEqual(call + 1, race.call_after_write);
    try t.expectEqual(backend.WriteProgress.failed, race.write_result.?);
    try t.expectEqual(@as(usize, 1), race.sink.calls);
    const result = try started(public.RenderObservation, invocation);
    const observed = try result.engine_result;
    try t.expect(observed.completed);
    try t.expectEqual(@as(u32, 256), observed.requested_frames);
    try t.expectEqual(frame, observed.frame_before);
    try t.expectEqual(frame + 256, observed.frame_after);
    try t.expectEqual(call, observed.call_sequence_before);
    try t.expectEqual(call + 2, observed.call_sequence_after);
    try t.expectEqual(frame + 256, renderer.renderFrame());
    try t.expectEqual(call + 2, renderer.callObservation().sequence);
    try t.expectEqual(reads, files.reads);
    try f.expectOpusPcm(oracle, frame - origin, 0, &during_pcm);
    try t.expect(f.authored.peak(&during_pcm) > 0.001);
    try t.expectEqual(backend.State.failed, result.recording_status.state);
    try t.expectEqual(chunks.TerminalReason.export_failed, result.recording_status.reason);
    try t.expect(result.recording_status.export_failed and result.recording_status.incomplete);
    const retained = result.recording_status.retained_inputs;
    const tick_before = owner.tick;
    const continued = try started(usize, owner.recordChunkControlTickV1(limit));
    _ = try continued.engine_result;
    try t.expectEqual(tick_before + 1, owner.tick);
    try t.expectEqual(chunks.TerminalReason.export_failed, continued.recording_status.reason);
    var after_pcm: [512]f32 = undefined;
    const next = try started(public.RenderObservation, owner.recordChunkRenderV1(&after_pcm, 256));
    const after = try next.engine_result;
    try t.expect(after.completed);
    try t.expectEqual(frame + 256, after.frame_before);
    try t.expectEqual(frame + 512, after.frame_after);
    try t.expectEqual(call + 2, after.call_sequence_before);
    try t.expectEqual(call + 4, after.call_sequence_after);
    try t.expectEqual(frame + 512, renderer.renderFrame());
    try t.expectEqual(call + 4, renderer.callObservation().sequence);
    try f.expectOpusPcm(oracle, frame + 256 - origin, 0, &after_pcm);
    try t.expect(f.authored.peak(&after_pcm) > 0.001);
    try t.expectEqual(reads, files.reads);
    try t.expectEqual(retained, next.recording_status.retained_inputs);
    try t.expectEqual(chunks.TerminalReason.export_failed, next.recording_status.reason);
    try t.expectEqual(@as(usize, 1), race.sink.calls);
    try legacyChunkExportsRejected(owner);
}

fn notStartedWithError(comptime T: type, invocation: public.Invocation(T), expected: anyerror) !void {
    switch (invocation) {
        .not_started => |err| try t.expectEqual(expected, err),
        .started => return error.ReentrantOwnerOperationStarted,
    }
}
const ReentrantChunkCalls = struct {
    owner: *music.MusicRuntime,
    storage: *backend.Storage,
    expected: anyerror = error.InvalidState,
    calls: usize = 0,
    failure: ?anyerror = null,
    nested_output: [2]f32 = .{ 0.375, -0.625 },
    const Frontier = struct {
        tick: u64,
        stream_tick: u64,
        frame: u64,
        call: u64,
        input_order: u64,
        diagnostic_inputs: usize,
        diagnostic_schedule: usize,
        next_command: u64,
        next_control: u64,
        next_reservation: u64,
        next_batch: u64,
        cursor_records: u64,
        status: backend.Status,
    };
    fn frontier(self: *const ReentrantChunkCalls) Frontier {
        const owner = self.owner;
        return .{
            .tick = owner.tick,
            .stream_tick = owner.control.stream_control_tick,
            .frame = owner.renderer.renderFrame(),
            .call = owner.renderer.callObservation().sequence,
            .input_order = owner.input_order,
            .diagnostic_inputs = owner.replayInputs().len,
            .diagnostic_schedule = owner.scheduleRecords().len,
            .next_command = owner.control.next_sequence.load(.acquire),
            .next_control = owner.control.next_control_sequence,
            .next_reservation = owner.control.instanceReservationFrontier(),
            .next_batch = owner.control.scheduled.next_batch_id,
            .cursor_records = owner.public_recording.chunk_cursor.?.records,
            .status = self.storage.status(),
        };
    }
    fn hook(raw: *anyopaque, stage: f.rt.scheduler.GateStage) void {
        const self: *ReentrantChunkCalls = @ptrCast(@alignCast(raw));
        if (stage != .before_span or self.calls != 0) return;
        // Mark entered first: a broken nested-render guard cannot recursively
        // re-enter this test callback without bound.
        self.calls += 1;
        self.observe() catch |err| {
            self.failure = err;
        };
    }
    fn tickHook(raw: *anyopaque, stage: music.MusicRuntime.TickStage) void {
        const self: *ReentrantChunkCalls = @ptrCast(@alignCast(raw));
        if (stage != .before_music_publish or self.calls != 0) return;
        self.calls += 1;
        self.observe() catch |err| {
            self.failure = err;
        };
    }
    fn observe(self: *ReentrantChunkCalls) !void {
        const before = self.frontier();
        try t.expect(self.owner.public_recording.driving);
        if (self.expected == error.ConcurrentControl) {
            try t.expect(self.owner.control_guard.load(.acquire));
            try t.expect(self.owner.control.control_active.load(.acquire));
            try t.expectEqual(@as(u64, 0), before.call & 1);
        } else {
            try t.expectEqual(@as(u64, 1), before.call & 1);
        }
        try healthy(before.status);
        try notStartedWithError(usize, self.owner.recordChunkControlTickV1(limit), self.expected);
        try t.expectEqualDeep(before, self.frontier());
        try notStartedWithError(public.RenderObservation, self.owner.recordChunkRenderV1(&self.nested_output, 1), self.expected);
        try t.expectEqualSlices(f32, &.{ 0.375, -0.625 }, &self.nested_output);
        try t.expectEqualDeep(before, self.frontier());
        try notStartedWithError(void, self.owner.endChunkRecordingV1(), self.expected);
        try t.expectEqualDeep(before, self.frontier());
    }
};

test "actual Control and render hooks reject nested chunk calls purely while the outer audible session completes" {
    const bytes = try f.build();
    defer a.free(bytes);
    const oracle = try f.opusOracle(bytes);
    defer a.free(oracle);
    const consumer = try Export.create();
    defer consumer.destroy();
    const files = try f.Files.create(bytes, f.default_config);
    defer files.finish() catch unreachable;
    const owner = files.run.owner;
    try consumer.begin(files);
    const origin = try startSource(files, consumer);
    const tick_entry = owner.tick;
    const tick_count = consumer.ticks;
    const render_count = consumer.renders;
    var control_hook: ReentrantChunkCalls = .{ .owner = owner, .storage = consumer.storage, .expected = error.ConcurrentControl };
    owner.test_tick_hook = .{ .context = &control_hook, .call = ReentrantChunkCalls.tickHook };
    defer owner.test_tick_hook = null;
    _ = try tick(files, consumer);
    owner.test_tick_hook = null;
    if (control_hook.failure) |err| return err;
    try t.expectEqual(@as(usize, 1), control_hook.calls);
    try t.expectEqualSlices(f32, &.{ 0.375, -0.625 }, &control_hook.nested_output);
    try t.expectEqual(tick_entry + 1, owner.tick);
    try t.expectEqual(tick_count + 1, consumer.ticks);
    try t.expectEqual(render_count, consumer.renders);
    const frame = files.run.renderer.renderFrame();
    const call = files.run.renderer.callObservation().sequence;
    const tick_before = owner.tick;
    const render_markers = consumer.renders;
    const tick_markers = consumer.ticks;
    var hook: ReentrantChunkCalls = .{ .owner = owner, .storage = consumer.storage };
    files.run.control.scheduled.test_hook = .{ .context = &hook, .call = ReentrantChunkCalls.hook };
    defer files.run.control.scheduled.test_hook = null;
    var output: [512]f32 = undefined;
    const observed = try render(files, consumer, &output, 256);
    files.run.control.scheduled.test_hook = null;
    if (hook.failure) |err| return err;
    try t.expectEqual(@as(usize, 1), hook.calls);
    try t.expectEqualSlices(f32, &.{ 0.375, -0.625 }, &hook.nested_output);
    try t.expect(observed.completed);
    try t.expectEqual(frame + 256, observed.frame_after);
    try t.expectEqual(call + 2, observed.call_sequence_after);
    try t.expectEqual(tick_before, owner.tick);
    try t.expectEqual(render_markers + 1, consumer.renders);
    try t.expectEqual(tick_markers, consumer.ticks);
    try f.expectOpusPcm(oracle, frame - origin, 0, &output);
    try t.expect(f.authored.peak(&output) > 0.001);
    _ = try tick(files, consumer);
    try stopSource(files, consumer);
    try consumer.success(files);
}

fn stateResources() !*public.SnapshotResources {
    const value = try a.create(public.SnapshotResources);
    value.* = .{};
    return value;
}
fn stateResult(comptime T: type, invocation: public.Invocation(T)) !T {
    const result = try started(T, invocation);
    try healthy(result.recording_status);
    return result.engine_result;
}
fn captureDirect(files: *f.Files, consumer: *Export, resources: *public.SnapshotResources) !void {
    const owner = files.run.owner;
    try files.workerDrain();
    _ = try tick(files, consumer);
    const frame = files.run.renderer.renderFrame();
    const ticket = try stateResult(save.TicketV1, owner.recordChunkCaptureStateV1(files.run.bank.?));
    try consumer.drain(owner);
    try t.expectEqual(.pending, try stateResult(save.PollV1, owner.recordChunkPollCaptureStateV1(ticket, resources)));
    try consumer.drain(owner);
    _ = try tick(files, consumer);
    var output: [512]f32 = undefined;
    _ = try render(files, consumer, &output, 256);
    try t.expect(!owner.resident_state.?.terminal);
    const before_tick = owner.tick;
    const result = try stateResult(save.PollV1, owner.recordChunkPollCaptureStateV1(ticket, resources));
    try t.expect(result == .ready);
    try t.expectEqual(before_tick, owner.tick);
    try t.expectEqual(frame, result.ready.capture_frame);
    try t.expectEqual(resources.snapshot.length, result.ready.byte_size);
    try t.expectEqualDeep(save.hash(resources.snapshot.slice()), result.ready.hash);
    const decoded = try a.create(save.Decoded);
    defer a.destroy(decoded);
    try save.decode(resources.snapshot.slice(), decoded);
    try t.expectEqual(save.stream_direct_profile_version, decoded.header.profile_version);
    try public.requireDirectSnapshot(decoded);
    try t.expectEqualDeep(save.resource(decoded, resources.snapshot.slice()), resources.resource.?);
    try consumer.drain(owner);
    try stateResult(void, owner.recordChunkAcknowledgeCaptureV1(ticket));
    try consumer.drain(owner);
    try t.expect(owner.resident_state == null);
}
fn failedResult(comptime T: type, invocation: public.Invocation(T), reason: chunks.TerminalReason) !T {
    const result = try started(T, invocation);
    try t.expectEqual(backend.State.failed, result.recording_status.state);
    try t.expectEqual(reason, result.recording_status.reason);
    try t.expect(result.recording_status.incomplete and !result.recording_status.successful_end_staged);
    return result.engine_result;
}
fn failedTick(files: *f.Files, reason: chunks.TerminalReason) !void {
    const before = files.run.owner.tick;
    _ = try failedResult(usize, files.run.owner.recordChunkControlTickV1(limit), reason);
    try t.expectEqual(before + 1, files.run.owner.tick);
    while (try files.run.owner.pollPhaseReceiptV1() != null) {}
}
fn failedRender(files: *f.Files, reason: chunks.TerminalReason, output: []f32, frames: u32) !void {
    const before = files.run.renderer.callObservation();
    const reads = files.reads;
    const result = try failedResult(public.RenderObservation, files.run.owner.recordChunkRenderV1(output, frames), reason);
    try t.expect(result.completed);
    try t.expectEqual(before.sequence + 2, result.call_sequence_after);
    try t.expectEqual(reads, files.reads);
}
fn failedStop(files: *f.Files, reason: chunks.TerminalReason) !void {
    const owner = files.run.owner;
    const request = try owner.submitV1(files.run.bank.?, .{ .stop = .emergency_ramp });
    try failedTick(files, reason);
    var output: [512]f32 = undefined;
    for (0..32) |_| {
        try files.workerDrain();
        try failedTick(files, reason);
        try failedRender(files, reason, &output, 256);
        try failedTick(files, reason);
        const drain = try owner.drainStatusV1();
        if ((try owner.snapshotV1()).state == .ready and owner.pending == null and
            drain.prepared_stream_windows + drain.live_instances + drain.active_music_groups + drain.retired_music_groups + drain.pending_plans == 0) break;
    }
    try t.expect((try terminal(files, request)) == .executed);
    const drain = try owner.drainStatusV1();
    try t.expectEqual(@as(u32, 0), drain.prepared_stream_windows + drain.live_instances + drain.active_music_groups + drain.retired_music_groups + drain.pending_plans);
    try files.workerDrain();
    try failedTick(files, reason);
}

test "chunk DIRECT profile admission rejects active-fill snapshot and resource capacity before owner side effects" {
    const bytes = try f.build();
    defer a.free(bytes);
    {
        const consumer = try Export.create();
        defer consumer.destroy();
        var config = direct_config;
        config.snapshot_profile = .stream_fill_v1;
        const files = try f.Files.create(bytes, config);
        defer files.finish() catch unreachable;
        var opts = options();
        opts.profile = .stream_direct_state_serial_v1;
        try notStarted(void, files.run.owner.beginChunkRecordingV1(consumer.storage, opts));
        try t.expectEqual(backend.State.uninitialized, consumer.storage.status().state);
        try t.expectEqual(@as(u64, 0), files.run.owner.tick);
        try t.expectEqual(@as(usize, 0), files.run.owner.replayInputs().len);
    }
    // This occupied table was captured through the real owner and fence. It is
    // used only to test capacity; no encoded snapshot or poll result is invented.
    const occupied = try stateResources();
    defer a.destroy(occupied);
    {
        const consumer = try Export.create();
        defer consumer.destroy();
        const files = try f.Files.create(bytes, direct_config);
        defer files.finish() catch unreachable;
        try consumer.beginProfile(files, .stream_direct_state_serial_v1);
        _ = try startSource(files, consumer);
        try captureDirect(files, consumer, occupied);
        try stopSource(files, consumer);
        try consumer.success(files);
    }
    const consumer = try Export.create();
    defer consumer.destroy();
    const files = try f.Files.create(bytes, direct_config);
    defer files.finish() catch unreachable;
    const owner = files.run.owner;
    const empty = try stateResources();
    defer a.destroy(empty);
    try consumer.beginProfile(files, .stream_direct_state_serial_v1);
    const initial = try owner.chunkRecordingStatusV1();
    const next = owner.ingress.next_ticket.load(.acquire);
    try notStarted(Ticket, owner.recordChunkRestoreStateV1(files.run.bank.?, empty));
    try t.expectEqual(next, owner.ingress.next_ticket.load(.acquire));
    try t.expect(owner.resident_state == null);
    try t.expectEqualDeep(initial, try owner.chunkRecordingStatusV1());
    const ticket = try stateResult(save.TicketV1, owner.recordChunkCaptureStateV1(files.run.bank.?));
    try consumer.drain(owner);
    const before = try owner.chunkRecordingStatusV1();
    const incarnation = owner.resident_state.?.incarnation;
    try notStarted(save.PollV1, owner.recordChunkPollCaptureStateV1(ticket, occupied));
    try notStarted(void, owner.recordChunkAcknowledgeCaptureV1(ticket));
    try notStarted(save.TicketV1, owner.recordChunkCaptureStateV1(files.run.bank.?));
    try t.expectEqual(incarnation, owner.resident_state.?.incarnation);
    try t.expectEqualDeep(before, try owner.chunkRecordingStatusV1());
    _ = try tick(files, consumer);
    var output: [512]f32 = undefined;
    _ = try render(files, consumer, &output, 256);
    try t.expect((try stateResult(save.PollV1, owner.recordChunkPollCaptureStateV1(ticket, empty))) == .ready);
    try stateResult(void, owner.recordChunkAcknowledgeCaptureV1(ticket));
    try consumer.drain(owner);
    _ = try tick(files, consumer);
    try consumer.success(files);
}

test "full chunk queue preserves the real capture ticket then poll ack and audible progression after failure" {
    const bytes = try f.build();
    defer a.free(bytes);
    const consumer = try Export.create();
    defer consumer.destroy();
    const files = try f.Files.create(bytes, direct_config);
    defer files.finish() catch unreachable;
    const resources = try stateResources();
    defer a.destroy(resources);
    const owner = files.run.owner;
    try consumer.beginProfile(files, .stream_direct_state_serial_v1);
    _ = try startSource(files, consumer);
    for (0..backend.data_cell_count) |_| {
        _ = try stateResult(usize, owner.recordChunkControlTickV1(limit));
        while (try owner.pollPhaseReceiptV1() != null) {}
        try t.expectEqual(backend.CaptureResult.retained, consumer.storage.flush());
    }
    const before = consumer.storage.status().retained_inputs;
    const next_incarnation = owner.resident_incarnation + 1;
    const ticket = try failedResult(save.TicketV1, owner.recordChunkCaptureStateV1(files.run.bank.?), .capacity_exhausted);
    try t.expectEqual(ticket.incarnation, owner.resident_state.?.incarnation);
    try t.expectEqual(next_incarnation, ticket.incarnation);
    try t.expectEqual(next_incarnation, owner.resident_incarnation);
    try t.expectEqual(.pending, try failedResult(save.PollV1, owner.recordChunkPollCaptureStateV1(ticket, resources), .capacity_exhausted));
    try failedTick(files, .capacity_exhausted);
    var output: [512]f32 = undefined;
    try failedRender(files, .capacity_exhausted, &output, 256);
    try t.expect(f.authored.peak(&output) > 0.001);
    const ready = try failedResult(save.PollV1, owner.recordChunkPollCaptureStateV1(ticket, resources), .capacity_exhausted);
    try t.expect(ready == .ready);
    try t.expectEqualDeep(save.hash(resources.snapshot.slice()), ready.ready.hash);
    try failedResult(void, owner.recordChunkAcknowledgeCaptureV1(ticket), .capacity_exhausted);
    try t.expect(owner.resident_state == null);
    try failedStop(files, .capacity_exhausted);
    try consumer.failedArtifact(files, .capacity_exhausted);
    try t.expectEqual(before, consumer.storage.status().retained_inputs);
    try t.expectEqual(next_incarnation, owner.resident_incarnation);
}

test "chunk exporter failure after real restore keeps poll ack results and late cancelled Worker ownership honest" {
    const bytes = try f.build();
    defer a.free(bytes);
    for ([_]bool{ false, true }) |raw_cancel_first| {
        const consumer = try Export.create();
        defer consumer.destroy();
        const files = try f.Files.create(bytes, direct_config);
        defer files.finish() catch unreachable;
        const resources = try stateResources();
        defer a.destroy(resources);
        const owner = files.run.owner;
        try consumer.beginProfile(files, .stream_direct_state_serial_v1);
        _ = try startSource(files, consumer);
        try captureDirect(files, consumer, resources);
        try stopSource(files, consumer);
        const next = owner.ingress.next_ticket.load(.acquire);
        const ticket = try stateResult(Ticket, owner.recordChunkRestoreStateV1(files.run.bank.?, resources));
        try t.expectEqual(next, ticket.request_id);
        try t.expectEqual(next + 1, owner.ingress.next_ticket.load(.acquire));
        if (raw_cancel_first) {
            _ = try stateResult(usize, owner.recordChunkControlTickV1(limit));
            while (try owner.pollPhaseReceiptV1() != null) {}
            try t.expectEqual(@as(u32, 4), (try owner.drainStatusV1()).prepared_stream_windows);
        }
        try t.expectEqual(backend.CaptureResult.retained, consumer.storage.flush());
        var sink: FailingSink = .{};
        try t.expectEqual(backend.WriteProgress.failed, try consumer.exporter.?.writeStep(.{ .context = &sink, .writeAt = FailingSink.write }, 64));
        try t.expectEqual(@as(usize, 1), sink.calls);
        if (raw_cancel_first) {
            // No chunk status, poll or tick has serviced the asynchronous exporter
            // failure. Ordinary cancel must still reach the real outstanding job.
            try owner.cancelRestoreV1(ticket);
        } else {
            try t.expectEqual(.pending, try failedResult(save.RestorePollV1, owner.recordChunkPollRestoreStateV1(ticket), .export_failed));
            try failedTick(files, .export_failed);
            try t.expectEqual(@as(u32, 4), (try owner.drainStatusV1()).prepared_stream_windows);
            try owner.cancelRestoreV1(ticket);
        }
        const polled = try failedResult(save.RestorePollV1, owner.recordChunkPollRestoreStateV1(ticket), .export_failed);
        try t.expect(polled == .failed);
        try notStarted(void, owner.recordChunkAcknowledgeRestoreV1(ticket));
        try t.expectEqual(chunks.TerminalReason.export_failed, (try owner.chunkRecordingStatusV1()).reason);
        try t.expect(owner.resident_state != null);
        const reads = files.reads;
        try files.workerDrain();
        try t.expectEqual(reads, files.reads);
        var cancelled: usize = 0;
        for (owner.owned_streaming.?.jobs) |job| {
            if (job.state.load(.acquire) == .free or job.descriptor.group != ticket.request_id) continue;
            try t.expectEqual(.completed, job.state.load(.acquire));
            try t.expectEqual(.cancelled, job.outcome);
            cancelled += 1;
        }
        try t.expectEqual(@as(usize, 4), cancelled);
        try failedTick(files, .export_failed);
        const collected = try failedResult(save.RestorePollV1, owner.recordChunkPollRestoreStateV1(ticket), .export_failed);
        try t.expect(collected == .failed);
        try t.expectEqual(polled.failed, collected.failed);
        try failedResult(void, owner.recordChunkAcknowledgeRestoreV1(ticket), .export_failed);
        try t.expect(owner.resident_state == null);
        try t.expectEqual(@as(u32, 0), (try owner.drainStatusV1()).prepared_stream_windows);
        try owner.owned_streaming.?.verifyReplayComplete();
        const receipt = try terminal(files, ticket);
        try t.expect(receipt == .rejected);
        try t.expectEqual(polled.failed, receipt.rejected);
        var output: [64]f32 = undefined;
        try failedRender(files, .export_failed, &output, 32);
        for (output) |sample| try t.expectEqual(@as(f32, 0), sample);
        try failedResult(void, owner.endChunkRecordingV1(), .export_failed);
        try t.expectEqual(next + 1, owner.ingress.next_ticket.load(.acquire));
        try t.expectEqual(@as(usize, 1), sink.calls);
        try t.expect((try owner.chunkRecordingStatusV1()).incomplete);
    }
}

test "chunk DIRECT end refuses a real unacknowledged capture without hiding its later poll and ack" {
    const bytes = try f.build();
    defer a.free(bytes);
    const consumer = try Export.create();
    defer consumer.destroy();
    const files = try f.Files.create(bytes, direct_config);
    defer files.finish() catch unreachable;
    const resources = try stateResources();
    defer a.destroy(resources);
    const owner = files.run.owner;
    try consumer.beginProfile(files, .stream_direct_state_serial_v1);
    const ticket = try stateResult(save.TicketV1, owner.recordChunkCaptureStateV1(files.run.bank.?));
    try consumer.drain(owner);
    try failedResult(void, owner.endChunkRecordingV1(), .runtime_closure_failed);
    try failedTick(files, .runtime_closure_failed);
    var output: [512]f32 = undefined;
    try failedRender(files, .runtime_closure_failed, &output, 256);
    try t.expect((try failedResult(save.PollV1, owner.recordChunkPollCaptureStateV1(ticket, resources), .runtime_closure_failed)) == .ready);
    try failedResult(void, owner.recordChunkAcknowledgeCaptureV1(ticket), .runtime_closure_failed);
    try t.expect(owner.resident_state == null);
    try consumer.failedArtifact(files, .runtime_closure_failed);
}

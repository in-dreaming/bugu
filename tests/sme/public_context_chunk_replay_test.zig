//! Real profile-7 typed host-call recording, immutable publication and replay.
//! Fixed scratch and per-render PCM; no injected Ready, plan, receipt or result.
const std = @import("std");
const f = @import("sme-public-context-stream-fixture");
const music = f.music;
const trace = music.trace;
const public = music.PublicReplayV1;
const replay = music.PublicChunkReplayV1;
const publisher = @import("sme-author-chunk-recording-export");
const backend = trace.chunk_recording;
const chunks = trace.chunks;
const proof = trace.chunk_pcm_proof;
const a = std.testing.allocator;
const t = std.testing;
const limit = f.rt.max_control_drain;
const max_records = 60_000;
const max_output_bytes = 128 * 1024 * 1024;
// Every step is bounded; each live writer additionally enforces 16 MiB before I/O.
const export_steps = max_records;
const Ticket = music.MusicRequestTicketV1;
const Receipt = music.MusicRuntimeReceiptV1;
const Terminal = @FieldType(@FieldType(Receipt, "event"), "terminal");
const rounded_low: f32 = 0.5 - 1.0 / 262144.0;
const rounded_high: f32 = 0.5 + 1.0 / 262144.0;
const below_threshold: f32 = 0.5 - 3.0 / 262144.0;
fn limits() replay.Source.Limits {
    return .{ .container = .{ .max_total_inputs = max_records, .max_total_schedule = max_records, .max_frames = 40_000, .max_total_bytes = max_output_bytes }, .max_read_calls = 1_000_000, .max_parser_calls = 1_000_000, .max_record_visits = 2 * max_records, .max_operation_records = 1016, .max_operations = max_records, .max_rendered_frames = 1_000_000 };
}
fn options(original: ?proof.Proof) replay.Options {
    return .{ .source_limits = limits(), .recording_nonce = @splat(0x77), .storage_id = 703, .incarnation = 1, .original_pcm = original };
}
fn engine(comptime T: type, value: public.Invocation(T)) !T {
    return switch (value) {
        .not_started => |err| err,
        .started => |result| result.engine_result,
    };
}
fn invoked(comptime T: type, value: public.Invocation(T)) !T {
    return switch (value) {
        .not_started => |err| err,
        .started => |result| blk: {
            try t.expectEqual(chunks.TerminalReason.none, result.recording_status.reason);
            try t.expect(!result.recording_status.export_failed);
            break :blk try result.engine_result;
        },
    };
}
const SourceFile = struct {
    file: std.Io.File,
    length: u64,
    owner: ?*music.MusicRuntime = null,
    calls: u64 = 0,
    fn source(self: *SourceFile) replay.Source.ImmutableSource {
        return .{ .context = self, .byte_length = self.length, .read_at = read };
    }
    fn read(raw: *anyopaque, offset: u64, buffer: []u8) anyerror!usize {
        const self: *SourceFile = @ptrCast(@alignCast(raw));
        if (self.owner) |owner| {
            if (owner.control_guard.load(.acquire) or owner.renderer.callObservation().sequence & 1 != 0) return error.SourceReadInsideEngine;
        }
        self.calls += 1;
        // Deliberate short reads exercise independent per-pass positional scans.
        return self.file.readPositionalAll(t.io, buffer[0..@min(buffer.len, 997)], offset);
    }
};

const Buffers = struct {
    session: replay.Session = .{},
    storage: *backend.Storage,
    export_scratch: *backend.Scratch,
    // Separate allocations make every live source pass/validator independent.
    io: [4][]u8,
    payload: [5][]u8,
    operation: []trace.Input,
    pcm: []f32,
    fn create() !*Buffers {
        const self = try a.create(Buffers);
        errdefer a.destroy(self);
        const storage = try a.create(backend.Storage);
        errdefer a.destroy(storage);
        storage.* = .{};
        const scratch = try a.create(backend.Scratch);
        errdefer a.destroy(scratch);
        self.* = .{ .storage = storage, .export_scratch = scratch, .io = undefined, .payload = undefined, .operation = undefined, .pcm = undefined };
        var ios: usize = 0;
        errdefer for (self.io[0..ios]) |v| a.free(v);
        for (&self.io) |*v| {
            v.* = try a.alloc(u8, 4096);
            ios += 1;
        }
        var payloads: usize = 0;
        errdefer for (self.payload[0..payloads]) |v| a.free(v);
        for (&self.payload) |*v| {
            v.* = try a.alloc(u8, chunks.max_payload_bytes);
            payloads += 1;
        }
        self.operation = try a.alloc(trace.Input, 1016);
        errdefer a.free(self.operation);
        self.pcm = try a.alloc(f32, 512);
        return self;
    }
    fn resources(self: *Buffers) replay.Resources {
        return .{ .preflight = .{ .io = self.io[0], .payload = self.payload[0] }, .groups = .{ .io = self.io[1], .payload = self.payload[1] }, .schedule = .{ .io = self.io[2], .payload = self.payload[2] }, .visibility = .{ .io = self.io[3], .payload = self.payload[3] }, .operation = self.operation, .pcm = self.pcm, .storage = self.storage, .export_scratch = self.export_scratch, .actual_payload = self.payload[4] };
    }
    fn destroy(self: *Buffers) void {
        // Driver detaches its exporter on both success and failure. Owner must
        // already be destroyed; storage is never reset or reused.
        if (self.storage.status().state != .uninitialized) self.storage.deinit() catch unreachable;
        a.destroy(self.storage);
        a.destroy(self.export_scratch);
        for (self.io) |v| a.free(v);
        for (self.payload) |v| a.free(v);
        a.free(self.operation);
        a.free(self.pcm);
        a.destroy(self);
    }
};
const PcmSink = struct {
    owner: *music.MusicRuntime,
    frames: u64 = 0,
    calls: u64 = 0,
    audible_samples: u64 = 0,
    behavior: enum { accept, partial, block, fail, uncertain } = .accept,
    fn sink(self: *PcmSink) replay.Sink {
        return .{ .context = self, .write = write };
    }
    fn write(raw: *anyopaque, span: replay.PcmSpan) replay.WriteResult {
        const self: *PcmSink = @ptrCast(@alignCast(raw));
        if (self.owner.control_guard.load(.acquire) or self.owner.renderer.callObservation().sequence & 1 != 0 or
            span.frame_begin != self.frames or span.render_index != self.calls) return .failed;
        self.calls += 1;
        self.frames += span.samples.len / 2;
        for (span.samples) |sample| if (@abs(sample) > 0.001) {
            self.audible_samples += 1;
        };
        return switch (self.behavior) {
            .accept => .{ .accepted = span.samples.len },
            .partial => .{ .accepted = span.samples.len - 1 },
            .block => .would_block,
            .fail => .failed,
            .uncertain => .uncertain,
        };
    }
};

const Live = struct {
    rig: *f.Rig,
    storage: *backend.Storage,
    capture: *proof.Capture,
    status: *publisher.Status,
    low: *const f.Oracle,
    high: *const f.Oracle,
    session: ?*publisher.Session = null,
    audible_samples: u64 = 0,
    audio_frames: u64 = 0,
    render_calls: u64 = 0,
    host_calls: u64 = 0,
    fn driver(self: *Live) publisher.Driver {
        return .{ .context = self, .run = run };
    }
    fn drain(self: *Live) !bool {
        try t.expect(!self.status.publication.payload_published and self.status.accepted == null);
        if (self.storage.status().state == .active) try t.expectEqual(backend.CaptureResult.retained, self.storage.flush());
        for (0..128) |_| {
            if (self.status.confirmed_file_bytes > max_output_bytes / 8 - 8192) return error.OutputByteLimit;
            switch (try self.session.?.step()) {
                .not_ready => return false,
                .complete => return true,
                .would_block, .progress, .frame_accepted => {},
            }
        }
        return error.PublicationDrainBudgetExceeded;
    }
    fn flush(self: *Live) !void {
        try t.expect(!try self.drain());
    }
    fn tick(self: *Live) !void {
        _ = try invoked(usize, self.rig.run.owner.recordChunkControlTickV1(limit));
        // No implicit receipt or phase drain: each poll below has its own call.
        try self.flush();
    }
    fn render(self: *Live, output: []f32, frames: u32) !void {
        if (self.audio_frames + frames > limits().max_rendered_frames) return error.RenderFrameLimit;
        const provider = self.rig.providers[0].?;
        const reads = provider.reads;
        const observation = try invoked(public.RenderObservation, self.rig.run.owner.recordChunkRenderV1(output, frames));
        try t.expect(observation.completed);
        try t.expectEqual(reads, provider.reads);
        try self.capture.appendSuccessfulRender(observation, output);
        self.audio_frames += frames;
        self.render_calls += 1;
        for (output) |sample| if (@abs(sample) > 0.001) {
            self.audible_samples += 1;
        };
        try self.flush();
    }
    fn step(self: *Live, frames: u32) !void {
        var output: [512]f32 = undefined;
        try self.rig.workers();
        try self.tick();
        try self.render(output[0 .. @as(usize, frames) * 2], frames);
        try self.tick();
    }
    fn submit(self: *Live, payload: music.MusicRequestPayload) !Ticket {
        const ticket = try invoked(Ticket, self.rig.run.owner.recordChunkSubmitV1(self.rig.run.bank.?, payload));
        self.host_calls += 1;
        try self.flush();
        return ticket;
    }
    fn poll(self: *Live) !?Receipt {
        const result = try invoked(?Receipt, self.rig.run.owner.recordChunkPollReceiptV1());
        self.host_calls += 1;
        try self.flush();
        return result;
    }
    fn next(self: *Live, ticket: Ticket) !Receipt {
        const result = (try self.poll()) orelse return error.MissingReceipt;
        try t.expectEqual(ticket, result.ticket);
        return result;
    }
    fn empty(self: *Live) !void {
        try t.expect((try self.poll()) == null);
    }
    fn phases(self: *Live) !void {
        for (0..64) |_| {
            const result = try invoked(?music.PhaseReceipt, self.rig.run.owner.recordChunkPollPhaseReceiptV1());
            self.host_calls += 1;
            try self.flush();
            if (result == null) return;
            try t.expectEqual(.executed, result.?.outcome);
        }
        return error.PhasesDidNotDrain;
    }
    fn pair(self: *Live, ticket: Ticket) !Terminal {
        try t.expect((try self.next(ticket)).event == .accepted);
        const receipt = try self.next(ticket);
        try t.expect(receipt.event == .terminal);
        try self.empty();
        return receipt.event.terminal;
    }
    fn context(self: *Live, payload: music.MusicRequestPayload) !void {
        const owner = self.rig.run.owner;
        const before = try owner.snapshotV1();
        const group = owner.active_group;
        const physical: ?f.rt.MusicGroupObservation = if (group) |handle| try self.rig.run.control.musicVoiceObservation(handle) else null;
        const reads = self.rig.providers[0].?.reads;
        const ticket = try self.submit(payload);
        try self.tick();
        const accepted = try self.next(ticket);
        try t.expect(accepted.event == .accepted);
        const receipt = try self.next(ticket);
        try t.expect(receipt.event == .terminal and receipt.event.terminal == .control_applied);
        const applied = receipt.event.terminal.control_applied;
        try t.expectEqual(accepted.event.accepted.control_tick, applied.control_tick);
        try t.expectEqual(before.render_frame, applied.render_frame);
        var matched: usize = 0;
        for (owner.replayInputs()) |input| {
            if (input.payload != .request or input.payload.request.request_id != ticket.request_id) continue;
            matched += 1;
            try t.expectEqual(input.position.control_tick, applied.control_tick);
            try t.expectEqual(input.position.accepted_control_frame, applied.render_frame);
            try t.expectEqual(input.position.input_order, applied.input_order);
        }
        try t.expectEqual(@as(usize, 1), matched);
        try self.empty();
        try self.phases();
        const after = try owner.snapshotV1();
        try t.expectEqual(before.state, after.state);
        try t.expectEqual(before.committed_segment, after.committed_segment);
        try t.expectEqual(before.rendering_segment, after.rendering_segment);
        try t.expectEqual(before.render_frame, after.render_frame);
        try t.expectEqual(before.transport_epoch, after.transport_epoch);
        try t.expectEqual(before.source_incarnation, after.source_incarnation);
        try t.expectEqual(group, owner.active_group);
        if (physical) |old| {
            const now = try self.rig.run.control.musicVoiceObservation(group.?);
            try t.expectEqual(old.group, now.group);
            try t.expectEqual(old.mutation_epoch, now.mutation_epoch);
            try t.expectEqual(old.cursor, now.cursor);
            try t.expectEqual(old.loop_epoch, now.loop_epoch);
            try t.expectEqual(old.layer_count, now.layer_count);
            for (old.layers[0..old.layer_count], now.layers[0..now.layer_count]) |prior, fresh| {
                try t.expectEqual(prior.stream_generation, fresh.stream_generation);
                try t.expectEqual(prior.sample_reads, fresh.sample_reads);
                try t.expectEqual(prior.gain, fresh.gain);
            }
        }
        try t.expectEqual(reads, self.rig.providers[0].?.reads);
    }
    fn scalar(self: *Live, value: f32) !void {
        try self.context(.{ .set_context = .{ .key = f.keys[2], .value = .{ .scalar = value } } });
    }
    fn synchronousFailures(self: *Live) !void {
        const owner = self.rig.run.owner;
        const frontier = owner.ingress.next_ticket.load(.acquire);
        const invalid = [_]music.MusicRequestPayload{
            .{ .set_context = .{ .key = f.keys[2], .value = .{ .scalar = @bitCast(@as(u32, 0x7fc00001)) } } },
            .{ .set_context = .{ .key = f.keys[2], .value = .{ .scalar = std.math.inf(f32) } } },
            .{ .set_context = .{ .key = f.keys[2], .value = .{ .scalar = -std.math.inf(f32) } } },
            .{ .set_context = .{ .key = @enumFromInt(0), .value = .{ .boolean = true } } },
            .{ .set_context = .{ .key = f.keys[3], .value = .{ .id = @enumFromInt(0) } } },
        };
        for (invalid) |payload| {
            try t.expectError(error.InvalidState, invoked(Ticket, owner.recordChunkSubmitV1(self.rig.run.bank.?, payload)));
            self.host_calls += 1;
            try self.flush();
        }
        var wrong = self.rig.run.bank.?;
        wrong.context += 1;
        try t.expectError(error.WrongContext, invoked(Ticket, owner.recordChunkSubmitV1(wrong, f.payload(0, true))));
        self.host_calls += 1;
        try self.flush();
        wrong = self.rig.run.bank.?;
        wrong.asset_generation += @as(u64, 1) << 32;
        try t.expectError(error.StaleAssetGeneration, invoked(Ticket, owner.recordChunkSubmitV1(wrong, f.payload(0, true))));
        self.host_calls += 1;
        try self.flush();
        try t.expectEqual(frontier, owner.ingress.next_ticket.load(.acquire));
        try self.empty();
        try self.phases();
    }
    fn start(self: *Live, segment: music.SegmentId, busy_context: bool) !u64 {
        const owner = self.rig.run.owner;
        const ticket = try invoked(Ticket, owner.recordChunkStartV1(self.rig.run.bank.?, f.state));
        self.host_calls += 1;
        try self.flush();
        try self.tick();
        try t.expect((try self.next(ticket)).event == .accepted);
        try self.empty();
        if (busy_context) {
            // Real queued Busy owns its own ticket, but has no accepted input
            // fact and no fabricated input_order. Original start still executes.
            const busy = try self.submit(f.payload(0, true));
            try self.tick();
            const result = try self.pair(busy);
            try t.expect(result == .rejected);
            try t.expectEqual(.request_in_progress, result.rejected);
            try t.expectEqual(ticket.request_id + 1, busy.request_id);
        }
        for (0..128) |_| {
            try self.step(256);
            const status = try owner.snapshotV1();
            if (status.state == .playing and !status.pending) break;
        }
        const terminal = try self.next(ticket);
        try t.expect(terminal.event == .terminal and terminal.event.terminal == .executed);
        try self.empty();
        try self.phases();
        const status = try owner.snapshotV1();
        try t.expectEqual(.playing, status.state);
        try t.expect(!status.pending);
        try t.expectEqual(segment, status.committed_segment);
        try t.expectEqual(segment, status.rendering_segment);
        const observed = try self.rig.run.control.musicVoiceObservation(owner.active_group.?);
        try t.expectEqual(@as(u16, 4), observed.layer_count);
        try t.expectEqual(@as(usize, 4), self.rig.run.renderer.activeVoiceCount());
        // start() and submit(set_state) are distinct public calls and retain
        // their different guards. Stable Playing start rejects synchronously.
        try t.expectError(error.InvalidState, invoked(Ticket, owner.recordChunkStartV1(self.rig.run.bank.?, f.state)));
        self.host_calls += 1;
        try self.flush();
        return terminal.event.terminal.executed.effective_frame;
    }
    fn play(self: *Live, oracle: *const f.Oracle, origin: u64, frames: u32) !void {
        var output: [512]f32 = undefined;
        var remaining = frames;
        while (remaining != 0) {
            const count = @min(remaining, 256);
            try self.rig.workers();
            try self.tick();
            const begin = self.rig.run.renderer.renderFrame();
            try self.render(output[0 .. @as(usize, count) * 2], count);
            try self.rig.evidence.expectPcm(oracle, begin, origin, output[0 .. @as(usize, count) * 2]);
            try self.tick();
            remaining -= count;
        }
    }
    fn stop(self: *Live) !void {
        const owner = self.rig.run.owner;
        const ticket = try self.submit(.{ .stop = .emergency_ramp });
        try self.tick();
        for (0..128) |_| {
            try self.step(256);
            const status = try owner.snapshotV1();
            const drain_status = try owner.drainStatusV1();
            if (status.state == .ready and !status.pending and drain_status.prepared_stream_windows == 0 and
                drain_status.active_music_groups == 0 and drain_status.retired_music_groups == 0 and drain_status.live_instances == 0) break;
        }
        try t.expect((try self.pair(ticket)) == .executed);
        try self.phases();
        try self.rig.workers();
        try self.tick();
        const drained = try owner.drainStatusV1();
        try t.expectEqual(@as(u32, 0), drained.prepared_stream_windows + drained.live_instances + drained.active_music_groups + drained.retired_music_groups + drained.pending_plans + drained.in_flight_requests);
        try t.expectEqual(.ready, (try owner.snapshotV1()).state);
        try t.expect(owner.active_group == null);
        try self.empty();
        try self.phases();
    }
    fn run(raw: *anyopaque, session: *publisher.Session) !void {
        const self: *Live = @ptrCast(@alignCast(raw));
        self.session = session;
        defer self.session = null;
        try self.flush();
        try self.synchronousFailures();
        // Every type is genuinely Control-applied in Ready before first start.
        for (0..4) |i| try self.context(f.payload(i, false));
        try self.scalar(@bitCast(@as(u32, 0x80000000)));
        try self.scalar(0.0);
        try self.context(.{ .set_context = .{ .key = f.keys[1], .value = .{ .integer = std.math.minInt(i64) } } });
        try self.context(.{ .set_context = .{ .key = f.keys[1], .value = .{ .integer = std.math.maxInt(i64) } } });
        const low_origin = try self.start(f.segment_low, true);
        try self.play(self.low, low_origin, 8192);
        // All four typed mutations in stable Playing keep the physical group
        // and exact next PCM on the low source, despite the next selector high.
        for (0..4) |i| try self.context(f.payload(i, true));
        try self.play(self.low, low_origin, 8192);
        try self.stop();
        const high_origin = try self.start(f.segment_high, false);
        try self.play(self.high, high_origin, 8192);
        try self.stop();
        // Each type independently gates the authored AND expression.
        for (0..4) |missing| {
            try self.context(f.payload(missing, false));
            _ = try self.start(f.segment_low, false);
            try self.stop();
            try self.context(f.payload(missing, true));
        }
        // Original f32 values differ, but unchanged live Q16 ties-to-even
        // semantics select the high branch on both sides within half an LSB.
        try self.scalar(rounded_low);
        _ = try self.start(f.segment_high, false);
        try self.stop();
        try self.scalar(rounded_high);
        _ = try self.start(f.segment_high, false);
        try self.stop();
        try self.scalar(below_threshold);
        _ = try self.start(f.segment_low, false);
        try self.stop();
        // More real lifetime phase results than the physical diagnostic queue
        // can hold. Explicit polls keep it bounded while legacy trace retention
        // really fills; neither a total-phase nor whole-history cap is imposed.
        for (0..160) |_| {
            _ = try self.start(f.segment_low, false);
            try self.stop();
        }
        const owner = self.rig.run.owner;
        const phase_capacity = owner.receipts.values.len;
        try t.expectEqual(@as(usize, 256), phase_capacity);
        try t.expect(owner.receipts.head.load(.acquire) > phase_capacity);
        try t.expectEqual(owner.receipts.head.load(.acquire), owner.receipts.tail.load(.acquire));
        try t.expectEqual(@as(usize, 4096), owner.replayInputs().len);
        try t.expect(owner.input_lost > 0 and owner.incomplete);
        // This is the public consequence of actual legacyTraceIncomplete(),
        // which is private; retained counters prove why it is incomplete here.
        const legacy = try owner.snapshotV1();
        try t.expect(!legacy.complete and legacy.trace_inputs_dropped > 0);
        try t.expect(!owner.public_recording.chunk_evidence_incomplete);
        try t.expectEqual(chunks.TerminalReason.none, self.storage.status().reason);
        try invoked(void, owner.endChunkRecordingV1());
        try t.expect(try self.drain());
        try t.expect(self.audible_samples > 0);
        try t.expectEqual(@as(u64, 0), (try self.rig.run.owner.snapshotV1()).stream_fault_count);
        try t.expect(self.rig.providers[0].?.reads > 0 and !self.rig.providers[0].?.wrong_owner);
    }
};
fn destroyStorage(storage: *backend.Storage, scratch: *backend.Scratch) void {
    if (storage.status().state != .uninitialized) {
        if (!storage.exporter_ever_attached) {
            var exporter = backend.Exporter.init(storage, scratch) catch unreachable;
            exporter.abandonArtifact() catch unreachable;
            storage.serviceFailure();
            exporter.discardRemaining() catch unreachable;
            exporter.deinit() catch unreachable;
        }
        storage.deinit() catch unreachable;
    }
    a.destroy(scratch);
    a.destroy(storage);
}
fn auditHostEvidence(source: *SourceFile, expected_calls: u64) !void {
    const buffers = try Buffers.create();
    defer buffers.destroy();
    const prepared = try replay.Source.preflightWithContextCalls(source.source(), buffers.resources().preflight, limits());
    try t.expectEqual(.stream_context_serial_v1, prepared.runtime_profile);
    var cursor = try replay.Source.InputCursor.init(&prepared, buffers.resources().groups);
    var calls: u64 = 0;
    var results: u64 = 0;
    var kinds: [4]u64 = @splat(0);
    var phase_values: u64 = 0;
    var phase_nulls: u64 = 0;
    var receipt_nulls: u64 = 0;
    var applied: u64 = 0;
    var busy: u64 = 0;
    var synchronous: u64 = 0;
    const scalar_bits = [_]u32{ 0x80000000, 0, @bitCast(rounded_low), @bitCast(rounded_high), @bitCast(below_threshold), 0x7fc00001, 0x7f800000, 0xff800000 };
    var found_bits: [scalar_bits.len]bool = @splat(false);
    var integers: [2]bool = @splat(false);
    var q16: [3]bool = @splat(false);
    while (try cursor.next()) |row| switch (row.value.payload) {
        .context_host_operation => |host| switch (host) {
            .call => |call| {
                calls += 1;
                if (call.args == .submit) switch (call.args.submit.payload) {
                    .context_boolean => kinds[0] += 1,
                    .context_integer => |value| {
                        kinds[1] += 1;
                        if (value.value == std.math.minInt(i64)) integers[0] = true;
                        if (value.value == std.math.maxInt(i64)) integers[1] = true;
                    },
                    .context_scalar => |value| {
                        kinds[2] += 1;
                        for (scalar_bits, 0..) |bits, i| if (value.scalar_bits == bits) {
                            found_bits[i] = true;
                        };
                    },
                    .context_id => kinds[3] += 1,
                    else => {},
                };
            },
            .result => |result| {
                results += 1;
                switch (result.outcome) {
                    .failed => synchronous += 1,
                    .receipt => |maybe| if (maybe) |receipt| {
                        if (receipt.event == .control_applied) applied += 1;
                        if (receipt.event == .rejected and receipt.event.rejected == .request_in_progress) busy += 1;
                    } else {
                        receipt_nulls += 1;
                    },
                    .phase_receipt => |maybe| {
                        if (maybe != null) phase_values += 1 else phase_nulls += 1;
                    },
                    else => {},
                }
            },
        },
        .request => |request| if (request.payload == .context_scalar) {
            const value = request.payload.context_scalar.value_q16;
            if (value == 0) q16[0] = true;
            if (value == 32768) q16[1] = true;
            if (value == 32767) q16[2] = true;
        },
        else => {},
    };
    try cursor.requireExhausted();
    try t.expectEqual(expected_calls, calls);
    try t.expectEqual(calls, results);
    for (kinds) |count| try t.expect(count >= 4);
    for (found_bits) |found| try t.expect(found);
    for (integers) |found| try t.expect(found);
    for (q16) |found| try t.expect(found);
    try t.expect(phase_values > 0 and phase_nulls > 0 and receipt_nulls > 0 and applied >= 23 and synchronous >= 7);
    try t.expectEqual(@as(u64, 1), busy);
}

const independent_environment = "SME_CONTEXT_CHUNK_REPLAY_INPUT";
const independent_success = "profile7 independent process verified\n";
fn independentInput() ?[]const u8 {
    return std.process.Environ.getPosix(t.environ, independent_environment);
}
/// Child entry authors nothing. Only the same immutable bank, recording and
/// persisted original proof cross the process boundary; every real owner,
/// provider, decoder, Director, receipt and Renderer is newly constructed.
fn replayIndependent(path: []const u8) !void {
    if (!std.fs.path.isAbsolute(path)) return error.AbsoluteInputRequired;
    var dir = try std.Io.Dir.openDirAbsolute(t.io, path, .{});
    defer dir.close(t.io);
    const bytes = try dir.readFileAlloc(t.io, "compiled-bank.sme", a, .limited(max_output_bytes / 8));
    defer a.free(bytes);
    const original_pcm = blk: {
        const file = try dir.openFile(t.io, "published/original.pcmproof", .{});
        defer file.close(t.io);
        try t.expectEqual(@as(u64, proof.proof_bytes), (try file.stat(t.io)).size);
        var wire: [proof.proof_bytes]u8 = undefined;
        try t.expectEqual(wire.len, try file.readPositionalAll(t.io, &wire, 0));
        break :blk try proof.decode(&wire);
    };
    const file = try dir.openFile(t.io, "published/" ++ publisher.file_name, .{});
    defer file.close(t.io);
    var source: SourceFile = .{ .file = file, .length = (try file.stat(t.io)).size };
    try t.expectEqual(original_pcm.source_bytes, source.length);
    const buffers = try Buffers.create();
    defer buffers.destroy();
    const candidate = try f.create(bytes);
    defer f.finish(candidate);
    const owner = candidate.run.owner;
    source.owner = owner;
    var sink: PcmSink = .{ .owner = owner };
    var config = options(original_pcm);
    config.sink = sink.sink();
    const result = try buffers.session.recomputeWithContextCalls(owner, source.source(), buffers.resources(), config);
    try t.expectEqual(replay.State.complete, buffers.session.state);
    try t.expectEqual(.actual_runtime_and_ordered_records_match, result.evidence);
    try t.expectEqual(original_pcm.source_inputs, result.inputs);
    try t.expectEqual(original_pcm.source_schedule, result.schedule);
    try t.expect(result.schedule > 0);
    try result.pcm.requireOriginalMatch();
    try t.expectEqualDeep(original_pcm.pcm_digest, result.pcm.pcm_digest);
    try t.expectEqual(original_pcm.audio_frames, sink.frames);
    try t.expectEqual(original_pcm.render_calls, sink.calls);
    try t.expect(sink.audible_samples > 0 and candidate.providers[0].?.reads > 0);
    try t.expect(!owner.streamReplayActiveV1());
    try t.expectEqual(owner.ingress.receipt_head.load(.acquire), owner.ingress.receipt_tail.load(.acquire));
    try t.expectEqual(owner.receipts.head.load(.acquire), owner.receipts.tail.load(.acquire));
    try t.expectEqual(@as(u64, 0), (try owner.snapshotV1()).stream_fault_count);
    // Parent requires this completed replay marker as well as successful exit.
    std.debug.print(independent_success, .{});
    std.debug.print("profile7 independent measurement: bytes={d} inputs={d} schedule={d} audio_frames={d}\n", .{ source.length, result.inputs, result.schedule, result.pcm.audio_frames });
}
fn runIndependent(dir: std.Io.Dir, bank_bytes: []const u8) !void {
    try t.expect(independentInput() == null);
    try t.expect(bank_bytes.len <= max_output_bytes / 8);
    {
        const bank_file = try dir.createFile(t.io, "compiled-bank.sme", .{ .exclusive = true });
        defer bank_file.close(t.io);
        try bank_file.writePositionalAll(t.io, bank_bytes, 0);
        try bank_file.sync(t.io);
    }
    // All bank/container/proof writers and the original owner are closed before
    // self-spawn. No live engine pointer, fixture patch or PCM array is passed.
    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const path = path_buffer[0..try dir.realPath(t.io, &path_buffer)];
    const executable = try std.process.executablePathAlloc(t.io, a);
    defer a.free(executable);
    var environment = try t.environ.createMap(a);
    defer environment.deinit();
    try environment.put(independent_environment, path);
    const result = try std.process.run(a, t.io, .{
        .argv = &.{executable},
        .environ_map = &environment,
        .stdout_limit = .limited(4 * 1024 * 1024),
        .stderr_limit = .limited(4 * 1024 * 1024),
        .timeout = .{ .deadline = .fromNow(t.io, .{ .raw = .fromSeconds(120), .clock = .awake }) },
    });
    defer a.free(result.stdout);
    defer a.free(result.stderr);
    const successful = result.term == .exited and result.term.exited == 0 and
        std.mem.indexOf(u8, result.stderr, independent_success) != null;
    if (!successful) {
        std.debug.print("profile7 independent child failed: {any}\nchild stdout:\n{s}\nchild stderr:\n{s}\n", .{ result.term, result.stdout, result.stderr });
        return error.IndependentReplayFailed;
    }
    const measurement = std.mem.indexOf(u8, result.stderr, "profile7 independent measurement:") orelse return error.MissingIndependentMeasurement;
    const line = result.stderr[measurement..];
    const end = std.mem.indexOfScalar(u8, line, '\n') orelse return error.MissingIndependentMeasurement;
    std.debug.print("{s}\n", .{line[0..end]});
}

const Rewrite = enum { changed_scalar, wrong_bank };
fn emit(file: std.Io.File, frame: chunks.EncodedFrame) !void {
    try file.writeStreamingAll(t.io, frame.header);
    try file.writeStreamingAll(t.io, frame.payload);
}
/// Negative-only valid framing: changes journal evidence, never a production
/// source or a runtime outcome. The unchanged artifact is always the oracle.
fn rewrite(original: *SourceFile, dir: std.Io.Dir, mode: Rewrite) !SourceFile {
    const buffers = try Buffers.create();
    defer buffers.destroy();
    const prepared = try replay.Source.preflightWithContextCalls(original.source(), buffers.resources().preflight, limits());
    var inputs = try replay.Source.InputCursor.init(&prepared, buffers.resources().groups);
    var schedule = try replay.Source.ScheduleCursor.init(&prepared, buffers.resources().schedule);
    var encoder = try chunks.Encoder.init(try chunks.Preamble.init(prepared.framing.identity, .stream_context_serial_v1, @splat(0x79)));
    const scratch = buffers.export_scratch;
    const writer = try dir.createFile(t.io, "negative.part", .{ .exclusive = true });
    var writing = true;
    defer if (writing) writer.close(t.io);
    try writer.writeStreamingAll(t.io, try chunks.encodePreamble(&scratch.preamble, encoder.preamble));
    const beginning = (try inputs.next()) orelse return error.NoBegin;
    try emit(writer, try encoder.encodeData(&scratch.header, &scratch.payload, &.{beginning.value}, &.{}));
    var next_schedule = try schedule.next();
    var altered = false;
    var wrong_serial: ?u64 = null;
    while (try inputs.next()) |row| {
        // Keep schedules at their original transport-frame frontier. Putting
        // all lifetime schedules before the first operation would falsely turn
        // a long valid recording into an oversized-burst negative.
        while (next_schedule) |entry| {
            if (entry.ordinal >= inputs.scan.validator.schedule_total) break;
            try emit(writer, try encoder.encodeData(&scratch.header, &scratch.payload, &.{}, &.{entry.value}));
            next_schedule = try schedule.next();
        }
        var value = row.value;
        if (value.payload == .context_host_operation) {
            const host = &value.payload.context_host_operation;
            if (!altered and host.* == .call) {
                if (mode == .changed_scalar and host.call.args == .submit and host.call.args.submit.payload == .context_scalar and
                    host.call.args.submit.payload.context_scalar.scalar_bits == @as(u32, @bitCast(rounded_low)))
                {
                    host.call.args.submit.payload.context_scalar.scalar_bits = @bitCast(below_threshold);
                    altered = true;
                } else if (mode == .wrong_bank and host.call.args == .start) {
                    host.call.args.start.bank.asset_generation += 1;
                    wrong_serial = host.call.operation_serial;
                    altered = true;
                }
            }
            if (wrong_serial) |serial| if (host.* == .result and host.result.operation_serial == serial and host.result.outcome == .submitted) {
                host.result.outcome.submitted.bank.asset_generation += 1;
                wrong_serial = null;
            };
        }
        if (value.payload == .runtime_step and value.payload.runtime_step.kind == .end) {
            const count = encoder.input_total + 1;
            try emit(writer, try encoder.encodeTerminal(&scratch.header, &scratch.payload, .{
                .status = .complete,
                .total_inputs = count,
                .total_schedule = encoder.schedule_total,
                .data_chunk_count = encoder.next_sequence,
                .final_control_tick = value.position.control_tick,
                .final_control_frame = value.position.accepted_control_frame,
                .final_render_call_sequence = value.payload.runtime_step.render_call_sequence,
                .attempted_input_frontier = count,
                .attempted_schedule_frontier = encoder.schedule_total,
            }, value));
        } else try emit(writer, try encoder.encodeData(&scratch.header, &scratch.payload, &.{value}, &.{}));
    }
    try inputs.requireExhausted();
    try schedule.requireExhausted();
    try t.expect(altered and wrong_serial == null and next_schedule == null);
    try t.expect((try writer.stat(t.io)).size <= max_output_bytes / 8);
    writer.close(t.io);
    writing = false;
    try dir.renamePreserve("negative.part", dir, "negative.sme", t.io);
    const file = try dir.openFile(t.io, "negative.sme", .{});
    return .{ .file = file, .length = (try file.stat(t.io)).size };
}

test "profile7 publishes real four-type four-stem recording and fresh owner matches ordered calls schedule receipts and PCM" {
    if (independentInput()) |path| return replayIndependent(path);
    const bytes = try f.build();
    defer a.free(bytes);
    var low = try f.Oracle.decodeSegment(bytes, f.segment_low.value());
    defer low.deinit();
    var high = try f.Oracle.decodeSegment(bytes, f.segment_high.value());
    defer high.deinit();
    var temporary = t.tmpDir(.{});
    defer temporary.cleanup();
    const storage = try a.create(backend.Storage);
    storage.* = .{};
    const scratch = a.create(backend.Scratch) catch |err| {
        a.destroy(storage);
        return err;
    };
    defer destroyStorage(storage, scratch);
    var status: publisher.Status = .{};
    var original_calls: u64 = 0;
    var original_audible: u64 = 0;
    const published = blk: {
        const rig = try f.create(bytes);
        defer f.finish(rig);
        try invoked(void, rig.run.owner.beginChunkRecordingV1(storage, .{ .profile = .stream_context_serial_v1, .recording_nonce = @splat(0x76), .storage_id = 702, .incarnation = 1, .max_inputs = max_records }));
        try t.expectError(error.UnsupportedPcmMode, proof.Capture.init(storage));
        var capture = try proof.Capture.initForProfile(storage, .stream_context_serial_v1);
        var live: Live = .{ .rig = rig, .storage = storage, .capture = &capture, .status = &status, .low = &low, .high = &high };
        const result = try publisher.publishWithOriginalPcm(t.io, temporary.dir, "published", storage, scratch, &capture, live.driver(), .{ .max_steps = export_steps, .bytes_per_step = 8192 }, &status);
        try t.expect(status.publication.payload_published and status.file_sync_completed);
        try t.expectEqual(.fresh_directory_no_replace, result.published.publication_scope);
        try t.expect(status.accepted != null and !storage.exporter_attached.load(.acquire));
        try t.expect(status.steps_used <= export_steps);
        try t.expectEqual(status.confirmed_file_bytes, result.published.completion.total_bytes);
        try t.expect(result.published.completion.total_bytes <= max_output_bytes / 8);
        try t.expectEqual(live.audio_frames, result.original_pcm.audio_frames);
        try t.expectEqual(live.render_calls, result.original_pcm.render_calls);
        original_calls = live.host_calls;
        original_audible = live.audible_samples;
        break :blk result;
    };
    // Original owner, provider resources and leases are gone. Persist and read
    // the companion before creating the independently loaded fresh owner.
    var encoded: [proof.proof_bytes]u8 = undefined;
    const original_pcm = blk: {
        {
            const file = try temporary.dir.createFile(t.io, "published/original.pcmproof", .{ .exclusive = true });
            defer file.close(t.io);
            try file.writePositionalAll(t.io, try proof.encode(&encoded, published.original_pcm), 0);
            try file.sync(t.io);
        }
        const file = try temporary.dir.openFile(t.io, "published/original.pcmproof", .{});
        defer file.close(t.io);
        var decoded: [proof.proof_bytes]u8 = undefined;
        try t.expectEqual(@as(usize, proof.proof_bytes), try file.readPositionalAll(t.io, &decoded, 0));
        break :blk try proof.decode(&decoded);
    };
    try t.expectEqualDeep(published.original_pcm, original_pcm);
    const file = try temporary.dir.openFile(t.io, "published/" ++ publisher.file_name, .{});
    defer file.close(t.io);
    var source: SourceFile = .{ .file = file, .length = (try file.stat(t.io)).size };
    try t.expectEqual(original_pcm.source_bytes, source.length);
    try auditHostEvidence(&source, original_calls);
    try runIndependent(temporary.dir, bytes);
    {
        const buffers = try Buffers.create();
        defer buffers.destroy();
        const candidate = try f.create(bytes);
        defer f.finish(candidate);
        const owner = candidate.run.owner;
        source.owner = owner;
        defer source.owner = null;
        var sink: PcmSink = .{ .owner = owner };
        var config = options(original_pcm);
        config.sink = sink.sink();
        const result = try buffers.session.recomputeWithContextCalls(owner, source.source(), buffers.resources(), config);
        try t.expectEqual(replay.State.complete, buffers.session.state);
        try t.expectEqual(.actual_runtime_and_ordered_records_match, result.evidence);
        try t.expectEqual(original_pcm.source_inputs, result.inputs);
        try t.expectEqual(original_pcm.source_schedule, result.schedule);
        try t.expect(result.schedule > 0 and result.operations > original_calls);
        try result.pcm.requireOriginalMatch();
        try t.expectEqualDeep(original_pcm.pcm_digest, result.pcm.pcm_digest);
        try t.expectEqual(original_pcm.audio_frames, sink.frames);
        try t.expectEqual(original_pcm.render_calls, sink.calls);
        try t.expectEqual(original_audible, sink.audible_samples);
        try t.expect(!owner.streamReplayActiveV1());
        try t.expectEqual(owner.ingress.receipt_head.load(.acquire), owner.ingress.receipt_tail.load(.acquire));
        try t.expectEqual(owner.receipts.head.load(.acquire), owner.receipts.tail.load(.acquire));
        try t.expectEqual(@as(u64, 0), (try owner.snapshotV1()).stream_fault_count);
    }
    // Compatibility and pure source failures never attach or tick an owner.
    const Fault = enum { old_entry, wrong_identity, truncated };
    inline for (std.meta.tags(Fault)) |fault| {
        const buffers = try Buffers.create();
        defer buffers.destroy();
        var config = f.config;
        if (fault == .wrong_identity) config.seed += 1;
        const candidate = try f.Rig.createWithConfig(config);
        defer f.finish(candidate);
        try candidate.load(bytes, try candidate.addProvider(0, bytes));
        var input = source.source();
        if (fault == .truncated) input.byte_length -= 1;
        const result = if (fault == .old_entry)
            buffers.session.recompute(candidate.run.owner, input, buffers.resources(), options(null))
        else
            buffers.session.recomputeWithContextCalls(candidate.run.owner, input, buffers.resources(), options(null));
        if (result) |_| return error.InvalidSourceAccepted else |_| {}
        try t.expect(!buffers.session.owner_attached);
        try t.expectEqual(@as(u64, 0), candidate.run.owner.tick);
        try t.expectEqual(@as(u64, 0), candidate.run.renderer.renderFrame());
        try t.expectEqual(backend.State.uninitialized, buffers.storage.status().state);
    }
    inline for (std.meta.tags(Rewrite)) |mode| {
        var negative_dir = t.tmpDir(.{});
        defer negative_dir.cleanup();
        var changed = try rewrite(&source, negative_dir.dir, mode);
        defer changed.file.close(t.io);
        const buffers = try Buffers.create();
        defer buffers.destroy();
        const candidate = try f.create(bytes);
        defer f.finish(candidate);
        try t.expectError(error.ReplayMismatch, buffers.session.recomputeWithContextCalls(candidate.run.owner, changed.source(), buffers.resources(), options(null)));
        try t.expectEqual(replay.State.failed, buffers.session.state);
        try t.expect(buffers.session.owner_attached);
        try t.expectEqual(if (mode == .changed_scalar) replay.Operation.control_tick else replay.Operation.context_start, buffers.session.last_operation);
    }
}

fn beginCapture(rig: *f.Rig, storage: *backend.Storage, profile: public.Profile) !void {
    try invoked(void, rig.run.owner.beginChunkRecordingV1(storage, .{ .profile = profile, .recording_nonce = @splat(0x7a), .storage_id = 704, .incarnation = 1, .max_inputs = max_records }));
}
fn failed(storage: *backend.Storage) !void {
    const status = storage.status();
    try t.expect(status.reason != .none and status.incomplete and !status.successful_end_staged);
}
fn rawStep(rig: *f.Rig) !void {
    var output: [512]f32 = undefined;
    try rig.workers();
    _ = try engine(usize, rig.run.owner.recordChunkControlTickV1(limit));
    const observation = try engine(public.RenderObservation, rig.run.owner.recordChunkRenderV1(&output, 256));
    try t.expect(observation.completed);
    _ = try engine(usize, rig.run.owner.recordChunkControlTickV1(limit));
}
fn rawPair(rig: *f.Rig, ticket: Ticket) !Terminal {
    const accepted = (try engine(?Receipt, rig.run.owner.recordChunkPollReceiptV1())) orelse return error.MissingReceipt;
    const terminal = (try engine(?Receipt, rig.run.owner.recordChunkPollReceiptV1())) orelse return error.MissingReceipt;
    try t.expectEqual(ticket, accepted.ticket);
    try t.expectEqual(ticket, terminal.ticket);
    try t.expect(accepted.event == .accepted and terminal.event == .terminal);
    try t.expect((try engine(?Receipt, rig.run.owner.recordChunkPollReceiptV1())) == null);
    return terminal.event.terminal;
}
test "profile7 genuine key type and finite Q16 tick errors permanently invalidate despite later real audio" {
    if (independentInput() != null) return error.SkipZigTest;
    const bytes = try f.build();
    defer a.free(bytes);
    const invalid = [_]music.MusicRequestPayload{
        .{ .set_context = .{ .key = music.MusicContextId.fromName("absent-recorded-context") catch unreachable, .value = .{ .boolean = false } } },
        .{ .set_context = .{ .key = f.keys[0], .value = .{ .integer = 0 } } },
        .{ .set_context = .{ .key = f.keys[2], .value = .{ .scalar = 32768 } } },
    };
    for (invalid, 0..) |payload, index| {
        const storage = try a.create(backend.Storage);
        storage.* = .{};
        const scratch = a.create(backend.Scratch) catch |err| {
            a.destroy(storage);
            return err;
        };
        defer destroyStorage(storage, scratch);
        const rig = try f.create(bytes);
        defer f.finish(rig);
        try beginCapture(rig, storage, .stream_context_serial_v1);
        const ticket = try invoked(Ticket, rig.run.owner.recordChunkSubmitV1(rig.run.bank.?, payload));
        const tick = rig.run.owner.recordChunkControlTickV1(limit);
        try t.expect(tick == .started);
        try t.expectError(if (index == 2) error.InvalidScalar else error.InvalidMusicGraph, engine(usize, tick));
        try failed(storage);
        const terminal = try rawPair(rig, ticket);
        try t.expect(terminal == .rejected);
        try t.expectEqual(.invalid_bank, terminal.rejected);
        const next = try engine(Ticket, rig.run.owner.recordChunkSubmitV1(rig.run.bank.?, f.payload(0, false)));
        try t.expectEqual(ticket.request_id + 1, next.request_id);
        _ = try engine(usize, rig.run.owner.recordChunkControlTickV1(limit));
        try t.expect((try rawPair(rig, next)) == .control_applied);
        const start_ticket = try engine(Ticket, rig.run.owner.recordChunkStartV1(rig.run.bank.?, f.state));
        for (0..128) |_| {
            try rawStep(rig);
            if ((try rig.run.owner.snapshotV1()).state == .playing and rig.run.owner.pending == null) break;
        }
        try t.expect((try rawPair(rig, start_ticket)) == .executed);
        try t.expectEqual(@as(usize, 4), rig.run.renderer.activeVoiceCount());
        try engine(void, rig.run.owner.endChunkRecordingV1());
        try failed(storage);
    }
}

test "profile7 legacy phase pop is real and sticky while undrained phase closure never secretly polls" {
    if (independentInput() != null) return error.SkipZigTest;
    const bytes = try f.build();
    defer a.free(bytes);
    inline for (.{ false, true }) |legacy_bypass| {
        const storage = try a.create(backend.Storage);
        storage.* = .{};
        const scratch = a.create(backend.Scratch) catch |err| {
            a.destroy(storage);
            return err;
        };
        defer destroyStorage(storage, scratch);
        const rig = try f.create(bytes);
        defer f.finish(rig);
        const owner = rig.run.owner;
        try beginCapture(rig, storage, .stream_context_serial_v1);
        const ticket = try invoked(Ticket, owner.recordChunkStartV1(rig.run.bank.?, f.state));
        for (0..128) |_| {
            try rawStep(rig);
            if ((try owner.snapshotV1()).state == .playing and owner.pending == null) break;
        }
        try t.expect((try rawPair(rig, ticket)) == .executed);
        try t.expect(storage.status().reason == .none);
        const before_pop = owner.receipts.tail.load(.acquire);
        try t.expect(owner.receipts.head.load(.acquire) > before_pop);
        if (legacy_bypass) {
            const actual = owner.pollReceipt() orelse return error.LegacyPhaseWasSynthesizedNull;
            try t.expect(actual == .phase_terminal);
            try t.expectEqual(before_pop + 1, owner.receipts.tail.load(.acquire));
            _ = try engine(usize, owner.recordChunkControlTickV1(limit));
            try failed(storage);
        }
        const stop_ticket = try engine(Ticket, owner.recordChunkSubmitV1(rig.run.bank.?, .{ .stop = .emergency_ramp }));
        for (0..128) |_| {
            try rawStep(rig);
            const state = try owner.snapshotV1();
            const drain = try owner.drainStatusV1();
            if (state.state == .ready and !state.pending and drain.prepared_stream_windows == 0 and drain.active_music_groups == 0 and drain.retired_music_groups == 0 and drain.live_instances == 0) break;
        }
        try t.expect((try rawPair(rig, stop_ticket)) == .executed);
        try t.expectEqual(.ready, (try owner.snapshotV1()).state);
        try t.expect(owner.active_group == null);
        const unread = owner.receipts.tail.load(.acquire);
        try t.expect(owner.receipts.head.load(.acquire) > unread);
        try engine(void, owner.endChunkRecordingV1());
        try failed(storage);
        try t.expectEqual(unread, owner.receipts.tail.load(.acquire));
        // Later explicit polls clean up but cannot retroactively certify capture.
        while (try engine(?music.PhaseReceipt, owner.recordChunkPollPhaseReceiptV1())) |_| {}
        try engine(void, owner.endChunkRecordingV1());
        try failed(storage);
    }
}

test "profile2 ignores a stale profile7 isolation marker" {
    if (independentInput() != null) return error.SkipZigTest;
    const bytes = try f.build();
    defer a.free(bytes);
    const storage = try a.create(backend.Storage);
    storage.* = .{};
    const scratch = a.create(backend.Scratch) catch |err| {
        a.destroy(storage);
        return err;
    };
    defer destroyStorage(storage, scratch);
    const rig = try f.create(bytes);
    defer f.finish(rig);
    // Targeted state regression only; this does not claim a real race witness.
    rig.run.owner.context_recording_violation.store(true, .release);
    try beginCapture(rig, storage, .stream_serial_v1);
    _ = try invoked(usize, rig.run.owner.recordChunkControlTickV1(limit));
    try invoked(void, rig.run.owner.endChunkRecordingV1());
    try t.expect(storage.status().successful_end_staged);
}

const PhaseOverflow = struct {
    rig: *f.Rig,
    storage: *backend.Storage,
    status: *publisher.Status,
    session: ?*publisher.Session = null,
    operations: u64 = 0,
    frames: u64 = 0,
    overflow: bool = false,
    overflow_tick: u64 = 0,
    overflow_frame: u64 = 0,
    completed_cycles: usize = 0,
    fn driver(self: *PhaseOverflow) publisher.Driver {
        return .{ .context = self, .run = run };
    }
    fn after(self: *PhaseOverflow, tick_call: bool, phase_count_before: u64) !void {
        self.operations += 1;
        if (self.operations > max_records) return error.OperationLimit;
        const owner = self.rig.run.owner;
        const status = self.storage.status();
        if (status.reason != .none) {
            if (!self.overflow) {
                // The first failure must be exactly a real Control phase push
                // into a full queue, not capture/export/legacy-trace overload.
                try t.expect(tick_call);
                try t.expectEqual(chunks.TerminalReason.runtime_closure_failed, status.reason);
                try t.expectEqual(owner.receipts.values.len, phase_count_before);
                try t.expectEqual(owner.receipts.values.len, owner.receipts.head.load(.acquire) - owner.receipts.tail.load(.acquire));
                try t.expect(owner.context_recording_violation.load(.acquire));
                try t.expect(owner.incomplete and !status.export_failed);
                self.overflow = true;
                self.overflow_tick = owner.tick;
                self.overflow_frame = self.rig.run.renderer.renderFrame();
            }
            try failed(self.storage);
            return;
        }
        try t.expect(!self.overflow);
        try t.expectEqual(backend.CaptureResult.retained, self.storage.flush());
        for (0..128) |_| {
            if (self.status.confirmed_file_bytes > max_output_bytes / 8 - 8192) return error.OutputByteLimit;
            switch (try self.session.?.step()) {
                .not_ready => return,
                .complete => return error.OverflowUnexpectedlyCompleted,
                .would_block, .progress, .frame_accepted => {},
            }
        }
        return error.PublicationDrainBudgetExceeded;
    }
    fn tick(self: *PhaseOverflow) !void {
        const owner = self.rig.run.owner;
        const before = owner.receipts.head.load(.acquire) - owner.receipts.tail.load(.acquire);
        _ = try engine(usize, owner.recordChunkControlTickV1(limit));
        try self.after(true, before);
    }
    fn step(self: *PhaseOverflow) !void {
        if (self.frames + 256 > limits().max_rendered_frames) return error.RenderFrameLimit;
        var output: [512]f32 = undefined;
        try self.rig.workers();
        try self.tick();
        const observation = try engine(public.RenderObservation, self.rig.run.owner.recordChunkRenderV1(&output, 256));
        try t.expect(observation.completed);
        self.frames += 256;
        try self.after(false, 0);
        try self.tick();
    }
    fn poll(self: *PhaseOverflow) !?Receipt {
        const result = try engine(?Receipt, self.rig.run.owner.recordChunkPollReceiptV1());
        try self.after(false, 0);
        return result;
    }
    fn pair(self: *PhaseOverflow, ticket: Ticket) !void {
        const accepted = (try self.poll()) orelse return error.MissingReceipt;
        const terminal = (try self.poll()) orelse return error.MissingReceipt;
        try t.expectEqual(ticket, accepted.ticket);
        try t.expectEqual(ticket, terminal.ticket);
        try t.expect(accepted.event == .accepted and terminal.event == .terminal and terminal.event.terminal == .executed);
        try t.expect((try self.poll()) == null);
    }
    fn cycle(self: *PhaseOverflow) !void {
        const owner = self.rig.run.owner;
        const start_ticket = try engine(Ticket, owner.recordChunkStartV1(self.rig.run.bank.?, f.state));
        try self.after(false, 0);
        for (0..128) |_| {
            try self.step();
            if ((try owner.snapshotV1()).state == .playing and owner.pending == null) break;
        }
        try self.pair(start_ticket);
        try t.expectEqual(@as(usize, 4), self.rig.run.renderer.activeVoiceCount());
        if (self.overflow) {
            // New genuine audio work succeeds after failure; do not retry the
            // tick whose partially completed recording became incomplete.
            try self.step();
            try t.expect(self.rig.run.renderer.renderFrame() > self.overflow_frame);
            try t.expect(owner.tick > self.overflow_tick);
            try t.expectEqual(@as(usize, 4), self.rig.run.renderer.activeVoiceCount());
        }
        const stop_ticket = try engine(Ticket, owner.recordChunkSubmitV1(self.rig.run.bank.?, .{ .stop = .emergency_ramp }));
        try self.after(false, 0);
        for (0..128) |_| {
            try self.step();
            const state = try owner.snapshotV1();
            const drain = try owner.drainStatusV1();
            if (state.state == .ready and !state.pending and drain.prepared_stream_windows == 0 and drain.active_music_groups == 0 and drain.retired_music_groups == 0 and drain.live_instances == 0) break;
        }
        try self.pair(stop_ticket);
        try self.rig.workers();
        try self.tick();
        const drain = try owner.drainStatusV1();
        try t.expectEqual(@as(u32, 0), drain.prepared_stream_windows + drain.live_instances + drain.active_music_groups + drain.retired_music_groups + drain.pending_plans + drain.in_flight_requests);
        try t.expectEqual(.ready, (try owner.snapshotV1()).state);
        try t.expect(owner.active_group == null);
        self.completed_cycles += 1;
    }
    fn run(raw: *anyopaque, session: *publisher.Session) !void {
        const self: *PhaseOverflow = @ptrCast(@alignCast(raw));
        self.session = session;
        defer self.session = null;
        const owner = self.rig.run.owner;
        try t.expectEqual(@as(usize, 256), owner.receipts.values.len);
        try self.after(false, 0);
        // Each real start and emergency stop yields one diagnostic phase. At
        // 128 cycles the queue is full; the next real start overflows it.
        for (0..owner.receipts.values.len / 2 + 1) |_| {
            try self.cycle();
            if (self.overflow) break;
            try t.expectEqual(@as(u64, @intCast(self.completed_cycles * 2)), owner.receipts.head.load(.acquire));
            try t.expectEqual(@as(u64, 0), owner.receipts.tail.load(.acquire));
        }
        try t.expect(self.overflow and self.completed_cycles == 129);
        try t.expectEqual(@as(u64, 256), owner.receipts.head.load(.acquire));
        try t.expectEqual(@as(u64, 0), owner.receipts.tail.load(.acquire));
        try t.expectEqual(owner.ingress.receipt_head.load(.acquire), owner.ingress.receipt_tail.load(.acquire));
        var polled: usize = 0;
        while (try engine(?music.PhaseReceipt, owner.recordChunkPollPhaseReceiptV1())) |_| {
            polled += 1;
            if (polled > owner.receipts.values.len) return error.PhaseDrainLimit;
        }
        try t.expectEqual(@as(usize, 256), polled);
        try engine(void, owner.endChunkRecordingV1());
        try failed(self.storage);
        try t.expectEqual(owner.receipts.head.load(.acquire), owner.receipts.tail.load(.acquire));
        return error.ObservedRealPhaseOverflow;
    }
};

test "profile7 actual diagnostic phase overflow permanently fails publication while request credits audio and drain survive" {
    if (independentInput() != null) return error.SkipZigTest;
    const bytes = try f.build();
    defer a.free(bytes);
    var temporary = t.tmpDir(.{});
    defer temporary.cleanup();
    const storage = try a.create(backend.Storage);
    storage.* = .{};
    const scratch = a.create(backend.Scratch) catch |err| {
        a.destroy(storage);
        return err;
    };
    defer destroyStorage(storage, scratch);
    const rig = try f.create(bytes);
    defer f.finish(rig);
    try beginCapture(rig, storage, .stream_context_serial_v1);
    var status: publisher.Status = .{};
    var live: PhaseOverflow = .{ .rig = rig, .storage = storage, .status = &status };
    try t.expectError(error.ObservedRealPhaseOverflow, publisher.publish(t.io, temporary.dir, "phase-overflow", storage, scratch, live.driver(), .{ .max_steps = max_records, .bytes_per_step = 8192 }, &status));
    try t.expect(live.overflow and live.completed_cycles == 129);
    try t.expect(!status.publication.payload_published and status.accepted == null);
    try t.expect(status.recording_cleanup_error == null);
    try t.expect(status.confirmed_file_bytes <= max_output_bytes / 8);
    try t.expect(!storage.exporter_attached.load(.acquire));
    try t.expectEqual(@as(u64, 0), (try rig.run.owner.snapshotV1()).stream_fault_count);
    try t.expectError(error.FileNotFound, temporary.dir.statFile(t.io, "phase-overflow", .{ .follow_symlinks = false }));
}

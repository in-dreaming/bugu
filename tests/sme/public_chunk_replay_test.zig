//! Genuine bounded-memory profile-2 replay integration. The existing authored
//! fixture compiles real Opus and reads it through the actual Worker provider.
//! Chunk bytes are finalized into a private immutable file; PCM is never kept
//! in a duration-sized array. Record count is not a wall-clock-duration claim.
const std = @import("std");
const f = @import("public_stream_replay_fixture.zig");
const music = f.music;
const trace = music.trace;
const public = music.PublicReplayV1;
const replay = music.PublicChunkReplayV1;
const publisher = @import("sme-author-chunk-recording-export");
const backend = trace.chunk_recording;
const chunks = trace.chunks;
const proof = trace.chunk_pcm_proof;
const save = music.ResidentStateCodecV1;
const direct_config: music.MusicRuntimeConfigV1 = config: {
    var value = f.default_config;
    value.snapshot_profile = .stream_direct_v1;
    break :config value;
};
const a = std.testing.allocator;
const t = std.testing;
const limit = f.rt.max_control_drain;
const max_records = 60_000;

fn limits() replay.Source.Limits {
    return .{ .container = .{ .max_total_inputs = max_records, .max_total_schedule = max_records, .max_frames = 40_000, .max_total_bytes = 64 * 1024 * 1024 }, .max_read_calls = 1_000_000, .max_parser_calls = 1_000_000, .max_record_visits = 2 * max_records, .max_operation_records = 1016, .max_operations = max_records, .max_rendered_frames = 1_000_000 };
}
fn options(original: ?proof.Proof) replay.Options {
    return .{ .source_limits = limits(), .recording_nonce = @splat(0x67), .storage_id = 203, .incarnation = 1, .original_pcm = original };
}
fn invoked(comptime T: type, value: public.Invocation(T)) !T {
    return switch (value) {
        .not_started => |err| err,
        .started => |result| blk: {
            const out = try result.engine_result;
            try t.expectEqual(chunks.TerminalReason.none, result.recording_status.reason);
            try t.expect(!result.recording_status.export_failed);
            break :blk out;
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

const Recording = struct {
    storage: *backend.Storage,
    scratch: *backend.Scratch,
    exporter: ?backend.Exporter = null,
    pcm: ?proof.Capture = null,
    temporary: t.TmpDir,
    writing: ?std.Io.File = null,
    finalized: ?SourceFile = null,
    pcm_proof: ?proof.Proof = null,
    byte_count: u64 = 0,
    writes: u64 = 0,
    fn create() !*Recording {
        const self = try a.create(Recording);
        errdefer a.destroy(self);
        const storage = try a.create(backend.Storage);
        errdefer a.destroy(storage);
        storage.* = .{};
        const scratch = try a.create(backend.Scratch);
        errdefer a.destroy(scratch);
        self.* = .{ .storage = storage, .scratch = scratch, .temporary = t.tmpDir(.{}) };
        errdefer self.temporary.cleanup();
        self.writing = try self.temporary.dir.createFile(t.io, "private.part", .{ .exclusive = true });
        return self;
    }
    // The real owner must be destroyed first because it borrows this storage.
    fn destroy(self: *Recording) void {
        if (self.exporter) |*exporter| {
            if (!exporter.detached) {
                if (!exporter.terminal_consumed) {
                    self.storage.fail(.cancelled_by_host, self.storage.frontier);
                    exporter.abandonArtifact() catch unreachable;
                    self.storage.serviceFailure();
                    exporter.discardRemaining() catch unreachable;
                }
                exporter.deinit() catch unreachable;
            }
        }
        if (self.storage.status().state != .uninitialized) self.storage.deinit() catch unreachable;
        if (self.writing) |file| file.close(t.io);
        if (self.finalized) |source| source.file.close(t.io);
        self.temporary.cleanup();
        a.destroy(self.scratch);
        a.destroy(self.storage);
        a.destroy(self);
    }
    fn begin(self: *Recording, files: *f.Files) !void {
        try self.beginProfile(files, .stream_serial_v1);
    }
    fn beginProfile(self: *Recording, files: *f.Files, profile: public.Profile) !void {
        try invoked(void, files.run.owner.beginChunkRecordingV1(self.storage, .{ .profile = profile, .recording_nonce = @splat(0x66), .storage_id = 202, .incarnation = 1, .max_inputs = max_records }));
        self.pcm = try proof.Capture.init(self.storage);
        self.exporter = try backend.Exporter.init(self.storage, self.scratch);
        try self.drain();
    }
    fn write(raw: *anyopaque, offset: u64, bytes: []const u8) backend.WriteResult {
        const self: *Recording = @ptrCast(@alignCast(raw));
        if (offset != self.byte_count) return .failed;
        const file = self.writing orelse return .failed;
        file.writePositionalAll(t.io, bytes, offset) catch return .uncertain;
        self.byte_count += bytes.len;
        self.writes += 1;
        return .{ .written = bytes.len };
    }
    fn drain(self: *Recording) !void {
        if (self.storage.status().state == .active) try t.expectEqual(backend.CaptureResult.retained, self.storage.flush());
        for (0..128) |_| switch (try self.exporter.?.writeStep(.{ .context = self, .writeAt = write }, 8192)) {
            .idle => return,
            .progress, .frame_accepted, .terminal_accepted => {},
            else => return error.CaptureWriteFailed,
        };
        return error.CaptureWriteBudgetExceeded;
    }
    fn prepareCaptureBoundary(_: *Recording) !void {}
    fn verifyCaptureBoundary(_: *Recording) !void {}
    fn flushState(self: *Recording) !void {
        try self.drain();
    }
    fn tick(self: *Recording, files: *f.Files) !void {
        _ = try invoked(usize, files.run.owner.recordChunkControlTickV1(limit));
        while (try files.run.owner.pollPhaseReceiptV1() != null) {}
        try self.drain();
    }
    fn render(self: *Recording, files: *f.Files, output: []f32, frames: u32) !void {
        const reads = files.reads;
        const observation = try invoked(public.RenderObservation, files.run.owner.recordChunkRenderV1(output, frames));
        try t.expect(observation.completed);
        try t.expectEqual(reads, files.reads);
        try self.pcm.?.appendSuccessfulRender(observation, output);
        try self.drain();
    }
    fn step(self: *Recording, files: *f.Files, frames: u32) !void {
        var output: [512]f32 = undefined;
        try files.workerDrain();
        try self.tick(files);
        try self.render(files, output[0 .. @as(usize, frames) * 2], frames);
        try self.tick(files);
    }
    fn finish(self: *Recording, files: *f.Files) !void {
        try invoked(void, files.run.owner.endChunkRecordingV1());
        try self.drain();
        self.pcm_proof = try self.pcm.?.finish(&self.exporter.?);
        const receipt = try self.exporter.?.completion();
        try t.expectEqual(self.byte_count, receipt.total_bytes);
        try self.exporter.?.deinit();
        self.writing.?.close(t.io);
        self.writing = null;
        // No writer remains; the test owns this private namespace and holds the
        // finalized file immutable until all independent replay scans finish.
        try self.temporary.dir.renamePreserve("private.part", self.temporary.dir, "recording.sme", t.io);
        const file = try self.temporary.dir.openFile(t.io, "recording.sme", .{});
        self.finalized = .{ .file = file, .length = (try file.stat(t.io)).size };
        try t.expectEqual(receipt.total_bytes, self.finalized.?.length);
    }
};
const Ticket = music.MusicRequestTicketV1;
const Terminal = @FieldType(@FieldType(music.MusicRuntimeReceiptV1, "event"), "terminal");
fn terminal(files: *f.Files, ticket: Ticket) !Terminal {
    var found: ?Terminal = null;
    var accepted: usize = 0;
    while (try files.run.owner.pollReceiptV1()) |receipt| {
        try t.expectEqual(ticket, receipt.ticket);
        if (receipt.event == .accepted) accepted += 1 else {
            try t.expect(found == null);
            found = receipt.event.terminal;
        }
    }
    try t.expectEqual(@as(usize, 1), accepted);
    return found orelse error.MissingTerminal;
}
fn start(recording: anytype, files: *f.Files) !u64 {
    const owner = files.run.owner;
    const ticket = try owner.start(files.run.bank.?, f.authored.state_source);
    try recording.tick(files);
    for (0..32) |_| {
        try recording.step(files, 256);
        if ((try owner.snapshotV1()).state == .playing and owner.pending == null) break;
    }
    const result = try terminal(files, ticket);
    try t.expect(result == .executed);
    try t.expectEqual(f.authored.state_source, (try owner.snapshotV1()).committed_state);
    try t.expectEqual(@as(usize, 4), files.run.renderer.activeVoiceCount());
    return result.executed.effective_frame;
}
fn stop(recording: anytype, files: *f.Files) !void {
    const owner = files.run.owner;
    const ticket = try owner.submitV1(files.run.bank.?, .{ .stop = .emergency_ramp });
    try recording.tick(files);
    for (0..16) |_| {
        try recording.step(files, 256);
        if ((try owner.snapshotV1()).state == .ready and owner.pending == null) break;
    }
    try t.expect((try terminal(files, ticket)) == .executed);
    for (0..16) |_| {
        const drain = try owner.drainStatusV1();
        if (drain.prepared_stream_windows == 0 and drain.active_music_groups == 0 and drain.retired_music_groups == 0 and drain.live_instances == 0) break;
        try recording.step(files, 32);
    }
    const drain = try owner.drainStatusV1();
    try t.expectEqual(@as(u32, 0), drain.prepared_stream_windows + drain.live_instances + drain.active_music_groups + drain.retired_music_groups + drain.pending_plans);
    try files.workerDrain();
    try recording.tick(files);
}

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

test "chunk replay keeps one real owner across more than 4096 inputs and three Opus ring rotations" {
    const bytes = try f.build();
    defer a.free(bytes);
    const oracle = try f.opusOracle(bytes);
    defer a.free(oracle);
    const recording = try Recording.create();
    defer recording.destroy();
    const original = try f.Files.create(bytes, f.default_config);
    defer original.finish() catch unreachable;
    try recording.begin(original);
    const origin = try start(recording, original);
    var output: [36]f32 = undefined;
    var audible: u64 = 0;
    for (0..1500) |_| {
        try original.workerDrain();
        try recording.tick(original);
        const before = original.run.renderer.renderFrame();
        try t.expect(before - origin + 18 <= f.span);
        try recording.render(original, &output, 18);
        try f.expectOpusPcm(oracle, before - origin, 0, &output);
        for (output) |sample| if (@abs(sample) > 0.001) {
            audible += 1;
        };
        try recording.tick(original);
    }
    var wrapped: usize = 0;
    for (original.run.owner.owned_streaming.?.slots) |*slot| if (slot.occupied) {
        const ring = &slot.pcm_ring;
        if (ring.consumed.load(.acquire) / ring.capacity_frames >= 3) wrapped += 1;
    };
    try t.expectEqual(@as(usize, 4), wrapped);
    try t.expect(audible > 0);
    try stop(recording, original);
    try recording.finish(original);
    try t.expect(recording.storage.status().retained_inputs > 4096);
    try t.expect(recording.exporter.?.next_sequence > backend.data_cell_count);
    try t.expectEqual(@as(usize, 4096), original.run.owner.replayInputs().len);
    try t.expect(original.run.owner.input_lost > 0);
    const buffers = try Buffers.create();
    defer buffers.destroy();
    const candidate = try f.Files.create(bytes, f.default_config);
    defer candidate.finish() catch unreachable;
    const owner = candidate.run.owner;
    const worker = owner.owned_streaming.?;
    const renderer = candidate.run.renderer;
    recording.finalized.?.owner = owner;
    var sink: PcmSink = .{ .owner = owner };
    var config = options(recording.pcm_proof);
    config.sink = sink.sink();
    const result = try buffers.session.recompute(owner, recording.finalized.?.source(), buffers.resources(), config);
    try t.expectEqual(replay.State.complete, buffers.session.state);
    try t.expect(result.inputs > 4096 and result.operations > 4096);
    try t.expect(result.schedule > 0 and result.pcm.audio_frames >= 27000);
    try result.pcm.requireOriginalMatch();
    try t.expectEqualDeep(recording.pcm_proof.?.pcm_digest, result.pcm.pcm_digest);
    try t.expectEqual(result.pcm.audio_frames, sink.frames);
    try t.expectEqual(result.pcm.render_calls, sink.calls);
    try t.expect(sink.audible_samples >= audible);
    try t.expect(owner == candidate.run.owner and worker == owner.owned_streaming.? and renderer == candidate.run.renderer);
    try t.expect(candidate.reads > 0 and !candidate.wrong_owner);
    try t.expect(!owner.streamReplayActiveV1() and !worker.replay_mode);
    try t.expectEqual(@as(usize, 0), owner.public_recording.tick_inputs.len);
    try t.expectEqual(@as(u64, 0), (try owner.snapshotV1()).stream_fault_count);
    try t.expect(!owner.recordingHeader().complete);
    const frame = renderer.renderFrame();
    try t.expectError(error.InvalidState, buffers.session.recompute(owner, recording.finalized.?.source(), buffers.resources(), config));
    try t.expectEqual(frame, renderer.renderFrame());
}

fn shortRecording(recording: *Recording, original: *f.Files) !void {
    try recording.begin(original);
    _ = try start(recording, original);
    try recording.step(original, 32);
    try stop(recording, original);
    try recording.finish(original);
}

test "chunk replay sink partial blocked failed and uncertain outcomes never repeat a real render" {
    const bytes = try f.build();
    defer a.free(bytes);
    const recording = try Recording.create();
    defer recording.destroy();
    const original = try f.Files.create(bytes, f.default_config);
    defer original.finish() catch unreachable;
    try shortRecording(recording, original);
    inline for (.{ .partial, .block, .fail, .uncertain }) |behavior| {
        const buffers = try Buffers.create();
        defer buffers.destroy();
        const candidate = try f.Files.create(bytes, f.default_config);
        defer candidate.finish() catch unreachable;
        var sink: PcmSink = .{ .owner = candidate.run.owner, .behavior = behavior };
        var config = options(recording.pcm_proof);
        config.sink = sink.sink();
        const expected = switch (behavior) {
            .partial => error.PcmSinkPartial,
            .block => error.PcmSinkWouldBlock,
            .fail => error.PcmSinkFailed,
            .uncertain => error.PcmSinkUncertain,
            else => unreachable,
        };
        try t.expectError(expected, buffers.session.recompute(candidate.run.owner, recording.finalized.?.source(), buffers.resources(), config));
        try t.expectEqual(replay.State.failed, buffers.session.state);
        try t.expectEqual(replay.Operation.render, buffers.session.last_operation);
        try t.expectEqual(@as(u64, 1), sink.calls);
        try t.expectEqual(@as(u64, 1), buffers.session.completed_renders);
        try t.expectEqual(@as(u64, 2), candidate.run.renderer.callObservation().sequence);
        try t.expectEqual(sink.frames, candidate.run.renderer.renderFrame());
        try t.expect(!candidate.run.owner.streamReplayActiveV1());
        try t.expectError(error.InvalidState, buffers.session.recompute(candidate.run.owner, recording.finalized.?.source(), buffers.resources(), config));
        try t.expectEqual(@as(u64, 2), candidate.run.renderer.callObservation().sequence);
    }
}

test "chunk replay validates source identity scratch and conservative limits before mutating owner" {
    const bytes = try f.build();
    defer a.free(bytes);
    const recording = try Recording.create();
    defer recording.destroy();
    const original = try f.Files.create(bytes, f.default_config);
    defer original.finish() catch unreachable;
    try shortRecording(recording, original);
    const PreflightFault = enum { short_pcm, overlap, burst_cap, work_cap, wrong_identity, truncated };
    inline for (std.meta.tags(PreflightFault)) |fault| {
        const buffers = try Buffers.create();
        defer buffers.destroy();
        var runtime_config = f.default_config;
        if (fault == .wrong_identity) runtime_config.seed += 1;
        const candidate = try f.Files.create(bytes, runtime_config);
        defer candidate.finish() catch unreachable;
        var config = options(null);
        var resources = buffers.resources();
        var source = recording.finalized.?.source();
        switch (fault) {
            .short_pcm => resources.pcm = resources.pcm[0..1],
            .overlap => resources.visibility.io = resources.groups.io,
            .burst_cap => config.source_limits.max_conservative_operation_burst_records = 1,
            .work_cap => config.source_limits.max_record_visits = 2,
            .wrong_identity => {},
            .truncated => source.byte_length -= 1,
        }
        if (buffers.session.recompute(candidate.run.owner, source, resources, config)) |_| return error.InvalidSourceAccepted else |_| {}
        try t.expect(!buffers.session.owner_attached);
        try t.expectEqual(@as(u64, 0), candidate.run.owner.tick);
        try t.expectEqual(@as(u64, 0), candidate.run.renderer.renderFrame());
        try t.expectEqual(@as(usize, 0), candidate.run.owner.replayInputs().len);
        try t.expectEqual(backend.State.uninitialized, buffers.storage.status().state);
    }
}

test "chunk replay uses actual Worker failure and missing original proof cannot claim PCM match" {
    const bytes = try f.build();
    defer a.free(bytes);
    const recording = try Recording.create();
    defer recording.destroy();
    const original = try f.Files.create(bytes, f.default_config);
    defer original.finish() catch unreachable;
    try shortRecording(recording, original);
    {
        const buffers = try Buffers.create();
        defer buffers.destroy();
        const candidate = try f.Files.create(bytes, f.default_config);
        defer candidate.finish() catch unreachable;
        try candidate.truncateSource();
        if (buffers.session.recompute(candidate.run.owner, recording.finalized.?.source(), buffers.resources(), options(recording.pcm_proof))) |_| return error.FabricatedReadyAccepted else |_| {}
        try t.expect(buffers.session.owner_attached);
        try t.expectEqual(replay.State.failed, buffers.session.state);
        try t.expect(candidate.reads > 0 and candidate.short_reads > 0);
        try t.expect(!candidate.run.owner.streamReplayActiveV1());
    }
    {
        const buffers = try Buffers.create();
        defer buffers.destroy();
        const candidate = try f.Files.create(bytes, f.default_config);
        defer candidate.finish() catch unreachable;
        const result = try buffers.session.recompute(candidate.run.owner, recording.finalized.?.source(), buffers.resources(), options(null));
        try t.expectEqual(.original_not_supplied, result.pcm.evidence);
        if (result.pcm.requireOriginalMatch()) |_| return error.UnjustifiedPcmMatch else |_| {}
        try t.expect(result.inputs > 0 and result.schedule > 0);
    }
}

const Rewrite = enum { schedule_mismatch, visibility_order, oversized_burst };
/// Negative oracle construction only: re-encode real captured rows under a new
/// valid chain, changing precisely the targeted semantic fact/burst. No such
/// rewritten oracle is accepted as actual runtime evidence or original PCM.
fn rewritten(original: *SourceFile, temporary: *t.TmpDir, mode: Rewrite) !SourceFile {
    const buffers = try Buffers.create();
    defer buffers.destroy();
    const prepared = try replay.Source.preflight(original.source(), buffers.resources().preflight, limits());
    var inputs = try replay.Source.InputCursor.init(&prepared, buffers.resources().groups);
    var schedule = try replay.Source.ScheduleCursor.init(&prepared, buffers.resources().schedule);
    const preamble = try chunks.Preamble.init(prepared.framing.identity, .stream_serial_v1, @splat(0x87));
    var encoder = try chunks.Encoder.init(preamble);
    const scratch = buffers.export_scratch;
    const writer = try temporary.dir.createFile(t.io, "rewrite.part", .{ .exclusive = true });
    var writing = true;
    defer if (writing) writer.close(t.io);
    try writer.writeStreamingAll(t.io, try chunks.encodePreamble(&scratch.preamble, preamble));
    const beginning = (try inputs.next()) orelse return error.NoBegin;
    try emitFrame(writer, try encoder.encodeData(&scratch.header, &scratch.payload, &.{beginning.value}, &.{}));
    var altered = false;
    var first_schedule: ?trace.ScheduleEntry = null;
    while (try schedule.next()) |row| {
        var value = row.value;
        if (first_schedule == null) first_schedule = value;
        if (mode == .schedule_mismatch and !altered and value == .event and value.event.kind == .planned) {
            value.event.command_id += 1;
            altered = true;
        }
        try emitFrame(writer, try encoder.encodeData(&scratch.header, &scratch.payload, &.{}, &.{value}));
    }
    if (mode == .oversized_burst) {
        const value = first_schedule orelse return error.NoSchedule;
        // >1016 COMBINED records between begin and next marker, while the
        // operation's input count is still one. Every individual frame is legal.
        for (0..1017) |_| try emitFrame(writer, try encoder.encodeData(&scratch.header, &scratch.payload, &.{}, &.{value}));
        altered = true;
    }
    var ended = false;
    while (try inputs.next()) |row| {
        var value = row.value;
        if (mode == .visibility_order and !altered and value.payload == .admission and value.payload.admission.kind == .stream_visibility) {
            value.payload.admission.batch_id += 1;
            altered = true;
        }
        if (value.payload == .runtime_step and value.payload.runtime_step.kind == .end) {
            const count = encoder.input_total + 1;
            const ending: chunks.Terminal = .{
                .status = .complete,
                .total_inputs = count,
                .total_schedule = encoder.schedule_total,
                .data_chunk_count = encoder.next_sequence,
                .final_control_tick = value.position.control_tick,
                .final_control_frame = value.position.accepted_control_frame,
                .final_render_call_sequence = value.payload.runtime_step.render_call_sequence,
                .attempted_input_frontier = count,
                .attempted_schedule_frontier = encoder.schedule_total,
            };
            try emitFrame(writer, try encoder.encodeTerminal(&scratch.header, &scratch.payload, ending, value));
            ended = true;
        } else try emitFrame(writer, try encoder.encodeData(&scratch.header, &scratch.payload, &.{value}, &.{}));
    }
    try inputs.requireExhausted();
    try schedule.requireExhausted();
    try t.expect(altered and ended);
    writer.close(t.io);
    writing = false;
    try temporary.dir.renamePreserve("rewrite.part", temporary.dir, "rewrite.sme", t.io);
    const file = try temporary.dir.openFile(t.io, "rewrite.sme", .{});
    return .{ .file = file, .length = (try file.stat(t.io)).size };
}
fn emitFrame(file: std.Io.File, frame: chunks.EncodedFrame) !void {
    try file.writeStreamingAll(t.io, frame.header);
    try file.writeStreamingAll(t.io, frame.payload);
}
const CorruptSource = struct {
    backing: *SourceFile,
    fn read(raw: *anyopaque, offset: u64, output: []u8) anyerror!usize {
        const self: *CorruptSource = @ptrCast(@alignCast(raw));
        const n = try SourceFile.read(self.backing, offset, output);
        const changed = chunks.preamble_bytes + chunks.frame_header_bytes + 5;
        if (offset <= changed and changed - offset < n) output[@intCast(changed - offset)] ^= 1;
        return n;
    }
    fn source(self: *CorruptSource) replay.Source.ImmutableSource {
        return .{ .context = self, .byte_length = self.backing.length, .read_at = read };
    }
};

test "chunk replay rejects valid-chain schedule and visibility order mismatch and over1016 burst before mutation" {
    const bytes = try f.build();
    defer a.free(bytes);
    const recording = try Recording.create();
    defer recording.destroy();
    const original = try f.Files.create(bytes, f.default_config);
    defer original.finish() catch unreachable;
    try shortRecording(recording, original);
    inline for (std.meta.tags(Rewrite)) |mode| {
        var temporary = t.tmpDir(.{});
        defer temporary.cleanup();
        var source = try rewritten(&recording.finalized.?, &temporary, mode);
        defer source.file.close(t.io);
        const buffers = try Buffers.create();
        defer buffers.destroy();
        const candidate = try f.Files.create(bytes, f.default_config);
        defer candidate.finish() catch unreachable;
        source.owner = candidate.run.owner;
        const expected = switch (mode) {
            .schedule_mismatch => error.ScheduleMismatch,
            .visibility_order => error.ReplayMismatch,
            .oversized_burst => error.OperationBurstTooLarge,
        };
        try t.expectError(expected, buffers.session.recompute(candidate.run.owner, source.source(), buffers.resources(), options(null)));
        try t.expectEqual(replay.State.failed, buffers.session.state);
        if (mode == .oversized_burst) {
            try t.expect(!buffers.session.owner_attached);
            try t.expectEqual(@as(u64, 0), candidate.run.owner.tick);
            try t.expectEqual(@as(u64, 0), candidate.run.renderer.renderFrame());
            try t.expectEqual(backend.State.uninitialized, buffers.storage.status().state);
        } else {
            try t.expect(buffers.session.owner_attached);
            try t.expect(!candidate.run.owner.streamReplayActiveV1());
        }
    }
    const buffers = try Buffers.create();
    defer buffers.destroy();
    const candidate = try f.Files.create(bytes, f.default_config);
    defer candidate.finish() catch unreachable;
    var corrupt: CorruptSource = .{ .backing = &recording.finalized.? };
    try t.expectError(error.HashMismatch, buffers.session.recompute(candidate.run.owner, corrupt.source(), buffers.resources(), options(null)));
    try t.expect(!buffers.session.owner_attached);
    try t.expectEqual(@as(u64, 0), candidate.run.owner.tick);
    try t.expectEqual(@as(u64, 0), candidate.run.renderer.renderFrame());
}

test "chunk replay returns real request receipt credits across more than the lifetime no-poll limit" {
    const bytes = try f.build();
    defer a.free(bytes);
    const recording = try Recording.create();
    defer recording.destroy();
    const original = try f.Files.create(bytes, f.default_config);
    defer original.finish() catch unreachable;
    try recording.begin(original);
    _ = try start(recording, original);
    try recording.step(original, 32);
    const owner = original.run.owner;
    const capacity = f.default_config.capacity;
    // Each normal submission reserves two credits above the reserved-lane
    // floor. Without real host polling, normal request 8065 fails even though
    // every request cell and prior operation has already been released.
    const requests: usize = (@as(usize, capacity.receipt_slots) - 2 * capacity.reserved_request_slots) / 2 + 1;
    try t.expectEqual(@as(usize, 8065), requests);
    for (0..requests) |_| {
        const ticket = try owner.submitV1(original.run.bank.?, .{ .set_state = .{ .state = f.authored.state_source } });
        try original.workerDrain();
        try recording.tick(original);
        const actual_terminal = try terminal(original, ticket);
        try t.expect(actual_terminal == .unchanged);
        try t.expectEqual(capacity.receipt_slots, owner.ingress.credits.load(.acquire));
    }
    try t.expectEqual(owner.ingress.receipt_head.load(.acquire), owner.ingress.receipt_tail.load(.acquire));
    try stop(recording, original);
    try recording.finish(original);
    const buffers = try Buffers.create();
    defer buffers.destroy();
    const candidate = try f.Files.create(bytes, f.default_config);
    defer candidate.finish() catch unreachable;
    recording.finalized.?.owner = candidate.run.owner;
    const result = try buffers.session.recompute(candidate.run.owner, recording.finalized.?.source(), buffers.resources(), options(recording.pcm_proof));
    try t.expectEqual(replay.State.complete, buffers.session.state);
    try t.expectEqual(recording.storage.status().retained_inputs, result.inputs);
    try t.expectEqual(recording.storage.status().retained_schedule, result.schedule);
    try t.expect(result.operations > requests and result.inputs > 2 * requests);
    try result.pcm.requireOriginalMatch();
    try t.expect(candidate.reads > 0 and !candidate.wrong_owner);
    try t.expectEqual(owner.ingress.next_ticket.load(.acquire), candidate.run.owner.ingress.next_ticket.load(.acquire));
    try t.expectEqual(capacity.receipt_slots, candidate.run.owner.ingress.credits.load(.acquire));
    try t.expectEqual(candidate.run.owner.ingress.receipt_head.load(.acquire), candidate.run.owner.ingress.receipt_tail.load(.acquire));
}

/// This driver is trusted, serialized, offline host code. Session is borrowed
/// only during run; every drain has a finite call budget, every file write is
/// capped at 8192 bytes, and every capture hashes at most one 256-frame quantum.
/// Neither capture nor replay retains PCM proportional to recording duration.
const LivePublication = struct {
    files: *f.Files,
    storage: *backend.Storage,
    capture: *proof.Capture,
    status: *publisher.Status,
    session: ?*publisher.Session = null,
    calls: usize = 0,
    audio_frames: u64 = 0,
    render_calls: u64 = 0,
    audible_samples: u64 = 0,
    state_resources: ?*public.SnapshotResources = null,
    state_scratch: ?*save.Decoded = null,
    split_state_sequence: ?u64 = null,

    fn driver(self: *LivePublication) publisher.Driver {
        return .{ .context = self, .run = run };
    }
    fn drain(self: *LivePublication) !bool {
        // The publisher has not committed while its driver is running. Its
        // result, including the original companion, is used only after return.
        try t.expect(!self.status.publication.payload_published);
        try t.expect(self.status.accepted == null);
        if (self.storage.status().state == .active) try t.expectEqual(backend.CaptureResult.retained, self.storage.flush());
        for (0..128) |_| switch (try self.session.?.step()) {
            .not_ready => return false,
            .complete => return true,
            .would_block, .progress, .frame_accepted => {},
        };
        return error.PublicationDrainBudgetExceeded;
    }
    fn prepareCaptureBoundary(self: *LivePublication) !void {
        // Fill only with genuine control calls. The next capture call occupies
        // the last row in one cell; its lifecycle/result must use another cell.
        try t.expect(self.storage.active == null);
        for (0..backend.records_per_cell - 1) |_| {
            _ = try invoked(usize, self.files.run.owner.recordChunkControlTickV1(limit));
            while (try self.files.run.owner.pollPhaseReceiptV1() != null) {}
        }
        try t.expectEqual(backend.records_per_cell - 1, self.storage.cells[self.storage.active.?].count);
        self.split_state_sequence = self.storage.next_sequence;
    }
    fn verifyCaptureBoundary(self: *LivePublication) !void {
        try t.expect(self.storage.next_sequence > self.split_state_sequence.?);
        try t.expect(self.storage.cells[self.storage.active.?].count > 0);
    }
    fn flushState(self: *LivePublication) !void {
        try t.expect(!try self.drain());
    }
    fn tick(self: *LivePublication, files: *f.Files) !void {
        _ = try invoked(usize, files.run.owner.recordChunkControlTickV1(limit));
        while (try files.run.owner.pollPhaseReceiptV1() != null) {}
        try t.expect(!try self.drain());
    }
    fn render(self: *LivePublication, files: *f.Files, output: []f32, frames: u32) !void {
        const reads = files.reads;
        const observation = try invoked(public.RenderObservation, files.run.owner.recordChunkRenderV1(output, frames));
        try t.expect(observation.completed);
        try t.expectEqual(reads, files.reads);
        // Hash this actual successful original output before any buffer reuse.
        try self.capture.appendSuccessfulRender(observation, output);
        self.audio_frames += frames;
        self.render_calls += 1;
        for (output) |sample| if (@abs(sample) > 0.001) {
            self.audible_samples += 1;
        };
        try t.expect(!try self.drain());
    }
    fn step(self: *LivePublication, files: *f.Files, frames: u32) !void {
        var output: [512]f32 = undefined;
        try files.workerDrain();
        try self.tick(files);
        try self.render(files, output[0 .. @as(usize, frames) * 2], frames);
        try self.tick(files);
    }
    fn run(raw: *anyopaque, session: *publisher.Session) !void {
        const self: *LivePublication = @ptrCast(@alignCast(raw));
        try t.expect(self.session == null);
        self.session = session;
        defer self.session = null;
        self.calls += 1;
        try t.expect(!try self.drain());
        const origin = try start(self, self.files);
        var output: [36]f32 = undefined;
        for (0..1500) |_| {
            try self.files.workerDrain();
            try self.tick(self.files);
            try t.expect(self.files.run.renderer.renderFrame() - origin + 18 <= f.span);
            try self.render(self.files, &output, 18);
            try self.tick(self.files);
        }
        var wrapped: usize = 0;
        for (self.files.run.owner.owned_streaming.?.slots) |*slot| if (slot.occupied) {
            const ring = &slot.pcm_ring;
            if (ring.consumed.load(.acquire) / ring.capacity_frames >= 3) wrapped += 1;
        };
        try t.expectEqual(@as(usize, 4), wrapped);
        try t.expect(self.audible_samples > 0);
        if (self.state_resources) |resources| {
            try t.expectEqual(@as(usize, 4096), self.files.run.owner.replayInputs().len);
            try t.expect(self.files.run.owner.input_lost > 0);
            var captured: [512]f32 = undefined;
            try captureDirect(self, self.files, resources, self.state_scratch.?, &captured);
            try stop(self, self.files);
            try restoreDirect(self, self.files, resources, &captured);
        }
        try stop(self, self.files);
        try invoked(void, self.files.run.owner.endChunkRecordingV1());
        try t.expect(try self.drain());
        try t.expect(self.files.reads > 0 and !self.files.wrong_owner);
        try t.expectEqual(@as(u64, 0), (try self.files.run.owner.snapshotV1()).stream_fault_count);
    }
};

fn destroyPublishedStorage(storage: *backend.Storage, scratch: *backend.Scratch) void {
    // Owners have already been destroyed. Cover an early test failure before
    // the publisher acquired an exporter as well as its normal detached result.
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

test "chunk replay verifies original PCM from successful no-replace publisher and persisted companion" {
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
    defer destroyPublishedStorage(storage, scratch);
    var status: publisher.Status = .{};
    var original_audible: u64 = 0;
    // The original owner and its source provider are completely destroyed before
    // replay. Only published immutable bytes and the encoded companion survive.
    const published = blk: {
        const original = try f.Files.create(bytes, f.default_config);
        defer original.finish() catch unreachable;
        try invoked(void, original.run.owner.beginChunkRecordingV1(storage, .{ .recording_nonce = @splat(0x66), .storage_id = 202, .incarnation = 1, .max_inputs = max_records }));
        var capture = try proof.Capture.init(storage);
        var live: LivePublication = .{ .files = original, .storage = storage, .capture = &capture, .status = &status };
        const result = try publisher.publishWithOriginalPcm(t.io, temporary.dir, "published", storage, scratch, &capture, live.driver(), .{ .max_steps = 100_000, .bytes_per_step = 8192 }, &status);
        try t.expectEqual(@as(usize, 1), live.calls);
        try t.expect(live.session == null);
        try t.expect(status.publication.payload_published and status.file_sync_completed and result.published.file_sync_completed);
        try t.expectEqual(.fresh_directory_no_replace, result.published.publication_scope);
        try t.expectEqual(.not_needed, status.publication.payload_cleanup);
        try t.expect(status.accepted != null and !storage.exporter_attached.load(.acquire));
        try t.expect(status.steps_used > 0 and status.steps_used <= 100_000);
        try t.expectEqualDeep(status.accepted.?, result.published.completion);
        try t.expectEqual(status.confirmed_file_bytes, result.published.completion.total_bytes);
        try t.expect(result.published.completion.total_inputs > 4096);
        try t.expect(result.published.completion.total_frames > backend.data_cell_count);
        try t.expectEqual(live.audio_frames, result.original_pcm.audio_frames);
        try t.expectEqual(live.render_calls, result.original_pcm.render_calls);
        try t.expectEqualDeep(result.published.completion.recording_id, result.original_pcm.recording_id);
        try t.expectEqualDeep(result.published.completion.terminal_hash, result.original_pcm.source_terminal_hash);
        original_audible = live.audible_samples;
        break :blk result;
    };
    // Persist the successful companion as a separate bounded host step. This
    // does not claim atomic publication of both files or directory durability.
    var encoded: [proof.proof_bytes]u8 = undefined;
    const wire = try proof.encode(&encoded, published.original_pcm);
    try t.expectEqual(@as(usize, proof.proof_bytes), wire.len);
    {
        const file = try temporary.dir.createFile(t.io, "published/original.pcmproof", .{ .exclusive = true });
        defer file.close(t.io);
        try file.writePositionalAll(t.io, wire, 0);
        try file.sync(t.io);
    }
    const original_pcm = blk: {
        const file = try temporary.dir.openFile(t.io, "published/original.pcmproof", .{});
        defer file.close(t.io);
        try t.expectEqual(@as(u64, proof.proof_bytes), (try file.stat(t.io)).size);
        var decoded: [proof.proof_bytes]u8 = undefined;
        try t.expectEqual(@as(usize, proof.proof_bytes), try file.readPositionalAll(t.io, &decoded, 0));
        break :blk try proof.decode(&decoded);
    };
    try t.expectEqualDeep(published.original_pcm, original_pcm);
    const source_file = try temporary.dir.openFile(t.io, "published/" ++ publisher.file_name, .{});
    defer source_file.close(t.io);
    var source: SourceFile = .{ .file = source_file, .length = (try source_file.stat(t.io)).size };
    try t.expectEqual(published.published.completion.total_bytes, source.length);
    try t.expectEqual(original_pcm.source_bytes, source.length);
    const buffers = try Buffers.create();
    defer buffers.destroy();
    const candidate = try f.Files.create(bytes, f.default_config);
    defer candidate.finish() catch unreachable;
    const owner = candidate.run.owner;
    const worker = owner.owned_streaming.?;
    const renderer = candidate.run.renderer;
    try t.expectEqual(@as(u64, 0), owner.tick);
    try t.expectEqual(@as(u64, 0), renderer.renderFrame());
    try t.expectEqual(@as(usize, 0), owner.replayInputs().len);
    const initial_reads = candidate.reads;
    source.owner = owner;
    var sink: PcmSink = .{ .owner = owner };
    var config = options(original_pcm);
    config.sink = sink.sink();
    const result = try buffers.session.recompute(owner, source.source(), buffers.resources(), config);
    try t.expectEqual(replay.State.complete, buffers.session.state);
    try t.expectEqual(.actual_runtime_and_ordered_records_match, result.evidence);
    try t.expectEqualDeep(original_pcm.recording_id, result.source_recording_id);
    try t.expectEqualDeep(original_pcm.source_terminal_hash, result.source_terminal_hash);
    try t.expectEqual(original_pcm.source_inputs, result.inputs);
    try t.expectEqual(original_pcm.source_schedule, result.schedule);
    try t.expect(result.inputs > 4096 and result.operations > 4096 and result.schedule > 0);
    try t.expect(result.pcm.audio_frames >= 27000);
    try result.pcm.requireOriginalMatch();
    try t.expectEqual(.original_pcm_matches, result.pcm.evidence);
    try t.expectEqualDeep(original_pcm.pcm_digest, result.pcm.pcm_digest);
    try t.expectEqual(original_pcm.audio_frames, result.pcm.audio_frames);
    try t.expectEqual(original_pcm.render_calls, result.pcm.render_calls);
    try t.expectEqual(result.pcm.audio_frames, sink.frames);
    try t.expectEqual(result.pcm.render_calls, sink.calls);
    try t.expectEqual(original_audible, sink.audible_samples);
    try t.expect(sink.audible_samples > 0);
    try t.expect(owner == candidate.run.owner and worker == owner.owned_streaming.? and renderer == candidate.run.renderer);
    try t.expect(candidate.reads > initial_reads and !candidate.wrong_owner);
    try t.expect(!owner.streamReplayActiveV1() and !worker.replay_mode);
    try t.expectEqual(@as(u64, 0), (try owner.snapshotV1()).stream_fault_count);
}

fn stateResources() !*public.SnapshotResources {
    const result = try a.create(public.SnapshotResources);
    result.* = .{};
    return result;
}

/// The terminal poll itself collects the real Render fence; no Control tick is
/// inserted between the successful render and this host observation.
fn captureDirect(recording: anytype, files: *f.Files, resources: *public.SnapshotResources, decoded: *save.Decoded, output: *[512]f32) !void {
    const owner = files.run.owner;
    try files.workerDrain();
    try recording.tick(files);
    const frame = files.run.renderer.renderFrame();
    try recording.prepareCaptureBoundary();
    const ticket = try invoked(save.TicketV1, owner.recordChunkCaptureStateV1(files.run.bank.?));
    try recording.verifyCaptureBoundary();
    try recording.flushState();
    try t.expectEqual(.pending, try invoked(save.PollV1, owner.recordChunkPollCaptureStateV1(ticket, resources)));
    try recording.flushState();
    try t.expect(resources.resource == null);
    try recording.tick(files);
    const before_tick = owner.tick;
    try recording.render(files, output, 256);
    try t.expect(!owner.resident_state.?.terminal);
    const result = try invoked(save.PollV1, owner.recordChunkPollCaptureStateV1(ticket, resources));
    try t.expect(result == .ready);
    try t.expectEqual(before_tick, owner.tick);
    try t.expectEqual(frame, result.ready.capture_frame);
    try t.expectEqual(resources.snapshot.length, result.ready.byte_size);
    try t.expectEqualDeep(save.hash(resources.snapshot.slice()), result.ready.hash);
    try save.decode(resources.snapshot.slice(), decoded);
    try t.expectEqual(save.stream_direct_profile_version, decoded.header.profile_version);
    try t.expectEqual(save.Mode.playing, decoded.header.mode);
    try public.requireDirectSnapshot(decoded);
    try t.expectEqualDeep(save.resource(decoded, resources.snapshot.slice()), resources.resource.?);
    try recording.flushState();
    try invoked(void, owner.recordChunkAcknowledgeCaptureV1(ticket));
    try recording.flushState();
    try t.expect(owner.resident_state == null);
}

/// Restore gets caller-owned bytes from a real capture. The temporary caller
/// table is destroyed immediately after admission, exercising the owner's copy.
fn restoreDirect(recording: anytype, files: *f.Files, resources: *const public.SnapshotResources, continuation: ?*const [512]f32) !void {
    const owner = files.run.owner;
    const caller = try stateResources();
    try caller.registerV1(a, resources.resource.?, resources.snapshot.slice());
    const ticket = invoked(Ticket, owner.recordChunkRestoreStateV1(files.run.bank.?, caller)) catch |err| {
        a.destroy(caller);
        return err;
    };
    caller.clearV1();
    @memset(caller.snapshot.bytes[0..resources.snapshot.length], 0xa5);
    a.destroy(caller);
    try recording.flushState();
    try t.expectEqual(.pending, try invoked(save.RestorePollV1, owner.recordChunkPollRestoreStateV1(ticket)));
    try recording.flushState();
    try recording.tick(files);
    try t.expectEqual(@as(u32, 4), (try owner.drainStatusV1()).prepared_stream_windows);
    try t.expectEqual(@as(usize, 0), files.run.renderer.activeVoiceCount());
    const reads = files.reads;
    try t.expect(try owner.workerOneV1());
    try t.expect(files.reads > reads);
    try recording.tick(files);
    try t.expectEqual(.pending, try invoked(save.RestorePollV1, owner.recordChunkPollRestoreStateV1(ticket)));
    try recording.flushState();
    try t.expectEqual(@as(usize, 0), files.run.renderer.activeVoiceCount());
    var installed: ?music.PhaseReceipt = null;
    var output: [512]f32 = undefined;
    var resumed: [512]f32 = undefined;
    var resumed_samples: usize = 0;
    for (0..16) |_| {
        try files.workerDrain();
        try recording.tick(files);
        const before_tick = owner.tick;
        const before_frame = files.run.renderer.renderFrame();
        const scheduled_install: ?u64 = if (owner.resident_state.?.restore_stage == .published) owner.resident_state.?.anchor.frame else null;
        try t.expect(!owner.resident_state.?.terminal);
        try recording.render(files, &output, 256);
        const result = try invoked(save.RestorePollV1, owner.recordChunkPollRestoreStateV1(ticket));
        try recording.flushState();
        try t.expectEqual(before_tick, owner.tick);
        if (result == .installed) {
            installed = result.installed;
            // Restore is scheduled at planningFrontier(), including the real
            // plan-lead/race budget. Its gate can lie inside this render quantum.
            try t.expectEqual(scheduled_install orelse return error.UnscheduledInstall, result.installed.effective_frame);
            try t.expect(result.installed.effective_frame >= before_frame);
            try t.expect(result.installed.effective_frame < files.run.renderer.renderFrame());
            const prefix: usize = @intCast((result.installed.effective_frame - before_frame) * 2);
            for (output[0..prefix]) |sample| try t.expectEqual(@as(f32, 0), sample);
            resumed_samples = output.len - prefix;
            @memcpy(resumed[0..resumed_samples], output[prefix..]);
            break;
        }
        try t.expect(result == .pending);
        try recording.tick(files);
    }
    const phase = installed orelse return error.RestoreDidNotInstall;
    try t.expectEqualDeep(phase, (try terminal(files, ticket)).executed);
    try files.workerDrain();
    try recording.tick(files);
    try invoked(void, owner.recordChunkAcknowledgeRestoreV1(ticket));
    try recording.flushState();
    try t.expect(owner.resident_state == null);
    try t.expectEqual(@as(usize, 4), files.run.renderer.activeVoiceCount());
    if (continuation) |expected| {
        // Keep one fixed quantum of post-install PCM, even when the gate split
        // the first call. Every additional sample comes from a recorded render.
        try t.expectEqual(phase.effective_frame + resumed_samples / 2, files.run.renderer.renderFrame());
        if (resumed_samples < resumed.len) {
            const remaining = resumed.len - resumed_samples;
            try files.workerDrain();
            try recording.tick(files);
            try recording.render(files, output[0..remaining], @intCast(remaining / 2));
            @memcpy(resumed[resumed_samples..], output[0..remaining]);
            try recording.tick(files);
        }
        try t.expect(f.authored.peak(expected) > 0.001 and f.authored.peak(&resumed) > 0.001);
        for (expected, resumed) |left, right| try t.expectApproxEqAbs(left, right, 0.0001);
    }
}

test "chunk DIRECT long capture restore replay proves actual original PCM after successful no-replace publication" {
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
    defer destroyPublishedStorage(storage, scratch);
    const snapshots = try stateResources();
    defer a.destroy(snapshots);
    const decoded = try a.create(save.Decoded);
    defer a.destroy(decoded);
    var status: publisher.Status = .{};
    var original_audible: u64 = 0;
    const published = blk: {
        const original = try f.Files.create(bytes, direct_config);
        defer original.finish() catch unreachable;
        try invoked(void, original.run.owner.beginChunkRecordingV1(storage, .{ .profile = .stream_direct_state_serial_v1, .recording_nonce = @splat(0x76), .storage_id = 302, .incarnation = 1, .max_inputs = max_records }));
        var capture = try proof.Capture.init(storage);
        var live: LivePublication = .{ .files = original, .storage = storage, .capture = &capture, .status = &status, .state_resources = snapshots, .state_scratch = decoded };
        const result = try publisher.publishWithOriginalPcm(t.io, temporary.dir, "published-direct", storage, scratch, &capture, live.driver(), .{ .max_steps = 100_000, .bytes_per_step = 8192 }, &status);
        try t.expectEqual(@as(usize, 1), live.calls);
        try t.expect(status.publication.payload_published and status.file_sync_completed and result.published.file_sync_completed);
        try t.expectEqual(.fresh_directory_no_replace, result.published.publication_scope);
        try t.expect(status.accepted != null and !storage.exporter_attached.load(.acquire));
        try t.expectEqualDeep(status.accepted.?, result.published.completion);
        try t.expectEqual(status.confirmed_file_bytes, result.published.completion.total_bytes);
        try t.expect(result.published.completion.total_inputs > 4096);
        try t.expect(result.published.completion.total_frames > backend.data_cell_count);
        try t.expectEqual(live.audio_frames, result.original_pcm.audio_frames);
        try t.expectEqual(live.render_calls, result.original_pcm.render_calls);
        try t.expectEqualDeep(result.published.completion.recording_id, result.original_pcm.recording_id);
        try t.expectEqualDeep(result.published.completion.terminal_hash, result.original_pcm.source_terminal_hash);
        try t.expect(!original.run.owner.recordingHeader().complete);
        try t.expectEqual(@as(u32, 0), (try original.run.owner.drainStatusV1()).resident_state_transactions);
        original_audible = live.audible_samples;
        break :blk result;
    };
    var encoded: [proof.proof_bytes]u8 = undefined;
    const wire = try proof.encode(&encoded, published.original_pcm);
    {
        const file = try temporary.dir.createFile(t.io, "published-direct/original.pcmproof", .{ .exclusive = true });
        defer file.close(t.io);
        try file.writePositionalAll(t.io, wire, 0);
        try file.sync(t.io);
    }
    const original_pcm = blk: {
        const file = try temporary.dir.openFile(t.io, "published-direct/original.pcmproof", .{});
        defer file.close(t.io);
        try t.expectEqual(@as(u64, proof.proof_bytes), (try file.stat(t.io)).size);
        var decoded_proof: [proof.proof_bytes]u8 = undefined;
        try t.expectEqual(@as(usize, proof.proof_bytes), try file.readPositionalAll(t.io, &decoded_proof, 0));
        break :blk try proof.decode(&decoded_proof);
    };
    try t.expectEqualDeep(published.original_pcm, original_pcm);
    const file = try temporary.dir.openFile(t.io, "published-direct/" ++ publisher.file_name, .{});
    defer file.close(t.io);
    var source: SourceFile = .{ .file = file, .length = (try file.stat(t.io)).size };
    try t.expectEqual(published.published.completion.total_bytes, source.length);
    const buffers = try Buffers.create();
    defer buffers.destroy();
    const candidate = try f.Files.create(bytes, direct_config);
    defer candidate.finish() catch unreachable;
    const replay_snapshots = try stateResources();
    defer a.destroy(replay_snapshots);
    const replay_decoded = try a.create(save.Decoded);
    defer a.destroy(replay_decoded);
    const owner = candidate.run.owner;
    source.owner = owner;
    var sink: PcmSink = .{ .owner = owner };
    var config = options(original_pcm);
    config.sink = sink.sink();
    const result = try buffers.session.recomputeWithStateResources(owner, source.source(), buffers.resources(), config, replay_snapshots, replay_decoded);
    try t.expectEqual(replay.State.complete, buffers.session.state);
    try t.expectEqual(.actual_runtime_and_ordered_records_match, result.evidence);
    try t.expect(result.inputs > 4096 and result.operations > 4096 and result.schedule > 0);
    try result.pcm.requireOriginalMatch();
    try t.expectEqualDeep(original_pcm.pcm_digest, result.pcm.pcm_digest);
    try t.expectEqual(original_pcm.audio_frames, result.pcm.audio_frames);
    try t.expectEqual(original_pcm.render_calls, result.pcm.render_calls);
    try t.expectEqual(result.pcm.audio_frames, sink.frames);
    try t.expectEqual(result.pcm.render_calls, sink.calls);
    try t.expectEqual(original_audible, sink.audible_samples);
    try t.expect(sink.audible_samples > 0 and candidate.reads > 0 and !candidate.wrong_owner);
    try t.expectEqualDeep(snapshots.resource, replay_snapshots.resource);
    try t.expectEqualSlices(u8, snapshots.snapshot.slice(), replay_snapshots.snapshot.slice());
    try t.expect(!owner.streamReplayActiveV1() and !owner.owned_streaming.?.replay_mode);
    try t.expectEqual(@as(u32, 0), (try owner.drainStatusV1()).resident_state_transactions);
    try t.expectEqual(@as(u64, 0), (try owner.snapshotV1()).stream_fault_count);
}

fn externalDirectCapture(bytes: []const u8, resources: *public.SnapshotResources, decoded: *save.Decoded) !void {
    const recording = try Recording.create();
    defer recording.destroy();
    const files = try f.Files.create(bytes, direct_config);
    defer files.finish() catch unreachable;
    try recording.beginProfile(files, .stream_direct_state_serial_v1);
    _ = try start(recording, files);
    var output: [512]f32 = undefined;
    try captureDirect(recording, files, resources, decoded, &output);
    try stop(recording, files);
    try recording.finish(files);
}
fn expectPristine(files: *f.Files, buffers: *Buffers, reads: usize, next_ticket: u64) !void {
    try t.expect(!buffers.session.owner_attached);
    try t.expectEqual(@as(u64, 0), files.run.owner.tick);
    try t.expectEqual(@as(u64, 0), files.run.renderer.renderFrame());
    try t.expectEqual(@as(u64, 0), files.run.renderer.callObservation().sequence);
    try t.expectEqual(@as(usize, 0), files.run.owner.replayInputs().len);
    try t.expectEqual(backend.State.uninitialized, buffers.storage.status().state);
    try t.expectEqual(next_ticket, files.run.owner.ingress.next_ticket.load(.acquire));
    try t.expectEqual(reads, files.reads);
    try t.expect(files.run.owner.resident_state == null);
}

test "chunk DIRECT external restore preflight rejects missing corrupt wrong-bank wrong-profile resources and capacity before side effects" {
    const bytes = try f.build();
    defer a.free(bytes);
    const snapshots = try stateResources();
    defer a.destroy(snapshots);
    const decoded = try a.create(save.Decoded);
    defer a.destroy(decoded);
    try externalDirectCapture(bytes, snapshots, decoded);
    const other_bytes = try f.buildWithSourceGain(-23);
    defer a.free(other_bytes);
    const other = try stateResources();
    defer a.destroy(other);
    try externalDirectCapture(other_bytes, other, decoded);
    const wrong_profile = try stateResources();
    defer a.destroy(wrong_profile);
    {
        var config = direct_config;
        config.snapshot_profile = .stream_fill_v1;
        const files = try f.Files.create(bytes, config);
        defer files.finish() catch unreachable;
        const ticket = try files.run.owner.captureStateV1(files.run.bank.?);
        try files.run.pump();
        a.free(try files.run.render(256));
        try files.run.pump();
        try t.expect((try files.run.owner.pollCaptureStateV1(ticket, &wrong_profile.snapshot)) == .ready);
        try files.run.owner.acknowledgeCaptureV1(ticket);
        try save.decode(wrong_profile.snapshot.slice(), decoded);
        try t.expectEqual(save.stream_fill_profile_version, decoded.header.profile_version);
        // This genuine unsupported snapshot is installed only into a negative
        // caller table; production registration correctly refuses its profile.
        wrong_profile.resource = save.resource(decoded, wrong_profile.snapshot.slice());
    }
    const recording = try Recording.create();
    defer recording.destroy();
    const original = try f.Files.create(bytes, direct_config);
    defer original.finish() catch unreachable;
    try recording.beginProfile(original, .stream_direct_state_serial_v1);
    try restoreDirect(recording, original, snapshots, null);
    try stop(recording, original);
    try recording.finish(original);
    const Fault = enum { missing, corrupt_hash, wrong_bank, wrong_profile, wrong_owner_bank, profile_configuration, operation_capacity, operation_budget, decoded_overlap, legacy_entrypoint };
    inline for (std.meta.tags(Fault)) |fault| {
        const buffers = try Buffers.create();
        defer buffers.destroy();
        const table = try stateResources();
        defer a.destroy(table);
        if (fault != .missing) try table.registerV1(a, snapshots.resource.?, snapshots.snapshot.slice());
        if (fault == .corrupt_hash) table.snapshot.bytes[table.snapshot.length / 2] ^= 1;
        if (fault == .wrong_bank) {
            table.clearV1();
            try table.registerV1(a, other.resource.?, other.snapshot.slice());
        }
        if (fault == .wrong_profile) {
            table.snapshot.length = wrong_profile.snapshot.length;
            @memcpy(table.snapshot.bytes[0..wrong_profile.snapshot.length], wrong_profile.snapshot.slice());
            table.resource = wrong_profile.resource;
        }
        var runtime_config = direct_config;
        if (fault == .profile_configuration) runtime_config.snapshot_profile = .stream_fill_v1;
        const candidate = try f.Files.create(if (fault == .wrong_owner_bank) other_bytes else bytes, runtime_config);
        defer candidate.finish() catch unreachable;
        const reads = candidate.reads;
        const next_ticket = candidate.run.owner.ingress.next_ticket.load(.acquire);
        var config = options(recording.pcm_proof);
        var resources = buffers.resources();
        if (fault == .operation_capacity) resources.operation = resources.operation[0..1];
        if (fault == .operation_budget) config.source_limits.max_operations = 2;
        const decode_scratch: *save.Decoded = if (fault == .decoded_overlap) @ptrCast(@alignCast(table)) else decoded;
        const result = if (fault == .legacy_entrypoint)
            buffers.session.recompute(candidate.run.owner, recording.finalized.?.source(), resources, config)
        else
            buffers.session.recomputeWithStateResources(candidate.run.owner, recording.finalized.?.source(), resources, config, table, decode_scratch);
        if (result) |_| return error.InvalidDirectSourceAccepted else |_| {}
        try expectPristine(candidate, buffers, reads, next_ticket);
    }
    // The same real external resource and recording remain replayable after all
    // negative attempts; each replay gets fresh storage, decoder and owner.
    const buffers = try Buffers.create();
    defer buffers.destroy();
    const candidate = try f.Files.create(bytes, direct_config);
    defer candidate.finish() catch unreachable;
    const table = try stateResources();
    defer a.destroy(table);
    try table.registerV1(a, snapshots.resource.?, snapshots.snapshot.slice());
    const result = try buffers.session.recomputeWithStateResources(candidate.run.owner, recording.finalized.?.source(), buffers.resources(), options(recording.pcm_proof), table, decoded);
    try result.pcm.requireOriginalMatch();
    try t.expectEqual(replay.State.complete, buffers.session.state);
}

const DirectRewrite = enum { missing_capture_ack, missing_end, open_host_call, wrong_bank_bytes };
/// Adversarial source only: reframe actual rows under a valid transport chain,
/// omitting an acknowledgement/end or corrupting a bank-byte descriptor. These
/// files must fail preflight; none is accepted as original runtime evidence.
fn rewriteDirect(original: *SourceFile, temporary: *t.TmpDir, mode: DirectRewrite) !SourceFile {
    const buffers = try Buffers.create();
    defer buffers.destroy();
    const table = try stateResources();
    defer a.destroy(table);
    const decoded = try a.create(save.Decoded);
    defer a.destroy(decoded);
    const prepared = try replay.Source.preflightWithStateResources(original.source(), buffers.resources().preflight, limits(), table, decoded);
    var inputs = try replay.Source.InputCursor.init(&prepared, buffers.resources().groups);
    var schedule = try replay.Source.ScheduleCursor.init(&prepared, buffers.resources().schedule);
    const preamble = try chunks.Preamble.init(prepared.framing.identity, .stream_direct_state_serial_v1, @splat(0x97));
    var encoder = try chunks.Encoder.init(preamble);
    const writer = try temporary.dir.createFile(t.io, "direct-rewrite.part", .{ .exclusive = true });
    var writing = true;
    defer if (writing) writer.close(t.io);
    const scratch = buffers.export_scratch;
    try writer.writeStreamingAll(t.io, try chunks.encodePreamble(&scratch.preamble, preamble));
    const beginning = (try inputs.next()) orelse return error.NoBegin;
    try emitFrame(writer, try encoder.encodeData(&scratch.header, &scratch.payload, &.{beginning.value}, &.{}));
    while (try schedule.next()) |row| try emitFrame(writer, try encoder.encodeData(&scratch.header, &scratch.payload, &.{}, &.{row.value}));
    var altered = false;
    var skip_ack_result = false;
    var ack_call = false;
    while (try inputs.next()) |row| {
        var value = row.value;
        if (value.payload == .state_host_operation) switch (value.payload.state_host_operation) {
            .call => |call| {
                if (call.kind == .capture_ack) {
                    ack_call = true;
                    if (mode == .missing_capture_ack) {
                        skip_ack_result = true;
                        altered = true;
                        continue;
                    }
                }
            },
            .result => {
                if (skip_ack_result or (mode == .open_host_call and ack_call)) {
                    skip_ack_result = false;
                    ack_call = false;
                    altered = true;
                    continue;
                }
                ack_call = false;
            },
        };
        if (mode == .wrong_bank_bytes and value.payload == .generation_preparation) {
            value.payload.generation_preparation.bank.byte_size += 1;
            altered = true;
        }
        if (value.payload == .runtime_step and value.payload.runtime_step.kind == .end) {
            if (mode == .missing_end) {
                altered = true;
                continue; // A hash-valid prefix is never a completed recording.
            }
            const count = encoder.input_total + 1;
            const ending: chunks.Terminal = .{
                .status = .complete,
                .total_inputs = count,
                .total_schedule = encoder.schedule_total,
                .data_chunk_count = encoder.next_sequence,
                .final_control_tick = value.position.control_tick,
                .final_control_frame = value.position.accepted_control_frame,
                .final_render_call_sequence = value.payload.runtime_step.render_call_sequence,
                .attempted_input_frontier = count,
                .attempted_schedule_frontier = encoder.schedule_total,
            };
            try emitFrame(writer, try encoder.encodeTerminal(&scratch.header, &scratch.payload, ending, value));
        } else try emitFrame(writer, try encoder.encodeData(&scratch.header, &scratch.payload, &.{value}, &.{}));
    }
    try inputs.requireExhausted();
    try schedule.requireExhausted();
    try t.expect(altered);
    writer.close(t.io);
    writing = false;
    try temporary.dir.renamePreserve("direct-rewrite.part", temporary.dir, "direct-rewrite.sme", t.io);
    const file = try temporary.dir.openFile(t.io, "direct-rewrite.sme", .{});
    return .{ .file = file, .length = (try file.stat(t.io)).size };
}

test "chunk DIRECT valid-chain open transaction missing end host call and bank bytes are rejected before owner attachment" {
    const bytes = try f.build();
    defer a.free(bytes);
    const recording = try Recording.create();
    defer recording.destroy();
    const original = try f.Files.create(bytes, direct_config);
    defer original.finish() catch unreachable;
    const snapshots = try stateResources();
    defer a.destroy(snapshots);
    const decoded = try a.create(save.Decoded);
    defer a.destroy(decoded);
    try recording.beginProfile(original, .stream_direct_state_serial_v1);
    _ = try start(recording, original);
    var output: [512]f32 = undefined;
    try captureDirect(recording, original, snapshots, decoded, &output);
    try stop(recording, original);
    try restoreDirect(recording, original, snapshots, &output);
    try stop(recording, original);
    try recording.finish(original);
    inline for (std.meta.tags(DirectRewrite)) |mode| {
        var temporary = t.tmpDir(.{});
        defer temporary.cleanup();
        var source = try rewriteDirect(&recording.finalized.?, &temporary, mode);
        defer source.file.close(t.io);
        const buffers = try Buffers.create();
        defer buffers.destroy();
        const candidate = try f.Files.create(bytes, direct_config);
        defer candidate.finish() catch unreachable;
        const table = try stateResources();
        defer a.destroy(table);
        const reads = candidate.reads;
        const next = candidate.run.owner.ingress.next_ticket.load(.acquire);
        if (buffers.session.recomputeWithStateResources(candidate.run.owner, source.source(), buffers.resources(), options(null), table, decoded)) |_| return error.InvalidDirectGrammarAccepted else |_| {}
        try expectPristine(candidate, buffers, reads, next);
    }
    // A recording that captures itself cannot be supplied a second snapshot
    // provenance, even when the bytes match the genuine original capture.
    const buffers = try Buffers.create();
    defer buffers.destroy();
    const candidate = try f.Files.create(bytes, direct_config);
    defer candidate.finish() catch unreachable;
    const reads = candidate.reads;
    const next = candidate.run.owner.ingress.next_ticket.load(.acquire);
    if (buffers.session.recomputeWithStateResources(candidate.run.owner, recording.finalized.?.source(), buffers.resources(), options(recording.pcm_proof), snapshots, decoded)) |_| return error.DuplicateCaptureProvenanceAccepted else |_| {}
    try expectPristine(candidate, buffers, reads, next);
}

/// Reframe a real external-restore recording with a deliberately changed,
/// checksum-correct snapshot resource. Only this negative test authorizes the
/// changed descriptor; it is never substituted for successful capture evidence.
fn rewriteExternalSnapshot(original: *SourceFile, original_table: *const public.SnapshotResources, changed: trace.schema.lifecycle.SnapshotResource, temporary: *t.TmpDir) !SourceFile {
    const buffers = try Buffers.create();
    defer buffers.destroy();
    const decoded = try a.create(save.Decoded);
    defer a.destroy(decoded);
    const prepared = try replay.Source.preflightWithStateResources(original.source(), buffers.resources().preflight, limits(), original_table, decoded);
    var inputs = try replay.Source.InputCursor.init(&prepared, buffers.resources().groups);
    var schedule = try replay.Source.ScheduleCursor.init(&prepared, buffers.resources().schedule);
    const preamble = try chunks.Preamble.init(prepared.framing.identity, .stream_direct_state_serial_v1, @splat(0xa7));
    var encoder = try chunks.Encoder.init(preamble);
    const writer = try temporary.dir.createFile(t.io, "semantic.part", .{ .exclusive = true });
    var writing = true;
    defer if (writing) writer.close(t.io);
    const scratch = buffers.export_scratch;
    try writer.writeStreamingAll(t.io, try chunks.encodePreamble(&scratch.preamble, preamble));
    const beginning = (try inputs.next()) orelse return error.NoBegin;
    try emitFrame(writer, try encoder.encodeData(&scratch.header, &scratch.payload, &.{beginning.value}, &.{}));
    while (try schedule.next()) |row| try emitFrame(writer, try encoder.encodeData(&scratch.header, &scratch.payload, &.{}, &.{row.value}));
    var host: usize = 0;
    var lifecycle: usize = 0;
    var preparation: usize = 0;
    while (try inputs.next()) |row| {
        var value = row.value;
        switch (value.payload) {
            .state_host_operation => |*operation| if (operation.* == .call and operation.call.kind == .restore_submit) {
                operation.call.snapshot = changed;
                host += 1;
            },
            .lifecycle => |*entry| if (entry.payload == .restore_state) {
                entry.payload.restore_state.snapshot = changed;
                lifecycle += 1;
            },
            .generation_preparation => |*entry| if (entry.kind == .restore_state) {
                entry.snapshot = changed;
                preparation += 1;
            },
            else => {},
        }
        if (value.payload == .runtime_step and value.payload.runtime_step.kind == .end) {
            const count = encoder.input_total + 1;
            const ending: chunks.Terminal = .{
                .status = .complete,
                .total_inputs = count,
                .total_schedule = encoder.schedule_total,
                .data_chunk_count = encoder.next_sequence,
                .final_control_tick = value.position.control_tick,
                .final_control_frame = value.position.accepted_control_frame,
                .final_render_call_sequence = value.payload.runtime_step.render_call_sequence,
                .attempted_input_frontier = count,
                .attempted_schedule_frontier = encoder.schedule_total,
            };
            try emitFrame(writer, try encoder.encodeTerminal(&scratch.header, &scratch.payload, ending, value));
        } else try emitFrame(writer, try encoder.encodeData(&scratch.header, &scratch.payload, &.{value}, &.{}));
    }
    try t.expectEqual(@as(usize, 1), host);
    try t.expectEqual(@as(usize, 1), lifecycle);
    try t.expectEqual(@as(usize, 1), preparation);
    try inputs.requireExhausted();
    try schedule.requireExhausted();
    writer.close(t.io);
    writing = false;
    try temporary.dir.renamePreserve("semantic.part", temporary.dir, "semantic.sme", t.io);
    const file = try temporary.dir.openFile(t.io, "semantic.sme", .{});
    return .{ .file = file, .length = (try file.stat(t.io)).size };
}

test "chunk DIRECT checksum-correct external unknown segment rejects before owner attachment" {
    const bytes = try f.build();
    defer a.free(bytes);
    const snapshots = try stateResources();
    defer a.destroy(snapshots);
    const decoded = try a.create(save.Decoded);
    defer a.destroy(decoded);
    try externalDirectCapture(bytes, snapshots, decoded);
    const recording = try Recording.create();
    defer recording.destroy();
    const original = try f.Files.create(bytes, direct_config);
    defer original.finish() catch unreachable;
    try recording.beginProfile(original, .stream_direct_state_serial_v1);
    try restoreDirect(recording, original, snapshots, null);
    try stop(recording, original);
    try recording.finish(original);
    const invalid = try stateResources();
    defer a.destroy(invalid);
    try save.decode(snapshots.snapshot.slice(), decoded);
    const unknown_segment = std.math.maxInt(u64);
    for (original.run.owner.generation.?.loaded.tables.segments) |segment| try t.expect(segment.key.id != unknown_segment);
    decoded.header.physical_segment = unknown_segment;
    try save.encode(decoded, &invalid.snapshot);
    try save.decode(invalid.snapshot.slice(), decoded);
    try public.requireDirectSnapshot(decoded);
    invalid.resource = save.resource(decoded, invalid.snapshot.slice());
    // Registration verifies the exact hash, checksum, identity and direct
    // envelope. Loaded-bank segment validation belongs to owner preflight.
    const table = try stateResources();
    defer a.destroy(table);
    try table.registerV1(a, invalid.resource.?, invalid.snapshot.slice());
    var temporary = t.tmpDir(.{});
    defer temporary.cleanup();
    var source = try rewriteExternalSnapshot(&recording.finalized.?, snapshots, table.resource.?, &temporary);
    defer source.file.close(t.io);
    const buffers = try Buffers.create();
    defer buffers.destroy();
    const prepared = try replay.Source.preflightWithStateResources(source.source(), buffers.resources().preflight, limits(), table, decoded);
    try t.expectEqual(public.Profile.stream_direct_state_serial_v1, prepared.runtime_profile);
    try t.expect(prepared.framing.total_inputs > 0 and prepared.total_operations > 0);
    const candidate = try f.Files.create(bytes, direct_config);
    defer candidate.finish() catch unreachable;
    const reads = candidate.reads;
    const next = candidate.run.owner.ingress.next_ticket.load(.acquire);
    source.owner = candidate.run.owner;
    if (buffers.session.recomputeWithStateResources(candidate.run.owner, source.source(), buffers.resources(), options(null), table, decoded)) |_| return error.UnknownSnapshotSegmentAccepted else |_| {}
    try expectPristine(candidate, buffers, reads, next);
}

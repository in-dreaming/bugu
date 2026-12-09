//! Real profile-4 paused-fill capture with an independent background file writer.
//! The PCM oracle is always successful original output; rewriting is negative-only.
const p = @import("public_chunk_paused_fill_fixture.zig");
const h = p.h;
const std = h.std;
const t = h.t;
const a = h.a;
const music = h.music;
const public = h.public;
const replay = h.replay;
const backend = h.backend;
const chunks = h.chunks;
const trace = h.trace;
const proof = h.proof;
const save = h.save;
const publisher = @import("sme-author-chunk-recording-async-export");
const async_fixture = @import("async_chunk_writer_fixture.zig");
const limit = h.limit;
const invoked = h.invoked;

/// This second real owner is an audio oracle only. Its fixed Render scratch
/// writes original PCM directly to the bounded on-disk suffix fixture.
const Raw = struct {
    pub fn tick(_: *Raw, files: *h.Files) !void {
        try files.run.pump();
        while (try files.run.owner.pollPhaseReceiptV1() != null) {}
    }
    pub fn render(_: *Raw, files: *h.Files, output: []f32, frames: u32) !void {
        const reads = files.reads;
        files.run.renderer.render(output, frames, 2);
        try t.expectEqual(reads, files.reads);
    }
    pub fn step(self: *Raw, files: *h.Files, frames: u32) !void {
        var output: [512]f32 = undefined;
        try files.workerDrain();
        try self.tick(files);
        try self.render(files, output[0 .. frames * 2], frames);
        try self.tick(files);
    }
};
fn originalPausedSuffix(bytes: []const u8, decoded: *const save.Decoded, suffix: *h.Suffix) !void {
    const original = try h.Files.create(bytes, h.default_config);
    defer original.finish() catch unreachable;
    var raw: Raw = .{};
    try h.start(&raw, original);
    const route = try h.prepare(&raw, original);
    try h.renderTo(&raw, original, route.frames[1] + p.pause_cursor, 16);
    _ = try p.pause(&raw, original, route);
    const actual = try original.run.control.musicVoiceObservation(original.run.owner.active_group.?);
    try t.expectEqual(decoded.header.cursor, actual.cursor);
    try t.expectEqual(decoded.header.loop_epoch, actual.loop_epoch);
    try t.expectEqual(decoded.header.fill_occurrence.?, original.run.owner.confirmed_fill.?.occurrence);
    try t.expectEqual(decoded.header.physical_segment, original.run.owner.rendering_segment);
    try t.expectEqual(h.f.state_source, (try original.run.owner.snapshotV1()).committed_state);
    _ = try p.resumeToTarget(&raw, original, suffix, false);
    try p.stop(&raw, original);
}

const LivePublication = struct {
    files: *h.Files,
    storage: *backend.Storage,
    capture: *proof.Capture,
    audio_frames: u64 = 0,
    render_calls: u64 = 0,
    audible_samples: u64 = 0,
    state_resources: *public.SnapshotResources,
    state_scratch: *save.Decoded,
    split_state_sequence: ?u64 = null,

    pub fn drain(self: *LivePublication) !void {
        // Explicit OFFLINE host pacing after a completed runtime operation.
        // The production recorder/Render path never waits for disk. Only the
        // independent writer encodes, writes, owns the exporter, or frees cells.
        if (self.storage.status().state == .active) try t.expectEqual(backend.CaptureResult.retained, self.storage.flush());
        for (0..20_000) |_| {
            const status = self.storage.status();
            if (status.reason != .none) return error.BackgroundRecordingFailed;
            var pending = false;
            for (&self.storage.cells) |*cell| pending = pending or cell.state.load(.acquire) != .free;
            if (!pending) return;
            try std.Io.sleep(t.io, .fromMicroseconds(50), .awake);
        }
        return error.BackgroundWriterDidNotDrain;
    }
    pub fn prepareCaptureBoundary(self: *LivePublication) !void {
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
    pub fn verifyCaptureBoundary(self: *LivePublication) !void {
        try t.expect(self.storage.next_sequence > self.split_state_sequence.?);
        try t.expect(self.storage.cells[self.storage.active.?].count > 0);
    }
    pub fn flushState(self: *LivePublication) !void {
        try self.drain();
    }
    pub fn tick(self: *LivePublication, files: *h.Files) !void {
        _ = try invoked(usize, files.run.owner.recordChunkControlTickV1(limit));
        while (try files.run.owner.pollPhaseReceiptV1() != null) {}
        try self.drain();
    }
    pub fn render(self: *LivePublication, files: *h.Files, output: []f32, frames: u32) !void {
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
        try self.drain();
    }
    pub fn step(self: *LivePublication, files: *h.Files, frames: u32) !void {
        var output: [512]f32 = undefined;
        try files.workerDrain();
        try self.tick(files);
        try self.render(files, output[0 .. @as(usize, frames) * 2], frames);
        try self.tick(files);
    }
    pub fn run(self: *LivePublication) !void {
        try self.drain();
        try h.start(self, self.files);
        const route = try h.prepare(self, self.files);
        try h.renderTo(self, self.files, route.frames[1] + p.pause_cursor, 16);
        try h.expectWrapped(self.files, 2);
        try t.expect(self.storage.status().retained_inputs > 4096);
        try t.expectEqual(@as(usize, 4096), self.files.run.owner.replayInputs().len);
        try t.expect(self.files.run.owner.input_lost > 0);
        _ = try p.pause(self, self.files, route);
        const frozen = try self.files.run.control.musicVoiceObservation(self.files.run.owner.active_group.?);
        try p.capture(self, self.files, self.state_resources, self.state_scratch);
        try t.expectEqual(@as(?u8, 1), self.state_scratch.header.fill_occurrence);
        try t.expectEqual(frozen.cursor, self.state_scratch.header.cursor);
        // The independent original owner creates only an audio oracle, never
        // another capture. It pauses the same authored occurrence/cursor and
        // resumes the same selected continuation using actual production calls.
        var suffix = try h.Suffix.create();
        defer suffix.destroy();
        try originalPausedSuffix(self.files.bytes, self.state_scratch, &suffix);
        try p.stop(self, self.files);
        _ = try p.restorePaused(self, self.files, self.state_resources, self.state_scratch);
        _ = try p.resumeToTarget(self, self.files, &suffix, true);
        try p.stop(self, self.files);
        try invoked(void, self.files.run.owner.endChunkRecordingV1());
        try p.drained(self.files);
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

test "async writer long four-stem profile4 paused capture restore resume publishes saved original PCM and exact fresh-owner replay" {
    {
        const bytes = try h.build(true);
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
        const snapshots = try h.stateResources();
        defer a.destroy(snapshots);
        const decoded = try a.create(save.Decoded);
        defer a.destroy(decoded);
        var original_audible: u64 = 0;
        const published = blk: {
            const original = try h.Files.create(bytes, h.default_config);
            defer original.finish() catch unreachable;
            try invoked(void, original.run.owner.beginChunkRecordingV1(storage, .{ .profile = h.profile, .recording_nonce = @splat(0x76), .storage_id = 302, .incarnation = 1, .max_inputs = h.max_records }));
            var capture = try proof.Capture.initForProfile(storage, h.profile);
            var writer: publisher.Session = .{};
            const identity = try writer.start(t.io, temporary.dir, "published-paused-fill", storage, scratch, .{ .limits = .{ .max_steps = 1_000_000, .bytes_per_step = 8192 }, .idle_sleep_ns = 50_000 });
            var handed_off = false;
            var joined = false;
            defer if (!joined) {
                _ = writer.cancel(identity) catch unreachable;
                if (!handed_off) {
                    _ = writer.producerService(identity) catch unreachable;
                    writer.handoffProducerClosed(identity, null) catch unreachable;
                }
                _ = writer.waitJoin(identity) catch unreachable;
            };
            try writer.waitReady(identity);
            var live: LivePublication = .{ .files = original, .storage = storage, .capture = &capture, .state_resources = snapshots, .state_scratch = decoded };
            try live.run();
            // A complete original Capture crosses to the writer only after all
            // actual Render, capture/restore, poll and acknowledgement calls stop.
            try writer.handoffProducerClosed(identity, &capture);
            handed_off = true;
            const result = try writer.waitJoin(identity);
            joined = true;
            try t.expect(result.failure == null and result.cleanup_error == null);
            try t.expect(result.published != null and result.original_pcm != null);
            try t.expect(result.publication.payload_published and result.file_sync_completed and result.published.?.file_sync_completed);
            try t.expectEqual(.fresh_directory_no_replace, result.published.?.publication_scope);
            try t.expect(result.accepted != null and !storage.exporter_attached.load(.acquire));
            try t.expectEqualDeep(result.accepted.?, result.published.?.completion);
            try t.expect(result.published.?.completion.total_inputs > 4096);
            try t.expect(result.published.?.completion.total_frames > backend.data_cell_count);
            try t.expectEqual(live.audio_frames, result.original_pcm.?.audio_frames);
            try t.expectEqual(live.render_calls, result.original_pcm.?.render_calls);
            try t.expectEqualDeep(result.published.?.completion.recording_id, result.original_pcm.?.recording_id);
            try t.expectEqualDeep(result.published.?.completion.terminal_hash, result.original_pcm.?.source_terminal_hash);
            try async_fixture.reclaimed(storage);
            try t.expect(!original.run.owner.recordingHeader().complete);
            try t.expectEqual(@as(u32, 0), (try original.run.owner.drainStatusV1()).resident_state_transactions);
            original_audible = live.audible_samples;
            break :blk result;
        };
        var encoded: [proof.proof_bytes]u8 = undefined;
        const wire = try proof.encode(&encoded, published.original_pcm.?);
        {
            const file = try temporary.dir.createFile(t.io, "published-paused-fill/original.pcmproof", .{ .exclusive = true });
            defer file.close(t.io);
            try file.writePositionalAll(t.io, wire, 0);
            try file.sync(t.io);
        }
        const original_pcm = blk: {
            const file = try temporary.dir.openFile(t.io, "published-paused-fill/original.pcmproof", .{});
            defer file.close(t.io);
            try t.expectEqual(@as(u64, proof.proof_bytes), (try file.stat(t.io)).size);
            var decoded_proof: [proof.proof_bytes]u8 = undefined;
            try t.expectEqual(@as(usize, proof.proof_bytes), try file.readPositionalAll(t.io, &decoded_proof, 0));
            break :blk try proof.decode(&decoded_proof);
        };
        try t.expectEqualDeep(published.original_pcm.?, original_pcm);
        const file = try temporary.dir.openFile(t.io, "published-paused-fill/" ++ publisher.file_name, .{});
        defer file.close(t.io);
        var source: h.SourceFile = .{ .file = file, .length = (try file.stat(t.io)).size };
        try t.expectEqual(published.published.?.completion.total_bytes, source.length);
        const buffers = try h.Buffers.create();
        defer buffers.destroy();
        const candidate = try h.Files.create(bytes, h.default_config);
        defer candidate.finish() catch unreachable;
        const replay_snapshots = try h.stateResources();
        defer a.destroy(replay_snapshots);
        const replay_decoded = try a.create(save.Decoded);
        defer a.destroy(replay_decoded);
        const owner = candidate.run.owner;
        source.owner = owner;
        var sink: h.PcmSink = .{ .owner = owner };
        var config = h.options(original_pcm);
        config.sink = sink.sink();
        try t.expect(replay_snapshots.resource == null);
        const result = try buffers.session.recomputeWithFillStateResources(owner, source.source(), buffers.resources(), config, replay_snapshots, replay_decoded);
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
        try p.drained(candidate);
    }
}

const AudioRole = struct {
    storage: *backend.Storage,
    capture: *proof.Capture,
    paced: bool = true,
    failure_seen: bool = false,
    audible: u64 = 0,
    render_calls: u64 = 0,

    fn accept(self: *AudioRole, comptime T: type, call: public.Invocation(T)) !T {
        return switch (call) {
            .not_started => return error.AudioInvocationDidNotStart,
            .started => |actual| blk: {
                // Preserve the actual engine result even when recording fails.
                // A recorder error never causes another engine invocation.
                const result = try actual.engine_result;
                if (actual.recording_status.reason != .none) {
                    try t.expectEqual(chunks.TerminalReason.capacity_exhausted, actual.recording_status.reason);
                    try t.expect(actual.recording_status.incomplete);
                    try t.expect(!actual.recording_status.successful_end_staged);
                    self.failure_seen = true;
                } else try t.expect(!self.failure_seen);
                break :blk result;
            },
        };
    }
    fn drain(self: *AudioRole) !void {
        if (!self.paced) return;
        try t.expectEqual(backend.CaptureResult.retained, self.storage.flush());
        for (0..20_000) |_| {
            try t.expectEqual(chunks.TerminalReason.none, self.storage.status().reason);
            var pending = false;
            for (&self.storage.cells) |*cell| pending = pending or cell.state.load(.acquire) != .free;
            if (!pending) return;
            try std.Io.sleep(t.io, .fromMicroseconds(50), .awake);
        }
        return error.BackgroundWriterDidNotDrain;
    }
    pub fn tick(self: *AudioRole, files: *h.Files) !void {
        const before = files.run.owner.tick;
        _ = try self.accept(usize, files.run.owner.recordChunkControlTickV1(limit));
        try t.expectEqual(before + 1, files.run.owner.tick);
        while (try files.run.owner.pollPhaseReceiptV1() != null) {}
        try self.drain();
    }
    pub fn render(self: *AudioRole, files: *h.Files, output: []f32, frames: u32) !void {
        const before = files.run.renderer.callObservation();
        const reads = files.reads;
        const observation = try self.accept(public.RenderObservation, files.run.owner.recordChunkRenderV1(output, frames));
        try t.expect(observation.completed);
        // Only genuine healthy original output enters this accumulator. Once
        // recording fails, audio still runs but those later outputs are excluded.
        if (!self.failure_seen) try self.capture.appendSuccessfulRender(observation, output);
        try t.expectEqual(before.sequence + 2, observation.call_sequence_after);
        try t.expectEqual(reads, files.reads);
        for (output) |sample| if (@abs(sample) > 0.001) {
            self.audible += 1;
        };
        self.render_calls += 1;
        try self.drain();
    }
    pub fn step(self: *AudioRole, files: *h.Files, frames: u32) !void {
        var output: [512]f32 = undefined;
        try files.workerDrain();
        try self.tick(files);
        try self.render(files, output[0 .. frames * 2], frames);
        try self.tick(files);
    }
};

test "async writer held real export lease fills exactly four cells while actual failed-recording audio and stop tickets continue" {
    const bytes = try h.build(true);
    defer a.free(bytes);
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const storage = try a.create(backend.Storage);
    storage.* = .{};
    const scratch = a.create(backend.Scratch) catch |err| {
        a.destroy(storage);
        return err;
    };
    defer destroyPublishedStorage(storage, scratch);
    const files = try h.Files.create(bytes, h.default_config);
    defer files.finish() catch unreachable;
    try invoked(void, files.run.owner.beginChunkRecordingV1(storage, .{ .profile = h.profile, .recording_nonce = @splat(0x78), .storage_id = 304, .incarnation = 1, .max_inputs = h.max_records }));
    var capture = try proof.Capture.initForProfile(storage, h.profile);
    var gate: async_fixture.Gate = .{ .event = .before_write };
    var probe: async_fixture.Probe = .{ .gate = &gate, .gate_enabled = .init(false) };
    var hooks = probe.hooks();
    var writer: publisher.Session = .{};
    const identity = try writer.start(t.io, tmp.dir, "failed-recording", storage, scratch, .{ .limits = .{ .max_steps = 1_000_000, .bytes_per_step = 8192 }, .idle_sleep_ns = 50_000, .testing_hooks = &hooks });
    var handed_off = false;
    var joined = false;
    defer if (!joined) {
        _ = writer.cancel(identity) catch unreachable;
        gate.open();
        if (!handed_off) {
            _ = writer.producerService(identity) catch unreachable;
            writer.handoffProducerClosed(identity, null) catch unreachable;
        }
        _ = writer.waitJoin(identity) catch unreachable;
    };
    try writer.waitReady(identity);
    var audio: AudioRole = .{ .storage = storage, .capture = &capture };
    try h.start(&audio, files);
    for (0..4) |_| try audio.step(files, 256);
    try t.expect(audio.audible > 0);
    const original_frames = capture.stream.audio_frames;
    const original_calls = capture.stream.render_calls;
    try t.expect(original_frames > 0 and original_calls > 0);
    // The worker is idle after a fully drained real playing prefix. Enabling
    // this atomic gate only controls its next actual lease/write boundary.
    audio.paced = false;
    probe.gate_enabled.store(true, .release);
    try audio.tick(files);
    try t.expectEqual(backend.CaptureResult.retained, storage.flush());
    try async_fixture.wait(&gate.entered);
    for (0..backend.data_cell_count - 1) |_| {
        try audio.tick(files);
        try t.expectEqual(backend.CaptureResult.retained, storage.flush());
    }
    var leased: usize = 0;
    var ready: usize = 0;
    for (&storage.cells) |*cell| switch (cell.state.load(.acquire)) {
        .leased => leased += 1,
        .ready => ready += 1,
        else => return error.UnexpectedQueueCapacity,
    };
    try t.expectEqual(@as(usize, 1), leased);
    try t.expectEqual(@as(usize, 3), ready);
    const retained = storage.status().retained_inputs;
    try audio.tick(files); // Real engine tick executes; its first unretained fact fails recording.
    try t.expect(audio.failure_seen);
    try t.expectEqual(chunks.TerminalReason.capacity_exhausted, storage.status().reason);
    try t.expect(storage.status().producer_closed and storage.status().incomplete);
    const before_frame = files.run.renderer.renderFrame();
    const before_calls = audio.render_calls;
    const before_audible = audio.audible;
    for (0..16) |_| try audio.step(files, 256);
    try t.expectEqual(before_frame + 4096, files.run.renderer.renderFrame());
    try t.expectEqual(before_calls + 16, audio.render_calls);
    try t.expect(audio.audible > before_audible);
    try t.expectEqual(retained, storage.status().retained_inputs);
    try t.expectEqual(.playing, (try files.run.owner.snapshotV1()).state);
    try p.stop(&audio, files); // Checks real accepted/terminal stop ticket and all resources.
    try audio.accept(void, files.run.owner.endChunkRecordingV1());
    try p.drained(files);
    try t.expectError(error.ProducerHandoffRequired, writer.tryJoin(identity));
    _ = try writer.producerService(identity);
    try t.expectEqual(original_frames, capture.stream.audio_frames);
    try t.expectEqual(original_calls, capture.stream.render_calls);
    try t.expectEqual(.active, capture.phase);
    // Transfer the REAL nonempty original accumulator; suppression is not a
    // null-option result. The writer must invalidate it on the failed attempt.
    try writer.handoffProducerClosed(identity, &capture);
    handed_off = true;
    try t.expect(try writer.tryJoin(identity) == null);
    try t.expectError(error.InUse, storage.deinit());
    gate.open();
    const result = try writer.waitJoin(identity);
    joined = true;
    try t.expect(result.failure != null and result.published == null and result.original_pcm == null);
    try t.expectEqual(.failed, capture.phase);
    try t.expect(result.cleanup_error == null and !result.publication.payload_published);
    try t.expectEqual(chunks.TerminalReason.capacity_exhausted, storage.status().reason);
    try t.expect(storage.status().incomplete and !storage.status().successful_end_staged);
    try async_fixture.reclaimed(storage);
    try async_fixture.absent(tmp.dir, "failed-recording");
}

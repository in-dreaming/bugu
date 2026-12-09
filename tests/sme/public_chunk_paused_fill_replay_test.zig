//! Real profile-4 paused-fill publication and exact fresh-owner replay.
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
const publisher = h.publisher;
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
    status: *publisher.Status,
    session: ?*publisher.Session = null,
    calls: usize = 0,
    audio_frames: u64 = 0,
    render_calls: u64 = 0,
    audible_samples: u64 = 0,
    state_resources: *public.SnapshotResources,
    state_scratch: *save.Decoded,
    split_state_sequence: ?u64 = null,

    pub fn driver(self: *LivePublication) publisher.Driver {
        return .{ .context = self, .run = run };
    }
    pub fn drain(self: *LivePublication) !bool {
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
        try t.expect(!try self.drain());
    }
    pub fn tick(self: *LivePublication, files: *h.Files) !void {
        _ = try invoked(usize, files.run.owner.recordChunkControlTickV1(limit));
        while (try files.run.owner.pollPhaseReceiptV1() != null) {}
        try t.expect(!try self.drain());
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
        try t.expect(!try self.drain());
    }
    pub fn step(self: *LivePublication, files: *h.Files, frames: u32) !void {
        var output: [512]f32 = undefined;
        try files.workerDrain();
        try self.tick(files);
        try self.render(files, output[0 .. @as(usize, frames) * 2], frames);
        try self.tick(files);
    }
    pub fn run(raw: *anyopaque, session: *publisher.Session) !void {
        const self: *LivePublication = @ptrCast(@alignCast(raw));
        try t.expect(self.session == null);
        self.session = session;
        defer self.session = null;
        self.calls += 1;
        try t.expect(!try self.drain());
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
        try t.expect(try self.drain());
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

test "profile4 paused occurrence one retains frozen state resumed suffix and published original PCM through fresh-owner replay" {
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
        var status: publisher.Status = .{};
        var original_audible: u64 = 0;
        const published = blk: {
            const original = try h.Files.create(bytes, h.default_config);
            defer original.finish() catch unreachable;
            try invoked(void, original.run.owner.beginChunkRecordingV1(storage, .{ .profile = h.profile, .recording_nonce = @splat(0x76), .storage_id = 302, .incarnation = 1, .max_inputs = h.max_records }));
            var capture = try proof.Capture.initForProfile(storage, h.profile);
            var live: LivePublication = .{ .files = original, .storage = storage, .capture = &capture, .status = &status, .state_resources = snapshots, .state_scratch = decoded };
            const result = try publisher.publishWithOriginalPcm(t.io, temporary.dir, "published-paused-fill", storage, scratch, &capture, live.driver(), .{ .max_steps = 100_000, .bytes_per_step = 8192 }, &status);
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
        try t.expectEqualDeep(published.original_pcm, original_pcm);
        const file = try temporary.dir.openFile(t.io, "published-paused-fill/" ++ publisher.file_name, .{});
        defer file.close(t.io);
        var source: h.SourceFile = .{ .file = file, .length = (try file.stat(t.io)).size };
        try t.expectEqual(published.published.completion.total_bytes, source.length);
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

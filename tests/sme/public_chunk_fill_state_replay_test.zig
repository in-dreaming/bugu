//! Real profile-4 active-fill recording, publication and fresh-owner replay.
//! The PCM oracle is always successful original output; rewriting is negative-only.
const h = @import("public_chunk_fill_state_fixture.zig");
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
    occurrence: usize,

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
        const cursor: u64 = if (self.occurrence == 0) 24_704 else 16_448;
        // Genuine short Render calls advance the active route while growing
        // authoritative evidence beyond the retained diagnostic prefix.
        try h.renderTo(self, self.files, route.frames[self.occurrence] + cursor, 16);
        try h.expectWrapped(self.files, if (self.occurrence == 0) 3 else 2);
        try t.expect(self.storage.status().retained_inputs > 4096);
        try t.expectEqual(@as(usize, 4096), self.files.run.owner.replayInputs().len);
        try t.expect(self.files.run.owner.input_lost > 0);
        var output: [512]f32 = undefined;
        const captured = try h.capture(self, self.files, self.state_resources, self.state_scratch, &output, true);
        try h.expectOccurrence(self.state_scratch, route, self.occurrence, captured.frame);
        try t.expectEqual(cursor, self.state_scratch.header.cursor);
        var suffix = try h.Suffix.create();
        defer suffix.destroy();
        try h.originalSuffix(self, self.files, route, self.state_scratch, captured, &output, &suffix);
        try h.stop(self, self.files);
        try h.restore(self, self.files, self.state_resources, self.state_scratch, &suffix);
        try h.stop(self, self.files);
        try invoked(void, self.files.run.owner.endChunkRecordingV1());
        try t.expect(try self.drain());
        try h.expectDrained(self.files);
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

test "profile4 repeated long fill occurrences retain exact state suffix and published original PCM through fresh-owner replay" {
    for ([_]usize{ 0, 1 }) |occurrence| {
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
            var live: LivePublication = .{ .files = original, .storage = storage, .capture = &capture, .status = &status, .state_resources = snapshots, .state_scratch = decoded, .occurrence = occurrence };
            const result = try publisher.publishWithOriginalPcm(t.io, temporary.dir, "published-fill", storage, scratch, &capture, live.driver(), .{ .max_steps = 100_000, .bytes_per_step = 8192 }, &status);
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
            const file = try temporary.dir.createFile(t.io, "published-fill/original.pcmproof", .{ .exclusive = true });
            defer file.close(t.io);
            try file.writePositionalAll(t.io, wire, 0);
            try file.sync(t.io);
        }
        const original_pcm = blk: {
            const file = try temporary.dir.openFile(t.io, "published-fill/original.pcmproof", .{});
            defer file.close(t.io);
            try t.expectEqual(@as(u64, proof.proof_bytes), (try file.stat(t.io)).size);
            var decoded_proof: [proof.proof_bytes]u8 = undefined;
            try t.expectEqual(@as(usize, proof.proof_bytes), try file.readPositionalAll(t.io, &decoded_proof, 0));
            break :blk try proof.decode(&decoded_proof);
        };
        try t.expectEqualDeep(published.original_pcm, original_pcm);
        const file = try temporary.dir.openFile(t.io, "published-fill/" ++ publisher.file_name, .{});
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
    }
}

fn emitFrame(file: std.Io.File, frame: chunks.EncodedFrame) !void {
    try file.writeStreamingAll(t.io, frame.header);
    try file.writeStreamingAll(t.io, frame.payload);
}

fn rewriteExternalSnapshot(original: *h.SourceFile, original_table: *const public.SnapshotResources, changed: trace.schema.lifecycle.SnapshotResource, temporary: *t.TmpDir) !h.SourceFile {
    const buffers = try h.Buffers.create();
    defer buffers.destroy();
    const decoded = try a.create(save.Decoded);
    defer a.destroy(decoded);
    const prepared = try replay.Source.preflightWithFillStateResources(original.source(), buffers.resources().preflight, h.limits(), original_table, decoded);
    var inputs = try replay.Source.InputCursor.init(&prepared, buffers.resources().groups);
    var schedule = try replay.Source.ScheduleCursor.init(&prepared, buffers.resources().schedule);
    const preamble = try chunks.Preamble.init(prepared.framing.identity, h.profile, @splat(0xa7));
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

fn externalFillCapture(bytes: []const u8, resources: *public.SnapshotResources, decoded: *save.Decoded) !void {
    const recording = try h.Recording.create();
    defer recording.destroy();
    const files = try h.Files.create(bytes, h.default_config);
    defer files.finish() catch unreachable;
    try recording.begin(files);
    try h.start(recording, files);
    const route = try h.prepare(recording, files);
    try h.renderTo(recording, files, route.frames[0] + 16_448, 256);
    try h.expectWrapped(files, 2);
    var output: [512]f32 = undefined;
    const captured = try h.capture(recording, files, resources, decoded, &output, false);
    try h.expectOccurrence(decoded, route, 0, captured.frame);
    var suffix = try h.Suffix.create();
    defer suffix.destroy();
    try h.originalSuffix(recording, files, route, decoded, captured, &output, &suffix);
    try h.stop(recording, files);
    try recording.finish(files);
}

test "profile4 external fill restore rejects wrong profile bank resource and insufficient scratch before attachment" {
    const bytes = try h.build(true);
    defer a.free(bytes);
    const wrong_bank = try h.build(false);
    defer a.free(wrong_bank);
    const snapshots = try h.stateResources();
    defer a.destroy(snapshots);
    const decoded = try a.create(save.Decoded);
    defer a.destroy(decoded);
    try externalFillCapture(bytes, snapshots, decoded);
    // A new actual recording has external restore provenance only.
    const recording = try h.Recording.create();
    defer recording.destroy();
    const original = try h.Files.create(bytes, h.default_config);
    defer original.finish() catch unreachable;
    try recording.begin(original);
    try h.restore(recording, original, snapshots, decoded, null);
    try h.stop(recording, original);
    try recording.finish(original);
    const Case = enum { missing, corrupt, metadata, bank, owner_profile, direct_entry, source_entry, capacity };
    for ([_]Case{ .missing, .corrupt, .metadata, .bank, .owner_profile, .direct_entry, .source_entry, .capacity }) |case| {
        const buffers = try h.Buffers.create();
        defer buffers.destroy();
        const table = try h.stateResources();
        defer a.destroy(table);
        if (case != .missing) try table.registerForProfileV1(a, h.profile, snapshots.resource.?, snapshots.snapshot.slice());
        if (case == .corrupt) table.snapshot.bytes[table.snapshot.length - 1] ^= 1;
        if (case == .metadata) table.resource.?.bytes_hash[0] ^= 1;
        const scratch = try a.create(save.Decoded);
        defer a.destroy(scratch);
        var config = h.default_config;
        if (case == .owner_profile) config.snapshot_profile = .stream_direct_v1;
        const candidate = try h.Files.create(if (case == .bank) wrong_bank else bytes, config);
        defer candidate.finish() catch unreachable;
        const reads = candidate.reads;
        const next = candidate.run.owner.ingress.next_ticket.load(.acquire);
        recording.finalized.?.owner = candidate.run.owner;
        var resources = buffers.resources();
        if (case == .capacity) resources.operation = resources.operation[0..1];
        if (case == .source_entry) {
            if (replay.Source.preflightWithStateResources(recording.finalized.?.source(), resources.preflight, h.limits(), table, scratch)) |_| return error.LegacySourceAcceptedFill else |_| {}
        } else if (case == .direct_entry) {
            if (buffers.session.recomputeWithStateResources(candidate.run.owner, recording.finalized.?.source(), resources, h.options(null), table, scratch)) |_| return error.LegacyReplayAcceptedFill else |_| {}
        } else {
            if (buffers.session.recomputeWithFillStateResources(candidate.run.owner, recording.finalized.?.source(), resources, h.options(null), table, scratch)) |_| return error.InvalidFillReplayAccepted else |_| {}
        }
        try h.expectPristine(candidate, buffers, reads, next);
    }
    // Rejection has not poisoned the exact original bytes/resources.
    const buffers = try h.Buffers.create();
    defer buffers.destroy();
    const candidate = try h.Files.create(bytes, h.default_config);
    defer candidate.finish() catch unreachable;
    const table = try h.stateResources();
    defer a.destroy(table);
    try table.registerForProfileV1(a, h.profile, snapshots.resource.?, snapshots.snapshot.slice());
    recording.finalized.?.owner = candidate.run.owner;
    const result = try buffers.session.recomputeWithFillStateResources(candidate.run.owner, recording.finalized.?.source(), buffers.resources(), h.options(recording.pcm_proof), table, decoded);
    try result.pcm.requireOriginalMatch();
    try h.expectDrained(candidate);
}

test "profile4 checksum-correct fill composition corruption is rejected before owner attachment" {
    const bytes = try h.build(true);
    defer a.free(bytes);
    const snapshots = try h.stateResources();
    defer a.destroy(snapshots);
    const decoded = try a.create(save.Decoded);
    defer a.destroy(decoded);
    try externalFillCapture(bytes, snapshots, decoded);
    const recording = try h.Recording.create();
    defer recording.destroy();
    const original = try h.Files.create(bytes, h.default_config);
    defer original.finish() catch unreachable;
    try recording.begin(original);
    try h.restore(recording, original, snapshots, decoded, null);
    try h.stop(recording, original);
    try recording.finish(original);
    const Mutation = enum { occurrence, entry_cursor, first_distance, later_distance, path, unknown_segment };
    for ([_]Mutation{ .occurrence, .entry_cursor, .first_distance, .later_distance, .path, .unknown_segment }) |mutation| {
        try save.decode(snapshots.snapshot.slice(), decoded);
        switch (mutation) {
            .occurrence => decoded.entries[0].occurrence = 0,
            .entry_cursor => decoded.entries[0].cursor = 32,
            .first_distance => decoded.entries[0].distance += 32,
            .later_distance => decoded.entries[1].distance += 32,
            .path => decoded.header.physical_path_id = std.math.maxInt(u64),
            .unknown_segment => decoded.header.physical_segment = std.math.maxInt(u64),
        }
        const invalid = try h.stateResources();
        defer a.destroy(invalid);
        try save.encode(decoded, &invalid.snapshot);
        try save.decode(invalid.snapshot.slice(), decoded);
        try public.requireSnapshotForProfile(decoded, h.profile);
        invalid.resource = save.resource(decoded, invalid.snapshot.slice());
        const table = try h.stateResources();
        defer a.destroy(table);
        try table.registerForProfileV1(a, h.profile, invalid.resource.?, invalid.snapshot.slice());
        var temporary = t.tmpDir(.{});
        defer temporary.cleanup();
        var source = try rewriteExternalSnapshot(&recording.finalized.?, snapshots, table.resource.?, &temporary);
        defer source.file.close(t.io);
        const buffers = try h.Buffers.create();
        defer buffers.destroy();
        // Authentic framing and the snapshot checksum/resource identity are
        // valid. Only loaded-bank route composition can reject these facts.
        const prepared = try replay.Source.preflightWithFillStateResources(source.source(), buffers.resources().preflight, h.limits(), table, decoded);
        try t.expectEqual(h.profile, prepared.runtime_profile);
        const candidate = try h.Files.create(bytes, h.default_config);
        defer candidate.finish() catch unreachable;
        const reads = candidate.reads;
        const next = candidate.run.owner.ingress.next_ticket.load(.acquire);
        source.owner = candidate.run.owner;
        if (buffers.session.recomputeWithFillStateResources(candidate.run.owner, source.source(), buffers.resources(), h.options(null), table, decoded)) |_| return error.InvalidFillCompositionAccepted else |_| {}
        try h.expectPristine(candidate, buffers, reads, next);
        try h.expectDrained(candidate);
    }
}

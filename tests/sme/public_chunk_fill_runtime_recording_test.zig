//! Real delayed collection and failure ownership under explicit chunk profile4.
//! No receipt, cursor, readiness result or cancellation outcome is injected.
const h = @import("public_chunk_fill_state_fixture.zig");
const std = h.std;
const t = h.t;
const a = h.a;
const music = h.music;
const public = h.public;
const backend = h.backend;
const chunks = h.chunks;
const save = h.save;
const invoked = h.invoked;
const Ticket = h.Ticket;
const limit = h.limit;

fn replayRecording(recording: *h.Recording, bytes: []const u8, captured: ?*const public.SnapshotResources) !void {
    const buffers = try h.Buffers.create();
    defer buffers.destroy();
    const candidate = try h.Files.create(bytes, h.default_config);
    defer candidate.finish() catch unreachable;
    const table = try h.stateResources();
    defer a.destroy(table);
    const decoded = try a.create(save.Decoded);
    defer a.destroy(decoded);
    recording.finalized.?.owner = candidate.run.owner;
    const result = try buffers.session.recomputeWithFillStateResources(candidate.run.owner, recording.finalized.?.source(), buffers.resources(), h.options(recording.pcm_proof), table, decoded);
    try result.pcm.requireOriginalMatch();
    try t.expectEqual(h.replay.State.complete, buffers.session.state);
    if (captured) |reference| {
        try t.expectEqualDeep(reference.resource, table.resource);
        try t.expectEqualSlices(u8, reference.snapshot.slice(), table.snapshot.slice());
    }
    try h.expectDrained(candidate);
}

fn expectAdmissionOnce(owner: *music.MusicRuntime, expected: h.trace.schema.Admission) !void {
    var count: usize = 0;
    var gate: u64 = 0;
    var order: u32 = 0;
    for (owner.replayInputs()) |input| if (input.payload == .admission) {
        const actual = input.payload.admission;
        try t.expect(actual.gate > gate or (actual.gate == gate and actual.gate_order > order));
        gate = actual.gate;
        order = actual.gate_order;
        if (actual.batch_id == expected.batch_id) {
            try t.expectEqualDeep(expected, actual);
            count += 1;
        }
    };
    try t.expectEqual(@as(usize, 1), count);
}

test "profile4 capture submitted after actual uncollected route admission retains global gate ordering" {
    const bytes = try h.build(true);
    defer a.free(bytes);
    const recording = try h.Recording.create();
    defer recording.destroy();
    const files = try h.Files.create(bytes, h.default_config);
    defer files.finish() catch unreachable;
    const owner = files.run.owner;
    const resources = try h.stateResources();
    defer a.destroy(resources);
    const decoded = try a.create(save.Decoded);
    defer a.destroy(decoded);
    try recording.begin(files);
    try h.start(recording, files);
    const route = try h.prepare(recording, files);
    const block = owner.pending.?.block;
    try t.expect(!owner.pending.?.admission_seen);
    var output: [512]f32 = undefined;
    // This is actual Render admission, with no subsequent Control collection.
    try recording.render(files, output[0..64], 32);
    const admission = files.run.control.scheduled.slots[block.index].admission orelse return error.NoActualRouteAdmission;
    try t.expect(!owner.pending.?.admission_seen);
    const scheduled = try files.run.control.residentCaptureFrame();
    const ticket = try invoked(save.TicketV1, owner.recordChunkCaptureStateV1(files.run.bank.?));
    try t.expect(!owner.pending.?.admission_seen);
    try recording.flushState();
    // Publish the newly submitted fence normally. There is deliberately no
    // terminal-poll warmup and no tick after its Render has completed.
    try recording.tick(files);
    const before = files.run.renderer.renderFrame();
    const before_tick = owner.tick;
    try recording.render(files, &output, 256);
    const result = try invoked(save.PollV1, owner.recordChunkPollCaptureStateV1(ticket, resources));
    try t.expect(result == .ready);
    try t.expectEqual(before_tick, owner.tick);
    try t.expectEqual(scheduled, result.ready.capture_frame);
    try save.decode(resources.snapshot.slice(), decoded);
    try t.expect(decoded.header.capture_gate > admission.gate);
    try expectAdmissionOnce(owner, admission);
    try t.expectEqual(save.stream_fill_profile_version, decoded.header.profile_version);
    try recording.flushState();
    try invoked(void, owner.recordChunkAcknowledgeCaptureV1(ticket));
    try recording.flushState();
    var suffix = try h.Suffix.create();
    defer suffix.destroy();
    try h.originalSuffix(recording, files, route, decoded, .{ .frame = scheduled, .prefix_samples = @intCast((scheduled - before) * 2) }, &output, &suffix);
    try h.stop(recording, files);
    try recording.finish(files);
    try replayRecording(recording, bytes, resources);
}

test "profile4 immediate capture poll preserves pre-boundary occurrence after Render enters repeated next fill" {
    const bytes = try h.build(true);
    defer a.free(bytes);
    const recording = try h.Recording.create();
    defer recording.destroy();
    const files = try h.Files.create(bytes, h.default_config);
    defer files.finish() catch unreachable;
    const resources = try h.stateResources();
    defer a.destroy(resources);
    const decoded = try a.create(save.Decoded);
    defer a.destroy(decoded);
    try recording.begin(files);
    try h.start(recording, files);
    const route = try h.prepare(recording, files);
    try h.renderTo(recording, files, route.frames[1] - 32, 256);
    try h.expectWrapped(files, 3);
    var output: [512]f32 = undefined;
    const captured = try h.capture(recording, files, resources, decoded, &output, false);
    try t.expectEqual(route.frames[1] - 32, captured.frame);
    try t.expect(files.run.renderer.renderFrame() > route.frames[1]);
    try h.expectOccurrence(decoded, route, 0, captured.frame);
    try t.expectEqual(h.span - 32, decoded.header.cursor);
    try t.expectEqual(@as(u64, 32), decoded.entries[0].distance);
    try recording.tick(files);
    try t.expectEqual(@as(u8, 1), files.run.owner.confirmed_fill.?.occurrence);
    var suffix = try h.Suffix.create();
    defer suffix.destroy();
    try h.originalSuffix(recording, files, route, decoded, captured, &output, &suffix);
    try h.stop(recording, files);
    try h.restore(recording, files, resources, decoded, &suffix);
    try h.stop(recording, files);
    try recording.finish(files);
    try replayRecording(recording, bytes, resources);
}

fn failedResult(comptime T: type, invocation: public.Invocation(T), reason: chunks.TerminalReason) !T {
    return switch (invocation) {
        .not_started => |err| err,
        .started => |result| blk: {
            try t.expectEqual(backend.State.failed, result.recording_status.state);
            try t.expectEqual(reason, result.recording_status.reason);
            try t.expect(result.recording_status.incomplete and !result.recording_status.successful_end_staged);
            break :blk try result.engine_result;
        },
    };
}
fn notStarted(comptime T: type, invocation: public.Invocation(T)) !void {
    switch (invocation) {
        .not_started => {},
        .started => return error.InvalidCallStarted,
    }
}
fn failedTick(files: *h.Files, reason: chunks.TerminalReason) !void {
    const before = files.run.owner.tick;
    _ = try failedResult(usize, files.run.owner.recordChunkControlTickV1(limit), reason);
    try t.expectEqual(before + 1, files.run.owner.tick);
    while (try files.run.owner.pollPhaseReceiptV1() != null) {}
}
fn failedRender(files: *h.Files, reason: chunks.TerminalReason, output: []f32, frames: u32) !void {
    const before = files.run.renderer.callObservation();
    const reads = files.reads;
    const result = try failedResult(public.RenderObservation, files.run.owner.recordChunkRenderV1(output, frames), reason);
    try t.expect(result.completed);
    try t.expectEqual(before.sequence + 2, result.call_sequence_after);
    try t.expectEqual(reads, files.reads);
}
fn failedStep(files: *h.Files, reason: chunks.TerminalReason, frames: u32) !void {
    try files.workerDrain();
    try failedTick(files, reason);
    var output: [512]f32 = undefined;
    try failedRender(files, reason, output[0 .. frames * 2], frames);
    try failedTick(files, reason);
}
fn failedStop(files: *h.Files, reason: chunks.TerminalReason) !void {
    const owner = files.run.owner;
    const request = try owner.submitV1(files.run.bank.?, .{ .stop = .emergency_ramp });
    try failedTick(files, reason);
    for (0..32) |_| {
        try failedStep(files, reason, 256);
        const drain = try owner.drainStatusV1();
        if ((try owner.snapshotV1()).state == .ready and owner.pending == null and
            drain.prepared_stream_windows + drain.live_instances + drain.active_music_groups + drain.retired_music_groups + drain.pending_plans == 0) break;
    }
    try t.expect((try h.terminal(files, request)) == .executed);
    try files.workerDrain();
    try failedTick(files, reason);
    try h.expectDrained(files);
}
const FailingSink = struct {
    calls: usize = 0,
    fn write(raw: *anyopaque, _: u64, _: []const u8) backend.WriteResult {
        const self: *FailingSink = @ptrCast(@alignCast(raw));
        self.calls += 1;
        return .failed;
    }
};

test "profile4 saturated exporter preserves actual active-fill capture ticket poll acknowledgement and suffix" {
    const bytes = try h.build(true);
    defer a.free(bytes);
    const recording = try h.Recording.create();
    defer recording.destroy();
    const files = try h.Files.create(bytes, h.default_config);
    defer files.finish() catch unreachable;
    const resources = try h.stateResources();
    defer a.destroy(resources);
    const decoded = try a.create(save.Decoded);
    defer a.destroy(decoded);
    const owner = files.run.owner;
    try recording.begin(files);
    try h.start(recording, files);
    const route = try h.prepare(recording, files);
    try h.renderTo(recording, files, route.frames[0] + 16_448, 256);
    try h.expectWrapped(files, 2);
    for (0..backend.data_cell_count) |_| {
        _ = try invoked(usize, owner.recordChunkControlTickV1(limit));
        while (try owner.pollPhaseReceiptV1() != null) {}
        try t.expectEqual(backend.CaptureResult.retained, recording.storage.flush());
    }
    const before = recording.storage.status().retained_inputs;
    const incarnation = owner.resident_incarnation + 1;
    const ticket = try failedResult(save.TicketV1, owner.recordChunkCaptureStateV1(files.run.bank.?), .capacity_exhausted);
    try t.expectEqual(incarnation, ticket.incarnation);
    try t.expectEqual(incarnation, owner.resident_state.?.incarnation);
    try t.expectEqual(.pending, try failedResult(save.PollV1, owner.recordChunkPollCaptureStateV1(ticket, resources), .capacity_exhausted));
    try failedTick(files, .capacity_exhausted);
    var output: [512]f32 = undefined;
    try failedRender(files, .capacity_exhausted, &output, 256);
    const ready = try failedResult(save.PollV1, owner.recordChunkPollCaptureStateV1(ticket, resources), .capacity_exhausted);
    try t.expect(ready == .ready);
    try save.decode(resources.snapshot.slice(), decoded);
    try h.expectOccurrence(decoded, route, 0, ready.ready.capture_frame);
    try failedResult(void, owner.recordChunkAcknowledgeCaptureV1(ticket), .capacity_exhausted);
    try t.expect(owner.resident_state == null);
    while (files.run.renderer.renderFrame() < route.frames[2] + 256) {
        const frames: u32 = @intCast(@min(@as(u64, 256), route.frames[2] + 256 - files.run.renderer.renderFrame()));
        try failedStep(files, .capacity_exhausted, frames);
    }
    try t.expect((try h.terminal(files, route.ticket)) == .executed);
    try failedStop(files, .capacity_exhausted);
    try t.expectEqual(before, recording.storage.status().retained_inputs);
    try t.expectEqual(incarnation, owner.resident_incarnation);
    try recording.drain();
    try t.expect((try owner.chunkRecordingStatusV1()).incomplete);
}

fn captureAndDrain(recording: *h.Recording, files: *h.Files, resources: *public.SnapshotResources, decoded: *save.Decoded) !void {
    try recording.begin(files);
    try h.start(recording, files);
    const route = try h.prepare(recording, files);
    try h.renderTo(recording, files, route.frames[0] + 16_448, 256);
    var output: [512]f32 = undefined;
    const captured = try h.capture(recording, files, resources, decoded, &output, false);
    try h.expectOccurrence(decoded, route, 0, captured.frame);
    var suffix = try h.Suffix.create();
    defer suffix.destroy();
    try h.originalSuffix(recording, files, route, decoded, captured, &output, &suffix);
    try h.stop(recording, files);
}

test "profile4 exporter failure preserves restore ticket and queued real cancellation until every window drains" {
    const bytes = try h.build(true);
    defer a.free(bytes);
    for ([_]bool{ false, true }) |raw_cancel_first| {
        const recording = try h.Recording.create();
        defer recording.destroy();
        const files = try h.Files.create(bytes, h.default_config);
        defer files.finish() catch unreachable;
        const resources = try h.stateResources();
        defer a.destroy(resources);
        const decoded = try a.create(save.Decoded);
        defer a.destroy(decoded);
        const owner = files.run.owner;
        try captureAndDrain(recording, files, resources, decoded);
        const expected_windows: u32 = (@as(u32, decoded.header.entry_count) + 1) * h.stems;
        const next = owner.ingress.next_ticket.load(.acquire);
        const ticket = try invoked(Ticket, owner.recordChunkRestoreStateV1(files.run.bank.?, resources));
        try t.expectEqual(next, ticket.request_id);
        if (raw_cancel_first) {
            _ = try invoked(usize, owner.recordChunkControlTickV1(limit));
            while (try owner.pollPhaseReceiptV1() != null) {}
            try t.expectEqual(expected_windows, (try owner.drainStatusV1()).prepared_stream_windows);
        }
        try t.expectEqual(backend.CaptureResult.retained, recording.storage.flush());
        var sink: FailingSink = .{};
        try t.expectEqual(backend.WriteProgress.failed, try recording.exporter.?.writeStep(.{ .context = &sink, .writeAt = FailingSink.write }, 64));
        if (raw_cancel_first) {
            try owner.cancelRestoreV1(ticket);
        } else {
            try t.expectEqual(.pending, try failedResult(save.RestorePollV1, owner.recordChunkPollRestoreStateV1(ticket), .export_failed));
            try failedTick(files, .export_failed);
            try t.expectEqual(expected_windows, (try owner.drainStatusV1()).prepared_stream_windows);
            try owner.cancelRestoreV1(ticket);
        }
        const polled = try failedResult(save.RestorePollV1, owner.recordChunkPollRestoreStateV1(ticket), .export_failed);
        try t.expect(polled == .failed);
        try t.expectEqual(music.MusicRuntimeFailureV1.cancelled, polled.failed);
        try notStarted(void, owner.recordChunkAcknowledgeRestoreV1(ticket));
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
        try t.expectEqual(expected_windows, cancelled);
        try failedTick(files, .export_failed);
        const collected = try failedResult(save.RestorePollV1, owner.recordChunkPollRestoreStateV1(ticket), .export_failed);
        try t.expect(collected == .failed);
        try t.expectEqual(polled.failed, collected.failed);
        try failedResult(void, owner.recordChunkAcknowledgeRestoreV1(ticket), .export_failed);
        try t.expect(owner.resident_state == null);
        const receipt = try h.terminal(files, ticket);
        try t.expect(receipt == .rejected);
        try t.expectEqual(polled.failed, receipt.rejected);
        try h.expectDrained(files);
        var output: [64]f32 = undefined;
        try failedRender(files, .export_failed, &output, 32);
        for (output) |sample| try t.expectEqual(@as(f32, 0), sample);
        try failedResult(void, owner.endChunkRecordingV1(), .export_failed);
        try t.expectEqual(next + 1, owner.ingress.next_ticket.load(.acquire));
        try t.expectEqual(@as(usize, 1), sink.calls);
    }
}

test "profile4 healthy stop consumes actual pending invalidation once and returns every scheduler reference" {
    const bytes = try h.build(true);
    defer a.free(bytes);
    const recording = try h.Recording.create();
    defer recording.destroy();
    const files = try h.Files.create(bytes, h.default_config);
    defer files.finish() catch unreachable;
    const owner = files.run.owner;
    try recording.begin(files);
    try h.start(recording, files);
    const route = try h.prepare(recording, files);
    try h.renderTo(recording, files, route.frames[0] + 16_448, 256);
    const stop_ticket = try owner.submitV1(files.run.bank.?, .{ .stop = .emergency_ramp });
    try recording.tick(files);
    const gate = owner.pending.?.invalidation orelse return error.NoActualPendingInvalidation;
    const intent = &files.run.control.scheduled.intents[gate.index];
    try t.expectEqual(gate.generation, intent.generation);
    try t.expect(intent.state.load(.acquire) != 3);
    var output: [512]f32 = undefined;
    try recording.render(files, &output, 256);
    try t.expectEqual(@as(u8, 3), intent.state.load(.acquire));
    const admission = intent.admission orelse return error.NoActualCancellationAdmission;
    const receipt = intent.receipt orelse return error.NoActualCancellationReceipt;
    try t.expectEqual(.cancelled, receipt.result);
    try t.expectEqual(@as(u32, 1), receipt.executed_prefix_count);
    try t.expectEqual(@as(u32, 2), receipt.cancelled_suffix_count);
    // Inspect the genuine receipt read-only. Only the production collector
    // calls the destructive cancellationResult and releases its references.
    try recording.tick(files);
    try t.expectEqual(@as(u8, 0), intent.state.load(.acquire));
    try t.expectError(error.InvalidState, files.run.control.cancellationResult(gate));
    try expectAdmissionOnce(owner, admission);
    for (0..32) |_| {
        try recording.step(files, 256);
        const drain = try owner.drainStatusV1();
        if ((try owner.snapshotV1()).state == .ready and owner.pending == null and
            drain.prepared_stream_windows + drain.live_instances + drain.active_music_groups + drain.retired_music_groups + drain.pending_plans == 0) break;
    }
    var route_accepted: usize = 0;
    var route_terminal: usize = 0;
    var stop_accepted: usize = 0;
    var stop_terminal: usize = 0;
    while (try owner.pollReceiptV1()) |item| {
        if (std.meta.eql(item.ticket, route.ticket)) {
            if (item.event == .accepted) route_accepted += 1 else {
                try t.expect(item.event.terminal == .rejected);
                try t.expectEqual(music.MusicRuntimeFailureV1.cancelled, item.event.terminal.rejected);
                route_terminal += 1;
            }
        } else {
            try t.expectEqual(stop_ticket, item.ticket);
            if (item.event == .accepted) stop_accepted += 1 else {
                try t.expect(item.event.terminal == .executed);
                stop_terminal += 1;
            }
        }
    }
    try t.expectEqual(@as(usize, 1), route_accepted);
    try t.expectEqual(@as(usize, 1), route_terminal);
    try t.expectEqual(@as(usize, 1), stop_accepted);
    try t.expectEqual(@as(usize, 1), stop_terminal);
    try files.workerDrain();
    try recording.tick(files);
    try h.expectDrained(files);
    for (files.run.control.scheduled.intents) |entry| try t.expectEqual(@as(u8, 0), entry.state.load(.acquire));
    for (files.run.control.scheduled.slots) |slot| {
        try t.expectEqual(h.rt.scheduler.State.free, slot.state.load(.acquire));
        try t.expectEqual(@as(u16, 0), slot.invalidation_refs);
    }
    try recording.finish(files);
    try replayRecording(recording, bytes, null);
}

test "profile4 construction stays explicit and the existing strict fill default is unchanged" {
    const defaults: music.MusicRuntimeConfigV1 = .{};
    try t.expectEqual(@as(@FieldType(music.MusicRuntimeConfigV1, "streamed_fill_mode"), .full_span), defaults.streamed_fill_mode);
    try t.expectEqual(@as(@FieldType(music.MusicRuntimeConfigV1, "streamed_fill_mode"), .rolling_high_watermark), h.default_config.streamed_fill_mode);
    const bytes = try h.build(true);
    defer a.free(bytes);
    const recording = try h.Recording.create();
    defer recording.destroy();
    for ([_]music.MusicSnapshotProfileV1{ .resident_v1, .stream_direct_v1 }) |snapshot_profile| {
        var config = h.default_config;
        config.snapshot_profile = snapshot_profile;
        const files = try h.Files.create(bytes, config);
        defer files.finish() catch unreachable;
        try notStarted(void, files.run.owner.beginChunkRecordingV1(recording.storage, .{ .profile = h.profile, .recording_nonce = @splat(0x44), .storage_id = 44, .incarnation = 1, .max_inputs = h.max_records }));
        try t.expectEqual(backend.State.uninitialized, recording.storage.status().state);
        try t.expectEqual(@as(u64, 0), files.run.owner.tick);
        try t.expectEqual(@as(usize, 0), files.run.owner.replayInputs().len);
    }
}

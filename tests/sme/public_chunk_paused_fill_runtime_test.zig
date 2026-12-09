//! Paused-fill cancellation ordering and failure ownership under profile 4.
//! No receipt, cursor, readiness result or cancellation outcome is injected.
const p = @import("public_chunk_paused_fill_fixture.zig");
const h = p.h;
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
    try p.drained(candidate);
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
    try p.drained(files);
}
const FailingSink = struct {
    calls: usize = 0,
    fn write(raw: *anyopaque, _: u64, _: []const u8) backend.WriteResult {
        const self: *FailingSink = @ptrCast(@alignCast(raw));
        self.calls += 1;
        return .failed;
    }
};

fn beginPaused(recording: *h.Recording, files: *h.Files) !void {
    try recording.begin(files);
    try h.start(recording, files);
    const route = try h.prepare(recording, files);
    try h.renderTo(recording, files, route.frames[1] + p.pause_cursor, 256);
    try h.expectWrapped(files, 2);
    _ = try p.pause(recording, files, route);
    try t.expectEqual(@as(u8, 1), files.run.owner.confirmed_fill.?.occurrence);
}

fn prepareResume(recording: *h.Recording, files: *h.Files) !Ticket {
    const owner = files.run.owner;
    const ticket = try owner.submitV1(files.run.bank.?, .@"resume");
    try recording.tick(files);
    var output: [64]f32 = undefined;
    for (0..64) |_| {
        try files.workerDrain();
        try recording.tick(files);
        if (owner.pending != null) break;
        // Real Render publishes newly decoded visibility while old music is
        // still frozen. Stop before Render ever sees the prepared resume plan.
        try recording.render(files, &output, 32);
        try p.silence(&output);
        try recording.tick(files);
        if (owner.pending != null) break;
    }
    try t.expectEqual(.resume_music, owner.pending.?.operation);
    try t.expectEqual(ticket, owner.pending.?.request_ticket.?);
    try t.expect(owner.pending.?.continuity != null and owner.state == .paused);
    return ticket;
}

test "profile4 stop distinguishes a prepared resume cancelled before Render from actual resume executed before collection" {
    const bytes = try h.build(true);
    defer a.free(bytes);
    for ([_]bool{ false, true }) |execute_first| {
        const recording = try h.Recording.create();
        defer recording.destroy();
        const files = try h.Files.create(bytes, h.default_config);
        defer files.finish() catch unreachable;
        const owner = files.run.owner;
        try beginPaused(recording, files);
        const selected = owner.generation.?.director.?.selectors[1];
        const group = owner.active_group.?;
        const frozen = try files.run.control.musicVoiceObservation(group);
        const resume_ticket = try prepareResume(recording, files);
        const block = owner.pending.?.block;
        const continuity = owner.pending.?.continuity.?;
        const manager = files.run.control.source_continuity_manager.?;
        try t.expectEqual(@as(usize, 2), manager.slots.len);
        try t.expectEqual(.bound, (try manager.get(continuity)).state.load(.acquire));
        var output: [512]f32 = undefined;
        var actual_resume_frame: ?u64 = null;
        if (execute_first) {
            // Deliberately leave the completed resume uncollected, then admit
            // stop normally. Control must preserve the already-real execution.
            try recording.render(files, &output, 256);
            try t.expectEqual(.paused, owner.state);
            const coordinate = (try manager.result(continuity)) orelse return error.NoExecutedResume;
            try t.expect(!coordinate.paused);
            try t.expectEqual(frozen.cursor, coordinate.cursor);
            try t.expectEqual(frozen.transport_epoch + 1, coordinate.transport_epoch);
            actual_resume_frame = coordinate.frame;
            try t.expectEqual(.complete, (try files.run.control.scheduleResult(block)).?.disposition);
        }
        const stop_ticket = try owner.submitV1(files.run.bank.?, .{ .stop = .emergency_ramp });
        try recording.tick(files);
        if (!execute_first) {
            const gate = owner.pending.?.invalidation orelse return error.NoResumeInvalidation;
            const intent = &files.run.control.scheduled.intents[gate.index];
            try recording.render(files, &output, 256);
            try p.silence(&output);
            const cancelled = intent.receipt orelse return error.NoResumeCancellation;
            try t.expectEqual(.cancelled, cancelled.result);
            try t.expectEqual(@as(u32, 0), cancelled.executed_prefix_count);
            try t.expectEqual(@as(u32, 1), cancelled.cancelled_suffix_count);
            try t.expect(intent.admission != null);
            try t.expect((try manager.result(continuity)) == null);
            const still = try files.run.control.musicVoiceObservation(group);
            try t.expect(still.paused);
            try t.expectEqual(frozen.cursor, still.cursor);
            try t.expectEqual(frozen.transport_epoch, still.transport_epoch);
            try recording.tick(files);
            try t.expectEqual(@as(u8, 0), intent.state.load(.acquire));
        }
        for (0..64) |_| {
            const drain = try owner.drainStatusV1();
            if (owner.state == .ready and drain.prepared_stream_windows + drain.live_instances + drain.active_music_groups + drain.retired_music_groups + drain.pending_plans + drain.source_continuity_descriptors == 0) break;
            try recording.step(files, 256);
            try p.bounded(files);
        }
        const stopped = try p.pair(files, resume_ticket, stop_ticket, execute_first);
        if (actual_resume_frame) |frame| try t.expect(stopped.effective_frame > frame);
        try t.expectEqualDeep(selected, owner.generation.?.director.?.selectors[1]);
        try t.expectEqual(h.f.state_source, (try owner.snapshotV1()).committed_state);
        try files.workerDrain();
        try recording.tick(files);
        try p.drained(files);
        try recording.finish(files);
        try replayRecording(recording, bytes, null);
    }
}

test "profile4 actual prepared resume I O failure retains rejected ticket and drains its selected fill without successful sealing" {
    const bytes = try h.build(true);
    defer a.free(bytes);
    const recording = try h.Recording.create();
    defer recording.destroy();
    const files = try h.Files.create(bytes, h.default_config);
    defer files.finish() catch unreachable;
    const owner = files.run.owner;
    try beginPaused(recording, files);
    const selected = owner.generation.?.director.?.selectors[1];
    const frozen = try files.run.control.musicVoiceObservation(owner.active_group.?);
    const ticket = try owner.submitV1(files.run.bank.?, .@"resume");
    try recording.tick(files);
    try t.expectEqual(ticket.request_id, owner.resuming_request.?);
    try t.expectEqual(@as(u32, h.stems), owner.generation.?.requestWindowCount(ticket.request_id));
    // Resume windows are request-owned, but their real Worker descriptor
    // group is the retained physical group generation (unlike restore jobs).
    // Prove the exact four fresh jobs before injecting the provider failure.
    const physical_group = owner.active_group.?.generation;
    var jobs: usize = 0;
    for (owner.generation.?.windows) |entry| if (entry) |window| {
        if (window.request_id != ticket.request_id) continue;
        for (owner.owned_streaming.?.jobs) |job| {
            if (job.state.load(.acquire) != .queued or !std.meta.eql(job.handle, window.binding.handle)) continue;
            try t.expectEqual(physical_group, job.descriptor.group);
            try t.expectEqual(frozen.transport_epoch + 1, job.descriptor.transport_epoch);
            try t.expectEqual(frozen.cursor, job.descriptor.target_cursor);
            try t.expectEqual(frozen.loop_epoch, job.descriptor.loop_epoch);
            try t.expectEqual(.seek, job.descriptor.operation);
            jobs += 1;
        }
    };
    try t.expectEqual(@as(usize, h.stems), jobs);
    const failed_reads = files.failed_reads;
    files.fail_request = physical_group;
    try files.workerDrain();
    files.fail_request = null;
    try t.expect(files.failed_reads >= failed_reads + h.stems);
    var failed_jobs: usize = 0;
    for (owner.owned_streaming.?.jobs) |job| {
        if (job.state.load(.acquire) != .completed or job.descriptor.group != physical_group or job.descriptor.transport_epoch != frozen.transport_epoch + 1) continue;
        try t.expectEqual(.failed, job.outcome);
        failed_jobs += 1;
    }
    try t.expectEqual(@as(usize, h.stems), failed_jobs);
    const tick = owner.tick;
    switch (owner.recordChunkControlTickV1(limit)) {
        .not_started => return error.FailedResumeDidNotInvokeTick,
        .started => |result| {
            try t.expectError(error.SourceReadFailed, result.engine_result);
            try t.expectEqual(backend.State.failed, result.recording_status.state);
            try t.expectEqual(chunks.TerminalReason.runtime_closure_failed, result.recording_status.reason);
            try t.expect(result.recording_status.incomplete and !result.recording_status.successful_end_staged);
        },
    }
    try t.expectEqual(tick + 1, owner.tick);
    try t.expect(files.failed_reads > 0);
    const rejected = try h.terminal(files, ticket);
    try t.expect(rejected == .rejected);
    try t.expectEqual(music.MusicRuntimeFailureV1.source_io, rejected.rejected);
    // Failure collection itself cannot invent a successful continuity transfer.
    const still = try files.run.control.musicVoiceObservation(owner.active_group.?);
    try t.expect(still.paused);
    try t.expectEqual(frozen.cursor, still.cursor);
    try t.expectEqual(frozen.transport_epoch, still.transport_epoch);
    try t.expectEqualDeep(selected, owner.generation.?.director.?.selectors[1]);
    for (0..64) |_| {
        try failedStep(files, .runtime_closure_failed, 256);
        const drain = try owner.drainStatusV1();
        if (owner.state == .ready and drain.prepared_stream_windows + drain.live_instances + drain.active_music_groups + drain.retired_music_groups + drain.pending_plans + drain.source_continuity_descriptors == 0) break;
    }
    try t.expectEqual(@as(u32, 0), owner.generation.?.requestWindowCount(ticket.request_id));
    try p.drained(files);
    try t.expect((try owner.pollReceiptV1()) == null);
    try failedResult(void, owner.endChunkRecordingV1(), .runtime_closure_failed);
    try recording.drain();
    try t.expectError(error.ExportFailed, recording.exporter.?.completion());
}

test "profile4 export failure preserves actual paused capture ticket poll bytes and acknowledgement" {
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
    try beginPaused(recording, files);
    const frozen = try files.run.control.musicVoiceObservation(owner.active_group.?);
    const incarnation = owner.resident_incarnation + 1;
    const ticket = try invoked(save.TicketV1, owner.recordChunkCaptureStateV1(files.run.bank.?));
    try t.expectEqual(incarnation, ticket.incarnation);
    try t.expectEqual(backend.CaptureResult.retained, recording.storage.flush());
    var sink: FailingSink = .{};
    try t.expectEqual(backend.WriteProgress.failed, try recording.exporter.?.writeStep(.{ .context = &sink, .writeAt = FailingSink.write }, 64));
    try t.expectEqual(.pending, try failedResult(save.PollV1, owner.recordChunkPollCaptureStateV1(ticket, resources), .export_failed));
    try failedTick(files, .export_failed);
    var output: [512]f32 = undefined;
    try failedRender(files, .export_failed, &output, 256);
    try p.silence(&output);
    const tick = owner.tick;
    const ready = try failedResult(save.PollV1, owner.recordChunkPollCaptureStateV1(ticket, resources), .export_failed);
    try t.expectEqual(tick, owner.tick);
    try t.expect(ready == .ready);
    try save.decode(resources.snapshot.slice(), decoded);
    try t.expectEqual(save.Mode.paused, decoded.header.mode);
    try t.expectEqual(frozen.cursor, decoded.header.cursor);
    try t.expectEqual(@as(?u8, 1), decoded.header.fill_occurrence);
    try t.expectEqualDeep(ready.ready.hash, save.hash(resources.snapshot.slice()));
    try failedResult(void, owner.recordChunkAcknowledgeCaptureV1(ticket), .export_failed);
    try t.expect(owner.resident_state == null);
    try t.expectEqual(incarnation, owner.resident_incarnation);
    try failedStop(files, .export_failed);
    try failedResult(void, owner.endChunkRecordingV1(), .export_failed);
    try t.expectEqual(@as(usize, 1), sink.calls);
}

fn captureAndDrain(recording: *h.Recording, files: *h.Files, resources: *public.SnapshotResources, decoded: *save.Decoded) !void {
    try beginPaused(recording, files);
    try p.capture(recording, files, resources, decoded);
    try p.stop(recording, files);
}

test "profile4 export failure preserves paused restore ticket cancellation poll and acknowledgement through Worker drain" {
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
        try p.drained(files);
        var output: [64]f32 = undefined;
        try failedRender(files, .export_failed, &output, 32);
        for (output) |sample| try t.expectEqual(@as(f32, 0), sample);
        try failedResult(void, owner.endChunkRecordingV1(), .export_failed);
        try t.expectEqual(next + 1, owner.ingress.next_ticket.load(.acquire));
        try t.expectEqual(@as(usize, 1), sink.calls);
    }
}

test "profile4 newly accepted pause after Render executed uncollected resume preserves healthy recording and actual phase order" {
    const bytes = try h.build(true);
    defer a.free(bytes);
    const recording = try h.Recording.create();
    defer recording.destroy();
    const files = try h.Files.create(bytes, h.default_config);
    defer files.finish() catch unreachable;
    const owner = files.run.owner;
    try beginPaused(recording, files);
    const selected = owner.generation.?.director.?.selectors[1];
    const group = owner.active_group.?;
    const frozen = try files.run.control.musicVoiceObservation(group);
    const resume_ticket = try prepareResume(recording, files);
    const block = owner.pending.?.block;
    const continuity = owner.pending.?.continuity.?;
    var output: [512]f32 = undefined;
    // This Render executes the genuine continuity transfer. There is no
    // Control call between it and the next public pause submission.
    try recording.render(files, &output, 256);
    try t.expectEqual(.paused, owner.state);
    try t.expectEqual(.resume_music, owner.pending.?.operation);
    try t.expect(!owner.pending.?.effective);
    const resumed = (try files.run.control.musicContinuityResult(continuity)) orelse return error.ResumeWasNotExecuted;
    try t.expect(!resumed.paused);
    try t.expectEqual(frozen.cursor, resumed.cursor);
    try t.expectEqual(frozen.transport_epoch + 1, resumed.transport_epoch);
    try t.expectEqual(.complete, (try files.run.control.scheduleResult(block)).?.disposition);
    const tick = owner.tick;
    const pause_ticket = try owner.submitV1(files.run.bank.?, .pause);
    try t.expectEqual(tick, owner.tick);
    // Inspect the real acceptance before asserting recording health. A failure
    // must not be misreported as a rejected/never-started pause request.
    switch (owner.recordChunkControlTickV1(limit)) {
        .not_started => return error.NewPauseTickDidNotStart,
        .started => |result| {
            _ = try result.engine_result;
            const accepted = owner.generation.?.director.?.pause_acceptance orelse return error.NewPauseWasNotAccepted;
            try t.expectEqual(pause_ticket.request_id, accepted.request_id);
            try t.expectEqual(pause_ticket.request_id, owner.generation.?.director.?.last_request_id);
            try t.expectEqual(tick + 1, owner.tick);
            try t.expectEqual(chunks.TerminalReason.none, result.recording_status.reason);
            try t.expectEqual(backend.State.active, result.recording_status.state);
        },
    }
    while (try owner.pollPhaseReceiptV1() != null) {}
    try recording.flushState();
    for (0..64) |_| {
        if (owner.state == .paused and owner.pending == null) break;
        try recording.step(files, 32);
    }
    const paused = try p.pair(files, resume_ticket, pause_ticket, true);
    try t.expect(paused.effective_frame > resumed.frame);
    const still = try files.run.control.musicVoiceObservation(group);
    try t.expect(still.paused);
    try t.expectEqual(frozen.cursor + paused.effective_frame - resumed.frame, still.cursor);
    try t.expectEqual(resumed.transport_epoch + 1, still.transport_epoch);
    try t.expectEqualDeep(selected, owner.generation.?.director.?.selectors[1]);
    try t.expect(owner.fill_continuation != null and owner.generation.?.director.?.suspended_target_entry != null);
    try p.frozenSilence(recording, files);
    try p.stop(recording, files);
    try recording.finish(files);
    try replayRecording(recording, bytes, null);
}

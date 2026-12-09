//! Real paused-fill helpers. All gates, tickets and physical coordinates are
//! acquired from production Render/Control; this fixture never edits them.
pub const h = @import("public_chunk_fill_state_fixture.zig");
const std = h.std;
const t = h.t;
const a = h.a;
const music = h.music;
const public = h.public;
const save = h.save;
const invoked = h.invoked;
pub const pause_cursor: u64 = 16_448;

pub fn silence(output: []const f32) !void {
    for (output) |sample| try t.expectEqual(@as(f32, 0), sample);
}
pub fn bounded(files: *h.Files) !void {
    try h.bounded(files);
    try t.expectEqual(@as(usize, 2), h.rt.source_continuity.capacity);
    if (files.run.control.source_continuity_manager) |manager| {
        try t.expectEqual(@as(usize, 2), manager.slots.len);
        try t.expect(manager.retained() <= 2);
    }
}
pub fn drained(files: *h.Files) !void {
    try h.expectDrained(files);
    try t.expectEqual(@as(u32, 0), (try files.run.owner.drainStatusV1()).source_continuity_descriptors);
    try t.expect(files.run.owner.paused_coordinate == null and files.run.owner.fill_continuation == null);
    if (files.run.control.source_continuity_manager) |manager| try t.expectEqual(@as(usize, 0), manager.retained());
    for (files.run.control.scheduled.intents) |entry| try t.expectEqual(@as(u8, 0), entry.state.load(.acquire));
    for (files.run.control.scheduled.slots) |slot| {
        try t.expectEqual(h.rt.scheduler.State.free, slot.state.load(.acquire));
        try t.expectEqual(@as(u16, 0), slot.invalidation_refs);
    }
}

/// Pause admission first cancels the original route's actual unexecuted suffix.
/// A separate genuine continuity phase then freezes the same physical fill.
pub fn pause(recording: anytype, files: *h.Files, route: h.Route) !music.PhaseReceipt {
    const owner = files.run.owner;
    const group = owner.active_group.?;
    const before = try files.run.control.musicVoiceObservation(group);
    const occurrence = owner.confirmed_fill.?.occurrence;
    const selected = owner.generation.?.director.?.selectors[1];
    const ticket = try owner.submitV1(files.run.bank.?, .pause);
    try recording.tick(files);
    const invalidation = owner.pending.?.invalidation orelse return error.NoPauseInvalidation;
    const intent = &files.run.control.scheduled.intents[invalidation.index];
    var output: [512]f32 = undefined;
    try recording.render(files, &output, 256);
    try t.expectEqual(@as(u8, 3), intent.state.load(.acquire));
    const cancellation = intent.receipt orelse return error.NoActualPauseCancellation;
    const cancellation_admission = intent.admission orelse return error.NoActualPauseAdmission;
    try t.expectEqual(.cancelled, cancellation.result);
    try t.expectEqual(@as(u32, occurrence) + 1, cancellation.executed_prefix_count);
    try t.expectEqual(@as(u32, 2 - occurrence), cancellation.cancelled_suffix_count);
    try recording.tick(files);
    try t.expectEqual(@as(u8, 0), intent.state.load(.acquire));
    for (0..64) |_| {
        if (owner.state == .paused and owner.pending == null) break;
        try recording.step(files, 32);
    }
    try t.expectEqual(.paused, owner.state);
    try t.expect(owner.pending == null and owner.fill_continuation != null);
    const phase = try pair(files, route.ticket, ticket, false);
    const frozen = try files.run.control.musicVoiceObservation(group);
    try t.expect(frozen.paused);
    try t.expectEqual(group, owner.active_group.?);
    try t.expectEqual(occurrence, owner.confirmed_fill.?.occurrence);
    try t.expectEqual(before.transport_epoch + 1, frozen.transport_epoch);
    try t.expectEqual(before.cursor + phase.effective_frame - before.frame, frozen.cursor);
    try t.expectEqual(before.loop_epoch, frozen.loop_epoch);
    try t.expectEqualDeep(selected, owner.generation.?.director.?.selectors[1]);
    try t.expectEqual(h.f.state_source, (try owner.snapshotV1()).committed_state);
    try t.expect(cancellation_admission.gate > 0);
    try t.expect(phase.effective_frame >= cancellation.effective_frame);
    try frozenSilence(recording, files);
    return phase;
}

/// Drain exactly the two genuine public request lifetimes, preserving whether
/// the earlier operation was executed before interruption or was cancelled.
pub fn pair(files: *h.Files, first: h.Ticket, second: h.Ticket, first_executed: bool) !music.PhaseReceipt {
    var accepted: [2]usize = .{ 0, 0 };
    var terminal: [2]usize = .{ 0, 0 };
    var second_phase: ?music.PhaseReceipt = null;
    while (try files.run.owner.pollReceiptV1()) |receipt| {
        const index: usize = if (std.meta.eql(receipt.ticket, first)) 0 else if (std.meta.eql(receipt.ticket, second)) 1 else return error.UnexpectedTicket;
        if (receipt.event == .accepted) {
            accepted[index] += 1;
        } else {
            terminal[index] += 1;
            const result = receipt.event.terminal;
            if (index == 0 and !first_executed) {
                try t.expect(result == .rejected);
                try t.expectEqual(music.MusicRuntimeFailureV1.cancelled, result.rejected);
            } else {
                try t.expect(result == .executed);
                if (index == 1) second_phase = result.executed;
            }
        }
    }
    try t.expectEqualDeep([2]usize{ 1, 1 }, accepted);
    try t.expectEqualDeep([2]usize{ 1, 1 }, terminal);
    return second_phase orelse error.NoSecondExecution;
}

pub fn frozenSilence(recording: anytype, files: *h.Files) !void {
    const owner = files.run.owner;
    // First let already queued retirement/decode acknowledgements settle.
    for (0..8) |_| {
        try files.workerDrain();
        try recording.tick(files);
    }
    const group = owner.active_group.?;
    const frozen = try files.run.control.musicVoiceObservation(group);
    const reads = files.reads;
    const epoch = owner.generation.?.transport.transport_epoch;
    const selected = owner.generation.?.director.?.selectors[1];
    var output: [512]f32 = undefined;
    for (0..3) |_| {
        try files.workerDrain();
        try recording.tick(files);
        try recording.render(files, &output, 256);
        try silence(&output);
        try recording.tick(files);
        const still = try files.run.control.musicVoiceObservation(group);
        try t.expect(still.paused);
        try t.expectEqual(frozen.cursor, still.cursor);
        try t.expectEqual(frozen.loop_epoch, still.loop_epoch);
        try t.expectEqual(frozen.transport_epoch, still.transport_epoch);
        for (frozen.layers[0..frozen.layer_count], still.layers[0..still.layer_count]) |x, y| try t.expectEqual(x.sample_reads, y.sample_reads);
        try t.expectEqual(reads, files.reads);
        try t.expectEqual(epoch, owner.generation.?.transport.transport_epoch);
        try t.expectEqualDeep(selected, owner.generation.?.director.?.selectors[1]);
        try bounded(files);
    }
}

pub fn capture(recording: anytype, files: *h.Files, resources: *public.SnapshotResources, decoded: *save.Decoded) !void {
    const owner = files.run.owner;
    const frozen = try files.run.control.musicVoiceObservation(owner.active_group.?);
    try t.expect(frozen.paused and frozen.cursor > 6144);
    const occurrence = owner.confirmed_fill.?.occurrence;
    const scheduled = try files.run.control.residentCaptureFrame();
    const ticket = try invoked(save.TicketV1, owner.recordChunkCaptureStateV1(files.run.bank.?));
    try recording.flushState();
    try t.expectEqual(.pending, try invoked(save.PollV1, owner.recordChunkPollCaptureStateV1(ticket, resources)));
    try recording.flushState();
    try t.expect(resources.resource == null);
    try recording.tick(files);
    const tick = owner.tick;
    var output: [512]f32 = undefined;
    try recording.render(files, &output, 256);
    try silence(&output);
    // This terminal host poll owns collection. No tick hides its side effects.
    const ready = try invoked(save.PollV1, owner.recordChunkPollCaptureStateV1(ticket, resources));
    try t.expect(ready == .ready);
    try t.expectEqual(tick, owner.tick);
    try t.expectEqual(scheduled, ready.ready.capture_frame);
    try save.decode(resources.snapshot.slice(), decoded);
    try public.requireSnapshotForProfile(decoded, h.profile);
    try t.expectEqual(save.Mode.paused, decoded.header.mode);
    try t.expectEqual(save.stream_fill_profile_version, decoded.header.profile_version);
    try t.expectEqual(frozen.cursor, decoded.header.cursor);
    try t.expectEqual(frozen.loop_epoch, decoded.header.loop_epoch);
    try t.expectEqual(@as(?u8, occurrence), decoded.header.fill_occurrence);
    try t.expectEqual(h.f.segments[1].value(), decoded.header.physical_segment);
    try t.expectEqual(@as(u8, 0), decoded.header.entry_count);
    try t.expectEqual(@as(u8, 0), decoded.header.executed_prefix);
    try t.expectEqualDeep(save.resource(decoded, resources.snapshot.slice()), resources.resource.?);
    try t.expectEqualDeep(save.hash(resources.snapshot.slice()), ready.ready.hash);
    try recording.flushState();
    try invoked(void, owner.recordChunkAcknowledgeCaptureV1(ticket));
    try recording.flushState();
    try t.expect(owner.resident_state == null);
}

pub fn stop(recording: anytype, files: *h.Files) !void {
    try h.stop(recording, files);
    try drained(files);
}

pub fn restorePaused(recording: anytype, files: *h.Files, resources: *const public.SnapshotResources, decoded: *const save.Decoded) !h.Ticket {
    try drained(files);
    const owner = files.run.owner;
    const caller = try h.stateResources();
    try caller.registerForProfileV1(a, h.profile, resources.resource.?, resources.snapshot.slice());
    const ticket = invoked(h.Ticket, owner.recordChunkRestoreStateV1(files.run.bank.?, caller)) catch |err| {
        a.destroy(caller);
        return err;
    };
    caller.clearV1();
    @memset(caller.snapshot.bytes[0..resources.snapshot.length], 0xa5);
    a.destroy(caller);
    try recording.flushState();
    try t.expectEqual(.pending, try invoked(save.RestorePollV1, owner.recordChunkPollRestoreStateV1(ticket)));
    try recording.flushState();
    var installed: ?music.PhaseReceipt = null;
    var output: [512]f32 = undefined;
    for (0..64) |_| {
        try files.workerDrain();
        try recording.tick(files);
        const scheduled: ?u64 = if (owner.resident_state.?.restore_stage == .published) owner.resident_state.?.anchor.frame else null;
        const tick = owner.tick;
        const before = files.run.renderer.renderFrame();
        try recording.render(files, &output, 256);
        try silence(&output);
        const result = try invoked(save.RestorePollV1, owner.recordChunkPollRestoreStateV1(ticket));
        try recording.flushState();
        try t.expectEqual(tick, owner.tick);
        if (result == .installed) {
            installed = result.installed;
            try t.expectEqual(scheduled orelse return error.UnscheduledRestore, result.installed.effective_frame);
            try t.expect(result.installed.effective_frame >= before and result.installed.effective_frame < files.run.renderer.renderFrame());
            break;
        }
        try t.expect(result == .pending);
    }
    const phase = installed orelse return error.RestoreDidNotInstall;
    try t.expectEqualDeep(phase, (try h.terminal(files, ticket)).executed);
    // Inspect the installed live Director before a Control tick publishes the
    // independently synchronized snapshot view.
    try t.expectEqual(.paused, owner.state);
    const generation = owner.generation.?;
    try t.expect(generation.director.?.paused and generation.director.?.suspended_target_entry != null);
    try t.expectEqual(h.f.state_source.value(), generation.loaded.tables.states[generation.director.?.committed_state].key.id);
    try t.expect(owner.pending == null and owner.fill_continuation != null);
    try t.expectEqual(decoded.header.fill_occurrence.?, owner.confirmed_fill.?.occurrence);
    const physical = try files.run.control.musicVoiceObservation(owner.active_group.?);
    try t.expect(physical.paused);
    try t.expectEqual(decoded.header.cursor, physical.cursor);
    try t.expectEqual(decoded.header.loop_epoch, physical.loop_epoch);
    const frame = files.run.renderer.renderFrame();
    const call = files.run.renderer.callObservation().sequence;
    try recording.tick(files);
    try t.expectEqual(frame, files.run.renderer.renderFrame());
    try t.expectEqual(call, files.run.renderer.callObservation().sequence);
    try t.expectEqual(.paused, (try owner.snapshotV1()).state);
    try t.expectEqual(h.f.state_source, (try owner.snapshotV1()).committed_state);
    try invoked(void, owner.recordChunkAcknowledgeRestoreV1(ticket));
    try recording.flushState();
    try t.expect(owner.resident_state == null);
    try frozenSilence(recording, files);
    return ticket;
}

/// Record or compare only the audible continuation beginning at its actual
/// resume gate. The oracle lives on disk; memory never holds a fill-span PCM.
pub fn resumeToTarget(recording: anytype, files: *h.Files, suffix: *h.Suffix, compare: bool) !music.PhaseReceipt {
    const owner = files.run.owner;
    const group = owner.active_group.?;
    const frozen = try files.run.control.musicVoiceObservation(group);
    const selected = owner.generation.?.director.?.selectors[1];
    const ticket = try owner.submitV1(files.run.bank.?, .@"resume");
    try recording.tick(files);
    var output: [512]f32 = undefined;
    var phase: ?music.PhaseReceipt = null;
    var resume_admission: ?h.trace.schema.Admission = null;
    for (0..64) |_| {
        try files.workerDrain();
        try recording.tick(files);
        const pending = owner.pending;
        const before = files.run.renderer.renderFrame();
        try recording.render(files, output[0..64], 32);
        var gate: ?u64 = null;
        if (pending) |value| if (value.operation == .resume_music) {
            if (try files.run.control.scheduleResult(value.block)) |result| {
                try t.expectEqual(.complete, result.disposition);
                const actual = (try files.run.control.musicContinuityResult(value.continuity.?)) orelse return error.NoActualResumeCoordinate;
                try t.expect(!actual.paused);
                try t.expectEqual(frozen.cursor, actual.cursor);
                try t.expectEqual(frozen.loop_epoch, actual.loop_epoch);
                try t.expectEqual(frozen.transport_epoch + 1, actual.transport_epoch);
                gate = actual.frame;
                resume_admission = files.run.control.scheduled.slots[value.block.index].admission;
            }
        };
        try recording.tick(files);
        if (gate) |frame| {
            const result = try h.terminal(files, ticket);
            try t.expect(result == .executed);
            phase = result.executed;
            try t.expectEqual(frame, result.executed.effective_frame);
            try t.expect(frame >= before and frame < files.run.renderer.renderFrame());
            const prefix: usize = @intCast((frame - before) * 2);
            try silence(output[0..prefix]);
            if (compare) try suffix.compare(output[prefix..64]) else try suffix.append(output[prefix..64]);
            break;
        }
        try silence(output[0..64]);
    }
    const resumed = phase orelse return error.ResumeDidNotExecute;
    try t.expect(resume_admission != null);
    try t.expectEqual(.playing, owner.state);
    try t.expectEqual(group, owner.active_group.?);
    try t.expectEqual(h.f.state_source, (try owner.snapshotV1()).committed_state);
    try t.expectEqualDeep(selected, owner.generation.?.director.?.selectors[1]);
    // The authored continue-after-a route has one remaining repeated fill,
    // even when the captured physical source was occurrence one of its old plan.
    for (0..64) |_| {
        if (owner.pending != null and owner.pending.?.transition != null) break;
        try files.workerDrain();
        try recording.tick(files);
        if (owner.pending != null and owner.pending.?.transition != null) break;
        try recording.render(files, output[0..64], 32);
        if (compare) try suffix.compare(output[0..64]) else try suffix.append(output[0..64]);
        try recording.tick(files);
    }
    const continuation = (owner.pending orelse return error.MissingResumedRoute).transition.?;
    try t.expectEqual(@as(u16, 2), continuation.cursor.phases.count);
    const first = continuation.cursor.phases.items[0];
    const target = continuation.cursor.phases.items[1];
    try t.expectEqual(h.f.segments[1].value(), first.segment);
    try t.expectEqual(resumed.effective_frame + h.span - frozen.cursor, first.execute_frame);
    try t.expectEqual(first.execute_frame + h.span, target.execute_frame);
    try t.expectEqual(h.f.segments[3].value(), target.segment);
    const end = target.execute_frame + 256;
    while (files.run.renderer.renderFrame() < end) {
        try files.workerDrain();
        try recording.tick(files);
        const before = files.run.renderer.renderFrame();
        const boundary = if (before < first.execute_frame) first.execute_frame else if (before < target.execute_frame) target.execute_frame else end;
        const frames: u32 = @intCast(@min(@as(u64, 256), boundary - before));
        try recording.render(files, output[0 .. frames * 2], frames);
        if (compare) try suffix.compare(output[0 .. frames * 2]) else try suffix.append(output[0 .. frames * 2]);
        try recording.tick(files);
        if (files.run.renderer.renderFrame() <= target.execute_frame) {
            try t.expectEqual(h.f.state_source, (try owner.snapshotV1()).committed_state);
            try t.expectEqualDeep(selected, owner.generation.?.director.?.selectors[1]);
        }
        try bounded(files);
    }
    try t.expectEqual(h.f.state_target, (try owner.snapshotV1()).committed_state);
    try t.expectEqual(selected.revision + 1, owner.generation.?.director.?.selectors[1].revision);
    try t.expectEqual(selected.epoch, owner.generation.?.director.?.selectors[1].epoch);
    try t.expect((try owner.pollReceiptV1()) == null);
    if (compare) try t.expectEqual(suffix.samples, suffix.compared) else {
        try t.expectEqual((end - resumed.effective_frame) * 2, suffix.samples);
        try t.expect(suffix.audible > 0);
    }
    return resumed;
}

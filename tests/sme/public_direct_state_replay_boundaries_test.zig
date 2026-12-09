//! The additive recorder must not certify omitted outstanding ownership, accept
//! unrecorded cancellations, or widen semantic snapshot profile 2 to fill state.
const std = @import("std");
const f = @import("public_direct_state_replay_fixture.zig");
const music = f.music;
const a = f.a;
const t = std.testing;
fn rejected(result: anytype) !void {
    if (result) |_| return error.AcceptedUnsupportedStateOperation else |_| {}
}
fn rawStep(files: *f.Files, frames: u32) !void {
    try files.workerDrain();
    try files.run.pump();
    const reads = files.reads;
    a.free(try files.run.render(frames));
    try t.expectEqual(reads, files.reads);
    try files.run.pump();
    while (try files.run.owner.pollPhaseReceiptV1() != null) {}
}
fn rawStart(files: *f.Files) !void {
    const ticket = try files.run.owner.start(files.run.bank.?, f.stream.authored.state_source);
    for (0..16) |_| {
        try rawStep(files, 256);
        if ((try files.run.owner.snapshotV1()).state == .playing and files.run.owner.pending == null) break;
    }
    try t.expect((try f.terminal(files, ticket)) == .executed);
}

const SealStage = enum { live_windows, pending_capture, unacknowledged_capture, queued_restore_jobs, pending_restore_visibility, unacknowledged_restore };
test "public DIRECT seal rejects live windows unfinished state tickets queued jobs and unpublished visibility" {
    const bytes = try f.stream.build();
    defer a.free(bytes);
    const source = try f.Files.create(bytes, f.config);
    defer source.finish() catch unreachable;
    const table = try f.resources();
    defer a.destroy(table);
    var source_pcm: f.Pcm = .empty;
    defer source_pcm.deinit(a);
    try source.run.owner.beginRecordingV1(.stream_direct_state_serial_v1);
    _ = try f.start(source, &source_pcm);
    _ = try f.capture(source, &source_pcm, table);
    try f.stopDrain(source, &source_pcm);
    try f.seal(source);
    inline for (std.meta.fields(SealStage)) |field| {
        const stage: SealStage = @enumFromInt(field.value);
        const files = try f.Files.create(bytes, f.config);
        defer files.finish() catch unreachable;
        const owner = files.run.owner;
        var pcm: f.Pcm = .empty;
        defer pcm.deinit(a);
        const scratch = try f.resources();
        defer a.destroy(scratch);
        try owner.beginRecordingV1(.stream_direct_state_serial_v1);
        switch (stage) {
            .live_windows => {
                _ = try f.start(files, &pcm);
                try t.expectEqual(@as(u32, 4), (try owner.drainStatusV1()).prepared_stream_windows);
            },
            .pending_capture, .unacknowledged_capture => {
                _ = try f.start(files, &pcm);
                const ticket = try owner.recordCaptureStateV1(files.run.bank.?);
                try t.expectEqual(.pending, try owner.recordPollCaptureStateV1(ticket, scratch));
                if (stage == .unacknowledged_capture) {
                    try f.tick(files);
                    _ = try f.render(files, &pcm, 256);
                    try f.tick(files);
                    try t.expect((try owner.recordPollCaptureStateV1(ticket, scratch)) == .ready);
                }
                try t.expectEqual(@as(u32, 1), (try owner.drainStatusV1()).resident_state_transactions);
            },
            .queued_restore_jobs, .pending_restore_visibility, .unacknowledged_restore => {
                const ticket = try owner.recordRestoreStateV1(files.run.bank.?, table);
                try t.expectEqual(.pending, try owner.recordPollRestoreStateV1(ticket));
                try f.tick(files);
                const service = owner.owned_streaming.?;
                if (stage == .queued_restore_jobs) {
                    var queued: usize = 0;
                    for (service.jobs) |job| queued += @intFromBool(job.state.load(.acquire) == .queued);
                    try t.expect(queued >= 4);
                } else {
                    try files.workerDrain();
                    try f.tick(files);
                    try t.expect(service.publication_head.load(.acquire) > service.publication_tail.load(.acquire));
                    if (stage == .unacknowledged_restore) {
                        var installed = false;
                        for (0..16) |_| {
                            try f.step(files, &pcm, 256);
                            const result = try owner.recordPollRestoreStateV1(ticket);
                            if (result == .installed) {
                                installed = true;
                                break;
                            }
                            try t.expect(result == .pending);
                        }
                        try t.expect(installed);
                        try t.expectEqual(@as(u32, 1), (try owner.drainStatusV1()).resident_state_transactions);
                    }
                }
            },
        }
        try rejected(owner.endRecordingV1());
        try t.expect(!owner.recordingHeader().complete);
    }
}

test "public DIRECT rejects stale duplicate early and raw state calls without dropping real capture ownership" {
    const bytes = try f.stream.build();
    defer a.free(bytes);
    const files = try f.Files.create(bytes, f.config);
    defer files.finish() catch unreachable;
    const owner = files.run.owner;
    const table = try f.resources();
    defer a.destroy(table);
    var pcm: f.Pcm = .empty;
    defer pcm.deinit(a);
    try owner.beginRecordingV1(.stream_direct_state_serial_v1);
    _ = try f.start(files, &pcm);
    const ticket = try owner.recordCaptureStateV1(files.run.bank.?);
    const input_count = owner.replayInputs().len;
    const incarnation = owner.resident_state.?.incarnation;
    try t.expectError(error.DrainPending, owner.recordAcknowledgeCaptureV1(ticket));
    try t.expectError(error.ResidentTransactionBusy, owner.recordCaptureStateV1(files.run.bank.?));
    var stale = ticket;
    stale.incarnation += 1;
    try t.expectError(error.StaleResidentTransaction, owner.recordPollCaptureStateV1(stale, table));
    try t.expectError(error.StaleResidentTransaction, owner.recordAcknowledgeCaptureV1(stale));
    try t.expectError(error.UnsupportedOperation, owner.cancelCaptureV1(ticket));
    try t.expectError(error.UnsupportedOperation, owner.captureStateV1(files.run.bank.?));
    try t.expectError(error.UnsupportedOperation, owner.acknowledgeCaptureV1(ticket));
    try t.expectError(error.ResidentTransactionBusy, owner.submitV1(files.run.bank.?, .{ .stop = .emergency_ramp }));
    try t.expectEqual(input_count, owner.replayInputs().len);
    try t.expectEqual(incarnation, owner.resident_state.?.incarnation);
    try t.expect(!owner.resident_state.?.cancel_requested);
    try t.expectEqual(.pending, try owner.recordPollCaptureStateV1(ticket, table));
    try f.tick(files);
    _ = try f.render(files, &pcm, 256);
    try f.tick(files);
    try t.expect((try owner.recordPollCaptureStateV1(ticket, table)) == .ready);
    try owner.recordAcknowledgeCaptureV1(ticket);
    try t.expectError(error.StaleResidentTransaction, owner.recordAcknowledgeCaptureV1(ticket));
    try t.expectError(error.StaleResidentTransaction, owner.recordPollCaptureStateV1(ticket, table));
    // Replacement is explicitly outside this profile. A live source must be
    // stopped and drained before a restore can own fresh windows.
    try t.expectError(error.DrainPending, owner.recordRestoreStateV1(files.run.bank.?, table));
    try f.stopDrain(files, &pcm);
    const restore = try owner.recordRestoreStateV1(files.run.bank.?, table);
    const restore_count = owner.replayInputs().len;
    var wrong_restore = restore;
    wrong_restore.request_id += 1;
    try t.expectError(error.StaleResidentTransaction, owner.recordPollRestoreStateV1(wrong_restore));
    try t.expectError(error.StaleResidentTransaction, owner.recordAcknowledgeRestoreV1(wrong_restore));
    try t.expectError(error.DrainPending, owner.recordAcknowledgeRestoreV1(restore));
    try t.expectError(error.UnsupportedOperation, owner.cancelRestoreV1(restore));
    try t.expectError(error.UnsupportedOperation, owner.restoreStateV1(files.run.bank.?, table.snapshot.slice()));
    try t.expectError(error.UnsupportedOperation, owner.acknowledgeRestoreV1(restore));
    try t.expectError(error.ResidentTransactionBusy, owner.recordRestoreStateV1(files.run.bank.?, table));
    try t.expectEqual(restore_count, owner.replayInputs().len);
    try t.expect(!owner.resident_state.?.cancel_requested);
    // Cleanup goes through the ordinary shutdown/drain path, not an invented
    // cancelled record or successful seal of an omitted outstanding transaction.
    try rejected(owner.endRecordingV1());
    try t.expect(!owner.recordingHeader().complete);
}

test "public DIRECT new profile rejects pause and fill routing while legacy snapshot profile2 remains unchanged" {
    const bytes = try f.stream.build();
    defer a.free(bytes);
    const old_replay = try f.Files.create(bytes, f.config);
    defer old_replay.finish() catch unreachable;
    try old_replay.run.owner.beginRecordingV1(.stream_serial_v1);
    try t.expectError(error.UnsupportedCapability, old_replay.run.owner.recordCaptureStateV1(old_replay.run.bank.?));
    const resident_replay = try f.Files.create(bytes, f.config);
    defer resident_replay.finish() catch unreachable;
    try t.expectError(error.UnsupportedCapability, resident_replay.run.owner.beginRecordingV1(.resident_serial_v1));
    const wrong_snapshot = try f.Files.create(bytes, f.stream.default_config);
    defer wrong_snapshot.finish() catch unreachable;
    try t.expectError(error.UnsupportedCapability, wrong_snapshot.run.owner.beginRecordingV1(.stream_direct_state_serial_v1));
    const recorded = try f.Files.create(bytes, f.config);
    defer recorded.finish() catch unreachable;
    var pcm: f.Pcm = .empty;
    defer pcm.deinit(a);
    try recorded.run.owner.beginRecordingV1(.stream_direct_state_serial_v1);
    _ = try f.start(recorded, &pcm);
    const next = recorded.run.owner.ingress.next_ticket.load(.acquire);
    try t.expectError(error.UnsupportedOperation, recorded.run.owner.submitV1(recorded.run.bank.?, .pause));
    try t.expectEqual(next, recorded.run.owner.ingress.next_ticket.load(.acquire));
    _ = try recorded.run.owner.submitV1(recorded.run.bank.?, .{ .set_state = .{ .state = f.stream.authored.state_target } });
    var fill_rejected = false;
    for (0..16) |_| {
        f.step(recorded, &pcm, 32) catch {
            fill_rejected = true;
            break;
        };
    }
    try t.expect(fill_rejected and !recorded.run.owner.recordingHeader().complete);
    // The previous snapshot profile still supports a genuine paused direct
    // snapshot. Only its admission to the new replay profile is prohibited.
    const paused = try f.Files.create(bytes, f.config);
    defer paused.finish() catch unreachable;
    try rawStart(paused);
    const pause = try paused.run.owner.submitV1(paused.run.bank.?, .pause);
    for (0..16) |_| {
        try rawStep(paused, 256);
        if ((try paused.run.owner.snapshotV1()).state == .paused) break;
    }
    try t.expect((try f.terminal(paused, pause)) == .executed);
    const saved = try a.create(music.MusicResidentSnapshotV1);
    defer a.destroy(saved);
    saved.* = .{};
    const capture = try paused.run.owner.captureStateV1(paused.run.bank.?);
    try rawStep(paused, 256);
    try t.expect((try paused.run.owner.pollCaptureStateV1(capture, saved)) == .ready);
    try paused.run.owner.acknowledgeCaptureV1(capture);
    const decoded = try a.create(f.codec.Decoded);
    defer a.destroy(decoded);
    try f.codec.decode(saved.slice(), decoded);
    try t.expectEqual(@as(u16, 2), decoded.header.profile_version);
    try t.expectEqual(f.codec.Mode.paused, decoded.header.mode);
    const table = try f.resources();
    defer a.destroy(table);
    try t.expectError(error.UnsupportedCapability, table.registerV1(a, f.codec.resource(decoded, saved.slice()), saved.slice()));
    const fill = try f.Files.create(bytes, f.config);
    defer fill.finish() catch unreachable;
    try rawStart(fill);
    _ = try fill.run.owner.submitV1(fill.run.bank.?, .{ .set_state = .{ .state = f.stream.authored.state_target } });
    for (0..256) |_| {
        try rawStep(fill, 256);
        if (fill.run.owner.confirmed_fill != null) break;
    }
    try t.expect(fill.run.owner.confirmed_fill != null);
    try t.expectError(error.UnsupportedCapability, fill.run.owner.captureStateV1(fill.run.bank.?));
}

test "public DIRECT recording admission rejects a genuine ready load until its actual ticket is acknowledged" {
    const bytes = try f.stream.build();
    defer a.free(bytes);
    const ready = try f.Files.createReadyUnacknowledged(bytes, f.config);
    const files = ready.files;
    defer files.finish() catch unreachable;
    const owner = files.run.owner;
    const loaded = try owner.pollLoad(ready.ticket);
    try t.expect(loaded == .ready);
    try t.expectEqual(files.run.bank.?, loaded.ready.bank);
    const before_inputs = owner.replayInputs().len;
    const before_schedule = owner.scheduleRecords().len;
    const reads = files.reads;
    const before_drain = try owner.drainStatusV1();
    // Loader work is already idle; the real ready-result ticket still owes ack.
    // This specifically exercises the ticket guard rather than queued loading.
    try t.expectEqual(@as(u32, 0), before_drain.load_transactions);
    try t.expectEqual(ready.ticket, owner.load_ticket.?);
    try t.expectError(error.UnsupportedCapability, owner.beginRecordingV1(.stream_direct_state_serial_v1));
    try t.expectEqual(.disabled, owner.public_recording.phase);
    try t.expectEqual(before_inputs, owner.replayInputs().len);
    try t.expectEqual(before_schedule, owner.scheduleRecords().len);
    try t.expect(!owner.recordingHeader().complete);
    try t.expectEqual(reads, files.reads);
    try t.expectEqual(@as(usize, 1), files.opens);
    try t.expectEqual(@as(usize, 0), files.closes);
    try t.expect((try owner.pollLoad(ready.ticket)) == .ready);
    try t.expectEqual(before_drain.load_transactions, (try owner.drainStatusV1()).load_transactions);
    try owner.acknowledgeLoad(ready.ticket);
    try t.expectEqual(@as(u32, 0), (try owner.drainStatusV1()).load_transactions);
    try owner.beginRecordingV1(.stream_direct_state_serial_v1);
    try t.expectEqual(.active, owner.public_recording.phase);
    try t.expectEqual(before_inputs + 1, owner.replayInputs().len);
    try f.tick(files);
    try f.seal(files);
}

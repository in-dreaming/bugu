//! Focused host-boundary coverage: polls themselves collect real Render fences,
//! and real temporary-file EOF fails restore asynchronously through its Worker.
//! External file fault setup is separate from canonical runtime host input.
const std = @import("std");
const f = @import("public_direct_state_replay_fixture.zig");
const a = f.a;
const t = std.testing;
const trace = f.trace;

fn captureExternal(bytes: []const u8, resources: *f.Resources) !void {
    const files = try f.Files.create(bytes, f.config);
    defer files.finish() catch unreachable;
    var pcm: f.Pcm = .empty;
    defer pcm.deinit(a);
    try files.run.owner.beginRecordingV1(.stream_direct_state_serial_v1);
    _ = try f.start(files, &pcm);
    _ = try f.capture(files, &pcm, resources);
    try f.stopDrain(files, &pcm);
    try f.seal(files);
}

test "public DIRECT host terminal polls acquire real capture and restore admissions immediately after Render" {
    const bytes = try f.stream.build();
    defer a.free(bytes);
    const original = try f.Files.create(bytes, f.config);
    defer original.finish() catch unreachable;
    var pcm: f.Pcm = .empty;
    defer pcm.deinit(a);
    const resources = try f.resources();
    defer a.destroy(resources);
    try original.run.owner.beginRecordingV1(.stream_direct_state_serial_v1);
    _ = try f.start(original, &pcm);
    // These variants assert the transaction was not terminal after Render,
    // then that the host poll (no tick) acquired a commands admission and fence.
    const captured = try f.captureAt(original, &pcm, resources, .after_render);
    try f.stopDrain(original, &pcm);
    const restored = try f.restoreAt(original, &pcm, resources, .after_render);
    try f.expectContinuation(pcm.items[captured.pcm_first..][0..captured.pcm_count], pcm.items[restored.pcm_first..][0..captured.pcm_count]);
    try f.stopDrain(original, &pcm);
    try f.seal(original);
    for ([_]i64{ 0, 250_000 }) |delay| {
        const replay = try f.Files.create(bytes, f.config);
        defer replay.finish() catch unreachable;
        replay.read_delay_ns = delay;
        const replay_resources = try f.resources();
        defer a.destroy(replay_resources);
        try f.expectReplay(original, replay, pcm.items, replay_resources);
        try t.expectEqualDeep(resources.resource, replay_resources.resource);
        try t.expectEqualSlices(u8, resources.snapshot.slice(), replay_resources.snapshot.slice());
    }
}

const FailedJob = struct { descriptor: trace.schema.readiness.JobDescriptor, failure_code: u16 };
fn pendingRequestJobs(files: *f.Files, request: u64) usize {
    var result: usize = 0;
    for (files.run.owner.owned_streaming.?.jobs) |job| {
        if (job.state.load(.acquire) == .free) continue;
        if (job.descriptor.group == request) result += 1;
    }
    return result;
}
fn expectDrainingAck(files: *f.Files, ticket: f.Ticket) !void {
    const owner = files.run.owner;
    const inputs = owner.replayInputs().len;
    const schedule = owner.scheduleRecords().len;
    const tracked = owner.public_recording.state_ticket.?;
    const incarnation = owner.resident_state.?.incarnation;
    try t.expectError(error.DrainPending, owner.recordAcknowledgeRestoreV1(ticket));
    try t.expectEqual(inputs, owner.replayInputs().len);
    try t.expectEqual(schedule, owner.scheduleRecords().len);
    try t.expectEqualDeep(tracked, owner.public_recording.state_ticket.?);
    try t.expectEqual(incarnation, owner.resident_state.?.incarnation);
    try t.expectEqual(.active, owner.public_recording.phase);
}

fn failAndDrain(files: *f.Files, resources: *const f.Resources, pcm: *f.Pcm) !FailedJob {
    const owner = files.run.owner;
    try owner.beginRecordingV1(.stream_direct_state_serial_v1);
    const ticket = try owner.recordRestoreStateV1(files.run.bank.?, resources);
    try t.expectEqual(.pending, try owner.recordPollRestoreStateV1(ticket));
    try f.tick(files);
    try t.expectEqual(@as(usize, 4), pendingRequestJobs(files, ticket.request_id));
    try t.expectEqual(@as(u32, 4), (try owner.drainStatusV1()).prepared_stream_windows);
    // Only our actual temporary Opus file is truncated. The bank bytes, table,
    // and authenticated resource remain unchanged. Real provider read_at sees
    // short EOF on the already opened file descriptor during this Worker call.
    try files.truncateSource();
    const reads = files.reads;
    try t.expect(try owner.workerOneV1());
    try t.expect(files.reads > reads and files.short_reads > 0);
    const service = owner.owned_streaming.?;
    var failed: ?FailedJob = null;
    for (service.jobs, 0..) |job, index| {
        if (job.state.load(.acquire) != .completed or job.descriptor.group != ticket.request_id) continue;
        try t.expect(failed == null);
        try t.expectEqual(.failed, job.outcome);
        try t.expectEqual(.io, job.failure);
        try t.expectEqual(index, service.slots[job.handle.index].pending_job.?);
        try t.expectEqual(@as(u64, 0), (try service.renderSource(job.handle)).ring.renderProduced());
        failed = .{ .descriptor = job.descriptor, .failure_code = @intFromEnum(job.failure) };
    }
    const failed_job = failed orelse return error.MissingActualWorkerFailure;
    try f.tick(files);
    const status = try owner.recordPollRestoreStateV1(ticket);
    try t.expect(status == .failed);
    try t.expectEqual(f.music.MusicRuntimeFailureV1.source_io, status.failed);
    const receipt = try f.terminal(files, ticket);
    try t.expect(receipt == .rejected);
    try t.expectEqual(status.failed, receipt.rejected);
    try t.expectEqual(@as(usize, 0), files.run.renderer.activeVoiceCount());
    try t.expect(owner.active_group == null and owner.resident_state.?.lower == null);
    try t.expectEqual(@as(usize, 3), pendingRequestJobs(files, ticket.request_id));
    try t.expect((try owner.drainStatusV1()).prepared_stream_windows > 0);
    try t.expect(owner.resident_state.?.request_windows_owned);
    try expectDrainingAck(files, ticket);
    // The other three genuinely queued jobs are cancelled by owned retirement.
    // They still run/complete and retain their windows until actual acceptance.
    const failure_reads = files.reads;
    try files.workerDrain();
    try t.expectEqual(failure_reads, files.reads);
    for (service.jobs) |job| {
        if (job.state.load(.acquire) == .free or job.descriptor.group != ticket.request_id) continue;
        try t.expectEqual(.completed, job.state.load(.acquire));
        try t.expectEqual(.cancelled, job.outcome);
    }
    try expectDrainingAck(files, ticket);
    try f.tick(files);
    try t.expectEqual(@as(usize, 0), pendingRequestJobs(files, ticket.request_id));
    try service.verifyReplayComplete();
    // Acceptance is complete, but this transaction still retains its last
    // collected window-ownership flag. Recorded ack must not run hidden cleanup.
    // A real recorded poll refreshes collectResidentWindows before acknowledgement.
    try t.expect(owner.resident_state.?.request_windows_owned);
    try expectDrainingAck(files, ticket);
    const collected = try owner.recordPollRestoreStateV1(ticket);
    try t.expect(collected == .failed);
    try t.expectEqual(status.failed, collected.failed);
    try t.expect(!owner.resident_state.?.request_windows_owned);
    try t.expectEqual(@as(u32, 0), (try owner.drainStatusV1()).prepared_stream_windows);
    try owner.recordAcknowledgeRestoreV1(ticket);
    try t.expectError(error.StaleResidentTransaction, owner.recordPollRestoreStateV1(ticket));
    // Silence is also real Render output, with no provider read on that owner.
    const output = try f.render(files, pcm, 32);
    for (output) |sample| try t.expectEqual(@as(f32, 0), sample);
    try f.tick(files);
    try f.seal(files);
    var failed_inputs: usize = 0;
    var cancelled_inputs: usize = 0;
    for (owner.replayInputs()) |input| if (input.payload == .worker and input.payload.worker.group == ticket.request_id) {
        if (input.payload.worker.state == .failed) {
            failed_inputs += 1;
            try t.expectEqualDeep(failed_job.descriptor, trace.replay.jobDescriptor(input.payload.worker));
            try t.expectEqual(failed_job.failure_code, input.payload.worker.failure_code);
        } else if (input.payload.worker.state == .cancelled) cancelled_inputs += 1 else return error.UnexpectedRestoreWorkerResult;
    };
    try t.expectEqual(@as(usize, 1), failed_inputs);
    try t.expectEqual(@as(usize, 3), cancelled_inputs);
    return failed_job;
}

/// Observe a completed actual decode before historical Worker acceptance.
/// The next job's pre-decode hook sees this job still held in Worker/window
/// custody. The actual outcome can be EOF failure or healthy ready PCM. Existing
/// Service acceptance subsequently applies recorded external failure/cancellation
/// facts; the public restore poll result is independently recomputed and compared.
/// This witness never assigns either kind of outcome.
const ActualOutcomeWitness = struct {
    const Provider = enum { truncated, healthy };
    files: *f.Files,
    expected: FailedJob,
    provider: Provider,
    observed: bool = false,
    failure: ?anyerror = null,
    fn hook(raw: *anyopaque, _: u64) void {
        const self: *ActualOutcomeWitness = @ptrCast(@alignCast(raw));
        self.observe() catch |err| {
            if (self.failure == null) self.failure = err;
        };
    }
    fn observe(self: *ActualOutcomeWitness) !void {
        const owner = self.files.run.owner;
        for (owner.owned_streaming.?.jobs, 0..) |job, index| {
            if (job.state.load(.acquire) != .completed or job.descriptor.job != self.expected.descriptor.job) continue;
            try t.expectEqualDeep(self.expected.descriptor, job.descriptor);
            switch (self.provider) {
                .truncated => {
                    try t.expectEqual(.failed, job.outcome);
                    try t.expectEqual(self.expected.failure_code, @as(u16, @intFromEnum(job.failure)));
                    try t.expect(self.files.short_reads > 0);
                },
                .healthy => {
                    try t.expectEqual(.ready, job.outcome);
                    try t.expectEqual(.none, job.failure);
                    try t.expectEqual(@as(usize, 0), self.files.short_reads);
                    try t.expect(job.count > 0 and !trace.schema.isZero(job.hash));
                    try t.expect(f.stream.authored.peak(job.pcm[0..job.count]) > 0.001);
                },
            }
            const service = owner.owned_streaming.?;
            try t.expectEqual(index, service.slots[job.handle.index].pending_job.?);
            const ring = (try service.renderSource(job.handle)).ring;
            try t.expectEqual(@as(u64, 0), ring.produced.load(.acquire));
            try t.expectEqual(@as(u64, 0), ring.renderProduced());
            for (owner.replayInputs()) |input| if (input.payload == .worker) try t.expect(input.payload.worker.job != job.descriptor.job);
            self.observed = true;
        }
    }
    fn verify(self: *const ActualOutcomeWitness) !void {
        if (self.failure) |err| return err;
        try t.expect(self.observed);
    }
};

test "public DIRECT EOF failure drains real ownership and replays with both failing and healthy provider outcomes" {
    const bytes = try f.stream.build();
    defer a.free(bytes);
    const resources = try f.resources();
    defer a.destroy(resources);
    try captureExternal(bytes, resources);
    const original = try f.Files.create(bytes, f.config);
    defer original.finish() catch unreachable;
    var pcm: f.Pcm = .empty;
    defer pcm.deinit(a);
    const expected = try failAndDrain(original, resources, &pcm);
    for ([_]ActualOutcomeWitness.Provider{ .truncated, .healthy }) |provider| {
        for ([_]i64{ 0, 250_000 }) |delay| {
            const replay = try f.Files.create(bytes, f.config);
            defer replay.finish() catch unreachable;
            replay.read_delay_ns = delay;
            // Each owner is independently authenticated against unchanged bank and
            // snapshot bytes. Only the EOF variant truncates its temporary source.
            // The healthy variant proves that actual ready PCM remains unpublished
            // before Service applies the recorded external failed/cancelled facts.
            // Neither the witness nor the test assigns Worker or host poll outcomes.
            if (provider == .truncated) try replay.truncateSource();
            const replay_resources = try f.resources();
            defer a.destroy(replay_resources);
            try replay_resources.registerV1(a, resources.resource.?, resources.snapshot.slice());
            var witness: ActualOutcomeWitness = .{ .files = replay, .expected = expected, .provider = provider };
            replay.run.owner.owned_streaming.?.test_worker_hook = .{ .context = &witness, .call = ActualOutcomeWitness.hook };
            defer replay.run.owner.owned_streaming.?.test_worker_hook = null;
            try f.expectReplay(original, replay, pcm.items, replay_resources);
            try witness.verify();
            if (provider == .truncated) try t.expect(replay.short_reads > 0) else try t.expectEqual(@as(usize, 0), replay.short_reads);
            // Full canonical inputs include the recorded failed host poll result;
            // expectReplay also compares every real schedule record and PCM sample.
            try t.expectEqualSlices(u8, &original.bank_hash, &replay.bank_hash);
            try t.expectEqualDeep(resources.resource, replay_resources.resource);
            try t.expectEqualSlices(u8, resources.snapshot.slice(), replay_resources.snapshot.slice());
        }
    }
}

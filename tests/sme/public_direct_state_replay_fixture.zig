//! Candidate-only Stage2 helpers. Import the unchanged authored/file-backed
//! WAV -> Opus fixture; every snapshot, job, gate and PCM sample is real.
const std = @import("std");
pub const stream = @import("public_stream_replay_fixture.zig");
pub const music = stream.music;
pub const trace = music.trace;
pub const public = music.PublicReplayV1;
pub const codec = music.ResidentStateCodecV1;
pub const a = std.testing.allocator;
const t = std.testing;
pub const Files = stream.Files;
pub const Resources = public.SnapshotResources;
pub const Pcm = std.ArrayList(f32);
pub const Ticket = music.MusicRequestTicketV1;
pub const Terminal = @FieldType(@FieldType(music.MusicRuntimeReceiptV1, "event"), "terminal");
pub const config: music.MusicRuntimeConfigV1 = value: {
    var value = stream.default_config;
    value.snapshot_profile = .stream_direct_v1;
    break :value value;
};
pub const wire_capacity = stream.record_capacity * trace.schema.max_record_bytes + 4096;

pub fn resources() !*Resources {
    const result = try a.create(Resources);
    result.* = .{};
    return result;
}
pub fn tick(files: *Files) !void {
    _ = try files.run.owner.recordControlTickV1(stream.rt.max_control_drain);
    while (try files.run.owner.pollPhaseReceiptV1() != null) {}
}
pub fn render(files: *Files, pcm: *Pcm, frames: u32) ![]const f32 {
    const first = pcm.items.len;
    try pcm.resize(a, first + @as(usize, frames) * 2);
    const reads = files.reads;
    try files.run.owner.recordRenderV1(pcm.items[first..], frames);
    try t.expectEqual(reads, files.reads);
    try t.expect(!files.wrong_owner);
    return pcm.items[first..];
}
pub fn step(files: *Files, pcm: *Pcm, frames: u32) !void {
    try files.workerDrain();
    try tick(files);
    _ = try render(files, pcm, frames);
    try tick(files);
}
pub fn terminal(files: *Files, ticket: Ticket) !Terminal {
    var accepted: usize = 0;
    var result: ?Terminal = null;
    while (try files.run.owner.pollReceiptV1()) |receipt| {
        try t.expectEqual(ticket, receipt.ticket);
        if (receipt.event == .accepted) accepted += 1 else {
            try t.expect(result == null);
            result = receipt.event.terminal;
        }
    }
    try t.expectEqual(@as(usize, 1), accepted);
    return result orelse error.MissingTerminal;
}
pub fn start(files: *Files, pcm: *Pcm) !music.PhaseReceipt {
    const owner = files.run.owner;
    const ticket = try owner.start(files.run.bank.?, stream.authored.state_source);
    try tick(files);
    for (0..16) |_| {
        try step(files, pcm, 256);
        if ((try owner.snapshotV1()).state == .playing and owner.pending == null) break;
    }
    const result = try terminal(files, ticket);
    try t.expect(result == .executed);
    try t.expectEqual(stream.authored.state_source, (try owner.snapshotV1()).committed_state);
    try t.expectEqual(@as(usize, 4), files.run.renderer.activeVoiceCount());
    return result.executed;
}
pub fn bounded(files: *Files) !void {
    const service = files.run.owner.owned_streaming.?;
    try t.expectEqual(@as(u32, 8192), service.profile.ring_frames);
    var occupied: usize = 0;
    for (service.slots) |*slot| if (slot.occupied) {
        occupied += 1;
        const ring = &slot.pcm_ring;
        const consumed = ring.consumed.load(.acquire);
        const produced = ring.produced.load(.acquire);
        try t.expect(consumed <= ring.renderProduced() and ring.renderProduced() <= produced);
        try t.expect(produced - consumed <= ring.capacity_frames);
    };
    try t.expect(occupied <= 4);
    try t.expectEqual(@as(u64, 0), (try files.run.owner.snapshotV1()).stream_fault_count);
    try t.expect(files.run.owner.replayInputs().len < stream.record_capacity);
    try t.expect(files.run.owner.scheduleRecords().len < stream.record_capacity);
}
pub fn playPastThreeRings(files: *Files, pcm: *Pcm, origin: u64, bank_bytes: []const u8) !void {
    const oracle = try stream.opusOracle(bank_bytes);
    defer a.free(oracle);
    const end = origin + 26_624;
    while (files.run.renderer.renderFrame() < end) {
        try files.workerDrain();
        try tick(files);
        const frame = files.run.renderer.renderFrame();
        const count: u32 = @intCast(@min(@as(u64, 256), end - frame));
        const output = try render(files, pcm, count);
        try stream.expectOpusPcm(oracle, frame - origin, 0, output);
        try t.expect(stream.authored.peak(output) > 0.001);
        try tick(files);
        try bounded(files);
    }
    const group = files.run.renderer.musicGroup(files.run.owner.active_group.?).?;
    try t.expectEqual(@as(u16, 4), group.layer_count);
    for (group.layers[0..4]) |layer| {
        const handle = try files.run.owner.owned_streaming.?.handleForSource(layer.stream().?);
        const ring = (try files.run.owner.owned_streaming.?.renderSource(handle)).ring;
        try t.expect(ring.consumed.load(.acquire) / ring.capacity_frames >= 3);
    }
}
pub const PollFrontier = enum { after_control_tick, after_render };
pub const Captured = struct { frame: u64, pcm_first: usize, pcm_count: usize };
pub fn capture(files: *Files, pcm: *Pcm, table: *Resources) !Captured {
    return captureAt(files, pcm, table, .after_control_tick);
}
pub fn captureAt(files: *Files, pcm: *Pcm, table: *Resources, poll_frontier: PollFrontier) !Captured {
    const owner = files.run.owner;
    try files.workerDrain();
    try tick(files);
    const frame = files.run.renderer.renderFrame();
    const ticket = try owner.recordCaptureStateV1(files.run.bank.?);
    try t.expectEqual(.pending, try owner.recordPollCaptureStateV1(ticket, table));
    try t.expect(table.resource == null);
    try tick(files);
    const first = pcm.items.len;
    const before_tick = owner.tick;
    _ = try render(files, pcm, 256);
    if (poll_frontier == .after_control_tick) try tick(files) else {
        try t.expectEqual(before_tick, owner.tick);
        try t.expect(!owner.resident_state.?.terminal);
    }
    const input_first = owner.replayInputs().len;
    const schedule_first = owner.scheduleRecords().len;
    const result = try owner.recordPollCaptureStateV1(ticket, table);
    try t.expect(result == .ready);
    if (poll_frontier == .after_render) {
        try t.expectEqual(before_tick, owner.tick);
        try expectHostCollectedFence(files, input_first, schedule_first, false);
    }
    try t.expectEqual(frame, result.ready.capture_frame);
    try t.expectEqual(result.ready.byte_size, table.snapshot.length);
    try t.expectEqualSlices(u8, &result.ready.hash, &codec.hash(table.snapshot.slice()));
    const decoded = try a.create(codec.Decoded);
    defer a.destroy(decoded);
    try codec.decode(table.snapshot.slice(), decoded);
    try t.expectEqual(@as(u16, 2), decoded.header.profile_version);
    try t.expectEqual(codec.Mode.playing, decoded.header.mode);
    try t.expectEqual(frame, decoded.header.capture_frame);
    try t.expectEqual(@as(u8, 0), decoded.header.entry_count);
    try t.expectEqual(@as(u8, 0), decoded.header.executed_prefix);
    try t.expectEqual(@as(?u8, null), decoded.header.fill_occurrence);
    try t.expectEqualDeep(codec.resource(decoded, table.snapshot.slice()), table.resource.?);
    try owner.recordAcknowledgeCaptureV1(ticket);
    try t.expectEqual(@as(u32, 0), (try owner.drainStatusV1()).resident_state_transactions);
    return .{ .frame = frame, .pcm_first = first, .pcm_count = 512 };
}
pub fn drained(files: *Files) !void {
    const status = try files.run.owner.drainStatusV1();
    try t.expectEqual(@as(u32, 0), status.prepared_stream_windows);
    try t.expectEqual(@as(u32, 0), status.active_music_groups + status.retired_music_groups + status.pending_plans);
    try t.expectEqual(@as(u32, 0), status.live_instances + status.in_flight_requests + status.queued_requests);
    try t.expectEqual(@as(u32, 0), status.resident_state_transactions);
    try t.expectEqual(@as(u64, 0), status.sample_leases);
    try t.expect(!status.worker_active);
    try t.expectEqual(@as(u64, 0), (try files.run.owner.memoryUsageV1()).resident_state_storage_bytes);
    try files.run.owner.owned_streaming.?.verifyReplayComplete();
}
pub fn stopDrain(files: *Files, pcm: *Pcm) !void {
    const owner = files.run.owner;
    const ticket = try owner.submitV1(files.run.bank.?, .{ .stop = .emergency_ramp });
    try tick(files);
    for (0..16) |_| {
        try step(files, pcm, 256);
        if ((try owner.snapshotV1()).state == .ready and owner.pending == null) break;
    }
    try t.expect((try terminal(files, ticket)) == .executed);
    for (0..16) |_| {
        try step(files, pcm, 32);
        const status = try owner.drainStatusV1();
        if (status.prepared_stream_windows == 0 and status.active_music_groups == 0 and status.retired_music_groups == 0 and status.live_instances == 0) break;
    }
    try files.workerDrain();
    try tick(files);
    try drained(files);
}
pub const Restored = struct { phase: music.PhaseReceipt, pcm_first: usize };
pub fn restore(files: *Files, pcm: *Pcm, table: *const Resources) !Restored {
    return restoreAt(files, pcm, table, .after_control_tick);
}
pub fn restoreAt(files: *Files, pcm: *Pcm, table: *const Resources, poll_frontier: PollFrontier) !Restored {
    const owner = files.run.owner;
    // Caller memory may disappear immediately after admission. The pending
    // transaction owns its snapshot independently of the input resource table.
    const caller = try resources();
    try caller.registerV1(a, table.resource.?, table.snapshot.slice());
    const ticket = owner.recordRestoreStateV1(files.run.bank.?, caller) catch |err| {
        a.destroy(caller);
        return err;
    };
    caller.clearV1();
    @memset(caller.snapshot.bytes[0..table.snapshot.length], 0xa5);
    a.destroy(caller);
    try t.expectEqual(.pending, try owner.recordPollRestoreStateV1(ticket));
    try tick(files);
    const service = owner.owned_streaming.?;
    var queued: usize = 0;
    for (service.jobs, 0..) |job, index| if (job.state.load(.acquire) == .queued and job.descriptor.group == ticket.request_id) {
        queued += 1;
        try t.expectEqual(index, service.slots[job.handle.index].pending_job.?);
        const ring = (try service.renderSource(job.handle)).ring;
        try t.expectEqual(@as(u64, 0), ring.renderProduced());
    };
    try t.expectEqual(@as(usize, 4), queued);
    try t.expectEqual(@as(u32, 4), (try owner.drainStatusV1()).prepared_stream_windows);
    try t.expectEqual(@as(usize, 0), files.run.renderer.activeVoiceCount());
    const reads = files.reads;
    try t.expect(try owner.workerOneV1());
    try t.expect(files.reads > reads);
    try tick(files);
    try t.expectEqual(.pending, try owner.recordPollRestoreStateV1(ticket));
    // One real stem is prepared; an all-layer install cannot be reported yet.
    try t.expectEqual(@as(usize, 0), files.run.renderer.activeVoiceCount());
    var installed: ?music.PhaseReceipt = null;
    for (0..16) |_| {
        if (poll_frontier == .after_control_tick) try step(files, pcm, 256) else {
            try files.workerDrain();
            try tick(files);
            try t.expect(!owner.resident_state.?.terminal);
            _ = try render(files, pcm, 256);
        }
        const before_tick = owner.tick;
        const input_first = owner.replayInputs().len;
        const schedule_first = owner.scheduleRecords().len;
        const result = try owner.recordPollRestoreStateV1(ticket);
        if (result == .installed) {
            if (poll_frontier == .after_render) {
                try t.expectEqual(before_tick, owner.tick);
                try expectHostCollectedFence(files, input_first, schedule_first, true);
            }
            installed = result.installed;
            break;
        }
        try t.expect(result == .pending);
        if (poll_frontier == .after_render) try tick(files);
    }
    const phase = installed orelse return error.RestoreDidNotInstall;
    try t.expectEqualDeep(phase, (try terminal(files, ticket)).executed);
    try files.workerDrain();
    try tick(files);
    try owner.recordAcknowledgeRestoreV1(ticket);
    try t.expectEqual(@as(u32, 0), (try owner.drainStatusV1()).resident_state_transactions);
    try t.expectEqual(@as(usize, 4), files.run.renderer.activeVoiceCount());
    // PCM is indexed by this owner's real frame. A fresh owner's epoch/frame
    // is not compared with the earlier external capture's absolute epoch/frame.
    const first = try std.math.mul(usize, @as(usize, @intCast(phase.effective_frame)), 2);
    while (pcm.items.len < first + 512) try step(files, pcm, 256);
    try bounded(files);
    return .{ .phase = phase, .pcm_first = first };
}
pub fn seal(files: *Files) !void {
    try drained(files);
    try files.run.owner.endRecordingV1();
    try t.expect(files.run.owner.recordingHeader().complete);
    try t.expect(!files.run.owner.incomplete and !files.run.owner.trace_counter_exhausted);
    try t.expectEqual(@as(u64, 0), files.run.owner.input_lost + files.run.owner.observation_lost);
    try t.expectEqual(@as(u64, 0), files.run.control.stream_input_overflow);
    try public.validate(files.run.owner.replayInputs());
    try bounded(files);
}
pub fn expectPcm(expected: []const f32, actual: []const f32) !void {
    try t.expectEqual(expected.len, actual.len);
    for (expected, actual) |left, right| try t.expectApproxEqAbs(left, right, 0.000001);
    try t.expectEqualSlices(f32, expected, actual);
}
pub fn expectContinuation(expected: []const f32, actual: []const f32) !void {
    try t.expectEqual(expected.len, actual.len);
    try t.expect(stream.authored.peak(expected) > 0.001 and stream.authored.peak(actual) > 0.001);
    for (expected, actual) |left, right| try t.expectApproxEqAbs(left, right, 0.0001);
}
pub fn encoded(files: *Files, inputs: []const trace.Input) ![]u8 {
    const storage = try a.alloc(u8, wire_capacity);
    defer a.free(storage);
    return a.dupe(u8, try trace.encode(trace.Input, storage, files.run.owner.recordingHeader(), inputs));
}
pub fn recompute(original: *Files, candidate: *Files, inputs: []const trace.Input, table: *Resources) !public.Result {
    const wire = try encoded(original, inputs);
    defer a.free(wire);
    return public.recomputeWithStateResources(candidate.run.owner, a, trace.inputEnvelope(original.run.owner.recordingHeader(), wire), original.run.owner.scheduleRecords(), table);
}
pub fn expectReplay(original: *Files, candidate: *Files, pcm: []const f32, table: *Resources) !void {
    const reads = candidate.reads;
    var result = try recompute(original, candidate, original.run.owner.replayInputs(), table);
    defer result.deinit();
    try t.expect(candidate.reads > reads);
    if (candidate.read_delay_ns != 0) try t.expect(candidate.delayed_reads > 0);
    try expectPcm(pcm, result.samples);
    try t.expectEqualDeep(original.run.owner.replayInputs(), candidate.run.owner.replayInputs());
    try t.expectEqualDeep(original.run.owner.scheduleRecords(), candidate.run.owner.scheduleRecords());
    try t.expectEqualDeep(original.run.owner.recordingHeader(), candidate.run.owner.recordingHeader());
    try drained(candidate);
}

pub fn sameOwner(files: *Files, bank_bytes: []const u8, pcm: *Pcm, table: *Resources, traverse: bool) !Captured {
    try files.run.owner.beginRecordingV1(.stream_direct_state_serial_v1);
    const source = try start(files, pcm);
    if (traverse) try playPastThreeRings(files, pcm, source.effective_frame, bank_bytes);
    const captured = try capture(files, pcm, table);
    try stopDrain(files, pcm);
    const restored = try restore(files, pcm, table);
    try t.expect(restored.phase.effective_frame > captured.frame);
    try expectContinuation(pcm.items[captured.pcm_first..][0..captured.pcm_count], pcm.items[restored.pcm_first..][0..captured.pcm_count]);
    try stopDrain(files, pcm);
    try seal(files);
    return captured;
}

/// Observe the production Worker hook during replay. Early real decoding must
/// retain all four restore jobs and their window ownership until each recorded
/// acceptance tick; no hook injects bytes or makes the rings Render-visible.
pub const RestoreCustodyWitness = struct {
    owner: *music.MusicRuntime,
    request_id: u64,
    jobs: [4]?u64 = @splat(null),
    held_completed: bool = false,
    failure: ?anyerror = null,
    pub fn restoreRequest(inputs: []const trace.Input) !u64 {
        var submit = false;
        for (inputs) |input| if (input.payload == .state_host_operation) switch (input.payload.state_host_operation) {
            .call => |call| submit = call.kind == .restore_submit,
            .result => |result| if (submit) return result.ticket,
        };
        return error.MissingRestoreSubmission;
    }
    pub fn hook(raw: *anyopaque, job_id: u64) void {
        const self: *RestoreCustodyWitness = @ptrCast(@alignCast(raw));
        self.observe(job_id) catch |err| {
            if (self.failure == null) self.failure = err;
        };
    }
    fn observe(self: *RestoreCustodyWitness, job_id: u64) !void {
        const service = self.owner.owned_streaming.?;
        const matched = for (service.jobs) |job| {
            if (job.state.load(.acquire) != .free and job.descriptor.job == job_id and job.descriptor.group == self.request_id and job.descriptor.operation == .seek) break true;
        } else false;
        if (!matched) return;
        try t.expect(self.owner.public_recording.recomputing and self.owner.worker_guard.load(.acquire));
        for (&self.jobs) |*seen| {
            if (seen.* == job_id) return error.DuplicateRestoreWorker;
        }
        var inserted = false;
        for (&self.jobs) |*seen| {
            if (seen.* != null) continue;
            seen.* = job_id;
            inserted = true;
            break;
        }
        try t.expect(inserted);
        var owned: usize = 0;
        for (service.jobs, 0..) |job, index| {
            if (job.state.load(.acquire) == .free or job.descriptor.group != self.request_id or job.descriptor.operation != .seek) continue;
            owned += 1;
            try t.expectEqual(index, service.slots[job.handle.index].pending_job.?);
            const ring = (try service.renderSource(job.handle)).ring;
            try t.expectEqual(@as(u64, 0), ring.renderProduced());
            if (job.state.load(.acquire) == .completed) self.held_completed = true;
        }
        try t.expectEqual(@as(usize, 4), owned);
    }
    pub fn verify(self: *const RestoreCustodyWitness) !void {
        if (self.failure) |err| return err;
        for (self.jobs) |seen| try t.expect(seen != null);
        try t.expect(self.held_completed);
    }
};

/// The host poll, without an intervening Control tick, must be the observer
/// acquiring both the actual gate admission and the actual resident fence.
fn expectHostCollectedFence(files: *Files, input_first: usize, schedule_first: usize, restored: bool) !void {
    const owner = files.run.owner;
    const inputs = owner.replayInputs()[input_first..];
    try t.expect(inputs.len >= 3);
    try t.expect(inputs[0].payload == .state_host_operation);
    try t.expect(inputs[0].payload.state_host_operation == .call);
    try t.expectEqual(if (restored) trace.schema.StateHostKind.restore_poll else .capture_poll, inputs[0].payload.state_host_operation.call.kind);
    try t.expect(inputs[inputs.len - 1].payload == .state_host_operation);
    try t.expect(inputs[inputs.len - 1].payload.state_host_operation == .result);
    var commands: usize = 0;
    for (inputs) |input| {
        try t.expectEqual(owner.tick, input.position.control_tick);
        try t.expect(input.payload != .runtime_step);
        if (input.payload == .admission and input.payload.admission.kind == .commands) commands += 1;
    }
    try t.expectEqual(@as(usize, 1), commands);
    var fences: usize = 0;
    for (owner.scheduleRecords()[schedule_first..]) |entry| if (entry == .resident_fence) {
        try t.expectEqual(restored, entry.resident_fence.restore);
        fences += 1;
    };
    try t.expectEqual(@as(usize, 1), fences);
    try t.expect(owner.resident_state.?.terminal);
}

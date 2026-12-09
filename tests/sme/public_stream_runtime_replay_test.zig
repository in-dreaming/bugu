//! Additive bounded public stream replay, through normal authored compiler Opus,
//! file-backed Worker/Service, production Control, scheduler, and Renderer.
//! This is not snapshot/restore, active-fill pause continuity, or TASK-021's
//! whole-workflow/cross-platform/device qualification.
const std = @import("std");
const f = @import("public_stream_replay_fixture.zig");
const music = f.music;
const trace = music.trace;
const public = music.PublicReplayV1;
const a = std.testing.allocator;
const t = std.testing;
const limit = f.rt.max_control_drain;
const Ticket = music.MusicRequestTicketV1;
const Terminal = @FieldType(@FieldType(music.MusicRuntimeReceiptV1, "event"), "terminal");
const wire_capacity = f.record_capacity * trace.schema.max_record_bytes + 4096;

fn tick(files: *f.Files) !void {
    _ = try files.run.owner.recordControlTickV1(limit);
    // Drain only real public diagnostic copies, never construct receipt facts.
    while (try files.run.owner.pollPhaseReceiptV1() != null) {}
}
fn render(files: *f.Files, pcm: *std.ArrayList(f32), frames: u32) ![]const f32 {
    const old = pcm.items.len;
    try pcm.resize(a, old + @as(usize, frames) * 2);
    const reads = files.reads;
    try files.run.owner.recordRenderV1(pcm.items[old..], frames);
    try t.expectEqual(reads, files.reads); // Render does no provider I/O.
    return pcm.items[old..];
}
fn step(files: *f.Files, pcm: *std.ArrayList(f32), frames: u32) !void {
    try files.workerDrain();
    try tick(files);
    _ = try render(files, pcm, frames);
    try tick(files);
}
fn terminal(files: *f.Files, ticket: Ticket) !Terminal {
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
fn prepared(files: *f.Files, pcm: *std.ArrayList(f32)) !void {
    for (0..32) |_| {
        if (files.run.owner.pending != null) return;
        try files.workerDrain();
        try tick(files);
        if (files.run.owner.pending != null) return;
        _ = try render(files, pcm, 32);
        try tick(files);
    }
    return error.NoPreparedTransition;
}
fn bounded(files: *f.Files) !void {
    const service = files.run.owner.owned_streaming.?;
    try t.expectEqual(@as(u32, 8192), service.profile.ring_frames);
    try t.expectEqual(@as(u32, 6144), service.profile.high_frames);
    for (service.slots) |*slot| if (slot.occupied) {
        const ring = &slot.pcm_ring;
        const consumed = ring.consumed.load(.acquire);
        const produced = ring.produced.load(.acquire);
        try t.expect(consumed <= ring.renderProduced() and ring.renderProduced() <= produced);
        try t.expect(produced - consumed <= ring.capacity_frames);
    };
    try t.expectEqual(@as(u64, 0), (try files.run.owner.snapshotV1()).stream_fault_count);
    try t.expect(files.run.owner.replayInputs().len < f.record_capacity);
    try t.expect(files.run.owner.scheduleRecords().len < f.record_capacity);
}
fn renderOracleTo(files: *f.Files, pcm: *std.ArrayList(f32), end: u64, origin: u64, segment: usize, oracle: []const f32) !void {
    const renderer = files.run.renderer;
    try t.expect(renderer.renderFrame() <= end);
    while (renderer.renderFrame() < end) {
        try files.workerDrain();
        try tick(files);
        const before = renderer.renderFrame();
        const count: u32 = @intCast(@min(@as(u64, 256), end - before));
        const actual = try render(files, pcm, count);
        try f.expectOpusPcm(oracle, before - origin, segment, actual);
        try tick(files);
        try bounded(files);
    }
}
const HeldJob = struct { descriptor: trace.schema.readiness.JobDescriptor, handle: f.rt.streaming.Handle };
const Withheld = struct {
    jobs: [8]HeldJob = undefined,
    tick: u64,
    free_jobs: usize,
    accepted: u64,
};
fn withholdWorkers(files: *f.Files, pcm: *std.ArrayList(f32), request_id: u64, origin: u64, oracle: []const f32) !Withheld {
    const owner = files.run.owner;
    const service = owner.owned_streaming.?;
    var held: Withheld = .{ .tick = owner.tick, .free_jobs = service.free_job_count, .accepted = service.accepted_count };
    var count: usize = 0;
    for (service.jobs) |job| {
        if (job.state.load(.acquire) != .queued or job.descriptor.group != request_id) continue;
        try t.expect(count < held.jobs.len);
        held.jobs[count] = .{ .descriptor = job.descriptor, .handle = job.handle };
        count += 1;
    }
    try t.expectEqual(held.jobs.len, count); // Four fill and four target stems.
    const first = owner.replayInputs().len;
    const reads = files.reads;
    const next_job = service.next_job;
    const source_group = owner.active_group.?;
    // Two genuine recorded ticks surround healthy source PCM while all eight
    // future-entry jobs remain queued. No Worker call occurs in this interval.
    try tick(files);
    const before = files.run.renderer.renderFrame();
    const output = try render(files, pcm, 32);
    try f.expectOpusPcm(oracle, before - origin, 0, output);
    try t.expect(f.authored.peak(output) > 0.001);
    try tick(files);
    try t.expectEqual(reads, files.reads);
    try t.expectEqual(held.accepted, service.accepted_count);
    // Source consumption legitimately queues fresh refill work. Account for
    // every new job by its real active-source window; none of the eight held
    // future-entry jobs may be accepted or freed to make room for those jobs.
    var source_refills: usize = 0;
    for (service.jobs, 0..) |job, index| {
        if (job.state.load(.acquire) == .free or job.descriptor.job < next_job) continue;
        try t.expectEqual(.queued, job.state.load(.acquire));
        try t.expectEqual(.decode, job.descriptor.operation);
        try t.expectEqual(index, service.slots[job.handle.index].pending_job.?);
        var bound_source = false;
        for (owner.generation.?.windows) |entry| if (entry) |window| {
            if (window.retiring or !std.meta.eql(window.binding.handle, job.handle)) continue;
            try t.expect(window.group != null and window.group.?.eql(source_group));
            try t.expectEqual(f.authored.segments[0].value(), window.binding.segment);
            try t.expectEqual(window.binding.layer, job.descriptor.layer);
            bound_source = true;
        };
        try t.expect(bound_source);
        source_refills += 1;
    }
    try t.expectEqual(@as(usize, 4), source_refills);
    try t.expectEqual(source_refills, service.next_job - next_job);
    try t.expectEqual(held.free_jobs, service.free_job_count + source_refills);
    try t.expect(owner.pending == null and owner.preparing != null);
    for (owner.replayInputs()[first..]) |input| try t.expect(input.payload != .worker);
    for (held.jobs) |expected| {
        var found = false;
        for (service.jobs, 0..) |job, index| {
            if (job.state.load(.acquire) == .free or job.descriptor.job != expected.descriptor.job) continue;
            found = true;
            try t.expectEqual(.queued, job.state.load(.acquire));
            try t.expectEqualDeep(expected.descriptor, job.descriptor);
            try t.expectEqual(expected.handle, job.handle);
            try t.expectEqual(index, service.slots[job.handle.index].pending_job.?);
            const ring = (try service.renderSource(job.handle)).ring;
            try t.expectEqual(@as(u64, 0), ring.produced.load(.acquire));
            try t.expectEqual(@as(u64, 0), ring.renderProduced());
        }
        try t.expect(found);
    }
    return held;
}
// Observation-only existing Worker hook. It proves recompute decodes those
// exact jobs before their historical acceptance tick, retaining completed PCM
// in job custody with zero published ring frames. Full actual input comparison
// below proves the intervening ticks cannot accept them early.
const EarlyDecodeWitness = struct {
    owner: *music.MusicRuntime,
    held: *const Withheld,
    seen: [8]bool = @splat(false),
    completed_still_owned: bool = false,
    failure: ?anyerror = null,
    fn hook(raw: *anyopaque, job_id: u64) void {
        const self: *EarlyDecodeWitness = @ptrCast(@alignCast(raw));
        self.observe(job_id) catch |err| {
            if (self.failure == null) self.failure = err;
        };
    }
    fn observe(self: *EarlyDecodeWitness, job_id: u64) !void {
        const selected = for (self.held.jobs, 0..) |job, i| {
            if (job.descriptor.job == job_id) break i;
        } else return;
        try t.expect(!self.seen[selected]);
        self.seen[selected] = true;
        try t.expect(self.owner.public_recording.recomputing);
        try t.expectEqual(self.held.tick, self.owner.tick);
        const service = self.owner.owned_streaming.?;
        try t.expectEqual(self.held.free_jobs, service.free_job_count);
        try t.expectEqual(self.held.accepted, service.accepted_count);
        for (self.held.jobs) |expected| {
            var found = false;
            for (service.jobs, 0..) |job, index| {
                const state = job.state.load(.acquire);
                if (state == .free or job.descriptor.job != expected.descriptor.job) continue;
                found = true;
                try t.expectEqualDeep(expected.descriptor, job.descriptor);
                try t.expectEqual(expected.handle, job.handle);
                try t.expectEqual(index, service.slots[job.handle.index].pending_job.?);
                if (state == .completed) self.completed_still_owned = true;
                const ring = (try service.renderSource(job.handle)).ring;
                try t.expectEqual(@as(u64, 0), ring.produced.load(.acquire));
                try t.expectEqual(@as(u64, 0), ring.renderProduced());
            }
            try t.expect(found);
        }
    }
    fn verify(self: *const EarlyDecodeWitness) !void {
        if (self.failure) |err| return err;
        for (self.seen) |seen| try t.expect(seen);
        try t.expect(self.completed_still_owned);
    }
};
const Session = struct { source: u64, fill: u64, target: u64, withheld: Withheld };
fn session(files: *f.Files, bytes: []const u8, pcm: *std.ArrayList(f32)) !Session {
    const owner = files.run.owner;
    const oracle = try f.opusOracle(bytes);
    defer a.free(oracle);
    try owner.beginRecordingV1(.stream_serial_v1);
    try t.expect(!owner.recordingHeader().complete);
    const start = try owner.start(files.run.bank.?, f.authored.state_source);
    try tick(files);
    try prepared(files, pcm);
    for (0..8) |_| {
        try step(files, pcm, 256);
        if ((try owner.snapshotV1()).committed_state == f.authored.state_source) break;
    }
    const source = try terminal(files, start);
    try t.expect(source == .executed);
    try t.expectEqual(f.authored.state_source, (try owner.snapshotV1()).committed_state);
    // Actual jobs warm the initial source before requesting the long fill.
    for (0..8) |_| {
        try files.workerDrain();
        try tick(files);
    }
    const target = try owner.submitV1(files.run.bank.?, .{ .set_state = .{ .state = f.authored.state_target } });
    try tick(files);
    const withheld = try withholdWorkers(files, pcm, target.request_id, source.executed.effective_frame, oracle);
    try prepared(files, pcm);
    const phases = owner.pending.?.transition.?.cursor.phases;
    try t.expectEqual(@as(u16, 2), phases.count);
    const enter = phases.items[0].execute_frame;
    const arrive = phases.items[1].execute_frame;
    try t.expectEqual(source.executed.effective_frame + f.span, enter);
    try t.expectEqual(enter + f.span, arrive);
    var handles: [4]f.rt.streaming.Handle = undefined;
    var count: usize = 0;
    for (owner.generation.?.windows) |entry| if (entry) |window| {
        if (window.retiring or window.request_id != target.request_id or window.binding.segment != f.authored.segments[1].value()) continue;
        try t.expect(count < handles.len);
        handles[count] = window.binding.handle;
        count += 1;
        try t.expect(window.group != null);
        const ring = (try owner.owned_streaming.?.renderSource(window.binding.handle)).ring;
        try t.expectEqual(@as(u64, 0), ring.consumed.load(.acquire));
        try t.expectEqual(@as(u64, 6144), ring.renderProduced());
        try t.expect(ring.renderProduced() < f.span);
    };
    try t.expectEqual(handles.len, count);
    try renderOracleTo(files, pcm, enter, source.executed.effective_frame, 0, oracle);
    try renderOracleTo(files, pcm, arrive, enter, 1, oracle);
    // Inspect before target Render retires its predecessor's real four rings.
    for (handles) |handle| {
        const ring = (try owner.owned_streaming.?.renderSource(handle)).ring;
        try t.expectEqual(f.span, ring.consumed.load(.acquire));
        try t.expect(ring.consumed.load(.acquire) / ring.capacity_frames >= 3);
    }
    try t.expectEqual(f.authored.state_source, (try owner.snapshotV1()).committed_state);
    try f.expectOpusPcm(oracle, 0, 3, try render(files, pcm, 64));
    try tick(files);
    const executed = try terminal(files, target);
    try t.expect(executed == .executed);
    try t.expectEqual(arrive, executed.executed.effective_frame);
    try t.expectEqual(f.authored.state_target, (try owner.snapshotV1()).committed_state);
    try t.expectEqual(@as(usize, 4), files.run.renderer.activeVoiceCount());
    const stop = try owner.submitV1(files.run.bank.?, .{ .stop = .emergency_ramp });
    try tick(files);
    for (0..16) |_| {
        try step(files, pcm, 256);
        if ((try owner.snapshotV1()).state == .ready and owner.pending == null) break;
    }
    try t.expect((try terminal(files, stop)) == .executed);
    for (0..16) |_| {
        const drain = try owner.drainStatusV1();
        if (drain.prepared_stream_windows == 0 and drain.active_music_groups == 0 and drain.retired_music_groups == 0 and drain.live_instances == 0) break;
        try step(files, pcm, 32);
    }
    const drain = try owner.drainStatusV1();
    try t.expectEqual(@as(u32, 0), drain.prepared_stream_windows);
    try t.expectEqual(@as(u32, 0), drain.live_instances);
    try t.expectEqual(@as(u32, 0), drain.active_music_groups + drain.retired_music_groups + drain.pending_plans);
    try files.workerDrain();
    try tick(files);
    try owner.endRecordingV1();
    try t.expect(owner.recordingHeader().complete);
    try t.expect(!owner.incomplete and !owner.trace_counter_exhausted);
    try t.expectEqual(@as(u64, 0), owner.input_lost + owner.observation_lost);
    try t.expectEqual(@as(u64, 0), files.run.control.stream_input_overflow);
    try bounded(files);
    try t.expect(f.authored.peak(pcm.items) > 0.001);
    return .{ .source = source.executed.effective_frame, .fill = enter, .target = arrive, .withheld = withheld };
}
fn encoded(header: trace.Header, inputs: []const trace.Input) ![]u8 {
    const buffer = try a.alloc(u8, wire_capacity);
    defer a.free(buffer);
    return a.dupe(u8, try trace.encode(trace.Input, buffer, header, inputs));
}
fn recompute(files: *f.Files, original: *f.Files, inputs: []const trace.Input, schedule: []const trace.ScheduleEntry) !public.Result {
    const header = original.run.owner.recordingHeader();
    const bytes = try encoded(header, inputs);
    defer a.free(bytes);
    return public.recompute(files.run.owner, a, trace.inputEnvelope(header, bytes), schedule);
}
fn rms(pcm: []const f32) f64 {
    var sum: f64 = 0;
    for (pcm) |sample| sum += @as(f64, sample) * sample;
    return @sqrt(sum / @as(f64, @floatFromInt(pcm.len)));
}
fn expectSealedIdentityFrozen(files: *f.Files) !void {
    const owner = files.run.owner;
    const service = owner.owned_streaming.?;
    const header = owner.recordingHeader();
    try t.expect(header.complete);
    const pristine = try encoded(header, owner.replayInputs());
    defer a.free(pristine);
    const buffer = try a.alloc(u8, wire_capacity);
    defer a.free(buffer);
    for (0..6) |change| {
        const config = owner.config;
        const config_v1 = owner.config_v1;
        const stream_profile = service.profile;
        defer {
            owner.config = config;
            owner.config_v1 = config_v1;
            service.profile = stream_profile;
        }
        switch (change) {
            0 => owner.config.seed += 1,
            1 => owner.config.quantum_frames = 128,
            2 => owner.config_v1.streamed_fill_mode = .full_span,
            3 => owner.config_v1.streaming_reservation = .release_profile,
            4 => owner.config_v1.snapshot_profile = .stream_direct_v1,
            5 => service.profile.deadline_margin_frames += 1,
            else => unreachable,
        }
        try t.expect(!owner.recordingHeader().complete);
        try t.expectError(error.IncompleteTrace, owner.exportReplayV1(buffer));
        // Read-only header/export validation cannot rewrite or poison the
        // immutable captured history. Restoring exact identity exports it.
        owner.config = config;
        owner.config_v1 = config_v1;
        service.profile = stream_profile;
        try t.expectEqualDeep(header, owner.recordingHeader());
        const restored = try owner.exportReplayV1(buffer);
        var decoded = try trace.decodeInputEnvelope(a, restored, f.record_capacity);
        defer decoded.deinit();
        try t.expectEqualSlices(u8, pristine, try trace.encode(trace.Input, buffer, decoded.header, decoded.records));
    }
}
fn expectPcm(original: []const f32, actual: []const f32) !void {
    // Existing same-target contract is abs 1e-6 per sample plus peak/RMS.
    // Also require exact equality here: this serialized CPU path can do better
    // without promising bit-identical PCM across different backends or SIMD.
    try t.expectEqual(original.len, actual.len);
    for (original, actual) |left, right| try t.expectApproxEqAbs(left, right, 0.000001);
    try t.expectApproxEqAbs(f.authored.peak(original), f.authored.peak(actual), 0.000001);
    try t.expectApproxEqAbs(rms(original), rms(actual), 0.000001);
    try t.expectEqualSlices(f32, original, actual);
}
fn expectSchedule(original: *f.Files, candidate: *f.Files) !void {
    const left = try a.alloc(u8, wire_capacity);
    defer a.free(left);
    const right = try a.alloc(u8, wire_capacity);
    defer a.free(right);
    try t.expectEqualSlices(u8, try trace.encode(trace.ScheduleEntry, left, original.run.owner.recordingHeader(), original.run.owner.scheduleRecords()), try trace.encode(trace.ScheduleEntry, right, candidate.run.owner.recordingHeader(), candidate.run.owner.scheduleRecords()));
}
const MixedGate = struct { visibility: usize, commands: usize };
fn mixedGate(inputs: []const trace.Input) !MixedGate {
    for (inputs, 0..) |input, command_index| {
        if (input.payload != .admission or input.payload.admission.kind != .commands) continue;
        const command = input.payload.admission;
        for (inputs[0..command_index], 0..) |prior, visibility_index| {
            if (prior.payload != .admission or prior.payload.admission.kind != .stream_visibility) continue;
            const visibility = prior.payload.admission;
            if (visibility.gate != command.gate) continue;
            try t.expectEqual(visibility.frame, command.frame);
            try t.expect(visibility.gate_order < command.gate_order);
            return .{ .visibility = visibility_index, .commands = command_index };
        }
    }
    return error.MissingMixedVisibilityAndCommandGate;
}
fn expectFacts(inputs: []const trace.Input) !void {
    var workers: usize = 0;
    var visibility: usize = 0;
    var measured: usize = 0;
    var eta: usize = 0;
    for (inputs, 0..) |input, i| switch (input.payload) {
        .worker => |worker| {
            workers += 1;
            try t.expect(worker.group != 0 and worker.layer != 0);
            try t.expect(!trace.schema.isZero(worker.job_descriptor_hash));
            if (worker.state == .ready) try t.expect(!trace.schema.isZero(worker.content_hash));
            var descriptor: [128]u8 = undefined;
            try trace.replay.verifyJobDescriptor(worker, try trace.replay.encodeJobDescriptor(&descriptor, trace.replay.jobDescriptor(worker)));
            for (inputs[0..i]) |earlier| if (earlier.payload == .worker) {
                try t.expect(earlier.payload.worker.job != worker.job);
            };
        },
        .admission => |admission| if (admission.kind == .stream_visibility) {
            visibility += 1;
            try t.expect(!trace.schema.isZero(admission.content_hash));
        },
        .readiness_snapshot => |readiness| {
            measured += @intFromBool(readiness.facts.throughput_pcm_frames_per_second != null);
            eta += @intFromBool(readiness.expected.estimated_ready_frame != null);
        },
        else => {},
    };
    try t.expect(workers > 12 and visibility > 12);
    try t.expect(measured > 0 and eta > 0);
}

test "public stream serial replays four real Opus stems through three ring wraps with exact schedule and PCM" {
    const bytes = try f.build();
    defer a.free(bytes);
    const original = try f.Files.create(bytes, f.default_config);
    defer original.finish() catch unreachable;
    var pcm: std.ArrayList(f32) = .empty;
    defer pcm.deinit(a);
    const route = try session(original, bytes, &pcm);
    try t.expect(route.target - route.fill > f.rt.streaming.release_profile.ring_frames);
    try public.validate(original.run.owner.replayInputs());
    try expectFacts(original.run.owner.replayInputs());
    for (route.withheld.jobs) |held| {
        var accepted_later = false;
        for (original.run.owner.replayInputs()) |input| {
            if (input.payload != .worker or input.payload.worker.job != held.descriptor.job) continue;
            try t.expect(input.position.control_tick > route.withheld.tick + 2);
            accepted_later = true;
        }
        try t.expect(accepted_later);
    }
    _ = try mixedGate(original.run.owner.replayInputs());
    const buffer = try a.alloc(u8, wire_capacity);
    defer a.free(buffer);
    const envelope = try original.run.owner.exportReplayV1(buffer);
    var decoded = try trace.decodeInputEnvelope(a, envelope, f.record_capacity);
    defer decoded.deinit();
    try t.expectEqualDeep(original.run.owner.replayInputs(), decoded.records);
    for ([_]i64{ 0, 250_000 }) |delay| {
        const candidate = try f.Files.create(bytes, f.default_config);
        defer candidate.finish() catch unreachable;
        const before_reads = candidate.reads;
        candidate.read_delay_ns = delay;
        var early: EarlyDecodeWitness = .{ .owner = candidate.run.owner, .held = &route.withheld };
        candidate.run.owner.owned_streaming.?.test_worker_hook = .{ .context = &early, .call = EarlyDecodeWitness.hook };
        defer candidate.run.owner.owned_streaming.?.test_worker_hook = null;
        var result = try public.recompute(candidate.run.owner, a, envelope, original.run.owner.scheduleRecords());
        defer result.deinit();
        try early.verify();
        try t.expect(candidate.reads > before_reads);
        if (delay != 0) try t.expect(candidate.delayed_reads > 0);
        try expectPcm(pcm.items, result.samples);
        try expectSchedule(original, candidate);
        // In particular, recorded throughput/ETA survive this run's real
        // different provider latency rather than being replaced by its clock.
        try t.expectEqualDeep(original.run.owner.replayInputs(), candidate.run.owner.replayInputs());
        try t.expect(candidate.run.owner.recordingHeader().complete);
        try t.expectEqual(@as(u32, 0), (try candidate.run.owner.drainStatusV1()).prepared_stream_windows);
    }
    try expectSealedIdentityFrozen(original);
    try t.expect(!music.capabilities.full_runtime);
}

const Mutation = enum { missing_worker, worker_hash, worker_job, worker_descriptor, worker_frame, missing_readiness, readiness_available, readiness_projection, missing_visibility, visibility_hash, visibility_gate };
fn mutate(inputs: []const trace.Input, kind: Mutation) ![]trace.Input {
    var list: std.ArrayList(trace.Input) = .empty;
    errdefer list.deinit(a);
    var changed = false;
    for (inputs) |source| {
        var input = source;
        if (!changed) switch (kind) {
            .missing_worker, .worker_hash, .worker_job, .worker_descriptor, .worker_frame => if (input.payload == .worker and input.payload.worker.state == .ready) {
                changed = true;
                switch (kind) {
                    .missing_worker => continue,
                    .worker_hash => input.payload.worker.content_hash[0] ^= 1,
                    .worker_job => input.payload.worker.job += 100_000,
                    .worker_descriptor => input.payload.worker.job_descriptor_hash[0] ^= 1,
                    .worker_frame => input.position.accepted_control_frame += 1,
                    else => unreachable,
                }
            },
            .missing_readiness, .readiness_available, .readiness_projection => if (input.payload == .readiness_snapshot and input.payload.readiness_snapshot.facts.available_frames > 0) {
                changed = true;
                switch (kind) {
                    .missing_readiness => continue,
                    .readiness_available => input.payload.readiness_snapshot.facts.available_frames -= 1,
                    .readiness_projection => input.payload.readiness_snapshot.expected.watermark_frames += 1,
                    else => unreachable,
                }
            },
            .missing_visibility, .visibility_hash, .visibility_gate => if (input.payload == .admission and input.payload.admission.kind == .stream_visibility) {
                changed = true;
                switch (kind) {
                    .missing_visibility => continue,
                    .visibility_hash => input.payload.admission.content_hash[0] ^= 1,
                    .visibility_gate => input.payload.admission.gate += 1,
                    else => unreachable,
                }
            },
        };
        try list.append(a, input);
    }
    try t.expect(changed);
    return list.toOwnedSlice(a);
}
fn expectRejected(candidate: *f.Files, original: *f.Files, inputs: []const trace.Input, schedule: []const trace.ScheduleEntry) !void {
    if (recompute(candidate, original, inputs, schedule)) |result| {
        a.free(result.samples);
        return error.AcceptedCorruptStreamRecording;
    } else |_| {}
    try t.expect(!candidate.run.owner.recordingHeader().complete);
}

test "public stream replay rejects missing or changed real Worker readiness and visibility facts" {
    const bytes = try f.build();
    defer a.free(bytes);
    const original = try f.Files.create(bytes, f.default_config);
    defer original.finish() catch unreachable;
    var pcm: std.ArrayList(f32) = .empty;
    defer pcm.deinit(a);
    _ = try session(original, bytes, &pcm);
    inline for (std.meta.fields(Mutation)) |kind| {
        const changed = try mutate(original.run.owner.replayInputs(), @enumFromInt(kind.value));
        defer a.free(changed);
        const candidate = try f.Files.create(bytes, f.default_config);
        defer candidate.finish() catch unreachable;
        try expectRejected(candidate, original, changed, original.run.owner.scheduleRecords());
    }
    const reordered = try a.dupe(trace.Input, original.run.owner.replayInputs());
    defer a.free(reordered);
    const mixed_gate = try mixedGate(reordered);
    // Keep the acceptance positions. Only reverse the actual same-gate
    // visibility/command facts, which must retain their shared gate ordering.
    std.mem.swap(trace.schema.InputPayload, &reordered[mixed_gate.visibility].payload, &reordered[mixed_gate.commands].payload);
    const wrong_order = try f.Files.create(bytes, f.default_config);
    defer wrong_order.finish() catch unreachable;
    try expectRejected(wrong_order, original, reordered, original.run.owner.scheduleRecords());
    const changed = try a.dupe(trace.ScheduleEntry, original.run.owner.scheduleRecords());
    defer a.free(changed);
    var altered = false;
    for (changed) |*entry| if (entry.* == .event and entry.event.kind == .planned) {
        entry.event.command_id += 1;
        altered = true;
        break;
    };
    try t.expect(altered);
    const candidate = try f.Files.create(bytes, f.default_config);
    defer candidate.finish() catch unreachable;
    try t.expectError(error.ScheduleMismatch, recompute(candidate, original, original.run.owner.replayInputs(), changed));
}

test "public stream replay rejects truncated markers unknown or mixed profiles and changed runtime configuration" {
    const bytes = try f.build();
    defer a.free(bytes);
    const original = try f.Files.create(bytes, f.default_config);
    defer original.finish() catch unreachable;
    var pcm: std.ArrayList(f32) = .empty;
    defer pcm.deinit(a);
    _ = try session(original, bytes, &pcm);
    const inputs = original.run.owner.replayInputs();
    try t.expectError(error.IncompleteTrace, public.validate(inputs[1..]));
    try t.expectError(error.IncompleteTrace, public.validate(inputs[0 .. inputs.len - 1]));
    const changed = try a.dupe(trace.Input, inputs);
    defer a.free(changed);
    changed[0].payload.runtime_step.profile = @enumFromInt(65535);
    try t.expectError(error.UnknownVersion, public.validate(changed));
    changed[0] = inputs[0];
    changed[changed.len - 1].payload.runtime_step.profile = .resident_serial_v1;
    const mixed = try f.Files.create(bytes, f.default_config);
    defer mixed.finish() catch unreachable;
    try expectRejected(mixed, original, changed, original.run.owner.scheduleRecords());
    const wire = try encoded(original.run.owner.recordingHeader(), inputs);
    defer a.free(wire);
    const truncated = try f.Files.create(bytes, f.default_config);
    defer truncated.finish() catch unreachable;
    if (public.recompute(truncated.run.owner, a, trace.inputEnvelope(original.run.owner.recordingHeader(), wire[0 .. wire.len - 1]), original.run.owner.scheduleRecords())) |result| {
        a.free(result.samples);
        return error.AcceptedTruncatedStreamWire;
    } else |_| {}
    try t.expect(!truncated.run.owner.recordingHeader().complete);
    // A long fill cannot load under strict full-span supply at all. Assert the
    // exact load failure separately from identity rejection on a loaded owner.
    var full_span = f.default_config;
    full_span.streamed_fill_mode = .full_span;
    try f.Files.expectLoadRejected(bytes, full_span, .unsupported_capability);
    for (1..5) |change| {
        var config = f.default_config;
        switch (change) {
            1 => config.snapshot_profile = .stream_direct_v1,
            2 => config.streaming_reservation = .release_profile,
            3 => config.seed += 1,
            4 => config.quantum_frames = 128,
            else => unreachable,
        }
        const candidate = try f.Files.create(bytes, config);
        defer candidate.finish() catch unreachable;
        try t.expectError(error.InvalidHeader, recompute(candidate, original, inputs, original.run.owner.scheduleRecords()));
        try t.expect(!candidate.run.owner.recordingHeader().complete);
    }
}

test "public resident default still rejects streams and stream capture cannot certify unfinished work or overflow" {
    const bytes = try f.build();
    defer a.free(bytes);
    const resident = try f.Files.create(bytes, f.default_config);
    defer resident.finish() catch unreachable;
    try t.expectError(error.UnsupportedCapability, resident.run.owner.beginRecordingV1(.resident_serial_v1));
    const unfinished = try f.Files.create(bytes, f.default_config);
    defer unfinished.finish() catch unreachable;
    try unfinished.run.owner.beginRecordingV1(.stream_serial_v1);
    _ = try unfinished.run.owner.start(unfinished.run.bank.?, f.authored.state_source);
    try tick(unfinished);
    try t.expectError(error.IncompleteTrace, unfinished.run.owner.endRecordingV1());
    try t.expect(!unfinished.run.owner.recordingHeader().complete);
    const overflow = try f.Files.create(bytes, f.default_config);
    defer overflow.finish() catch unreachable;
    try overflow.run.owner.beginRecordingV1(.stream_serial_v1);
    var failed = false;
    for (0..f.record_capacity) |_| tick(overflow) catch |err| {
        try t.expectEqual(error.IncompleteTrace, err);
        failed = true;
        break;
    };
    try t.expect(failed);
    try t.expect(!overflow.run.owner.recordingHeader().complete);
}

test "public stream capture freezes its initial identity and rejects mid-capture configuration changes" {
    const bytes = try f.build();
    defer a.free(bytes);
    for (0..6) |change| {
        const files = try f.Files.create(bytes, f.default_config);
        defer files.finish() catch unreachable;
        const owner = files.run.owner;
        const service = owner.owned_streaming.?;
        try owner.beginRecordingV1(.stream_serial_v1);
        const config = owner.config;
        const config_v1 = owner.config_v1;
        const stream_profile = service.profile;
        switch (change) {
            0 => owner.config.seed += 1,
            1 => owner.config.quantum_frames = 128,
            2 => owner.config_v1.streamed_fill_mode = .full_span,
            3 => owner.config_v1.streaming_reservation = .release_profile,
            4 => owner.config_v1.snapshot_profile = .stream_direct_v1,
            5 => service.profile.deadline_margin_frames += 1,
            else => unreachable,
        }
        try t.expectError(error.InvalidHeader, owner.recordControlTickV1(limit));
        try t.expectEqual(@as(u64, 0), owner.tick);
        try t.expectEqual(@as(usize, 1), owner.replayInputs().len);
        try t.expect(owner.incomplete and !owner.recordingHeader().complete);
        // Repairing the configuration cannot repair lost recording identity.
        owner.config = config;
        owner.config_v1 = config_v1;
        service.profile = stream_profile;
        try t.expectError(error.InvalidState, owner.endRecordingV1());
        try t.expect(!owner.recordingHeader().complete);
    }
}

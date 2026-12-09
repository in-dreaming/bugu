//! Offline same-engine reconstruction of a restricted public lower-level setup
//! request cut. Forced barriers are test-only; the unblocked trials separately
//! exercise genuine overlap. Neither qualifies a device callback or recording.
const std = @import("std");
const f = @import("sme-render-causal-fixture");
const rt = f.rt;
const w = rt.render_causal_witness;
const cw = rt.control_frontier_witness;
const sw = rt.stream_acceptance_witness;
const t = std.testing;
const a = t.allocator;
const interval: u64 = 26260828;
const reads_per_gate = 65; // one frontier then the 64 distinct acquires
const end_rank: i32 = f.calls * reads_per_gate;

/// The driver has only setup/source requests and eligibility constraints. It
/// cannot address expected PCM, admissions, dispositions, receipts or terminals.
const Driving = struct {
    setup: f.Setup,
    release_after: [3]i32, // actual stream-head release, slot A, slot B, FIFO
    batches: [2]f.Batch,
    source_hash: [32]u8,
    pub fn validate(self: Driving) !void {
        var previous: i32 = -1;
        for (self.release_after) |rank| {
            if (rank < previous or rank >= end_rank) return error.ImpossibleEligibility;
            previous = rank;
        }
        if (self.batches[0].slot >= self.batches[1].slot) return error.ImpossibleEligibility;
        if (self.setup.prelude_frames != 32 and self.setup.prelude_frames != 1024) return error.UnsupportedCut;
    }
};
const Evidence = struct {
    events: [w.slot_capacity]w.Event = undefined,
    count: usize = 0,
    terminal: w.Terminal = undefined,
    binding: w.Manifest = undefined,
    control: [16]cw.Event = undefined,
    control_count: usize = 0,
    control_terminal: cw.Terminal = undefined,
    acceptance: [8]sw.Event = undefined,
    acceptance_count: usize = 0,
    acceptance_terminal: sw.Terminal = undefined,
    batches: [2]f.Batch = undefined,
    source_hash: [32]u8 = undefined,
    worker_job: u64 = 0,
};
const Outputs = struct {
    pcm: [f.samples]f32 = undefined,
    schedules: [2]?rt.ScheduleResult = .{ null, null },
    group_terminal: ?rt.music_group.Terminal = null,
    stream_fault: ?rt.StreamFault = null,
    visibility_error: bool = false,
    cleanup: f.Cleanup = undefined,
    // Genuine run-local measurements, never overwritten or equality-normalized.
    elapsed_ns: u64 = 0,
    source_reads: usize = 0,
    source_bytes: usize = 0,
};
const Capture = struct { evidence: Evidence = .{}, outputs: Outputs = .{} };

const Attached = struct {
    render: *w.Bridge,
    control: *cw.Bridge,
    acceptance: *sw.Bridge,
    render_session: w.Session,
    control_session: cw.Session,
    acceptance_session: sw.Session,
    fn init(run: *f.Fixture) !Attached {
        const rb = try a.create(w.Bridge);
        errdefer a.destroy(rb);
        rb.* = .{};
        const cb = try a.create(cw.Bridge);
        errdefer a.destroy(cb);
        cb.* = .{};
        const sb = try a.create(sw.Bridge);
        errdefer a.destroy(sb);
        sb.* = .{};
        const cs = try run.control.attachControlFrontierWitness(cb, interval);
        const ss = try run.control.attachStreamAcceptanceWitness(sb, interval);
        const q = try run.renderer.acquireDeviceQuiescence();
        defer run.renderer.releaseDeviceQuiescence(q) catch unreachable;
        const rs = try run.renderer.attachRenderCausalWitness(rb, q, interval);
        return .{ .render = rb, .control = cb, .acceptance = sb, .render_session = rs, .control_session = cs, .acceptance_session = ss };
    }
    fn close(self: *Attached, run: *f.Fixture, evidence: *Evidence) !void {
        const q = try run.renderer.acquireDeviceQuiescence();
        defer run.renderer.releaseDeviceQuiescence(q) catch unreachable;
        try run.renderer.closeRenderCausalWitness(q, self.render_session);
        try run.control.closeControlFrontierWitness(self.control_session);
        try run.control.closeStreamAcceptanceWitness(self.acceptance_session);
        while (try self.render.pop(self.render_session)) |event| {
            if (evidence.count == evidence.events.len) return error.EvidenceCapacity;
            evidence.events[evidence.count] = event;
            evidence.count += 1;
        }
        while (try self.control.pop(self.control_session)) |event| {
            if (evidence.control_count == evidence.control.len) return error.EvidenceCapacity;
            evidence.control[evidence.control_count] = event;
            evidence.control_count += 1;
        }
        while (try self.acceptance.pop(self.acceptance_session)) |event| {
            if (evidence.acceptance_count == evidence.acceptance.len) return error.EvidenceCapacity;
            evidence.acceptance[evidence.acceptance_count] = event;
            evidence.acceptance_count += 1;
        }
        evidence.terminal = (try self.render.terminal(self.render_session)).?;
        evidence.control_terminal = (try self.control.terminal(self.control_session)).?;
        evidence.acceptance_terminal = (try self.acceptance.terminal(self.acceptance_session)).?;
        try run.renderer.detachRenderCausalWitness(q, self.render_session);
        try run.control.detachControlFrontierWitness(self.control_session);
        try run.control.detachStreamAcceptanceWitness(self.acceptance_session);
        a.destroy(self.render);
        a.destroy(self.control);
        a.destroy(self.acceptance);
    }
};

/// Bounded offline barriers only. Each original operational load/store still
/// executes once in the production engine. Timeouts release ALL waiters before
/// join/teardown; production code has no waits or harness dependencies.
const Interleave = struct {
    run: *f.Fixture,
    releases: ?[3]i32,
    rank: std.atomic.Value(i32) = .init(-2),
    released: std.atomic.Value(u32) = .init(0),
    ready: std.atomic.Value(bool) = .init(false),
    abort: std.atomic.Value(bool) = .init(false),
    timed_out: std.atomic.Value(bool) = .init(false),
    done: std.atomic.Value(bool) = .init(false),
    failure: ?anyerror = null,
    render_gate: usize = 0,
    output: []f32,
    render_failure: ?anyerror = null,
    batches: [2]f.Batch,
    expected_batches: ?*const [2]f.Batch = null,
    fn wait(self: *Interleave, comptime field: []const u8, target: anytype) bool {
        const start = std.Io.Clock.awake.now(t.io);
        while (@field(self, field).load(.acquire) < target) {
            if (self.abort.load(.acquire)) return false;
            if (start.durationTo(std.Io.Clock.awake.now(t.io)).nanoseconds > 5 * std.time.ns_per_s) {
                self.timed_out.store(true, .release);
                self.abort.store(true, .release);
                return false;
            }
            std.atomic.spinLoopHint();
        }
        return true;
    }
    fn waitReady(self: *Interleave) !void {
        const start = std.Io.Clock.awake.now(t.io);
        while (!self.ready.load(.acquire)) {
            if (self.done.load(.acquire)) return self.failure orelse error.MissingPublication;
            if (start.durationTo(std.Io.Clock.awake.now(t.io)).nanoseconds > 5 * std.time.ns_per_s) {
                self.abort.store(true, .release);
                return error.InterleaveTimeout;
            }
            std.atomic.spinLoopHint();
        }
    }
    fn beforeRelease(self: *Interleave, operation: usize) void {
        if (operation == 0) self.ready.store(true, .release);
        const target = if (self.releases) |release| release[operation] else -1;
        _ = self.wait("rank", target);
    }
    fn afterRelease(self: *Interleave, operation: usize) void {
        self.released.store(@intCast(operation + 1), .release);
    }
    fn reach(self: *Interleave, rank: i32) void {
        self.rank.store(rank, .release);
        const releases = self.releases orelse return;
        var count: u32 = 0;
        for (releases) |release| if (release <= rank) {
            count += 1;
        };
        _ = self.wait("released", count);
    }
    fn streamHook(raw: *anyopaque, stage: f.streaming.stream.PublicationStage, _: u64) void {
        const self: *Interleave = @ptrCast(@alignCast(raw));
        switch (stage) {
            .before_publication_release => self.beforeRelease(0),
            .after_publication_release => self.afterRelease(0),
            .before_frontier => if (self.releases != null and self.render_gate == 0) self.reach(-1),
            .after_frontier => if (self.releases != null) self.reach(@intCast(self.render_gate * reads_per_gate)),
        }
    }
    fn schedulePublish(raw: *anyopaque, stage: rt.scheduler.PublicationStage, handle: rt.scheduler.Handle) void {
        const self: *Interleave = @ptrCast(@alignCast(raw));
        const index: usize = if (std.meta.eql(handle, self.run.blocks[0])) 0 else if (std.meta.eql(handle, self.run.blocks[1])) 1 else {
            self.abort.store(true, .release);
            return;
        };
        if (stage == .before_release) {
            // Control still exclusively owns this immutable payload here.
            const block = &self.run.control.scheduled.slots[handle.index].block;
            self.batches[index].sequence = block.commands[0].sequence;
            self.batches[index].hash = block.content_hash;
            if (self.expected_batches) |expected| {
                if (!same([32]u8, expected[index].hash, block.content_hash) or expected[index].sequence != block.commands[0].sequence) {
                    self.failure = error.CanonicalBatchMismatch;
                    self.abort.store(true, .release);
                }
            }
            self.beforeRelease(index + 1);
        } else self.afterRelease(index + 1);
    }
    fn scanHook(raw: *anyopaque, stage: rt.scheduler.GateStage) void {
        const self: *Interleave = @ptrCast(@alignCast(raw));
        if (stage != .after_acquire_scan) return;
        self.reach(@intCast(self.render_gate * reads_per_gate + 1 + self.run.control.scheduled.test_scan_index));
    }
    fn produce(self: *Interleave) void {
        self.run.pump() catch |err| {
            self.failure = err;
        };
        self.done.store(true, .release);
    }
    fn renderCut(self: *Interleave) void {
        self.waitReady() catch |err| {
            self.render_failure = err;
            self.abort.store(true, .release);
            return;
        };
        // Control remains on the MusicRuntime's constructing owner thread.
        // Only Render runs here, matching the production ownership contract.
        if (self.releases == null) self.rank.store(-1, .release);
        for (0..f.calls) |i| {
            self.render_gate = i;
            self.run.renderer.render(self.output[i * f.quantum * 2 ..][0 .. f.quantum * 2], f.quantum, 2);
        }
        self.rank.store(end_rank, .release);
    }
};

fn execute(setup: f.Setup, release: ?[3]i32, input: ?*const Driving) !*Capture {
    const run = try f.Fixture.create(setup);
    var finished = false;
    defer if (!finished) {
        _ = run.finish() catch unreachable;
    };
    if (input) |drive| {
        try drive.validate();
        try t.expectEqualSlices(u8, &drive.source_hash, &run.index.encoded_hash);
        for (drive.batches, run.batches) |old, fresh| {
            try t.expectEqual(old.slot, fresh.slot);
            try t.expectEqual(old.generation, fresh.generation);
            try t.expectEqual(old.id, fresh.id);
            try t.expectEqualSlices(u8, &old.prepared_hash, &fresh.prepared_hash);
            try t.expectEqualDeep(old.command, fresh.command);
        }
    }
    const result = try a.create(Capture);
    errdefer a.destroy(result);
    result.* = .{};
    result.evidence.source_hash = run.index.encoded_hash;
    result.evidence.worker_job = run.worker_job;
    result.outputs.elapsed_ns = run.worker_elapsed_ns;
    var attached = try Attached.init(run);
    result.evidence.binding = attached.render.manifest;
    var is_attached = true;
    defer if (is_attached) attached.close(run, &result.evidence) catch unreachable;
    var context: Interleave = .{ .run = run, .releases = release, .batches = run.batches, .output = &result.outputs.pcm, .expected_batches = if (input) |value| &value.batches else null };
    run.service.test_publication_hook = .{ .context = &context, .call = Interleave.streamHook };
    run.control.scheduled.test_publication_hook = .{ .context = &context, .call = Interleave.schedulePublish };
    if (release != null) run.control.scheduled.test_hook = .{ .context = &context, .call = Interleave.scanHook };
    const producer = try std.Thread.spawn(.{}, Interleave.renderCut, .{&context});
    var joined = false;
    defer if (!joined) {
        context.abort.store(true, .release);
        producer.join();
        run.service.test_publication_hook = null;
        run.control.scheduled.test_publication_hook = null;
        run.control.scheduled.test_hook = null;
    };
    const reads = run.source.reads;
    context.produce(); // MusicRuntime's actual original Control owner thread.
    producer.join();
    joined = true;
    run.service.test_publication_hook = null;
    run.control.scheduled.test_publication_hook = null;
    run.control.scheduled.test_hook = null;
    if (context.timed_out.load(.acquire)) return error.InterleaveTimeout;
    if (context.failure) |err| return err;
    if (context.render_failure) |err| return err;
    try t.expectEqual(@as(u32, 3), context.released.load(.acquire));
    try t.expectEqual(reads, run.source.reads);
    result.evidence.batches = context.batches;
    for (run.blocks, &result.outputs.schedules) |block, *out| out.* = try run.control.scheduleResult(block);
    result.outputs.group_terminal = try run.control.musicGroupTerminal(run.group);
    result.outputs.stream_fault = run.control.pollStreamFault();
    result.outputs.visibility_error = run.renderer.stream_visibility_error;
    result.outputs.source_reads = run.source.reads;
    result.outputs.source_bytes = run.source.bytes_read;
    try attached.close(run, &result.evidence);
    is_attached = false;
    result.outputs.cleanup = try run.finish();
    finished = true;
    return result;
}

fn reconstruct(input: *const Driving) !*Capture {
    // No expected-output argument, global, callback or retained owner pointer.
    return execute(input.setup, input.release_after, input);
}

fn require(value: bool) !void {
    if (!value) return error.InvalidEvidence;
}
fn same(comptime T: type, x: T, y: T) bool {
    return std.meta.eql(x, y);
}
fn sessionMatches(event: anytype, session: w.ControlSession) bool {
    return event.incarnation == session.incarnation and event.generation == session.generation and event.owner_identity == session.owner_identity and event.interval_id == session.interval_id;
}
const Cursor = struct {
    evidence: *const Evidence,
    index: usize = 0,
    fn next(self: *Cursor, kind: w.Kind) !*const w.Event {
        if (self.index >= self.evidence.count) return error.InvalidEvidence;
        const event = &self.evidence.events[self.index];
        self.index += 1;
        try require(event.sequence == self.index and event.incarnation == self.evidence.terminal.incarnation and event.generation == self.evidence.terminal.generation and std.meta.activeTag(event.payload) == kind);
        return event;
    }
};

/// Validate the finite operation set and producer joins before deriving actual
/// load eligibility. Expected DSP/receipt outcomes are not an input here.
fn derive(e: *const Evidence, setup: f.Setup) !Driving {
    const terminal = e.terminal;
    const m = terminal.manifest;
    try require(same(w.Manifest, m, e.binding));
    try require(!terminal.incomplete and terminal.failure == .none and !terminal.suppressed_work and terminal.refused_events == 0);
    try require(terminal.calls_opened == f.calls and terminal.calls_closed == f.calls and terminal.events_published == e.count and terminal.events_attempted == e.count);
    // This public lower-level setup has no bank load: the genuine music bank
    // handle incarnation is zero. Exact live-owner/session bindings still apply.
    try require(m.interval_id == interval and m.renderer_identity != 0 and m.music_handle_incarnation == 0 and m.music_context == 1 and m.sample_rate == 48_000 and m.channels == 2 and m.transport_epoch == 1 and m.asset_generation == 1);
    for (e.batches, 0..) |batch, i| {
        try require(batch.command.token.plan_id.value() == i + 2 and batch.command.phase_order == 0 and batch.command.token.phase_id.value() == 1 and batch.command.execute_frame == m.initial_frame);
    }
    try require(m.initial_frame == setup.prelude_frames and m.initial_gate == setup.prelude_frames / f.quantum and m.initial_call_sequence == m.initial_gate * 2);
    try require(terminal.final_frame == m.initial_frame + f.calls * f.quantum and terminal.final_call_sequence == m.initial_call_sequence + f.calls * 2 and terminal.final_gate == m.initial_gate + f.calls);
    try require(sessionMatches(e.control_terminal, m.control_frontier) and sessionMatches(e.acceptance_terminal, m.stream_acceptance));
    try require(!e.control_terminal.incomplete and !e.acceptance_terminal.incomplete and e.control_terminal.ticks_opened == 1 and e.control_terminal.ticks_closed == 1 and e.control_terminal.ticks_failed == 0 and e.control_terminal.planning_queries == 0 and e.acceptance_terminal.ticks_opened == 1 and e.acceptance_terminal.ticks_closed == 1 and e.acceptance_terminal.ticks_failed == 0);
    try require(e.control_terminal.events_published == e.control_count and e.acceptance_terminal.events_published == e.acceptance_count);
    try require(e.control_count == 4 and e.acceptance_count == 5);
    const tick = e.control[0].tick_serial;
    const control_tick = e.control[0].control_tick;
    try require(tick != 0 and control_tick != 0);
    try require(e.control_terminal.failure == .none and e.control_terminal.dropped_events == 0 and e.control_terminal.events_attempted == e.control_count and e.control_terminal.last_tick_serial == tick and e.control_terminal.last_control_tick == control_tick and e.control_terminal.last_query_ordinal == 0 and e.control_terminal.last_outcome == .success and e.control_terminal.last_error_code == 0 and e.control_terminal.last_exit_phase == .publish);
    try require(e.acceptance_terminal.failure == .none and e.acceptance_terminal.dropped_events == 0 and e.acceptance_terminal.events_attempted == e.acceptance_count and e.acceptance_terminal.last_tick_serial == tick and e.acceptance_terminal.last_control_tick == control_tick and e.acceptance_terminal.last_attempt_ordinal == 3 and e.acceptance_terminal.operation_attempts == 3 and e.acceptance_terminal.last_outcome == .success and e.acceptance_terminal.last_error_code == 0 and e.acceptance_terminal.last_exit_phase == .publish);
    const control_kinds = [_]cw.Kind{ .tick_open, .collect_frame, .accept_frame, .tick_close };
    const control_phases = [_]cw.Phase{ .collect, .collect, .accept, .publish };
    for (e.control[0..e.control_count], 0..) |event, i| {
        const expected: cw.Event = .{
            .incarnation = m.control_frontier.incarnation,
            .generation = m.control_frontier.generation,
            .owner_identity = m.control_frontier.owner_identity,
            .interval_id = interval,
            .sequence = i + 1,
            .kind = control_kinds[i],
            .phase = control_phases[i],
            .tick_serial = tick,
            .control_tick = control_tick,
            .frame = if (i == 1 or i == 2) m.initial_frame else 0,
            .outcome = if (i == 3) .success else .none,
            .exit_phase = if (i == 3) .publish else .idle,
        };
        try require(same(cw.Event, event, expected));
    }
    const acceptance_kinds = [_]sw.Kind{ .tick_open, .visibility_poll, .acceptance, .acceptance, .tick_close };
    const acceptance_phases = [_]sw.Phase{ .collect, .accept, .accept, .accept, .publish };
    for (e.acceptance[0..e.acceptance_count], 0..) |event, i| {
        try require(event.kind == acceptance_kinds[i] and event.phase == acceptance_phases[i] and event.control_tick == control_tick);
        var expected: sw.Event = .{
            .incarnation = m.stream_acceptance.incarnation,
            .generation = m.stream_acceptance.generation,
            .owner_identity = m.stream_acceptance.owner_identity,
            .interval_id = interval,
            .sequence = i + 1,
            .kind = acceptance_kinds[i],
            .phase = acceptance_phases[i],
            .tick_serial = tick,
            .control_tick = control_tick,
            .attempt_ordinal = if (i == 4) 3 else i,
            .outcome = if (i == 4) .success else .none,
            .exit_phase = if (i == 4) .publish else .idle,
        };
        if (i >= 1 and i <= 3) expected.position = .{ .accepted_control_frame = m.initial_frame, .control_tick = control_tick, .input_order = if (i == 3) 1 else 0 };
        if (i == 1) expected.visibility = .{ .tail = 1, .read = 1 };
        if (i == 2 or i == 3) {
            const value = event.acceptance orelse return error.InvalidEvidence;
            try require(same(@TypeOf(value.position), value.position, expected.position) and event.batch_id == value.batch_id);
            expected.acceptance = value;
            expected.batch_id = value.batch_id;
            if (i == 3) {
                try require(value.batch_id == e.acceptance[2].batch_id + 1);
                const empty: sw.observation.Acceptance = .{ .position = expected.position, .batch_id = value.batch_id, .runtime_attached = true, .job_slots = f.streaming.release_profile.job_capacity, .scanned = f.streaming.release_profile.job_capacity, .outcome = .no_completion };
                try require(same(sw.observation.Acceptance, value, empty));
            }
        }
        try require(same(sw.Event, event, expected));
    }
    var publication: ?f.streaming.visibility.Descriptor = null;
    var accepted_jobs: usize = 0;
    var empty_jobs: usize = 0;
    var attempt_ordinal: u64 = 0;
    for (e.acceptance[0..e.acceptance_count], 0..) |event, i| {
        try require(event.sequence == i + 1 and sessionMatches(event, m.stream_acceptance) and event.tick_serial == tick);
        if (event.kind == .acceptance or event.kind == .visibility_poll) {
            attempt_ordinal += 1;
            try require(event.attempt_ordinal == attempt_ordinal);
        }
        if (event.acceptance) |value| {
            try require(value.representation_complete and value.runtime_attached and !value.replay_mode and value.scanned == value.job_slots);
            if (value.outcome == .accepted) {
                accepted_jobs += 1;
                const selected = value.selected orelse return error.InvalidEvidence;
                const actual = value.actual_worker orelse return error.InvalidEvidence;
                const accepted = value.accepted orelse return error.InvalidEvidence;
                const descriptor = value.publication orelse return error.InvalidEvidence;
                var completed_count: usize = 0;
                for (value.states[0..value.scanned]) |state| {
                    if (state == .completed) completed_count += 1 else try require(state == .free);
                }
                try require(completed_count == 1);
                try require(value.states[selected.slot] == .completed and selected.descriptor.job == e.worker_job and actual.job == e.worker_job and descriptor.worker_job == e.worker_job);
                try require(actual.state == .ready and !accepted.stale and same(@TypeOf(actual), actual, accepted.input.payload.worker));
                try require(value.effects.job_released and value.effects.pcm_published and value.effects.publication_published);
                try require(descriptor.publication_ordinal == 2 and descriptor.prefix_start == 1024 and descriptor.prefix_end == 2048 and descriptor.target_cursor == 1024 and descriptor.channels == 2 and descriptor.asset == 11 and descriptor.asset_generation == 1 and descriptor.transport_epoch == 1);
                try require(same([32]u8, descriptor.pcm_hash, actual.content_hash) and same([32]u8, descriptor.job_descriptor_hash, actual.job_descriptor_hash));
                publication = descriptor;
            } else if (value.outcome == .no_completion) {
                empty_jobs += 1;
                try require(value.selected == null and value.accepted == null);
            } else return error.UnsupportedCut;
        }
    }
    try require(accepted_jobs == 1 and empty_jobs == 1 and publication != null);
    const descriptor = publication.?;
    const canonical = f.streaming.visibility.encode(descriptor);
    var descriptor_hash: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(&canonical, &descriptor_hash, .{});
    var lower: [3]i32 = @splat(-1);
    var upper: [3]i32 = @splat(end_rank);
    var seen: [2]bool = @splat(false);
    var past_queue: [2]bool = @splat(false);
    var last_frontier: u64 = 1;
    var publication_read: u64 = 1;
    var cursor: Cursor = .{ .evidence = e };
    for (0..f.calls) |call| {
        const frame = m.initial_frame + call * f.quantum;
        const gate = m.initial_gate + call + 1;
        const sequence = m.initial_call_sequence + call * 2 + 1;
        const begin = try cursor.next(.call_begin);
        try require(begin.render_call_sequence == sequence and begin.frame == frame and begin.gate == gate - 1 and begin.payload.call_begin.valid and begin.payload.call_begin.requested_frames == f.quantum and begin.payload.call_begin.channels == 2);
        const opening = try cursor.next(.gate_begin);
        try require(opening.gate == gate and opening.frame == frame and opening.render_call_sequence == sequence and opening.payload.gate_begin == .live);
        const frontier = try cursor.next(.frontier);
        const value = frontier.payload.frontier.value;
        try require(frontier.gate == gate and frontier.frame == frame and frontier.render_call_sequence == sequence and value >= last_frontier and value <= 2);
        const rank: i32 = @intCast(call * reads_per_gate);
        if (value == 1) lower[0] = rank else upper[0] = @min(upper[0], rank);
        last_frontier = value;
        var order: u32 = 0;
        while (true) {
            const attempt_event = try cursor.next(.stream_attempt);
            const attempt = attempt_event.payload.stream_attempt;
            try require(attempt_event.render_call_sequence == sequence and attempt_event.gate == gate and attempt_event.frame == frame and attempt_event.gate_order == order and attempt.gate == gate and attempt.frame == frame and attempt.order == order and attempt.frontier == value and attempt.read == publication_read);
            if (publication_read >= value) {
                try require(attempt.result == .empty and attempt.head == null and attempt.descriptor == null and attempt.generation == null and attempt.visible_produced == null and attempt.produced == null and attempt.stopped == null and attempt.disposition == null and same([32]u8, attempt.content_hash, @splat(0)) and !attempt.effects.visible_advanced and !attempt.effects.read_advanced and attempt.error_code == 0);
                break;
            }
            try require(publication_read == 1 and attempt.head != null and attempt.head.? == 2 and attempt.descriptor != null and same(f.streaming.visibility.Descriptor, attempt.descriptor.?, descriptor));
            try require(same([32]u8, attempt.content_hash, descriptor_hash) and attempt.generation == descriptor.stream_generation and attempt.visible_produced == descriptor.prefix_start and attempt.produced == descriptor.prefix_end and attempt.stopped != null);
            try require(attempt.error_code == 0 and attempt.effects.visible_advanced and attempt.effects.read_advanced);
            // These are comparison-only results. They never choose release rank.
            try require(attempt.disposition != null and ((attempt.result == .admitted and attempt.disposition.? == .admitted and !attempt.stopped.?) or (attempt.result == .rejected and attempt.disposition.? == .rejected and attempt.stopped.?)));
            publication_read += 1;
            order += 1;
        }
        for (0..16) |chunk_index| {
            const event = try cursor.next(.scan_chunk);
            const chunk = event.payload.scan_chunk;
            try require(event.render_call_sequence == sequence and event.gate == gate and event.frame == frame and chunk.gate == gate and chunk.frame == frame);
            for (chunk.reads, 0..) |read, offset| {
                const slot = chunk_index * 4 + offset;
                try require(read.slot_index == slot);
                const block: ?usize = if (slot == e.batches[0].slot) 0 else if (slot == e.batches[1].slot) 1 else null;
                if (block) |b| {
                    const actual = e.batches[b];
                    const slot_rank = rank + 1 + @as(i32, @intCast(slot));
                    switch (read.state) {
                        .queued => {
                            try require(!past_queue[b]);
                            lower[b + 1] = slot_rank;
                        },
                        .published => {
                            try require(!seen[b] and !past_queue[b]);
                            seen[b] = true;
                            past_queue[b] = true;
                            upper[b + 1] = @min(upper[b + 1], slot_rank);
                            try require(read.generation == actual.generation);
                            try require(read.batch_id == actual.id);
                            try require(same([32]u8, read.content_hash, actual.hash));
                            try require(read.command_count == 1);
                            try require(read.first_command_id == actual.command.command_id);
                            try require(read.first_execute_frame == actual.command.execute_frame);
                            try require(read.first_group_id == actual.command.group_id);
                            try require(read.first_phase_order == actual.command.phase_order);
                            try require(read.first_sequence == actual.sequence);
                            try require(read.admission_disposition != null and read.admission_order == order);
                            order += 1;
                        },
                        .terminal => {
                            // Independent plans cannot retire another block
                            // through the uncaptured cancellation-state scan.
                            try require(seen[b]);
                            past_queue[b] = true;
                            upper[b + 1] = @min(upper[b + 1], slot_rank);
                        },
                        else => return error.UnsupportedCut,
                    }
                } else try require(read.state == .free);
                if (read.state != .published) {
                    var empty: w.scheduler_observation.SlotRead = .{};
                    empty.slot_index = read.slot_index;
                    empty.state = read.state;
                    try require(same(w.scheduler_observation.SlotRead, empty, read));
                }
            }
        }
        const close_gate = try cursor.next(.gate_end);
        try require(close_gate.gate == gate and close_gate.frame == frame and close_gate.render_call_sequence == sequence and close_gate.payload.gate_end == frame + f.quantum);
        const close_call = try cursor.next(.call_end);
        try require(close_call.gate == gate and close_call.frame == frame + f.quantum and close_call.render_call_sequence == sequence and close_call.payload.call_end.frame_end == frame + f.quantum and close_call.payload.call_end.completed and close_call.payload.call_end.error_code == 0);
    }
    try require(cursor.index == e.count);
    // A real single Control tick publishes visibility then A then B. Combine
    // lower constraints in that FIFO, rejecting cycles rather than reordering.
    for (1..3) |i| lower[i] = @max(lower[i], lower[i - 1]);
    for (lower, upper) |lo, hi| if (lo >= hi) return error.ImpossibleEligibility;
    const result: Driving = .{ .setup = setup, .release_after = lower, .batches = e.batches, .source_hash = e.source_hash };
    try result.validate();
    return result;
}

fn compare(expected: *const Capture, actual: *const Capture) !void {
    // Session identities have a verified fresh-owner bijection, not equality.
    const x = &expected.evidence;
    const y = &actual.evidence;
    if (x.terminal.manifest.renderer_identity == y.terminal.manifest.renderer_identity or x.terminal.incarnation == y.terminal.incarnation) return error.OutputMismatch;
    if (x.count != y.count or x.control_count != y.control_count or x.acceptance_count != y.acceptance_count) return error.OutputMismatch;
    for (x.events[0..x.count], y.events[0..y.count]) |old, new| {
        if (old.sequence != new.sequence or old.render_call_sequence != new.render_call_sequence or old.gate != new.gate or old.frame != new.frame or old.gate_order != new.gate_order or !same(w.Payload, old.payload, new.payload)) return error.OutputMismatch;
    }
    for (x.control[0..x.control_count], y.control[0..y.control_count]) |old, new| {
        inline for (std.meta.fields(cw.Event)) |field| {
            if (comptime !std.mem.eql(u8, field.name, "incarnation") and !std.mem.eql(u8, field.name, "generation") and !std.mem.eql(u8, field.name, "owner_identity")) {
                if (!same(field.type, @field(old, field.name), @field(new, field.name))) return error.OutputMismatch;
            }
        }
    }
    for (x.acceptance[0..x.acceptance_count], y.acceptance[0..y.acceptance_count]) |old, new| {
        inline for (std.meta.fields(sw.Event)) |field| {
            if (comptime !std.mem.eql(u8, field.name, "incarnation") and !std.mem.eql(u8, field.name, "generation") and !std.mem.eql(u8, field.name, "owner_identity")) {
                if (!same(field.type, @field(old, field.name), @field(new, field.name))) return error.OutputMismatch;
            }
        }
    }
    for (expected.outputs.schedules, actual.outputs.schedules) |old, new| {
        if ((old == null) != (new == null)) return error.OutputMismatch;
        if (old) |o| {
            const n = new.?;
            if (o.count != n.count or o.disposition != n.disposition or !same(@TypeOf(o.admission), o.admission, n.admission) or !same(@TypeOf(o.cancellation), o.cancellation, n.cancellation)) return error.OutputMismatch;
            for (o.receipts[0..o.count], n.receipts[0..n.count]) |p, q| if (!same(@TypeOf(p), p, q)) return error.OutputMismatch;
        }
    }
    if (!pcmBitsEqual(&expected.outputs.pcm, &actual.outputs.pcm) or !same(@TypeOf(expected.outputs.group_terminal), expected.outputs.group_terminal, actual.outputs.group_terminal) or !same(@TypeOf(expected.outputs.stream_fault), expected.outputs.stream_fault, actual.outputs.stream_fault) or expected.outputs.visibility_error != actual.outputs.visibility_error or !same(f.Cleanup, expected.outputs.cleanup, actual.outputs.cleanup)) return error.OutputMismatch;
}

fn pcmBitsEqual(expected: []const f32, actual: []const f32) bool {
    // Same-process representation comparison preserves the existing PCM proof's
    // exact-bit policy, including signed zero and every NaN sign/payload. This
    // does not serialize samples or change its versioned f32LE wire encoding.
    return std.mem.eql(u8, std.mem.sliceAsBytes(expected), std.mem.sliceAsBytes(actual));
}

fn nonzero(pcm: []const f32) bool {
    for (pcm) |value| if (value != 0) return true;
    return false;
}
fn roundTrip(setup: f.Setup, releases: ?[3]i32) !*Capture {
    const original = try execute(setup, releases, null);
    errdefer a.destroy(original);
    const inputs = try derive(&original.evidence, setup);
    const fresh = try reconstruct(&inputs);
    defer a.destroy(fresh);
    _ = try derive(&fresh.evidence, setup);
    try compare(original, fresh);
    return original;
}

test "public lower-level setup Opus cut reconstructs actual partial FIFO publication and nonzero PCM on a fresh owner" {
    const original = try roundTrip(.{}, .{ 2, 2, 2 });
    defer a.destroy(original);
    try t.expect(nonzero(&original.outputs.pcm));
    try t.expect(original.outputs.source_reads > 0 and original.outputs.source_bytes > 0);
    const first = original.outputs.schedules[0].?;
    const second = original.outputs.schedules[1].?;
    try t.expectEqual(.late, first.admission.?.disposition);
    try t.expectEqual(.admitted, second.admission.?.disposition);
    try t.expectEqual(rt.scheduler.trace.Reason.late, first.receipts[0].reason);
    try t.expectEqual(rt.scheduler.trace.Reason.none, second.receipts[0].reason);
    try t.expect(second.admission.?.frame < first.admission.?.frame);
    var counterfactual = try derive(&original.evidence, .{});
    counterfactual.release_after = .{ -1, -1, 65 }; // A early, B late: ignore captured eligibility
    const changed = try reconstruct(&counterfactual);
    defer a.destroy(changed);
    try t.expect(nonzero(&changed.outputs.pcm));
    try t.expect(!std.mem.eql(f32, &original.outputs.pcm, &changed.outputs.pcm));
    try t.expectError(error.OutputMismatch, compare(original, changed));
}

test "independent plans reconstruct delayed publication across internally late plan retirement" {
    // This exact release pattern is ambiguous with a shared two-phase plan:
    // its cancellation scanner can consume B outside acquirePublished. The
    // supported independent-plan requests remove that hidden dependency.
    const actual = try roundTrip(.{}, .{ -1, 3, 130 });
    defer a.destroy(actual);
    try t.expect(nonzero(&actual.outputs.pcm));
    try t.expectEqual(rt.scheduler.trace.Reason.late, actual.outputs.schedules[0].?.receipts[0].reason);
    try t.expectEqual(rt.scheduler.trace.Reason.late, actual.outputs.schedules[1].?.receipts[0].reason);
    try t.expect(actual.outputs.schedules[0].?.admission.?.frame < actual.outputs.schedules[1].?.admission.?.frame);
}

test "live stream frontier before and after exhausted prefix reconstruct real Opus audio versus original starvation fault" {
    const setup: f.Setup = .{ .prelude_frames = 1024 };
    const before = try roundTrip(setup, .{ -1, -1, -1 });
    defer a.destroy(before);
    const after = try execute(setup, .{ 0, 0, 0 }, null);
    defer a.destroy(after);
    const input = try derive(&after.evidence, setup);
    const fresh = try reconstruct(&input);
    defer a.destroy(fresh);
    _ = try derive(&fresh.evidence, setup);
    try compare(after, fresh);
    try t.expect(nonzero(&before.outputs.pcm));
    try t.expect(!std.mem.eql(f32, &before.outputs.pcm, &after.outputs.pcm));
    try t.expect(before.outputs.stream_fault == null and after.outputs.stream_fault != null);
    try t.expect(after.outputs.group_terminal != null);
    // Mutate only the sign bit of an actually rendered zero, never substitute
    // synthetic PCM for the original starvation output or its fresh replay.
    const zero_index = for (after.outputs.pcm, 0..) |sample, index| {
        if (sample == 0) break index;
    } else return error.MissingZeroSample;
    const zero_bits: u32 = @bitCast(after.outputs.pcm[zero_index]);
    after.outputs.pcm[zero_index] = @bitCast(zero_bits ^ 0x80000000);
    try t.expectEqual(@as(f32, 0), after.outputs.pcm[zero_index]);
    try t.expectError(error.OutputMismatch, compare(after, fresh));
    after.outputs.pcm[zero_index] = @bitCast(zero_bits);
    try compare(after, fresh);
}

test "bounded unblocked Render trials reconstruct every actually captured overlap without outcome filtering" {
    for (0..4) |trial| {
        const actual = try roundTrip(.{}, null);
        defer a.destroy(actual);
        const inputs = try derive(&actual.evidence, .{});
        std.debug.print("render-causal unblocked trial {d}: actual release constraints {any}; {d} captured events; nonzero Opus={any}\n", .{ trial, inputs.release_after, actual.evidence.count, nonzero(&actual.outputs.pcm) });
        try t.expect(nonzero(&actual.outputs.pcm));
    }
}

fn findEvent(e: *const Evidence, kind: w.Kind) !usize {
    for (e.events[0..e.count], 0..) |event, i| if (std.meta.activeTag(event.payload) == kind) return i;
    return error.MissingTestEvidence;
}
fn renumber(e: *Evidence) void {
    for (e.events[0..e.count], 0..) |*event, i| event.sequence = i + 1;
    e.terminal.events_attempted = e.count;
    e.terminal.events_published = e.count;
}
fn removeEvent(e: *Evidence, at: usize) void {
    std.mem.copyForwards(w.Event, e.events[at .. e.count - 1], e.events[at + 1 .. e.count]);
    e.count -= 1;
    renumber(e);
}
fn insertEvent(e: *Evidence, at: usize, event: w.Event) void {
    std.mem.copyBackwards(w.Event, e.events[at + 1 .. e.count + 1], e.events[at..e.count]);
    e.events[at] = event;
    e.count += 1;
    renumber(e);
}

test "causal input validation refuses missing duplicate reordered tampered and impossible read evidence" {
    const original = try execute(.{}, .{ 2, 2, 2 }, null);
    defer a.destroy(original);
    _ = try derive(&original.evidence, .{});
    const bad = try a.create(Evidence);
    defer a.destroy(bad);
    const first_scan = try findEvent(&original.evidence, .scan_chunk);
    const frontier = try findEvent(&original.evidence, .frontier);
    const attempt = try findEvent(&original.evidence, .stream_attempt);
    const endpoint = try findEvent(&original.evidence, .call_end);
    const published_slot: usize = original.evidence.batches[1].slot % 4;
    // Repair envelope counts/sequences after structural mutations so these
    // exercise the parser's exact read coverage, not only its outer counter.
    bad.* = original.evidence;
    removeEvent(bad, first_scan);
    try t.expectError(error.InvalidEvidence, derive(bad, .{}));
    bad.* = original.evidence;
    insertEvent(bad, first_scan, bad.events[first_scan]);
    try t.expectError(error.InvalidEvidence, derive(bad, .{}));
    bad.* = original.evidence;
    std.mem.swap(w.Event, &bad.events[first_scan], &bad.events[first_scan + 1]);
    renumber(bad);
    try t.expectError(error.InvalidEvidence, derive(bad, .{}));
    for ([_]usize{ frontier, attempt, endpoint }) |missing| {
        bad.* = original.evidence;
        removeEvent(bad, missing);
        try t.expectError(error.InvalidEvidence, derive(bad, .{}));
    }
    bad.* = original.evidence;
    bad.events[first_scan].payload.scan_chunk.reads[0].slot_index += 1;
    try t.expectError(error.InvalidEvidence, derive(bad, .{}));
    bad.* = original.evidence;
    bad.events[first_scan].sequence += 1;
    try t.expectError(error.InvalidEvidence, derive(bad, .{}));
    bad.* = original.evidence;
    bad.events[first_scan].render_call_sequence += 2;
    try t.expectError(error.InvalidEvidence, derive(bad, .{}));
    bad.* = original.evidence;
    bad.events[first_scan].payload.scan_chunk.reads[published_slot].generation += 1;
    try t.expectError(error.InvalidEvidence, derive(bad, .{}));
    bad.* = original.evidence;
    bad.events[first_scan].payload.scan_chunk.reads[published_slot].batch_id += 1;
    try t.expectError(error.InvalidEvidence, derive(bad, .{}));
    bad.* = original.evidence;
    bad.events[first_scan].payload.scan_chunk.reads[published_slot].content_hash[0] ^= 1;
    try t.expectError(error.InvalidEvidence, derive(bad, .{}));
    bad.* = original.evidence;
    bad.events[attempt].payload.stream_attempt.head = 2; // empty branch never loaded head
    try t.expectError(error.InvalidEvidence, derive(bad, .{}));
    bad.* = original.evidence;
    bad.events[attempt].payload.stream_attempt.content_hash[0] = 1;
    try t.expectError(error.InvalidEvidence, derive(bad, .{}));
    inline for (.{ "control", "acceptance" }) |producer_name| {
        // Removing either endpoint or the first semantic observation used to
        // pass a count-only check. Repair all sequence/accounting fields.
        const original_count = @field(original.evidence, producer_name ++ "_count");
        for ([_]usize{ 0, 1, original_count - 1 }) |removed| {
            bad.* = original.evidence;
            const events = &@field(bad, producer_name);
            std.mem.copyForwards(@TypeOf(events[0]), events[removed .. original_count - 1], events[removed + 1 .. original_count]);
            @field(bad, producer_name ++ "_count") -= 1;
            const count = @field(bad, producer_name ++ "_count");
            for (events[0..count], 0..) |*event, i| event.sequence = i + 1;
            @field(bad, producer_name ++ "_terminal").events_attempted = count;
            @field(bad, producer_name ++ "_terminal").events_published = count;
            try t.expectError(error.InvalidEvidence, derive(bad, .{}));
        }
        bad.* = original.evidence;
        const events = &@field(bad, producer_name);
        std.mem.swap(@TypeOf(events[0]), &events[0], &events[1]);
        for (events[0..original_count], 0..) |*event, i| event.sequence = i + 1;
        try t.expectError(error.InvalidEvidence, derive(bad, .{}));
    }
    bad.* = original.evidence;
    bad.acceptance[2].kind = .visibility_poll;
    try t.expectError(error.InvalidEvidence, derive(bad, .{}));
    bad.* = original.evidence;
    bad.acceptance[1].visibility.?.acknowledged = true;
    try t.expectError(error.InvalidEvidence, derive(bad, .{}));
    bad.* = original.evidence;
    bad.control_terminal.last_control_tick += 1;
    try t.expectError(error.InvalidEvidence, derive(bad, .{}));
    bad.* = original.evidence;
    bad.acceptance_terminal.operation_attempts += 1;
    try t.expectError(error.InvalidEvidence, derive(bad, .{}));
    bad.* = original.evidence;
    bad.events[frontier].payload.frontier.value = 3; // no third publication exists
    try t.expectError(error.InvalidEvidence, derive(bad, .{}));
    bad.* = original.evidence;
    bad.terminal.manifest.renderer_identity += 1;
    try t.expectError(error.InvalidEvidence, derive(bad, .{}));
    bad.* = original.evidence;
    bad.terminal.manifest.transport_epoch += 1;
    try t.expectError(error.InvalidEvidence, derive(bad, .{}));
    bad.* = original.evidence;
    bad.acceptance_terminal.owner_identity += 1;
    try t.expectError(error.InvalidEvidence, derive(bad, .{}));
    bad.* = original.evidence;
    bad.terminal.incomplete = true;
    try t.expectError(error.InvalidEvidence, derive(bad, .{}));
    bad.* = original.evidence;
    bad.terminal.failure = .queue_full;
    try t.expectError(error.InvalidEvidence, derive(bad, .{}));
    bad.* = original.evidence;
    insertEvent(bad, endpoint - 1, bad.events[1]); // extra actual gate unsupported
    try t.expectError(error.InvalidEvidence, derive(bad, .{}));
    var visible_attempt: ?usize = null;
    for (original.evidence.events[0..original.evidence.count], 0..) |event, i| {
        if (event.payload == .stream_attempt and event.payload.stream_attempt.descriptor != null) visible_attempt = i;
    }
    const visible = visible_attempt orelse return error.MissingTestEvidence;
    bad.* = original.evidence;
    bad.events[visible].payload.stream_attempt.descriptor.?.worker_job += 1;
    try t.expectError(error.InvalidEvidence, derive(bad, .{}));
    bad.* = original.evidence;
    bad.events[visible].payload.stream_attempt.descriptor.?.publication_ordinal += 1;
    try t.expectError(error.InvalidEvidence, derive(bad, .{}));
    bad.* = original.evidence;
    bad.events[visible].payload.stream_attempt.visible_produced = 1025;
    try t.expectError(error.InvalidEvidence, derive(bad, .{}));
    bad.* = original.evidence;
    bad.events[visible].payload.stream_attempt.produced = null;
    try t.expectError(error.InvalidEvidence, derive(bad, .{}));
    bad.* = original.evidence;
    bad.events[visible].payload.stream_attempt.head = 1;
    try t.expectError(error.InvalidEvidence, derive(bad, .{}));
    bad.* = original.evidence;
    var a_publication: ?w.scheduler_observation.SlotRead = null;
    for (bad.events[0..bad.count]) |*event| {
        if (event.payload == .scan_chunk and event.payload.scan_chunk.gate == bad.binding.initial_gate + 2) {
            for (&event.payload.scan_chunk.reads) |*read| if (read.slot_index == bad.batches[0].slot) {
                a_publication = read.*;
                read.* = .{ .slot_index = read.slot_index, .state = .terminal };
            };
        }
    }
    try t.expectError(error.InvalidEvidence, derive(bad, .{}));
    bad.* = original.evidence;
    // Keep a structurally valid queued -> published -> terminal history for A,
    // but move its first acquisition past B's mandatory FIFO publication.
    for (bad.events[0..bad.count]) |*event| {
        if (event.payload != .scan_chunk) continue;
        for (&event.payload.scan_chunk.reads) |*read| {
            if (read.slot_index != bad.batches[0].slot) continue;
            if (event.payload.scan_chunk.gate == bad.binding.initial_gate + 2) {
                read.* = .{ .slot_index = read.slot_index, .state = .queued };
            } else if (event.payload.scan_chunk.gate == bad.binding.initial_gate + 3) {
                read.* = a_publication.?;
                read.admission_order = 0;
            }
        }
    }
    try t.expectError(error.ImpossibleEligibility, derive(bad, .{}));
    var input = try derive(&original.evidence, .{});
    input.release_after = .{ 2, 1, 0 };
    try t.expectError(error.ImpossibleEligibility, input.validate());
    input = try derive(&original.evidence, .{});
    input.setup.prelude_frames = 64;
    try t.expectError(error.UnsupportedCut, input.validate());
}

test "expected outcomes are withheld from reconstruction and tampered receipt disposition or PCM fails only comparison" {
    // Comparator policy only: these special values are never engine inputs or
    // represented as captured PCM. Identical NaN bits must compare equal too.
    const bits = [_]u32{ 0x00000000, 0x80000000, 0x7f800000, 0xff800000, 0x7fc01234, 0xffa01234 };
    var reference: [bits.len]f32 = undefined;
    var identical: [bits.len]f32 = undefined;
    for (bits, &reference, &identical) |sample_bits, *left, *right| {
        left.* = @bitCast(sample_bits);
        right.* = @bitCast(sample_bits);
    }
    try t.expect(pcmBitsEqual(&reference, &identical));
    for ([_]usize{ 4, 5 }) |index| {
        for ([_]u32{ 1, 0x80000000 }) |mask| {
            var changed = reference;
            changed[index] = @bitCast(bits[index] ^ mask);
            try t.expect(!pcmBitsEqual(&reference, &changed));
        }
    }
    const original = try execute(.{}, .{ -1, -1, -1 }, null);
    defer a.destroy(original);
    const input = try derive(&original.evidence, .{});
    const saved = try a.create(Outputs);
    defer a.destroy(saved);
    saved.* = original.outputs;
    // The expected result is deliberately unavailable while the fresh engine
    // runs. No fixture/controller signature can reach this storage.
    original.outputs = .{};
    const fresh = try reconstruct(&input);
    defer a.destroy(fresh);
    original.outputs = saved.*;
    try compare(original, fresh);
    original.outputs.pcm[0] += 0.25;
    try t.expectError(error.OutputMismatch, compare(original, fresh));
    original.outputs = saved.*;
    original.outputs.schedules[0].?.receipts[0].executed_prefix_count += 1;
    try t.expectError(error.OutputMismatch, compare(original, fresh));
    original.outputs = saved.*;
    original.outputs.schedules[0].?.admission.?.disposition = .rejected;
    try t.expectError(error.OutputMismatch, compare(original, fresh));
    original.outputs = saved.*;
    original.outputs.schedules[0].?.receipts[0].reason = .invalid_state;
    try t.expectError(error.OutputMismatch, compare(original, fresh));
    original.outputs = saved.*;
}

const StopProbe = struct {
    run: *f.Fixture,
    bridge: *w.Bridge,
    session: w.Session,
    checked: bool = false,
    failed: bool = false,
    fn hook(raw: *anyopaque, stage: rt.scheduler.GateStage) void {
        const self: *StopProbe = @ptrCast(@alignCast(raw));
        if (stage != .acquire_scan or self.checked) return;
        self.checked = true;
        const terminal = self.bridge.terminal(self.session) catch {
            self.failed = true;
            return;
        };
        if (terminal != null or self.run.renderer.callObservation().sequence & 1 != 1) self.failed = true;
    }
};

test "pending stop closes only after the actual even Render call boundary and retains attachment until drain" {
    const run = try f.Fixture.create(.{});
    defer {
        _ = run.finish() catch unreachable;
    }
    const e = try a.create(Evidence);
    defer a.destroy(e);
    e.* = .{};
    var attached = try Attached.init(run);
    var closed = false;
    defer if (!closed) attached.close(run, e) catch unreachable;
    try attached.render.requestStop(attached.render_session);
    try t.expect(try attached.render.terminal(attached.render_session) == null);
    var probe: StopProbe = .{ .run = run, .bridge = attached.render, .session = attached.render_session };
    run.control.scheduled.test_hook = .{ .context = &probe, .call = StopProbe.hook };
    var pcm: [f.quantum * 2]f32 = undefined;
    run.renderer.render(&pcm, f.quantum, 2);
    run.control.scheduled.test_hook = null;
    try t.expect(probe.checked and !probe.failed);
    const terminal = (try attached.render.terminal(attached.render_session)).?;
    try t.expect(!terminal.incomplete);
    try t.expectEqual(@as(u64, 1), terminal.calls_closed);
    try t.expectEqual(run.renderer.callObservation().sequence, terminal.final_call_sequence);
    try t.expectEqual(@as(u64, 0), terminal.final_call_sequence & 1);
    const q = try run.renderer.acquireDeviceQuiescence();
    const refused = run.renderer.detachRenderCausalWitness(q, attached.render_session);
    try run.renderer.releaseDeviceQuiescence(q);
    try t.expectError(error.Undrained, refused);
    try attached.close(run, e);
    closed = true;
}

fn budgetScenario(frames: u32, iterations: usize, drain_each: bool, failure: w.Failure) !void {
    const observed = try f.Fixture.create(.{});
    defer {
        _ = observed.finish() catch unreachable;
    }
    const plain = try f.Fixture.create(.{});
    defer {
        _ = plain.finish() catch unreachable;
    }
    const e = try a.create(Evidence);
    defer a.destroy(e);
    e.* = .{};
    var attached = try Attached.init(observed);
    var closed = false;
    defer if (!closed) attached.close(observed, e) catch unreachable;
    var x: [512]f32 = undefined;
    var y: [512]f32 = undefined;
    for (0..iterations) |_| {
        observed.renderer.render(x[0 .. frames * 2], frames, 2);
        plain.renderer.render(y[0 .. frames * 2], frames, 2);
        try t.expect(pcmBitsEqual(x[0 .. frames * 2], y[0 .. frames * 2]));
        if (drain_each) while (try attached.render.pop(attached.render_session) != null) {};
    }
    const status = try attached.render.status(attached.render_session);
    try t.expect(status.incomplete and status.suppressed_work and status.refused_events == 1);
    try t.expectEqual(failure, status.failure);
    const published = status.events_published;
    observed.renderer.render(x[0..64], f.quantum, 2);
    plain.renderer.render(y[0..64], f.quantum, 2);
    try t.expect(pcmBitsEqual(x[0..64], y[0..64]));
    try t.expectEqual(published, (try attached.render.status(attached.render_session)).events_published);
    try attached.close(observed, e);
    closed = true;
    try t.expect(e.terminal.incomplete and e.terminal.suppressed_work);
    try t.expectEqual(failure, e.terminal.failure);
}

test "ring call and session capture limits latch permanently incomplete while same-engine PCM continues unchanged" {
    try t.expect(@sizeOf(w.Event) <= 512);
    try t.expectEqual(@as(usize, 256), w.slot_capacity);
    try t.expectEqual(@as(u32, 64), w.events_per_call);
    try t.expectEqual(@as(u64, 4096), w.events_per_session);
    try budgetScenario(32, 13, false, .queue_full);
    try budgetScenario(256, 1, false, .call_budget);
    try budgetScenario(32, 200, true, .session_budget);
}

test "adapter and actual immediate lane activity fail closed instead of claiming a supported direct causal cut" {
    for ([_]bool{ false, true }) |adapter_case| {
        const run = try f.Fixture.create(.{});
        defer {
            _ = run.finish() catch unreachable;
        }
        const e = try a.create(Evidence);
        defer a.destroy(e);
        e.* = .{};
        var attached = try Attached.init(run);
        var closed = false;
        defer if (!closed) attached.close(run, e) catch unreachable;
        var pcm: [64]f32 = undefined;
        if (adapter_case) {
            var adapter = try f.audio.device.RuntimeFixedQuantumAdapter.init(run.renderer, f.quantum, 2);
            try adapter.renderChecked(&pcm, f.quantum);
        } else {
            try run.control.submitBus(.{ .bus = .music, .gain = 0.25, .ramp_frames = 1 });
            try run.pump();
            run.renderer.render(&pcm, f.quantum, 2);
        }
        try attached.close(run, e);
        closed = true;
        try t.expect(e.terminal.incomplete);
        try t.expectEqual(if (adapter_case) w.Failure.unsupported_adapter else w.Failure.unsupported_immediate, e.terminal.failure);
    }
}
